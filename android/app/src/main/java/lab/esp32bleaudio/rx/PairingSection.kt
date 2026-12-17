// 「裝置」分頁的 BLE 設定：新增裝置、配對提示、解除配對。對應 iOS ContentView 的 PairingSection。
package lab.esp32bleaudio.rx

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.content.Intent
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp

/** 權限 → 開藍牙 → 系統選擇器，一步接一步；回傳「開始」。 */
@Composable
fun rememberAddDevice(rx: RxController): () -> Unit {
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { r ->
        if (r.resultCode == Activity.RESULT_OK) rx.setup.onPicked(r.data)
    }
    val search = { rx.setup.search { picker.launch(IntentSenderRequest.Builder(it).build()) } }
    val enable = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { r ->
        if (r.resultCode == Activity.RESULT_OK) search()
    }
    val permissions = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
        rx.bluetooth.refresh()
        // 通知權限沒給也能用，只是看不到連線通知
        if (granted[Manifest.permission.BLUETOOTH_CONNECT] == true) {
            if (rx.bluetooth.enabled) search() else enable.launch(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE))
        }
    }
    return {
        permissions.launch(buildList {
            add(Manifest.permission.BLUETOOTH_CONNECT)
            if (Build.VERSION.SDK_INT >= 33) add(Manifest.permission.POST_NOTIFICATIONS)
        }.toTypedArray())
    }
}

@Composable
fun PairingSection(rx: RxController) {
    val s = rx.snapshot
    val setup = rx.setup
    val add = rememberAddDevice(rx)
    var confirm by remember { mutableStateOf(false) }
    Section("配對") {
        rx.bluetooth.pairingCode?.let { PairingCodeCard(it) }
        val t = setup.target
        if (t == null) {
            Note("讓裝置在出廠狀態，或在裝置上選「配對新手機」，再按「新增裝置」。第一次連線時，確認手機與裝置上的 6 位數字相同。")
            Button(onClick = add, enabled = !setup.searching) { Text(if (setup.searching) "搜尋中…" else "新增裝置") }
        } else {
            InfoRow("已設定的裝置", t.name)
            if (s.pairingLost) Warn("裝置上已經沒有這支手機的配對資料（可能被重置過）。請移除裝置，再重新新增。")
            if (s.pairingFailed) Warn("配對沒有完成。請在裝置上選「配對新手機」，再按「連線」重試。")
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(onClick = { confirm = true }, enabled = !s.unpairing) { Text(if (s.unpairing) "解除中…" else "解除配對") }
            }
        }
        setup.error?.let { Warn(it) }
        rx.setupNote?.let { Note(it) }
    }
    if (confirm) AlertDialog(
        onDismissRequest = { confirm = false },
        title = { Text("解除配對？") },
        text = { Text(if (s.ready) "裝置會刪除這支手機的配對資料。已同步的錄音會保留。" else "裝置沒有連線，只會清掉手機這邊。裝置上的配對資料要在裝置的「連線設定」裡重置。") },
        confirmButton = { TextButton(onClick = { confirm = false; rx.unpair() }) { Text("解除配對", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { confirm = false }) { Text("取消") } },
    )
}

/** 配對中：大字顯示要比對的數字。系統不一定會跳自己的視窗，這是使用者唯一能比對的地方。 */
@Composable
private fun PairingCodeCard(code: String) = Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.primaryContainer)) {
    Column(Modifier.fillMaxWidth().padding(16.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text("配對中：確認裝置上的數字", style = MaterialTheme.typography.titleSmall)
        Text(code, style = MaterialTheme.typography.displayMedium, fontWeight = FontWeight.Bold, modifier = Modifier.semantics { contentDescription = "配對數字 $code" })
        Text("一樣才在裝置上按確認；不一樣就在裝置上按取消。", style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center)
    }
}

@Composable
private fun Warn(text: String) = Text(text, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium)
