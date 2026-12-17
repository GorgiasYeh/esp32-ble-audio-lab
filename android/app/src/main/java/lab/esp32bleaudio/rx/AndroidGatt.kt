// GattLink 的 Android 實作：包 BluetoothGatt，並把藍牙開關、配對狀態的廣播轉給 GattLink。
package lab.esp32bleaudio.rx

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import java.util.UUID
import lab.esp32bleaudio.core.Bytes
import lab.esp32bleaudio.core.GattClient
import lab.esp32bleaudio.core.GattLink
import lab.esp32bleaudio.core.PairingCode
import lab.esp32bleaudio.core.ProtocolV2
import lab.esp32bleaudio.core.Scheduler

/** 權限在執行中可能被收回，所以每個藍牙呼叫都擋 SecurityException。 */
private inline fun bt(block: () -> Boolean): Boolean = try {
    block()
} catch (e: SecurityException) {
    Log.w("ErhYu", "沒有藍牙權限", e)
    false
}

@SuppressLint("MissingPermission") // 見 bt()
class AndroidGatt(
    private val context: Context,
    val device: BluetoothDevice,
    /** 選擇器給的名稱；系統還沒有名稱時用。 */
    private val fallbackName: String,
    private val link: GattLink,
    private val scheduler: Scheduler,
) : GattClient {
    // 只在 scheduler 執行緒上讀寫
    private var gatt: BluetoothGatt? = null
    private var callback: Callback? = null

    override val name: String get() = runCatching { device.name }.getOrNull() ?: fallbackName
    override val bonded: Boolean get() = bt { device.bondState == BluetoothDevice.BOND_BONDED }

    override fun connect(auto: Boolean): Boolean = bt {
        val cb = Callback()
        callback = cb
        gatt = device.connectGatt(context, auto, cb, BluetoothDevice.TRANSPORT_LE)
        gatt != null
    }

    override fun close() {
        callback = null
        bt { gatt?.disconnect(); gatt?.close(); true }
        gatt = null
    }

    override fun createBond(): Boolean = bt { device.bondState == BluetoothDevice.BOND_BONDING || device.createBond() }
    override fun requestMtu(mtu: Int): Boolean = bt { gatt?.requestMtu(mtu) == true }
    override fun discoverServices(): Boolean = bt { gatt?.discoverServices() == true }
    override fun read(characteristic: UUID): Boolean = bt { find(characteristic)?.let { gatt?.readCharacteristic(it) } == true }

    override fun subscribe(characteristic: UUID): Boolean = bt {
        val g = gatt ?: return@bt false
        val c = find(characteristic) ?: return@bt false
        val d = c.getDescriptor(CCCD) ?: return@bt false
        // 兩步都要：前者讓系統把 notify 交給 App，後者才是告訴裝置開始送
        if (!g.setCharacteristicNotification(c, true)) return@bt false
        val on = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
        if (Build.VERSION.SDK_INT >= 33) g.writeDescriptor(d, on) == BluetoothStatusCodes.SUCCESS
        else @Suppress("DEPRECATION") { d.value = on; g.writeDescriptor(d) }
    }

    override fun write(characteristic: UUID, data: Bytes): Boolean = bt {
        val g = gatt ?: return@bt false
        val c = find(characteristic) ?: return@bt false
        val type = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        if (Build.VERSION.SDK_INT >= 33) g.writeCharacteristic(c, data.toByteArray(), type) == BluetoothStatusCodes.SUCCESS
        else @Suppress("DEPRECATION") { c.writeType = type; c.value = data.toByteArray(); g.writeCharacteristic(c) }
    }

    private fun find(ch: UUID) = gatt?.getService(ProtocolV2.SERVICE_UUID)?.getCharacteristic(ch)

    /** 每次連線一個。系統在 binder 執行緒呼叫；轉到 scheduler 後，已經關掉的連線的回呼就丟掉。 */
    private inner class Callback : BluetoothGattCallback() {
        private fun post(block: GattLink.() -> Unit) = scheduler.post { if (callback === this) link.block() }

        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) = post {
            if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) onConnected()
            else if (newState == BluetoothProfile.STATE_DISCONNECTED) onDisconnected(status)
        }
        override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) = post { onMtu(mtu, status == 0) }
        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) = post {
            onServices(status == 0 && ALL.all { find(it) != null })
        }
        override fun onServiceChanged(g: BluetoothGatt) = post { onServiceChanged() }
        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) = post {
            if (d.uuid == CCCD) onSubscribed(d.characteristic.uuid, status == 0, status in AUTH_ERRORS)
        }
        override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) = post { onWritten(c.uuid, status) }

        // Android 13 起呼叫帶 value 的版本；較舊的版本要在回呼裡馬上複製 c.value（下一則 notify 會蓋掉它）
        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray, status: Int) =
            post { onRead(c.uuid, Bytes(value), status == 0, status in AUTH_ERRORS) }
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) =
            Bytes(value).let { data -> post { onNotify(c.uuid, data) } }

        @Deprecated("Android 12")
        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) {
            @Suppress("DEPRECATION") onCharacteristicRead(g, c, c.value?.clone() ?: ByteArray(0), status)
        }
        @Deprecated("Android 12")
        override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) {
            @Suppress("DEPRECATION") onCharacteristicChanged(g, c, c.value?.clone() ?: return)
        }
    }

    private companion object {
        val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
        val ALL = listOf(ProtocolV2.AUDIO_UUID, ProtocolV2.CONTROL_UUID, ProtocolV2.STATUS_UUID, ProtocolV2.FILE_UUID)
        /** insufficient authentication / authorization / encryption，以及 Android 內部的 GATT_AUTH_FAIL。 */
        val AUTH_ERRORS = setOf(5, 8, 15, 137)
    }
}

/** 藍牙開關、權限、配對狀態。 */
class BluetoothMonitor(private val context: Context, private val link: GattLink, private val target: () -> String?) {
    private val adapter: BluetoothAdapter? = context.getSystemService(BluetoothManager::class.java)?.adapter

    /** 配對中、要跟裝置比對的數字（「857 467」）；配對結束後是 null。 */
    var pairingCode by mutableStateOf<String?>(null); private set

    init {
        val filter = IntentFilter().apply {
            addAction(BluetoothAdapter.ACTION_STATE_CHANGED)
            addAction(BluetoothDevice.ACTION_BOND_STATE_CHANGED)
            // 系統的配對視窗不一定會跳（Samsung 對 CompanionDeviceManager 登記過的裝置直接接受），App 自己顯示數字。
            // 只讀數字，不回應也不攔截，系統照常處理。
            addAction(BluetoothDevice.ACTION_PAIRING_REQUEST)
            if (Build.VERSION.SDK_INT >= 36) addAction(BluetoothDevice.ACTION_KEY_MISSING)
        }
        context.registerReceiver(object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                if (i.action == BluetoothAdapter.ACTION_STATE_CHANGED) return refresh()
                val d = IntentCompat.getParcelableExtra(i, BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                if (d == null || d.address != target()) return
                when (i.action) {
                    BluetoothDevice.ACTION_PAIRING_REQUEST -> pairingCode = PairingCode.display(
                        i.getIntExtra(BluetoothDevice.EXTRA_PAIRING_VARIANT, -1), i.getIntExtra(BluetoothDevice.EXTRA_PAIRING_KEY, -1),
                    )
                    BluetoothDevice.ACTION_BOND_STATE_CHANGED -> when (i.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, -1)) {
                        BluetoothDevice.BOND_BONDED -> { pairingCode = null; link.onBond(true) }
                        BluetoothDevice.BOND_NONE -> { pairingCode = null; link.onBond(false) }
                    }
                    else -> link.onKeyMissing()
                }
            }
        }, filter)
        refresh()
    }

    val enabled: Boolean get() = adapter?.isEnabled == true

    /** 藍牙開關或權限可能變了（廣播、回到 App、剛給完權限）。 */
    fun refresh() = link.setUnavailable(
        when {
            adapter == null -> "這台手機不支援藍牙"
            !hasPermission(context) -> "沒有「鄰近裝置」權限"
            !adapter.isEnabled -> "藍牙關閉"
            else -> null
        },
    )

    companion object {
        fun hasPermission(c: Context) =
            ContextCompat.checkSelfPermission(c, Manifest.permission.BLUETOOTH_CONNECT) == PackageManager.PERMISSION_GRANTED
    }
}
