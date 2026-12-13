// 「診斷」分頁：收包統計、系統狀態、log。對應 iOS ContentView 的 DiagnosticsTab。
package lab.esp32bleaudio.rx

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import lab.esp32bleaudio.core.LinkKind
import lab.esp32bleaudio.core.ProtocolSelfTest.Outcome

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun DiagnosticsScreen(rx: RxController) {
    val s = rx.snapshot
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
        item { Text("診斷", style = MaterialTheme.typography.titleLarge) }
        item {
            Section("連線") {
                InfoRow("狀態", s.link.label)
                InfoRow("MTU", if (s.mtu > 0) "${s.mtu}" else "—")
                InfoRow("斷線次數", "${s.disconnects}")
            }
        }
        item {
            Section("串流統計（以 frame 計）") {
                InfoRow("收到封包", "${s.received}")
                InfoRow("收到 frame", "${s.receivedFrames}")
                InfoRow("遺失（seq 缺口）", "${s.lost}", highlight = s.lost > 0)
                InfoRow("最大單次缺口", "${s.maxGap}")
                InfoRow("重複 / 亂序補到", "${s.duplicates} / ${s.outOfOrder}")
                InfoRow("補傳補回", "${s.recovered}")
                InfoRow("段數", "${s.segments}")
                InfoRow("最後 seq", s.lastSeq?.toString() ?: "—")
                InfoRow("吞吐量（1 秒）", "%.2f KB/s".format(s.kBps1s))
                InfoRow("吞吐量（平均）", "%.2f KB/s".format(s.kBpsAvg))
            }
        }
        item { SelfTestSection(rx) }
        if (s.linkKind == LinkKind.BLE) item {
            Section("配對") {
                InfoRow("已設定的裝置", rx.setup.target?.name ?: "—")
                OutlinedButton(onClick = rx::resetSetup, enabled = rx.setup.target != null) { Text("移除裝置（只清手機這邊）") }
                Note("兩邊配對資料不一致時用。之後到「裝置」分頁重新新增；裝置那邊用「連線設定 > 重置」清。")
            }
        }
        item {
            Section("系統") {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("前景時保持螢幕常亮", Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
                    Switch(rx.keepScreenOn, onCheckedChange = { rx.keepScreenOn = it })
                }
                InfoRow("App 狀態", s.context.appState)
                InfoRow("通話", s.context.callState)
                InfoRow("Log 檔", s.logFile)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(onClick = { rx.engine.resetStats() }) { Text("重設統計") }
                    OutlinedButton(onClick = { rx.engine.newLogFile() }) { Text("開新 log 檔") }
                    OutlinedButton(onClick = rx::shareLog, enabled = s.logFile.isNotEmpty()) { Text("分享 log 檔") }
                }
            }
        }
        item { Text("最近事件", style = MaterialTheme.typography.titleSmall) }
        items(rx.events) {
            Text(it, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
        }
    }
}

@Composable
private fun SelfTestSection(rx: RxController) {
    val s = rx.snapshot
    Section("協定自我測試") {
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton(onClick = { rx.engine.runSelfTest() }, enabled = s.ready && !s.selfTestRunning) {
                Text(if (s.selfTestRunning) "測試中…" else "執行（約 6 秒）")
            }
            if (s.selfTestReport != null) OutlinedButton(onClick = { rx.shareSelfTest() }) { Text("分享報告") }
        }
        s.selfTestSummary?.let { sum ->
            val ok = s.selfTestChecks.isNotEmpty() && s.selfTestChecks.all { it.outcome == Outcome.PASS }
            Text(sum, style = MaterialTheme.typography.titleMedium, color = if (ok) Color(0xFF2E7D32) else MaterialTheme.colorScheme.error)
        }
        s.selfTestChecks.forEach { c ->
            val (mark, color) = when (c.outcome) {
                Outcome.PASS -> "✓" to Color(0xFF2E7D32)
                Outcome.FAIL -> "✗" to MaterialTheme.colorScheme.error
                Outcome.SKIP -> "–" to MaterialTheme.colorScheme.onSurfaceVariant
            }
            Text("$mark ${c.id}. ${c.title}", style = MaterialTheme.typography.bodyMedium, color = color)
            Note(c.detail)
        }
        Note("依 ble-gatt.md 逐條驗收目前連線的裝置。裝置要在待機；會錄約 3 秒，驗完只刪除那一段，其他檔案不動。")
    }
}
