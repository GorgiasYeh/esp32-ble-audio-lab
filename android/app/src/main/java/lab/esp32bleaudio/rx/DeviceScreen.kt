// 「裝置」分頁：連線、虛擬裝置面板、裝置狀態、從 App 操作、本次接收、補傳、故障注入、同步。對應 iOS ContentView 的 DeviceTab。
package lab.esp32bleaudio.rx

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import lab.esp32bleaudio.core.FileSyncClient.Phase
import lab.esp32bleaudio.core.LinkKind
import lab.esp32bleaudio.core.LinkState
import lab.esp32bleaudio.core.ProtocolV2
import lab.esp32bleaudio.core.RxSnapshot
import lab.esp32bleaudio.core.VirtualDevice
import lab.esp32bleaudio.core.label

@Composable
fun DeviceScreen(rx: RxController) {
    val s = rx.snapshot
    val engine = rx.engine
    Column(
        Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text("耳語", style = MaterialTheme.typography.titleLarge)
        Section("連線") {
            Choice("裝置來源", listOf(LinkKind.VIRTUAL to "虛擬裝置", LinkKind.BLE to "BLE"), s.linkKind, true, rx::switchLink)
            InfoRow("狀態", s.link.label)
            InfoRow("裝置", s.deviceName.ifEmpty { "—" })
            s.deviceInfo?.let { InfoRow("韌體／協定", "${it.firmware}・v${it.protoMajor}.${it.protoMinor}") }
            if (s.link == LinkState.Idle || s.link is LinkState.Unavailable) {
                Button(onClick = engine::connect, enabled = s.link == LinkState.Idle && (s.linkKind == LinkKind.VIRTUAL || rx.setup.target != null)) { Text("連線") }
            } else OutlinedButton(onClick = engine::disconnect) { Text("中斷連線") }
        }
        if (s.linkKind == LinkKind.BLE) PairingSection(rx)
        Section("從 App 操作") {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (s.recording) {
                    Button(onClick = engine::stopRecording, enabled = s.ready) { Text("停止錄音") }
                    OutlinedButton(onClick = engine::addMarker, enabled = s.ready) { Text("加標記") }
                } else {
                    Button(onClick = engine::startRecording, enabled = s.ready) { Text("開始錄音") }
                }
            }
            s.lastError?.let { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium) }
            s.lastWarning?.let { Text(it, color = MaterialTheme.colorScheme.tertiary, style = MaterialTheme.typography.bodyMedium) }
        }
        if (s.linkKind == LinkKind.VIRTUAL) Section("虛擬裝置（裝置本身的操作）") { VirtualDevicePanel(rx.panel) }
        Section("裝置狀態（以裝置為準）") {
            val d = s.device
            if (d == null) Note("尚未收到裝置狀態") else {
                InfoRow("狀態", if (s.recording) "● 錄音中（第 ${d.session} 段）" else "待機", highlight = s.recording)
                if (s.recording) InfoRow("標記", "${d.markers}")
                InfoRow("最近變化來源", d.source.label)
                InfoRow("電量", "${d.batteryPercent}%${if (d.charging) "（充電中）" else ""}")
                InfoRow("剩餘可錄", "${d.freeMinutes / 60} 小時 ${d.freeMinutes % 60} 分")
                InfoRow("未同步檔案", "${d.unsyncedFiles}")
                InfoRow("已對時", if (d.timeValid) "是" else "否")
            }
        }
        s.liveFile?.let { f ->
            Section("本次接收（即時串流存檔）") {
                InfoRow("檔案", f.fileName)
                InfoRow("已接收", minSec(f.frames * ProtocolV2.FRAME_MS))
                InfoRow("目前缺 frame", "${f.lostFrames}", highlight = f.lostFrames > 0)
                InfoRow("補傳補回", "${f.recoveredFrames ?: 0} frame")
                InfoRow("標記", "${f.markers.size}")
                if (f.joinedLate) Note("中途才連上：開頭由補傳要回來；停止後也會從裝置讀完整檔")
            }
        }
        Section("補傳（斷線、掉包的缺口）") {
            InfoRow("進行中", s.resendInFlight?.let { "seq ${it.first}…${it.last}" } ?: "—")
            InfoRow("請求次數", "${s.resendRequests}")
            InfoRow("補回 frame（本次統計）", "${s.recovered}")
        }
        if (s.faultSupported) FaultSection(s, engine::setFault)
        Section("同步（裝置上的檔案 → App）") {
            InfoRow("進度", describe(s))
            (s.sync.phase as? Phase.Reading)?.takeIf { it.total > 0 }?.let { p ->
                LinearProgressIndicator(progress = { p.received.toFloat() / p.total }, Modifier.fillMaxWidth())
            }
            InfoRow("已同步", "${s.syncCompleted} 段")
            InfoRow("續傳 / 缺塊重讀 / CRC 不符", "${s.syncResumed} / ${s.syncRereads} / ${s.syncCrcFailures}", highlight = s.syncCrcFailures > 0)
            s.syncLast?.let { Note(it) }
            TextButton(onClick = { engine.syncNow() }, enabled = s.ready) { Text("立即同步") }
            Note("連上時自動同步；錄音中也可以，即時串流優先。驗過 CRC 並存好後才刪除裝置上的檔案。")
        }
    }
}

private fun describe(s: RxSnapshot): String {
    val text = when (val p = s.sync.phase) {
        Phase.Idle -> return "閒置"
        Phase.Listing -> "列出裝置檔案"
        is Phase.Reading -> "讀取第 ${p.session} 段"
        is Phase.Markers -> "讀取第 ${p.session} 段的標記"
        is Phase.Deleting -> "已存好，刪除裝置上的第 ${p.session} 段"
    }
    return if (s.sync.fileCount > 0) "$text（${s.sync.fileIndex} / ${s.sync.fileCount}）" else text
}

/** 虛擬裝置的 setFault：掉包、隨機斷線、降速。設定存在裝置上（重連後仍有效）。 */
@Composable
private fun FaultSection(s: RxSnapshot, apply: (VirtualDevice.Fault) -> Unit) {
    val f = s.fault
    Section("故障注入（只有虛擬裝置）") {
        Choice("掉包", listOf(0 to "無", 50 to "5%", 100 to "10%", 200 to "20%"), f.dropPermille, s.ready) { apply(f.copy(dropPermille = it)) }
        Choice("隨機斷線", listOf(0L to "不斷", 10_000L to "約 10 秒", 30_000L to "約 30 秒"), f.disconnectAfterMs, s.ready) {
            apply(f.copy(disconnectAfterMs = it))
        }
        Choice("降速", listOf(0 to "無", 50 to "50%", 80 to "80%"), f.throttlePercent, s.ready) { apply(f.copy(throttlePercent = it)) }
        Note("掉包只影響 Audio 與 File（狀態與指令回應不丟）；斷線後約 0.5 秒自動重連。")
    }
}

@Composable
private fun <T> Choice(title: String, options: List<Pair<T, String>>, selected: T, enabled: Boolean, onSelect: (T) -> Unit) {
    Column {
        Text(title, style = MaterialTheme.typography.bodyMedium)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            options.forEach { (v, label) ->
                FilterChip(selected = v == selected, onClick = { onSelect(v) }, label = { Text(label) }, enabled = enabled)
            }
        }
    }
}
