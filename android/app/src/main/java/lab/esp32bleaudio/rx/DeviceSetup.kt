// 首次設定與移除裝置（CompanionDeviceManager，ADR 0021 D1）。對應 iOS 的 AccessorySetup.swift。
package lab.esp32bleaudio.rx

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.companion.AssociationInfo
import android.companion.AssociationRequest
import android.companion.BluetoothLeDeviceFilter
import android.companion.CompanionDeviceManager
import android.content.Context
import android.content.Intent
import android.content.IntentSender
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.IntentCompat
import androidx.core.content.edit
import lab.esp32bleaudio.core.ProtocolV2

/**
 * 系統的選擇器只列出廣播我們 service UUID 的裝置（ESP32 與 mac-sim 都會），所以 App 不用掃描權限。
 * 選好之後 App 只連這一台；數字比對在第一次連線時由系統處理。只在主執行緒使用。
 */
class DeviceSetup(private val context: Context) {
    data class Target(val address: String, val name: String)

    var target by mutableStateOf<Target?>(null); private set
    var error by mutableStateOf<String?>(null); private set
    var searching by mutableStateOf(false); private set
    var onChange: ((Target?) -> Unit)? = null

    private val manager: CompanionDeviceManager? =
        if (context.packageManager.hasSystemFeature(PackageManager.FEATURE_COMPANION_DEVICE_SETUP))
            context.getSystemService(CompanionDeviceManager::class.java) else null
    private val prefs = context.getSharedPreferences("erh-yu", Context.MODE_PRIVATE)

    init { target = load() }

    private fun load(): Target? {
        val m = manager ?: return null
        val address = if (Build.VERSION.SDK_INT >= 33) m.myAssociations.lastOrNull()?.deviceMacAddress?.toString()
        else @Suppress("DEPRECATION") m.associations.lastOrNull()
        return address?.let { Target(it.uppercase(), prefs.getString(NAME_KEY, null) ?: "耳語 錄音機") }
    }

    fun device(t: Target): BluetoothDevice =
        context.getSystemService(BluetoothManager::class.java).adapter.getRemoteDevice(t.address)

    /** 開始搜尋；找到裝置後用 [launch] 打開系統選擇器，結果交給 [onPicked]。 */
    fun search(launch: (IntentSender) -> Unit) {
        val m = manager
        if (m == null) { error = "這台手機不支援系統的裝置設定"; return }
        error = null
        searching = true
        val filter = BluetoothLeDeviceFilter.Builder()
            .setScanFilter(ScanFilter.Builder().setServiceUuid(ParcelUuid(ProtocolV2.SERVICE_UUID)).build()).build()
        val request = AssociationRequest.Builder().addDeviceFilter(filter).build()
        runCatching {
            m.associate(request, object : CompanionDeviceManager.Callback() {
                override fun onAssociationPending(sender: IntentSender) { searching = false; launch(sender) }
                @Deprecated("Android 12")
                override fun onDeviceFound(sender: IntentSender) { searching = false; launch(sender) }
                override fun onAssociationCreated(info: AssociationInfo) {}
                override fun onFailure(e: CharSequence?) {
                    searching = false
                    error = if (e == "user_rejected") "沒有新增裝置。" else "找不到裝置（$e）。請確認裝置已開機，而且是出廠狀態或在「配對新手機」畫面。"
                }
            }, Handler(Looper.getMainLooper()))
        }.onFailure { searching = false; error = "無法搜尋裝置：${it.message}" }
    }

    @SuppressLint("MissingPermission")
    fun onPicked(data: Intent?) {
        val scan = data?.let { @Suppress("DEPRECATION") IntentCompat.getParcelableExtra(it, CompanionDeviceManager.EXTRA_DEVICE, ScanResult::class.java) }
        val shownName = if (Build.VERSION.SDK_INT >= 33) data?.let {
            IntentCompat.getParcelableExtra(it, CompanionDeviceManager.EXTRA_ASSOCIATION, AssociationInfo::class.java)
        }?.displayName?.toString() else null
        val name = scan?.scanRecord?.deviceName ?: shownName ?: runCatching { scan?.device?.name }.getOrNull()
        prefs.edit { if (name.isNullOrBlank()) remove(NAME_KEY) else putString(NAME_KEY, name) }
        target = load()
        error = null
        onChange?.invoke(target)
    }

    /** 移除設定好的裝置。回傳手機的配對資料是否也清掉了（Android 16 起 App 才有權限清）。 */
    @SuppressLint("MissingPermission") // 沒有權限時由 runCatching 接住
    fun remove(): Boolean {
        val m = manager ?: return true
        val bonded = target?.let { t -> runCatching { device(t).bondState != BluetoothDevice.BOND_NONE }.getOrDefault(true) } ?: false
        var unbonded = !bonded
        runCatching {
            if (Build.VERSION.SDK_INT >= 33) m.myAssociations.forEach { a ->
                if (Build.VERSION.SDK_INT >= 36 && bonded) unbonded = m.removeBond(a.id) || unbonded
                m.disassociate(a.id)
            } else @Suppress("DEPRECATION") m.associations.forEach { m.disassociate(it) }
        }.onFailure { error = "移除失敗：${it.message}" }
        target = load()
        onChange?.invoke(target)
        return unbonded
    }

    private companion object { const val NAME_KEY = "deviceName" }
}
