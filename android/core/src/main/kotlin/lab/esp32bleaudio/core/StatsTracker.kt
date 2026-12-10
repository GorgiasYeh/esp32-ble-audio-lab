package lab.esp32bleaudio.core

/**
 * 依 (session, seq) 統計收到的 frame、遺失、重複、亂序。純資料邏輯，不碰藍牙。
 * v0.2：seq 以 frame 計，一個封包可帶多個 frame；換 session 時重新計算期望值。
 * 對應 Swift：shared/BLEAudioKit/Sources/BLEAudioKit/StatsTracker.swift。
 */
class StatsTracker {
    /** 收到的封包數。 */
    var received = 0L; private set
    var receivedFrames = 0L; private set
    var bytes = 0L; private set
    /** 目前仍缺的 frame 數（亂序補到會扣回）。 */
    var lost = 0L; private set
    var duplicates = 0L; private set
    /** 晚到但補上缺口的 frame。 */
    var outOfOrder = 0L; private set
    /** 由補傳（flags bit0）補上的 frame。 */
    var recovered = 0L; private set
    var resentPackets = 0L; private set
    /** 發生缺口的次數。 */
    var gapEvents = 0L; private set
    /** 單次最大缺口（frame 數）。 */
    var maxGap = 0L; private set
    /** 看過的 session 數。 */
    var segments = 0L; private set
    var lastSeq: Long? = null; private set
    var session: Long? = null; private set
    private var expected: Long? = null
    private val missing = HashSet<Long>()
    private val missingLimit = 20_000

    /** 補傳封包（flags bit0）：補上缺口就扣回 lost；不影響即時串流的期望 seq。 */
    fun recordResent(p: StreamPacket, byteCount: Int) {
        resentPackets++
        bytes += byteCount
        if (p.session != session) return
        for (s in p.seq until p.seq + p.frames.size) if (missing.remove(s)) { lost--; recovered++ }
    }

    fun record(p: StreamPacket, byteCount: Int) {
        received++
        bytes += byteCount
        if (p.session != session) {
            // 新的一段（或中途加入）：從這裡開始算，之前的不算遺失。
            session = p.session
            segments++
            missing.clear()
            expected = null
        }
        val count = p.frames.size
        if (count == 0) return
        receivedFrames += count
        val end = p.seq + count // 不繞回：seq 在一段內不會接近 2^32（每 frame 20 ms ≈ 2.7 年）

        val exp = expected
        if (exp != null) {
            if (p.seq > exp) {
                val gap = p.seq - exp
                lost += gap
                gapEvents++
                maxGap = maxOf(maxGap, gap)
                if (missing.size + gap <= missingLimit) for (s in exp until p.seq) missing += s
            } else if (p.seq < exp) {
                for (s in p.seq until minOf(end, exp)) {
                    if (missing.remove(s)) { lost--; outOfOrder++ } else duplicates++
                }
                lastSeq = end - 1
                return
            }
        }
        expected = end
        lastSeq = end - 1
    }
}
