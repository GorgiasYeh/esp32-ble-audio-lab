// 裝置畫面與 LED 的模型（不含像素）。對應 Swift：DeviceUI.swift；規格 docs/research/device-ux.md。
package lab.esp32bleaudio.core

data class DeviceUI(
    val screen: Screen,
    val connected: Boolean,
    /** 狀態列時間（unix 毫秒；未對時為 null，顯示 --:--）。 */
    val clockMs: Long?,
    val battery: Int,
    val led: LED,
) {
    sealed interface Screen {
        data class Idle(val unsynced: Int) : Screen
        /** canPlay：裝置上有錄音可試聽，資訊頁再觸控一次就播放（ADR 0010）。 */
        data class Info(val battery: Int, val freeMinutes: Int, val firmware: String, val name: String, val canPlay: Boolean) : Screen
        data class Recording(val minutes: Int, val markers: Int, val offline: Boolean) : Screen
        /** 傳檔中（待機時）：目前這個檔案的進度（每 10% 更新）與尚未同步的段數。 */
        data class Syncing(val percent: Int, val unsynced: Int) : Screen
        data class Off(val unsynced: Int, val lastRecordingMs: Long?, val battery: Int) : Screen
        /** 本機試聽（ADR 0010）：第 index / total 段（1 = 最新），下方三區對應觸控左中右。 */
        data class Playing(val session: Long, val index: Int, val total: Int, val paused: Boolean) : Screen
    }

    enum class LED {
        OFF, ON,
        /** 離線錄音：1 s 亮 / 1 s 滅。 */
        SLOW_BLINK,
        /** 傳檔中：每 3 s 閃一下。 */
        SYNC_PULSE,
    }

    /** 短暫的 LED 提示，疊在 [led] 之上。 */
    enum class Flash {
        /** 收到長按：快閃 3 下。 */
        ACK,
        /** 標記：短暫反相 100 ms。 */
        MARKER,
    }
}

/** 電子紙刷新方式：局刷約 0.3 s、全刷約 2 s。 */
enum class EPaperRefresh(val durationMs: Long) { PARTIAL(300), FULL(2000) }

/** 局刷累計一定次數後全刷一次清殘影（device-ux.md：暫定 10 次）。 */
class EPaperRefreshPolicy(val partialsBeforeFull: Int = 10) {
    var partialCount = 0; private set

    /** deferFull：播放器裡連續操作時不插入 2 秒的全刷，殘影最多累積到 3 倍（與韌體 display.c 相同）。 */
    fun next(forceFull: Boolean, deferFull: Boolean = false): EPaperRefresh {
        if (forceFull || partialCount >= partialsBeforeFull * (if (deferFull) 3 else 1)) {
            partialCount = 0
            return EPaperRefresh.FULL
        }
        partialCount++
        return EPaperRefresh.PARTIAL
    }
}
