// App 端的補傳（F4，ble-gatt.md「斷線後重連」）。對應 Swift：shared/BLEAudioKit/Sources/BLEAudioKit/Resend.swift。
package lab.esp32bleaudio.core

/**
 * 把一段錄音的 frame 依 seq 放回原位：即時串流照順序到、補傳的晚到也放得回去。
 * 缺的位置是 null；寫檔時變成 len = 0（`.baf` 的遺失 frame）。
 */
class FrameAssembler(val session: Long) {
    enum class InsertResult {
        /** 新的位置（可能在前面留下缺口）。 */
        NEW,
        /** 補上原本缺的 frame。 */
        RECOVERED,
        DUPLICATE,
    }

    private val _frames = ArrayList<Bytes?>()
    val frames: List<Bytes?> get() = _frames
    var missingCount = 0; private set
    var recoveredCount = 0; private set
    var duplicateCount = 0; private set
    /** 這個位置之前都已收齊（找缺口時從這裡開始掃）。 */
    private var scanFrom = 0

    val count: Int get() = _frames.size

    fun insert(seq: Long, frame: Bytes): InsertResult {
        val i = seq.toInt()
        if (i >= _frames.size) {
            extend(i)
            _frames += frame
            return InsertResult.NEW
        }
        if (_frames[i] != null) { duplicateCount++; return InsertResult.DUPLICATE }
        _frames[i] = frame
        missingCount--
        recoveredCount++
        return InsertResult.RECOVERED
    }

    /** 知道總長度時（sessionStopped 的 frames）把尾巴也算成缺。 */
    fun extend(total: Int) {
        if (total <= _frames.size) return
        missingCount += total - _frames.size
        repeat(total - _frames.size) { _frames += null }
    }

    /**
     * 由前往後的缺口（含頭尾）。兩個缺口之間只隔 `mergeGap` 個已收到的 frame 就合併成一段要，
     * 少送幾個請求；每段最多 `maxLength` 個 frame。
     */
    fun missingRanges(maxLength: Int = 200, mergeGap: Int = 8, limit: Int = 1): List<LongRange> {
        if (missingCount <= 0) return emptyList()
        val result = mutableListOf<LongRange>()
        var i = scanFrom
        while (i < _frames.size && _frames[i] != null) i++
        scanFrom = i
        while (i < _frames.size && result.size < limit) {
            if (_frames[i] != null) { i++; continue }
            val start = i
            var end = i
            var j = i + 1
            while (j < _frames.size && j - start < maxLength) {
                if (_frames[j] == null) { end = j; j++; continue }
                // 往後看 mergeGap 內有沒有下一個缺口
                var k = j
                while (k < _frames.size && k - j < mergeGap && _frames[k] != null) k++
                if (!(k < _frames.size && k - j < mergeGap && k - start < maxLength)) break
                j = k
            }
            result += start.toLong()..end.toLong()
            i = end + 1
        }
        return result
    }

    /** 寫成 `.baf`（缺的 frame 寫 len = 0）。 */
    fun encodeBaf(startUnix: Long): Bytes =
        Baf.encode(RecordingFileHeader(session, startUnix), _frames.map { it ?: Bytes.EMPTY })
}

/**
 * App 端的補傳請求：看 [FrameAssembler] 的缺口，一次要一個範圍。
 * 收到範圍最後一個 frame（或閒置逾時）就算這輪結束，再看還缺什麼。補傳封包本身也可能遺失，
 * 下一輪自然會再要。只能在單一執行緒上使用。時間一律是毫秒（單調時鐘），方便測試傳入。
 */
class ResendClient(private val clock: () -> Long = { System.nanoTime() / 1_000_000 }) {
    data class InFlight(val session: Long, val range: LongRange, val lastActivityMs: Long)

    var send: ((Command) -> Unit)? = null
    var onLog: ((String) -> Unit)? = null
    var maxFramesPerRequest = 200
    /** 送出後這麼久沒收到任何補傳 frame，就當這輪結束（最後一包可能掉了）。 */
    var idleTimeoutMs = 1_500L
    var busyBackoffMs = 1_000L

    var inFlight: InFlight? = null; private set
    var requests = 0; private set
    var framesReceived = 0; private set
    private var blockedUntilMs = Long.MIN_VALUE
    /** 裝置說找不到的段：不再要。 */
    private val givenUp = mutableSetOf<Long>()

    /** 有缺口且沒有進行中的請求就送一個。收包發現新缺口、計時器、上一輪結束時呼叫。 */
    fun poll(a: FrameAssembler?, now: Long = clock()) {
        if (a == null || a.session in givenUp) return
        inFlight?.let { f ->
            when {
                f.session != a.session -> inFlight = null
                now - f.lastActivityMs > idleTimeoutMs -> {
                    onLog?.invoke("補傳 seq ${f.range.first}...${f.range.last} 逾時，重新檢查缺口")
                    inFlight = null
                }
                else -> return
            }
        }
        if (now < blockedUntilMs) return
        val r = a.missingRanges(maxLength = maxFramesPerRequest).firstOrNull() ?: return
        inFlight = InFlight(a.session, r, now)
        requests++
        send?.invoke(Command.Resend(a.session, r.first, r.last))
    }

    /** 收到補傳封包（已放進 assembler 之後呼叫）。 */
    fun handleResent(p: StreamPacket, assembler: FrameAssembler?, now: Long = clock()) {
        framesReceived += p.frames.size
        val f = inFlight ?: return
        if (f.session != p.session || p.frames.isEmpty()) return
        if (p.nextSeq - 1 >= f.range.last) {
            inFlight = null
            poll(assembler, now)
        } else {
            inFlight = f.copy(lastActivityMs = now)
        }
    }

    fun handleResponse(r: DeviceMessage.Response, now: Long = clock()) {
        if (r.opcode != Opcode.RESEND) return
        val f = inFlight ?: return
        when (r.result) {
            Result.OK -> inFlight = f.copy(lastActivityMs = now)
            Result.BUSY -> { inFlight = null; blockedUntilMs = now + busyBackoffMs }
            else -> {
                onLog?.invoke("補傳 session=${f.session} 失敗：${r.result}，這段不再補傳（結束後由讀檔補齊）")
                givenUp += f.session
                inFlight = null
            }
        }
    }

    fun linkDown() { inFlight = null }
}
