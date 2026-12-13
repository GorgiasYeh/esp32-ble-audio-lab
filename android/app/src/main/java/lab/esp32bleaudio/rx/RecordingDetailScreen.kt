// 一段錄音的詳細頁：播放、摘要、翻譯、逐字稿（點一句從那裡播、長按翻譯那句）。對應 iOS RecordingDetailView.swift。
package lab.esp32bleaudio.rx

import android.content.ClipData
import android.content.ClipboardManager
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import lab.esp32bleaudio.core.RecordingMeta
import lab.esp32bleaudio.core.Summary
import lab.esp32bleaudio.core.Transcript
import lab.esp32bleaudio.core.TranslatedNotes

@Composable
fun RecordingDetailScreen(store: RecordingStore, notes: NotesStore, m: RecordingMeta, live: Boolean, onBack: () -> Unit, onSettings: () -> Unit) {
    val t = notes.transcripts[m.id]
    val tr = notes.translations[m.id]
    var showTranslated by rememberSaveable(m.id) { mutableStateOf(false) }
    // 翻好就切到譯文（進頁面時已經有的不切）
    var seen by remember(m.id) { mutableStateOf(tr) }
    LaunchedEffect(tr) { if (tr != null && tr != seen) showTranslated = true; seen = tr }
    LaunchedEffect(m.id) { notes.refreshModels() }
    val shown = tr.takeIf { showTranslated }
    // 重轉過的逐字稿句數不同，舊譯文對不上就顯示原文
    val lines = shown?.segments?.takeIf { it.size == t?.segments?.size }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            TextButton(onClick = onBack, contentPadding = PaddingValues(0.dp)) { Text("‹ 錄音") }
            Text((shown?.summary ?: notes.summaries[m.id]?.content ?: shown?.draft ?: notes.drafts[m.id]?.content)?.title ?: "第 ${m.session} 段", style = MaterialTheme.typography.titleLarge)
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
        if (tr != null) item {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(!showTranslated, { showTranslated = false }, { Text("原文") })
                FilterChip(showTranslated, { showTranslated = true }, { Text("譯文（${TranslatedNotes.displayName(tr.target)}）") })
            }
        }
        item { SummarySection(notes, m, t, shown?.summary, onSettings) }
        notes.drafts[m.id]?.let { d ->
            item { Section("草稿（iPhone 上產生）") { SummaryContent(shown?.draft ?: d.content); Note("小模型可能把例子歸錯，重要內容請對照逐字稿或 Claude 摘要。") } }
        }
        if (t != null && t.segments.isNotEmpty()) item { TranslationSection(notes, m, t) }
        item {
            Text("逐字稿", style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            when {
                t == null -> Note("還沒有逐字稿。Android 的轉文字還沒做，要先在手機上確認支援繁體中文。")
                t.segments.isEmpty() -> Note("沒有辨識到說話。")
                else -> {
                    if (t.isStale(m)) Text("⚠ 錄音檔更新過，逐字稿可能不完整", color = WarnOrange, style = MaterialTheme.typography.bodySmall)
                    Note("${t.locale}・${t.engine}。點一句從那裡播放，長按可以翻譯或拷貝。")
                    OutlinedButton(onClick = { notes.shareTranscript(m) }) { Text("分享逐字稿") }
                }
            }
        }
        if (t != null) items(t.lines(m.markers)) { line ->
            when (line) {
                is Transcript.Line.Mark ->
                    Text("⚑ 標記 ${line.index}・${Transcript.timestamp(line.time)}", color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelLarge)
                is Transcript.Line.Sentence -> SentenceRow(
                    line, lines?.get(line.index) ?: line.segment.text,
                    onPlay = { if (!live) store.play(m, (line.time * 1000).toLong()) },
                    onTranslate = { notes.translateLine(line.segment.text, t) },
                )
            }
        }
    }
    notes.lineTranslation?.let { (text, result) ->
        AlertDialog(
            onDismissRequest = notes::closeLineTranslation, title = { Text("翻譯") },
            text = { Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { Note(text); Text(result ?: "翻譯中…（第一次要下載語言模型）") } },
            confirmButton = { TextButton(onClick = notes::closeLineTranslation) { Text("好") } },
        )
    }
    ErrorDialog(store.error) { store.error = null }
    ErrorDialog(notes.error) { notes.error = null }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SentenceRow(line: Transcript.Line.Sentence, text: String, onPlay: () -> Unit, onTranslate: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val clipboard = LocalContext.current.getSystemService(ClipboardManager::class.java)
    Box {
        Row(
            Modifier.fillMaxWidth().combinedClickable(onLongClick = { menu = true }, onClick = onPlay).padding(vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(Transcript.timestamp(line.time), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Text(text, Modifier.weight(1f))
        }
        DropdownMenu(menu, { menu = false }) {
            DropdownMenuItem({ Text("翻譯這句") }, { menu = false; onTranslate() })
            DropdownMenuItem({ Text("從這裡播放") }, { menu = false; onPlay() })
            DropdownMenuItem({ Text("拷貝") }, { menu = false; clipboard.setPrimaryClip(ClipData.newPlainText("逐字稿", text)) })
        }
    }
}

@Composable
private fun TranslationSection(notes: NotesStore, m: RecordingMeta, t: Transcript) {
    val target = notes.targetFor(t)
    val existing = notes.translations[m.id]
    val progress = notes.translating[m.id]
    var menu by remember { mutableStateOf(false) }
    Section("翻譯（手機上・免費）") {
        when {
            progress == null -> {
                Box {
                    OutlinedButton(onClick = { menu = true }) { Text("翻成：${TranslatedNotes.displayName(target)} ▾") }
                    DropdownMenu(menu, { menu = false }) {
                        for (id in notes.targetChoices(t.locale)) {
                            val state = when (notes.isModelReady(t.locale, id)) { true -> "　✓ 已下載"; false -> "　↓ 需下載"; null -> "" }
                            DropdownMenuItem({ Text(TranslatedNotes.displayName(id) + state) }, { menu = false; notes.translationTarget = id })
                        }
                    }
                }
                if (existing != null && existing.target != target) Note("目前的譯文是${TranslatedNotes.displayName(existing.target)}。")
                else if (notes.isTranslationStale(m)) Text("⚠ 逐字稿、摘要或草稿改過，譯文可能過期", color = WarnOrange, style = MaterialTheme.typography.bodySmall)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(onClick = { notes.translate(m) }) { Text(if (existing?.target == target) "重新翻譯" else "翻譯") }
                    if (existing != null) OutlinedButton(onClick = { notes.shareTranslation(m) }) { Text("分享譯文") }
                }
            }
            progress < 0 -> { Text("下載語言模型中…"); LinearProgressIndicator(Modifier.fillMaxWidth()) }
            else -> { Text("翻譯中…"); LinearProgressIndicator({ progress }, Modifier.fillMaxWidth()) }
        }
        notes.translationErrors[m.id]?.let { Text("⚠ $it", color = WarnOrange, style = MaterialTheme.typography.bodySmall) }
        Note("在手機上翻逐字稿與摘要：文字不離開手機、不花錢。「↓」的語言第一次要下載模型（每種約 30 MB）。口語、專有名詞和辨識錯字會照翻，摘要的譯文最可靠。")
    }
}

@Composable
private fun SummarySection(notes: NotesStore, m: RecordingMeta, t: Transcript?, translated: Summary.Content?, onSettings: () -> Unit) {
    val s = notes.summaries[m.id]
    val busy = m.id in notes.summarizing
    Section("摘要（Claude）") {
        if (s != null) SummaryContent(translated ?: s.content)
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
