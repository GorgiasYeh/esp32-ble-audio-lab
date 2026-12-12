// 虛擬裝置面板（F9）：電子紙、LED、PWR 鍵、觸控三區。對應 iOS VirtualDevicePanel.swift。
package lab.esp32bleaudio.rx

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import lab.esp32bleaudio.core.DeviceUI
import lab.esp32bleaudio.core.EPaperRefresh
import lab.esp32bleaudio.core.VirtualDevice.TouchZone

/**
 * 電子紙顯示模擬：畫面模型到了之後，局刷 0.3 s / 全刷 2 s 才換上新畫面；局刷留殘影，全刷先黑後白清掉殘影。
 * LED 不受刷新影響、立即反應（device-ux.md）。所有方法在主執行緒呼叫。
 */
class VirtualPanelModel {
    var shown by mutableStateOf<DeviceUI?>(null); private set
    var ghost by mutableStateOf<DeviceUI?>(null); private set
    var refreshing by mutableStateOf<EPaperRefresh?>(null); private set
    var flashBlack by mutableStateOf(false); private set
    var led by mutableStateOf(DeviceUI.LED.OFF); private set
    var partials by mutableStateOf(0); private set
    var fulls by mutableStateOf(0); private set
    var outOfRange by mutableStateOf(false); private set
    var sourceKind by mutableStateOf(VirtualSourceKind.SPEECH)

    var onPower: ((Boolean) -> Unit)? = null
    var onTouch: ((TouchZone) -> Unit)? = null
    var onOutOfRange: ((Boolean) -> Unit)? = null
    var onSource: ((VirtualSourceKind) -> Unit)? = null

    private val scope = MainScope()
    private var pending: Pair<DeviceUI, EPaperRefresh>? = null
    private var busy = false
    private var flashKind: DeviceUI.Flash? = null
    private var flashStart = 0L

    fun changeOutOfRange(v: Boolean) { outOfRange = v; onOutOfRange?.invoke(v) }

    fun selectSource(k: VirtualSourceKind) {
        if (k == sourceKind) return
        sourceKind = k
        onSource?.invoke(k)
    }

    fun receive(ui: DeviceUI, refresh: EPaperRefresh) {
        led = ui.led
        // 刷新中又來新畫面：只保留最新的（真的驅動也是畫完這張再畫下一張）；排隊中的全刷不降級。
        pending = ui to if (pending?.second == EPaperRefresh.FULL) EPaperRefresh.FULL else refresh
        if (!busy) runNext()
    }

    fun flash(f: DeviceUI.Flash) {
        flashKind = f
        flashStart = System.currentTimeMillis()
    }

    private fun runNext() {
        val (ui, refresh) = pending ?: run { busy = false; return }
        pending = null
        busy = true
        refreshing = refresh
        scope.launch {
            if (refresh == EPaperRefresh.FULL) {
                flashBlack = true
                delay(refresh.durationMs / 2)
                flashBlack = false
                delay(refresh.durationMs / 2)
                ghost = null
                shown = ui
                fulls++
            } else {
                delay(refresh.durationMs)
                ghost = shown
                shown = ui
                partials++
            }
            refreshing = null
            runNext()
        }
    }

    /** LED 此刻是否亮（畫面每 50 ms 問一次）。 */
    fun ledLit(nowMs: Long): Boolean {
        val base = when (led) {
            DeviceUI.LED.OFF -> false
            DeviceUI.LED.ON -> true
            DeviceUI.LED.SLOW_BLINK -> (nowMs / 1000) % 2 == 0L
            DeviceUI.LED.SYNC_PULSE -> nowMs % 3000 < 100 // 每 3 秒亮 0.1 秒
        }
        val dt = nowMs - flashStart
        return when {
            flashKind == DeviceUI.Flash.ACK && dt < 600 -> (dt / 100) % 2 == 0L // 快閃 3 下
            flashKind == DeviceUI.Flash.MARKER && dt < 100 -> !base
            else -> base
        }
    }
}

// 面板

@Composable
fun VirtualDevicePanel(model: VirtualPanelModel, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(20.dp)) {
            EPaper(
                model.shown, model.ghost, model.flashBlack,
                Modifier
                    .size(212.dp)
                    .semantics { contentDescription = "電子紙觸控區" }
                    // 觸控分三區（x 三等分，與韌體 FT6336 相同）：播放器的上一段 / 暫停 / 下一段。
                    .pointerInput(Unit) {
                        detectTapGestures { p ->
                            val w = size.width
                            model.onTouch?.invoke(
                                when {
                                    p.x < w / 3f -> TouchZone.LEFT
                                    p.x >= w * 2 / 3f -> TouchZone.RIGHT
                                    else -> TouchZone.CENTER
                                },
                            )
                        }
                    },
            )
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Led(model)
                Text("LED", style = MaterialTheme.typography.labelSmall, color = Color.Gray)
                Spacer(Modifier.height(8.dp))
                PowerButton(model)
            }
        }
        Row(Modifier.fillMaxWidth()) {
            Text(
                when (model.refreshing) { EPaperRefresh.FULL -> "全刷中…"; EPaperRefresh.PARTIAL -> "局刷中…"; null -> " " },
                style = MaterialTheme.typography.bodySmall, color = Color.Gray,
            )
            Spacer(Modifier.weight(1f))
            Text("局刷 ${model.partials}・全刷 ${model.fulls}", style = MaterialTheme.typography.bodySmall, color = Color.Gray)
        }
        Text(
            "PWR：短按開始・長按 1.5 秒停止／關機・播放中退出\n觸控：錄音中加標記・待機看資訊頁・資訊頁再點播放",
            style = MaterialTheme.typography.bodySmall, color = Color.Gray,
        )
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
            VirtualSourceKind.entries.forEachIndexed { i, k ->
                SegmentedButton(
                    selected = model.sourceKind == k,
                    onClick = { model.selectSource(k) },
                    shape = SegmentedButtonDefaults.itemShape(i, VirtualSourceKind.entries.size),
                ) { Text(k.label) }
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("模擬超出藍牙範圍", Modifier.weight(1f))
            Switch(model.outOfRange, onCheckedChange = model::changeOutOfRange)
        }
    }
}

@Composable
private fun Led(model: VirtualPanelModel) {
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(Unit) {
        while (true) { delay(50); now = System.currentTimeMillis() }
    }
    val lit = model.ledLit(now)
    Box(
        Modifier
            .size(16.dp)
            .shadow(if (lit) 6.dp else 0.dp, CircleShape, ambientColor = Color.Green, spotColor = Color.Green)
            .background(if (lit) Color(0xFF34C759) else Color.Gray.copy(alpha = 0.25f), CircleShape),
    )
}

/** 按下 / 放開分開送給裝置，短按 / 長按由裝置判斷（與韌體相同）。 */
@Composable
private fun PowerButton(model: VirtualPanelModel) {
    var pressed by remember { mutableStateOf(false) }
    Box(
        Modifier
            .size(58.dp)
            .clip(CircleShape)
            .background(Color.Gray.copy(alpha = if (pressed) 0.5f else 0.2f))
            .border(1.dp, Color.Gray, CircleShape)
            .semantics { contentDescription = "PWR 鍵" }
            .pointerInput(Unit) {
                awaitEachGesture {
                    awaitFirstDown()
                    pressed = true
                    model.onPower?.invoke(true)
                    do {
                        val e = awaitPointerEvent()
                    } while (e.changes.any { it.pressed })
                    pressed = false
                    model.onPower?.invoke(false)
                }
            },
        contentAlignment = Alignment.Center,
    ) { Text("PWR", fontWeight = FontWeight.Bold, fontSize = 13.sp) }
}

// 電子紙畫面（200×200 黑白）

private val Paper = Color(0xFFF5F5F0)
private val Ink = Color(0xFF121212)

@Composable
fun EPaper(shown: DeviceUI?, ghost: DeviceUI?, flashBlack: Boolean, modifier: Modifier = Modifier) {
    Box(modifier.background(Color(0xFF2B2B2B), RoundedCornerShape(8.dp)).padding(6.dp)) {
        Box(Modifier.fillMaxSize().clip(RoundedCornerShape(3.dp)).background(Paper)) {
            ghost?.let { EPaperContent(it, Modifier.alpha(0.1f)) }
            shown?.let { EPaperContent(it, Modifier.background(Paper.copy(alpha = 0.85f))) }
            if (flashBlack) Box(Modifier.fillMaxSize().background(Ink))
        }
    }
}

@Composable
private fun Rule(vertical: Boolean = false) =
    Box(if (vertical) Modifier.width(2.dp).fillMaxHeight().background(Ink) else Modifier.fillMaxWidth().height(2.dp).background(Ink))

@Composable
private fun EPaperContent(ui: DeviceUI, modifier: Modifier) {
    Column(modifier.fillMaxSize()) {
        if (ui.screen !is DeviceUI.Screen.Off) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 5.dp)) {
                Text(if (ui.connected) "BLE ✓" else "BLE ✕", color = Ink, fontSize = 13.sp)
                Spacer(Modifier.weight(1f))
                Text(ui.clockMs?.let { fmt("HH:mm", it) } ?: "--:--", color = Ink, fontSize = 13.sp)
                Spacer(Modifier.weight(1f))
                Text("${ui.battery}%", color = Ink, fontSize = 13.sp)
            }
            Rule()
        }
        Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) { Main(ui.screen) }
        hint(ui.screen)?.let {
            Rule()
            Text(it, color = Ink, fontSize = 12.sp, modifier = Modifier.align(Alignment.CenterHorizontally).padding(vertical = 5.dp))
        }
    }
}

@Composable
private fun T(s: String, size: Int, bold: Boolean = false) =
    // 行高貼近字高（Compose 預設行高比 SwiftUI 高，200 dp 的畫面放不下錄音頁四行）
    Text(s, color = Ink, fontSize = size.sp, lineHeight = (size * 1.15).sp, fontWeight = if (bold) FontWeight.Medium else FontWeight.Normal)

@Composable
private fun Main(screen: DeviceUI.Screen) {
    val center = Modifier.fillMaxWidth()
    when (screen) {
        is DeviceUI.Screen.Idle -> Column(center, horizontalAlignment = Alignment.CenterHorizontally) {
            T("待機", 40, true)
            T(if (screen.unsynced > 0) "${screen.unsynced} 段未同步" else "按 PWR 開始錄音", 14)
        }
        is DeviceUI.Screen.Info -> Column(Modifier.padding(horizontal = 16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            T(screen.name, 16, true)
            T("電量 ${screen.battery}%", 14)
            T("可錄 ${screen.freeMinutes / 60} 小時 ${screen.freeMinutes % 60} 分", 14)
            T(screen.firmware, 12)
        }
        is DeviceUI.Screen.Playing -> Column(Modifier.fillMaxSize()) {
            Column(Modifier.weight(1f).fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
                T(if (screen.paused) "暫停中" else "▶ 播放中", 26, true)
                T("第 ${screen.index} / ${screen.total} 段", 22)
            }
            Rule()
            // 下方三顆大按鈕，對應觸控的左中右三區
            Row(Modifier.fillMaxWidth().height(52.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.weight(1f), contentAlignment = Alignment.Center) { T("⏮", 24) }
                Rule(vertical = true)
                Box(Modifier.weight(1f), contentAlignment = Alignment.Center) { T(if (screen.paused) "▶" else "❚❚", 24) } // ⏸ 在 Android 會變成彩色 emoji
                Rule(vertical = true)
                Box(Modifier.weight(1f), contentAlignment = Alignment.Center) { T("⏭", 24) }
            }
        }
        is DeviceUI.Screen.Recording -> Column(center, horizontalAlignment = Alignment.CenterHorizontally) {
            T("● REC", 24, true)
            T("${screen.minutes} 分", 44, true)
            T(if (screen.markers > 0) "標記 ${screen.markers}" else " ", 13)
            if (screen.offline) T("離線・存在本機", 13)
        }
        is DeviceUI.Screen.Syncing -> Column(center, horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
            T("同步中", 32, true)
            Box(Modifier.width(150.dp).height(14.dp).border(2.dp, Ink)) {
                Box(Modifier.width((150 * screen.percent / 100).dp).fillMaxHeight().background(Ink))
            }
            T("${screen.percent}%・剩 ${screen.unsynced} 段", 14)
        }
        is DeviceUI.Screen.Off -> Column(center, horizontalAlignment = Alignment.CenterHorizontally) {
            T("已關機", 30, true)
            if (screen.unsynced > 0) T("${screen.unsynced} 段未同步", 14)
            screen.lastRecordingMs?.let { T("最後錄音 ${fmt("MM/dd HH:mm", it)}", 12) }
            T("電量 ${screen.battery}%", 12)
        }
    }
}

private fun hint(screen: DeviceUI.Screen): String? = when (screen) {
    is DeviceUI.Screen.Idle -> "短按 PWR 開始"
    is DeviceUI.Screen.Info -> if (screen.canPlay) "觸控播放錄音" else "10 秒後返回"
    is DeviceUI.Screen.Recording -> "長按 PWR 停止"
    is DeviceUI.Screen.Syncing -> "可照常按 PWR 錄音"
    is DeviceUI.Screen.Playing, is DeviceUI.Screen.Off -> null
}

private fun fmt(pattern: String, ms: Long) = SimpleDateFormat(pattern, Locale.TAIWAN).format(Date(ms))
