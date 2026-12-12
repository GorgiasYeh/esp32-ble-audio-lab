// 把統計寫成 CSV（欄位跟 iOS 的 StatsLogger.swift 相同，分析工具可以共用）。
package lab.esp32bleaudio.core

import java.io.File
import java.io.FileWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** 寫 log 時附帶的系統狀態。 */
data class LogContext(
    /** active / inactive / background */
    val appState: String = "active",
    /** false ≈ 螢幕鎖定 */
    val protectedDataAvailable: Boolean = true,
    /** none / incoming / connected */
    val callState: String = "none",
)

class StatsLogger(directory: File, private val scheduler: Scheduler) : AutoCloseable {
    private val startMs = scheduler.nowMs()
    private val iso = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSSXXX", Locale.ROOT)
    val file: File
    private val out: FileWriter?

    init {
        directory.mkdirs()
        val base = "rx-${SimpleDateFormat("yyyyMMdd-HHmmss", Locale.ROOT).format(Date(scheduler.wallMs()))}"
        // 同一秒開兩個檔時加序號，不覆蓋前一個
        file = generateSequence(1) { it + 1 }.map { File(directory, if (it == 1) "$base.csv" else "$base-$it.csv") }.first { !it.exists() }
        out = runCatching { FileWriter(file).apply { write(HEADER + "\n"); flush() } }.getOrNull()
    }

    fun write(event: String, context: LogContext, stats: StatsTracker, kBps1s: Double, kBpsAvg: Double, mtu: Int, detail: String = "") {
        val row = listOf(
            iso.format(Date(scheduler.wallMs())), "%.1f".format(Locale.ROOT, (scheduler.nowMs() - startMs) / 1000.0), event,
            context.appState, if (context.protectedDataAvailable) "1" else "0", context.callState,
            stats.received, stats.lost, stats.duplicates, stats.outOfOrder, stats.gapEvents, stats.maxGap, stats.segments,
            stats.lastSeq ?: "", "%.2f".format(Locale.ROOT, kBps1s), "%.2f".format(Locale.ROOT, kBpsAvg), mtu,
            "\"" + detail.replace('"', '\'').replace('\n', ' ') + "\"",
        ).joinToString(",")
        runCatching { out?.run { write(row + "\n"); flush() } }
    }

    override fun close() { runCatching { out?.close() } }

    companion object {
        const val HEADER = "time,elapsed_s,event,app_state,protected_data,call,received,lost,dup,out_of_order,gap_events,max_gap,segments,last_seq,kBps_1s,kBps_avg,mtu,detail"
    }
}
