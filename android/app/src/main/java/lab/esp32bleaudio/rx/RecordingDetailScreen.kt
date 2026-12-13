// 一段錄音的詳細頁：播放、摘要、逐字稿（點一句從那裡播）。對應 iOS RecordingDetailView.swift（草稿與翻譯在 A6）。
package lab.esp32bleaudio.rx

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import lab.esp32bleaudio.core.RecordingMeta
import lab.esp32bleaudio.core.Summary
import lab.esp32bleaudio.core.Transcript

@Composable
fun RecordingDetailScreen(store: RecordingStore, notes: NotesStore, m: RecordingMeta, live: Boolean, onBack: () -> Unit, onSettings: () -> Unit) {
    val t = notes.transcripts[m.id]
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            TextButton(onClick = onBack, contentPadding = PaddingValues(0.dp)) { Text("‹ 錄音") }
            Text(notes.summaries[m.id]?.content?.title ?: "第 ${m.session} 段", style = MaterialTheme.typography.titleLarge)
            Note("${dateText(m)}・${minSec(m.durationMs)}")
        }
        item {
            Section("播放") {
                Button(onClick = { store.togglePlay(m) }, enabled = !live) {
                    Text(if (store.playingId == m.id && !store.paused) "暫停" else "播放")
                }
                if (store.playingId == m.id) Progress(store, m)
            }
        }
        item { SummarySection(notes, m, t, onSettings) }
        item {
            Text("逐字稿", style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            when {
                t == null -> Note("還沒有逐字稿。Android 的轉文字還沒做，要先在手機上確認支援繁體中文。")
                t.segments.isEmpty() -> Note("沒有辨識到說話。")
                else -> {
                    if (t.isStale(m)) Text("⚠ 錄音檔更新過，逐字稿可能不完整", color = WarnOrange, style = MaterialTheme.typography.bodySmall)
                    Note("${t.locale}・${t.engine}。點一句從那裡播放。")
                    OutlinedButton(onClick = { notes.shareTranscript(m) }) { Text("分享逐字稿") }
                }
            }
        }
        if (t != null) items(t.lines(m.markers)) { line ->
            when (line) {
                is Transcript.Line.Mark ->
                    Text("⚑ 標記 ${line.index}・${Transcript.timestamp(line.time)}", color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelLarge)
                is Transcript.Line.Sentence -> Row(
                    Modifier.fillMaxWidth().clickable(enabled = !live) { store.play(m, (line.time * 1000).toLong()) }.padding(vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Text(Transcript.timestamp(line.time), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text(line.segment.text, Modifier.weight(1f))
                }
            }
        }
    }
    ErrorDialog(store.error) { store.error = null }
    ErrorDialog(notes.error) { notes.error = null }
}

@Composable
private fun SummarySection(notes: NotesStore, m: RecordingMeta, t: Transcript?, onSettings: () -> Unit) {
    val s = notes.summaries[m.id]
    val busy = m.id in notes.summarizing
    Section("摘要（Claude）") {
        if (s != null) SummaryContent(s.content)
        if (s != null && t != null && s.isStale(t)) Text("⚠ 逐字稿更新過，摘要可能過期", color = WarnOrange, style = MaterialTheme.typography.bodySmall)
        when {
            busy -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                CircularProgressIndicator(Modifier.size(20.dp)); Text("Claude 整理中…")
            }
            !notes.hasApiKey -> OutlinedButton(onClick = onSettings) { Text("設定 Claude API key 才能產生摘要") }
            else -> Button(onClick = { notes.summarize(m) }, enabled = t != null && t.segments.isNotEmpty()) { Text(if (s == null) "產生摘要" else "重新產生摘要") }
        }
        if (s != null) {
            OutlinedButton(onClick = { notes.shareSummary(m) }) { Text("分享摘要") }
            val time = s.createdAt.atZone(ZoneId.systemDefault()).format(DateTimeFormatter.ofPattern("MM/dd HH:mm"))
            Note("${s.model}・輸入 ${s.inputTokens} / 輸出 ${s.outputTokens} tokens・$time")
        } else Note(if (t == null) "要先有逐字稿。" else "會把逐字稿送到 Claude（約 US$0.01／3 分鐘）。")
    }
}

@Composable
private fun SummaryContent(c: Summary.Content) {
    Text(c.overview)
    for (s in c.sections) Points(s.heading, "・", s.points)
    if (c.decisions.isNotEmpty()) Points("決議", "✓ ", c.decisions)
    if (c.todos.isNotEmpty()) Points("待辦", "○ ", c.todos)
}

@Composable
private fun Points(heading: String, bullet: String, points: List<String>) = Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
    Text(heading, style = MaterialTheme.typography.titleMedium)
    points.forEach { Text(bullet + it, style = MaterialTheme.typography.bodyMedium) }
}

fun dateText(m: RecordingMeta): String = SimpleDateFormat("yyyy/MM/dd HH:mm", Locale.TAIWAN).format(Date(m.startMs))
