// 一次做一件、依序的工作佇列（轉文字、草稿）。避免同時佔用模型、手機發熱（ADR 0018）。
package lab.esp32bleaudio.core

import java.util.concurrent.Executor

/**
 * - 同一個 key 排隊中又送一次：換成新的內容，不重複排。做到一半又送：做完再做一次（例如同步回完整檔）。
 * - [work] 丟 [NeedsForeground]：留在隊伍最前面，等 [resume]。其他錯誤由 [work] 自己處理。
 * - [onState] 在狀態改變時呼叫（null = 做完了），可能在任何執行緒。
 */
class JobQueue<T>(
    private val executor: Executor,
    private val key: (T) -> String,
    private val onState: (String, State?) -> Unit,
    private val work: (T) -> Unit,
) {
    enum class State { QUEUED, RUNNING, WAITING_FOREGROUND }

    private val waiting = ArrayList<T>()
    private var running = false
    private var runningKey: String? = null
    private var blocked = false

    @Synchronized fun submit(item: T) {
        val k = key(item)
        val i = waiting.indexOfFirst { key(it) == k }
        if (i >= 0) waiting[i] = item else waiting += item
        if (k != runningKey) onState(k, if (blocked) State.WAITING_FOREGROUND else State.QUEUED)
        pump()
    }

    /** App 回到前景。 */
    @Synchronized fun resume() {
        if (!blocked) return
        blocked = false
        waiting.forEach { onState(key(it), State.QUEUED) }
        pump()
    }

    private fun pump() {
        if (running || blocked || waiting.isEmpty()) return
        running = true
        executor.execute(::runNext)
    }

    private fun runNext() {
        val item = synchronized(this) { waiting.removeAt(0).also { runningKey = key(it); onState(key(it), State.RUNNING) } }
        val interrupted = try { work(item); false } catch (_: NeedsForeground) { true }
        synchronized(this) {
            val k = key(item)
            running = false
            runningKey = null
            if (interrupted) {
                blocked = true
                if (waiting.none { key(it) == k }) waiting.add(0, item)
                waiting.forEach { onState(key(it), State.WAITING_FOREGROUND) }
            } else onState(k, if (waiting.any { key(it) == k }) State.QUEUED else null)
            pump()
        }
    }
}
