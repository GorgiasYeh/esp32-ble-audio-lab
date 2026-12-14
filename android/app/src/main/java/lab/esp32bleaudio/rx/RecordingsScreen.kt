// 「錄音」分頁：清單、播放、匯出 m4a、刪除。對應 iOS RecordingsView.swift。
package lab.esp32bleaudio.rx

import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay
import lab.esp32bleaudio.core.ProtocolV2
import lab.esp32bleaudio.core.RecordingMeta

@Composable
fun RecordingsScreen(store: RecordingStore, notes: NotesStore, liveId: String?, openId: String?, onOpen: (String?) -> Unit, onSettings: () -> Unit) {
    LaunchedEffect(store.items) { notes.load(store.items) }
    LaunchedEffect(liveId) { store.reload() }
    // 每次都從清單拿最新的（同步回來後 frames、標記會變）；被刪掉就回清單
    val open = store.items.firstOrNull { it.id == openId }
    val listState = rememberLazyListState()
    @Composable fun Detail(m: RecordingMeta, onBack: (() -> Unit)?) =
        key(m.id) { RecordingDetailScreen(store, notes, m, live = m.id == liveId, onBack = onBack, onSettings = onSettings) }

    if (open != null) BackHandler { onOpen(null) }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        // 寬螢幕（展開的摺疊機、平板）左邊清單、右邊詳細頁；窄螢幕一次一頁。跟 iOS 相同
        if (maxWidth >= 680.dp) Row {
            Box(Modifier.width(340.dp)) { RecordingList(store, notes, liveId, openId, listState, onOpen) }
            VerticalDivider()
            Box(Modifier.weight(1f).fillMaxHeight(), contentAlignment = Alignment.Center) {
                if (open != null) Detail(open, null) else Note("左邊點一段錄音，看逐字稿與摘要。")
            }
        } else if (open != null) Detail(open) { onOpen(null) } else RecordingList(store, notes, liveId, null, listState, onOpen)
    }
    ErrorDialog(store.error) { store.error = null }
}

@Composable
private fun RecordingList(store: RecordingStore, notes: NotesStore, liveId: String?, selectedId: String?, state: LazyListState, onOpen: (String) -> Unit) {
    var deleting by remember { mutableStateOf<RecordingMeta?>(null) }
    LazyColumn(Modifier.fillMaxSize(), state, contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { Text("錄音", style = MaterialTheme.typography.titleLarge) }
        if (store.items.isEmpty()) item { Note("還沒有錄音。到「裝置」分頁按 PWR 或「開始錄音」。") }
        items(store.items, key = { it.id }) { m ->
            // 接收中的那段還在寫，不能刪
            RecordingRow(store, notes, m, live = m.id == liveId, selected = m.id == selectedId, onOpen = { onOpen(m.id) }, onDelete = { deleting = m })
        }
    }

    deleting?.let { m ->
        AlertDialog(
            onDismissRequest = { deleting = null },
            title = { Text("刪除這段錄音？") },
            text = { Text("${dateText(m)}，${minSec(m.durationMs)}。刪除後無法復原。") },
            confirmButton = {
                TextButton(onClick = { store.delete(m); deleting = null }) { Text("刪除", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text("取消") } },
        )
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun RecordingRow(store: RecordingStore, notes: NotesStore, m: RecordingMeta, live: Boolean, selected: Boolean, onOpen: () -> Unit, onDelete: () -> Unit) {
    val current = store.playingId == m.id
    Card(
        onClick = onOpen, modifier = Modifier.fillMaxWidth(),
        colors = if (selected) CardDefaults.cardColors(MaterialTheme.colorScheme.secondaryContainer) else CardDefaults.cardColors(),
    ) {
        Column(Modifier.padding(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                val playing = current && !store.paused
                FilledIconButton(onClick = { store.togglePlay(m) }, enabled = !live) {
                    Icon(
                        painterResource(if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play),
                        contentDescription = if (playing) "暫停" else "播放",
                    )
                }
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    val title = (notes.summaries[m.id] ?: notes.drafts[m.id])?.content?.title
                    Text(title ?: dateText(m), style = MaterialTheme.typography.titleMedium, maxLines = 2)
                    if (title != null) Note(dateText(m))
                    Note("第 ${m.session} 段・${minSec(m.durationMs)}・${Formatter.formatShortFileSize(LocalContext.current, m.size)}")
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (live) Tag("● 接收中", MaterialTheme.colorScheme.error)
                        if (m.syncedFromDevice == true) Tag("✓ 已同步", OkGreen)
                        if (m.lostFrames > 0) Tag("缺 ${m.lostFrames} frame", WarnOrange)
                        if (!m.complete && !live) Tag("未完整", WarnOrange)
                        when (m.id) {
                            in notes.transcribing -> Tag("轉文字中", MaterialTheme.colorScheme.onSurfaceVariant)
                            in notes.drafting -> Tag("草稿整理中", MaterialTheme.colorScheme.onSurfaceVariant)
                            in notes.summarizing -> Tag("整理中", MaterialTheme.colorScheme.onSurfaceVariant)
                            in notes.summaries -> Tag("摘要", MaterialTheme.colorScheme.primary)
                            in notes.drafts -> Tag("草稿", MaterialTheme.colorScheme.primary)
                            in notes.transcripts -> Tag("逐字稿", MaterialTheme.colorScheme.primary)
                        }
                        if (m.id in notes.translations) Tag("譯", MaterialTheme.colorScheme.tertiary)
                        if (m.markers.isNotEmpty()) {
                            Tag("標記 " + m.markers.joinToString("、") { minSec(it * ProtocolV2.FRAME_MS) }, MaterialTheme.colorScheme.primary)
                        }
                    }
                }
                if (store.exportingId == m.id) {
                    Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator(Modifier.size(24.dp)) }
                } else {
                    IconButton(onClick = { store.shareM4a(m) }, enabled = !live && store.exportingId == null) {
                        Icon(painterResource(android.R.drawable.ic_menu_share), contentDescription = "分享 m4a")
                    }
                }
                IconButton(onClick = onDelete, enabled = !live) {
                    Icon(painterResource(android.R.drawable.ic_menu_delete), contentDescription = "刪除")
                }
            }
            if (current) Progress(store, m)
        }
    }
}

@Composable
fun Progress(store: RecordingStore, m: RecordingMeta) {
    var position by remember(m.id) { mutableLongStateOf(store.positionMs) }
    var dragging by remember(m.id) { mutableStateOf<Float?>(null) }
    LaunchedEffect(m.id) {
        while (true) { position = store.positionMs; delay(100) }
    }
    val total = m.durationMs.coerceAtLeast(1)
    val shown = dragging?.toLong() ?: position.coerceAtMost(total)
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(minSec(shown), style = MaterialTheme.typography.bodySmall)
        Slider(
            value = shown.toFloat(), valueRange = 0f..total.toFloat(), modifier = Modifier.weight(1f),
            onValueChange = { dragging = it },
            onValueChangeFinished = { dragging?.let { store.play(m, it.toLong()) }; dragging = null },
        )
        Text(minSec(total), style = MaterialTheme.typography.bodySmall)
    }
}

@Composable
private fun Tag(text: String, color: Color) = Text(text, style = MaterialTheme.typography.labelMedium, color = color)
