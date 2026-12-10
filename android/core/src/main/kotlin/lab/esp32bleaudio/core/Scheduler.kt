package lab.esp32bleaudio.core

import java.util.PriorityQueue
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

fun interface Cancellable { fun cancel() }

/**
 * Swift 版的 `DispatchQueue`：裝置邏輯、LoopbackLink 與 delegate 回呼都跑在同一個 scheduler 的執行緒上。
 * 時間也從這裡拿，測試用 [ManualScheduler] 就能「快轉」虛擬時間，不用真的 sleep。
 */
interface Scheduler {
    /** 單調時鐘（毫秒），算按住多久、逾時用。 */
    fun nowMs(): Long
    /** 牆上時鐘（unix 毫秒），對時與畫面時間用。 */
    fun wallMs(): Long
    fun post(task: () -> Unit)
    fun postDelayed(delayMs: Long, task: () -> Unit): Cancellable
    /** 固定間隔重複執行（20 ms 錄音計時器、傳檔節流）。 */
    fun repeat(periodMs: Long, initialDelayMs: Long = periodMs, task: () -> Unit): Cancellable
}

/** 正式用：單一執行緒。 */
class ExecutorScheduler(name: String = "device") : Scheduler, AutoCloseable {
    private val exec: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, name).apply { isDaemon = true }
    }

    override fun nowMs() = System.nanoTime() / 1_000_000
    override fun wallMs() = System.currentTimeMillis()
    override fun post(task: () -> Unit) { exec.execute(task) }
    override fun postDelayed(delayMs: Long, task: () -> Unit): Cancellable {
        val f = exec.schedule(task, delayMs, TimeUnit.MILLISECONDS)
        return Cancellable { f.cancel(false) }
    }
    override fun repeat(periodMs: Long, initialDelayMs: Long, task: () -> Unit): Cancellable {
        val f = exec.scheduleAtFixedRate(task, initialDelayMs, periodMs, TimeUnit.MILLISECONDS)
        return Cancellable { f.cancel(false) }
    }

    /** 在 scheduler 執行緒上執行並等結果（Swift 的 `queue.sync`）。 */
    fun <T> sync(block: () -> T): T = exec.submit<T> { block() }.get()

    override fun close() { exec.shutdownNow() }
}

/** 測試用：虛擬時間。[advance] 依時間順序執行到期的工作；同一時間的照加入順序。 */
class ManualScheduler(private val wallStartMs: Long = 1_793_949_940_000) : Scheduler {
    /** 重複工作每輪重新排同一個物件，所以取消一次就永遠不再執行。 */
    private class Job(var at: Long, var order: Long, val period: Long, val task: () -> Unit) {
        var cancelled = false
    }

    private val queue = PriorityQueue<Job>(compareBy<Job>({ it.at }, { it.order }))
    private var order = 0L
    var now = 0L; private set

    override fun nowMs() = now
    override fun wallMs() = wallStartMs + now
    override fun post(task: () -> Unit) { add(0, 0, task) }
    override fun postDelayed(delayMs: Long, task: () -> Unit): Cancellable = add(delayMs, 0, task)
    override fun repeat(periodMs: Long, initialDelayMs: Long, task: () -> Unit): Cancellable =
        add(initialDelayMs, periodMs, task)

    private fun add(delay: Long, period: Long, task: () -> Unit): Cancellable {
        val j = Job(now + maxOf(0, delay), order++, period, task)
        queue += j
        return Cancellable { j.cancelled = true }
    }

    /** 時間往前 ms 毫秒，途中到期的工作都執行（工作裡新排的、在期限內的也會執行）。 */
    fun advance(ms: Long) {
        val end = now + ms
        while (true) {
            val j = queue.peek() ?: break
            if (j.at > end) break
            queue.poll()
            if (j.cancelled) continue
            now = j.at
            j.task()
            if (j.period > 0 && !j.cancelled) {
                j.at += j.period
                j.order = order++
                queue += j
            }
        }
        now = end
    }

    /** 執行目前時間已到期的工作（post 進來的）。 */
    fun runPending() = advance(0)
}
