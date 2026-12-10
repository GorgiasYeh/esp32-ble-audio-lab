// 「裝置」分頁：連線狀態、從 App 錄音、收包統計、虛擬裝置面板。
package lab.esp32bleaudio.rx

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import lab.esp32bleaudio.core.LinkState
import lab.esp32bleaudio.core.StatusSnapshot

@Composable
fun DeviceScreen(rx: RxController) {
    Column(
        Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        Text("虛擬裝置", style = MaterialTheme.typography.titleLarge)
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                val ready = rx.linkState == LinkState.Ready
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("連線：${rx.linkState.label}", Modifier.weight(1f))
                    if (ready) Text("MTU ${rx.mtu}", color = Color.Gray)
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (rx.linkState == LinkState.Idle) Button(onClick = rx::connect) { Text("連線") }
                    else OutlinedButton(onClick = rx::disconnect) { Text("中斷") }
                }
                val recording = rx.deviceStatus?.state == StatusSnapshot.State.RECORDING
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (recording) {
                        Button(onClick = rx::stopRecording, enabled = ready) { Text("停止錄音") }
                        OutlinedButton(onClick = rx::addMarker, enabled = ready) { Text("標記") }
                    } else {
                        Button(onClick = rx::startRecording, enabled = ready) { Text("開始錄音") }
                    }
                }
                HorizontalDivider()
                val s = rx.stats
                Text("session ${s.session ?: "-"}・封包 ${s.packets}・frame ${s.frames}・遺失 ${s.lost}・${s.kbytes} KB",
                    style = MaterialTheme.typography.bodySmall)
                rx.deviceStatus?.let {
                    Text("裝置：${if (it.state == StatusSnapshot.State.RECORDING) "錄音中" else "待機"}・未同步 ${it.unsyncedFiles} 段・可錄 ${it.freeMinutes} 分",
                        style = MaterialTheme.typography.bodySmall, color = Color.Gray)
                }
            }
        }
        Card(Modifier.fillMaxWidth()) { VirtualDevicePanel(rx.panel, Modifier.padding(16.dp)) }
        Text("Log", style = MaterialTheme.typography.titleSmall)
        rx.log.take(30).forEach { Text(it, style = MaterialTheme.typography.bodySmall, color = Color.Gray) }
    }
}
