// 協定自我測試（F8）。對應 Swift：SelfTest.swift，22 項的編號、名稱與順序相同，兩個 App 的報告可以直接對照。
package lab.esp32bleaudio.core

import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs

/**
 * 照 `docs/research/ble-gatt.md` 逐條驗收一台裝置（虛擬裝置、mac-sim 或 ESP32 韌體）。
 * 會錄一段約 [recordMs] 的測試錄音，驗完後**只刪除這一段**；裝置上原有的檔案不動。
 *
 * [run] 會擋住呼叫的執行緒；notify 可以從任何執行緒餵進來（內部加鎖）。
 * [sleep] 與 [nowMs] 可以換掉，測試就能跑在虛擬時間上。
 */
class ProtocolSelfTest(
    private val send: (Bytes) -> Unit,
    private val mtu: () -> Int,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000 },
    private val wallMs: () -> Long = System::currentTimeMillis,
    private val sleep: (Long) -> Unit = Thread::sleep,
) {
    enum class Outcome { PASS, FAIL, SKIP }
    data class Check(val id: String, val title: String, val outcome: Outcome, val detail: String)

    data class Report(
        val startedAtMs: Long, val finishedAtMs: Long,
        val deviceName: String, val firmware: String, val mtu: Int, val checks: List<Check>,
    ) {
        val passed get() = checks.count { it.outcome == Outcome.PASS }
        val failed get() = checks.count { it.outcome == Outcome.FAIL }
        val skipped get() = checks.count { it.outcome == Outcome.SKIP }
        val allPassed get() = failed == 0 && skipped == 0 && checks.isNotEmpty()

        /** 可分享的文字報告，格式跟 iOS 相同。 */
        val markdown: String get() = buildString {
            val t = Instant.ofEpochMilli(startedAtMs).truncatedTo(ChronoUnit.SECONDS).atZone(ZoneId.systemDefault())
            append("# 協定 v${ProtocolV2.VERSION_MAJOR}.${ProtocolV2.VERSION_MINOR} 自我測試\n\n")
            append("- 時間：${t.format(DateTimeFormatter.ISO_OFFSET_DATE_TIME)}（${one((finishedAtMs - startedAtMs) / 1000.0)} 秒）\n")
            append("- 裝置：$deviceName・韌體 $firmware・MTU $mtu\n")
            append("- 結果：通過 $passed、失敗 $failed、略過 $skipped\n\n")
            append("| # | 項目 | 結果 | 說明 |\n|---|---|---|---|\n")
            for (c in checks) {
                val mark = when (c.outcome) { Outcome.PASS -> "✅"; Outcome.FAIL -> "❌"; Outcome.SKIP -> "⏭" }
                append("| ${c.id} | ${c.title} | $mark | ${c.detail.replace("|", "\\|")} |\n")
            }
        }
    }

    var deviceName = ""
    /** 每完成一項就回報（在執行 [run] 的執行緒上）。 */
    var onCheck: ((Check) -> Unit)? = null
    var recordMs = 3000L
    /** 等一則回應 / 事件最多多久（ble-gatt.md：3 秒視為逾時）。 */
    var timeoutMs = 3000L

    private val lock = Any()
    private val messages = ArrayList<DeviceMessage>()
    private val packets = ArrayList<StreamPacket>()
    private val chunks = ArrayList<FileChunk>()
    private var badNotifies = 0
    private var nextReq = 0xA0
    private val checks = ArrayList<Check>()

    fun receiveStatus(data: Bytes) {
        val m = DeviceMessage.decode(data)
        synchronized(lock) { if (m != null) messages += m else badNotifies++ }
    }
    fun receiveAudio(data: Bytes) {
        val p = StreamPacket.decode(data)
        synchronized(lock) { if (p != null) packets += p else badNotifies++ }
    }
    fun receiveFile(data: Bytes) {
        val c = FileChunk.decode(data)
        synchronized(lock) { if (c != null) chunks += c else badNotifies++ }
    }

    fun run(): Report {
        val started = wallMs()
        checks.clear()
        var info: DeviceInfo? = null
        var session: Long? = null
        var startUnix = 0L
        var markerFrame: Long? = null
        var live: Map<Long, Bytes> = emptyMap()
        var stoppedFrames: Long? = null
        var entry: FileEntry? = null
        var file: Bytes? = null
        var unsyncedBefore = 0
        var recordStart = 0L
        var recordStop = 0L
        var idle = false

        // 1. 連線與基本資訊
        check("1", "getInfo：協定主版本相同") {
            val i = request(Command.GetInfo).bodyAs<DeviceMessage.Body.Info>("回應沒有裝置資訊").info
            info = i
            expect(i.protoMajor == ProtocolV2.VERSION_MAJOR) {
                "裝置 v${i.protoMajor}.${i.protoMinor}，App v${ProtocolV2.VERSION_MAJOR}.${ProtocolV2.VERSION_MINOR}"
            }
            "v${i.protoMajor}.${i.protoMinor}・${i.firmware}・capabilities 0x${i.capabilities.toString(16)}"
        }
        check("2", "MTU ≥ ${ProtocolV2.MINIMUM_MTU}") {
            val m = mtu()
            expect(m >= ProtocolV2.MINIMUM_MTU) { "MTU $m" }
            "MTU $m"
        }
        check("3", "getStatus：回狀態快照、裝置待機") {
            val s = status()
            unsyncedBefore = s.unsyncedFiles
            expect(s.state == StatusSnapshot.State.IDLE) { "裝置錄音中（第 ${s.session} 段）：請先停止再測" }
            idle = true
            "待機・未同步 ${s.unsyncedFiles} 段・電量 ${s.batteryPercent}%・剩 ${s.freeMinutes} 分"
        }
        check("4", "setTime：對時後 time_valid = 1") {
            val now = wallMs()
            request(Command.SetTime(now / 1000, TimeZone.getDefault().getOffset(now) / 60_000))
            expect(status().timeValid) { "time_valid = 0" }
            "已對時"
        }

        // 2. 錯誤處理（ble-gatt.md「錯誤處理」）
        check("5", "未知 opcode → unknown_opcode，帶回 req_id") {
            val req = takeReq()
            val r = requestRaw(bytes(0x7F, req), 0x7F, req)
            expect(r.result == Result.UNKNOWN_OPCODE) { "回 ${r.result}" }
            "0x7F → unknown_opcode"
        }
        check("6", "指令不到 2 bytes → bad_param、req_id = 0") {
            val r = requestRaw(bytes(0x03), 0x03, 0)
            expect(r.result == Result.BAD_PARAM) { "回 ${r.result}" }
            "[0x03] → bad_param"
        }
        check("7", "參數不足 → bad_param") {
            val req = takeReq()
            val r = requestRaw(bytes(Opcode.SET_TIME.raw, req, 0x01), Opcode.SET_TIME.raw, req)
            expect(r.result == Result.BAD_PARAM) { "回 ${r.result}" }
            "setTime 只給 1 byte → bad_param"
        }
        check("8", "待機時 stop / addMarker → invalid_state") {
            if (!idle) skip("裝置不在待機")
            val a = request(Command.StopRecording, allowError = true)
            val b = request(Command.AddMarker, allowError = true)
            expect(a.result == Result.INVALID_STATE && b.result == Result.INVALID_STATE) { "stop 回 ${a.result}、addMarker 回 ${b.result}" }
            "兩者皆 invalid_state"
        }
        check("9", "setFault：虛擬裝置可設定、韌體回 unsupported") {
            val supports = (info?.capabilities ?: 0) and ProtocolV2.Capabilities.FAULT_INJECTION != 0
            val r = request(Command.SetFault(0, 0, 0), allowError = true)
            if (supports) {
                expect(r.result == Result.OK) { "capabilities 說支援，但回 ${r.result}" }
                "支援；已清除所有故障"
            } else {
                expect(r.result == Result.UNSUPPORTED) { "capabilities 說不支援，應回 unsupported，實際 ${r.result}" }
                "不支援（unsupported）"
            }
        }

        // 3. 錄音與即時串流（F1、F2）
        val markA = mark()
        check("10", "startRecording：回 session、發出 sessionStarted(app)") {
            if (!idle) skip("裝置不在待機")
            val s = request(Command.StartRecording).bodyAs<DeviceMessage.Body.Session>("回應沒有 session").session
            if (s == 0L) fail("回應沒有 session")
            session = s
            val ev = waitMessage(markA) { (it as? DeviceMessage.SessionStarted)?.takeIf { e -> e.session == s } }
            startUnix = ev.startUnix
            recordStart = nowMs()
            expect(ev.source == Source.APP) { "sessionStarted source = ${ev.source}" }
            "session $s・start_unix ${ev.startUnix}"
        }
        check("11", "addMarker：回 ok、發出 marker 事件") {
            val s = session ?: skip("沒有開始錄音")
            sleep(minOf(1000, recordMs / 2))
            val m = mark()
            request(Command.AddMarker)
            val ev = waitMessage(m) { (it as? DeviceMessage.Marker)?.takeIf { e -> e.session == s } }
            markerFrame = ev.frame
            expect(ev.index == 1 && ev.source == Source.APP) { "index ${ev.index}、source ${ev.source}" }
            "frame ${ev.frame}（${"%.2f".format(Locale.ROOT, ev.frame * 0.02)} s）"
        }
        check("12", "錄音中的段：readFile → invalid_state、listFiles 標為錄音中") {
            val s = session ?: skip("沒有開始錄音")
            val r = request(Command.ReadFile(s, 0, 0), allowError = true)
            expect(r.result == Result.INVALID_STATE) { "readFile 回 ${r.result}" }
            val e = listAll().firstOrNull { it.session == s } ?: fail("listFiles 沒有這一段")
            expect(e.recording) { "recording 旗標 = 0" }
            "invalid_state；列表中 recording = 1"
        }
        sleep(maxOf(0, recordMs - 1000))
        check("13", "resend：補傳 seq 0–9，flags bit0、內容與即時相同") {
            val s = session ?: skip("沒有開始錄音")
            val m = synchronized(lock) { packets.size }
            request(Command.Resend(s, 0, 9))
            val resent = wait("補傳的 frame 沒有到齊") {
                collect(packets.drop(m), s, resend = true).takeIf { f -> (0L..9L).all { it in f } }
            }
            val now = frames(s)
            for (seq in 0L..9L) expect(resent[seq] == now[seq]) { "seq $seq 內容不同" }
            val bad = synchronized(lock) {
                packets.drop(m).any { it.session == s && it.flags and ProtocolV2.StreamFlags.RESEND != 0 && it.flags != ProtocolV2.StreamFlags.RESEND }
            }
            expect(!bad) { "補傳封包 flags 不只 bit0" }
            "10 個 frame 相同"
        }
        val markStop = mark()
        check("14", "stopRecording：回 session、最後一包 bit2、sessionStopped") {
            val s = session ?: skip("沒有開始錄音")
            val r = request(Command.StopRecording)
            expect(r.body == DeviceMessage.Body.Session(s)) { "回應的 session 不同" }
            val ev = waitMessage(markStop) { (it as? DeviceMessage.SessionStopped)?.takeIf { e -> e.session == s } }
            stoppedFrames = ev.frames
            recordStop = nowMs()
            expect(ev.source == Source.APP) { "sessionStopped source = ${ev.source}" }
            val last = wait("等不到對應的 Audio 封包") {
                packets.lastOrNull { it.session == s && it.flags and ProtocolV2.StreamFlags.SESSION_END != 0 }
            }
            expect(last.nextSeq == ev.frames) { "最後一包到 seq ${last.nextSeq}，sessionStopped 說 ${ev.frames} frames" }
            "${ev.frames} frames（${one(ev.frames * 0.02)} s）"
        }
        check("15", "即時串流：seq 從 0 連續、bit1 開頭、frame 數正確") {
            val s = session; val total = stoppedFrames
            if (s == null || total == null) skip("沒有完成錄音")
            val ps = synchronized(lock) { packets.filter { it.session == s && it.flags and ProtocolV2.StreamFlags.RESEND == 0 } }
            val first = ps.firstOrNull() ?: fail("沒有收到任何即時封包")
            expect(first.seq == 0L && first.flags and ProtocolV2.StreamFlags.SESSION_START != 0) { "第一包 seq ${first.seq}、flags ${first.flags}" }
            var expected = 0L
            var gaps = 0
            for (p in ps) {
                if (p.seq != expected) gaps++
                expected = p.nextSeq
                expect(p.frames.all { it.size in 1..255 }) { "seq ${p.seq} 有空的或過長的 frame" }
            }
            expect(gaps == 0) { "seq 有 $gaps 個缺口" }
            expect(expected == total) { "收到 $expected frames，裝置說 $total" }
            live = frames(s)
            val rate = total * 1000.0 / maxOf(1, recordStop - recordStart)
            expect(abs(rate - 50) < 10) { "每秒 ${one(rate)} frames（應約 50）" }
            "${ps.size} 包、$total frames、約 ${one(rate)} frames/s"
        }

        // 4. 檔案（F3、F5）
        check("16", "listFiles：新的一段已結束、frames / 標記數正確") {
            val s = session; val total = stoppedFrames
            if (s == null || total == null) skip("沒有完成錄音")
            val entries = listAll()
            val e = entries.firstOrNull { it.session == s } ?: fail("列表沒有第 $s 段")
            entry = e
            expect(!e.recording) { "recording 仍為 1" }
            expect(e.frames == total) { "frames ${e.frames}，應為 $total" }
            expect(e.markers == if (markerFrame == null) 0 else 1) { "標記 ${e.markers} 個" }
            expect(e.startUnix == startUnix) { "start_unix ${e.startUnix} ≠ $startUnix" }
            "${entries.size} 個檔案；本段 ${e.size} bytes、CRC ${"%08X".format(e.crc32)}"
        }
        check("17", "readFile 整檔：分塊連續、CRC32 相符、.baf 內容與即時相同") {
            val e = entry ?: skip("沒有檔案")
            val data = readFile(e.session, 0, 0, e.size.toInt())
            file = data
            val crc = CRC32.checksum(data)
            expect(crc == e.crc32) { "CRC %08X ≠ %08X".format(crc, e.crc32) }
            val baf = Baf.decode(data) ?: fail(".baf 格式錯誤")
            expect(baf.header.session == e.session && baf.header.startUnix == e.startUnix) { "header session / start_unix 不符" }
            expect(baf.frames.size.toLong() == e.frames) { "檔案有 ${baf.frames.size} frames" }
            expect(baf.frames.all { it.size > 0 }) { "裝置檔案不應有 len = 0 的 frame" }
            if (live.isNotEmpty()) {
                val diff = baf.frames.indices.count { live[it.toLong()] != baf.frames[it] }
                expect(diff == 0) { "$diff 個 frame 與即時串流不同" }
            }
            "${data.size} bytes、${baf.frames.size} frames 與即時串流相同"
        }
        check("18", "readFile offset / length：回傳指定範圍") {
            val e = entry; val full = file
            if (e == null || full == null || full.size <= 40) skip("沒有檔案")
            val off = 16
            val len = minOf(100, full.size - off)
            val part = readFile(e.session, off, len, len)
            expect(part == Bytes(full.raw().copyOfRange(off, off + len))) { "內容不同" }
            "offset $off、length $len 正確"
        }
        check("19", "readFile 錯誤：offset 超過檔尾 → bad_param、不存在 → not_found") {
            val e = entry ?: skip("沒有檔案")
            val a = request(Command.ReadFile(e.session, e.size + 1, 0), allowError = true)
            val b = request(Command.ReadFile((e.session + 100_000) and 0xFFFF_FFFFL, 0, 0), allowError = true)
            expect(a.result == Result.BAD_PARAM && b.result == Result.NOT_FOUND) { "offset 超過回 ${a.result}、不存在回 ${b.result}" }
            "bad_param / not_found"
        }
        check("20", "getMarkers：與 marker 事件相同") {
            val e = entry ?: skip("沒有檔案")
            val m = request(Command.GetMarkers(e.session, 0)).bodyAs<DeviceMessage.Body.Markers>("回應沒有標記")
            expect(m.frames == listOfNotNull(markerFrame) && m.total == m.frames.size) { "標記 ${m.frames}，事件為 ${markerFrame ?: "無"}" }
            "${m.frames}"
        }
        check("21", "deleteFile：只刪測試的這一段，再刪 → not_found") {
            val e = entry ?: skip("沒有檔案")
            request(Command.DeleteFile(e.session))
            val again = request(Command.DeleteFile(e.session), allowError = true)
            expect(again.result == Result.NOT_FOUND) { "第二次回 ${again.result}" }
            expect(listAll().none { it.session == e.session }) { "刪除後仍在列表" }
            val s = status()
            expect(s.unsyncedFiles == unsyncedBefore) { "未同步 ${s.unsyncedFiles} 段，測試前 $unsyncedBefore 段" }
            "已刪除；未同步段數回到 $unsyncedBefore"
        }
        check("22", "所有 notify 都解得開") {
            val bad = synchronized(lock) { badNotifies }
            expect(bad == 0) { "$bad 則 notify 格式錯誤（可能被 MTU 截斷）" }
            "格式皆正確"
        }
        return Report(started, wallMs(), deviceName, info?.firmware ?: "?", mtu(), checks.toList())
    }

    // 檢查框架

    private class Failed(message: String) : Exception(message)
    private class Skipped(message: String) : Exception(message)

    private fun fail(message: String): Nothing = throw Failed(message)
    private fun skip(message: String): Nothing = throw Skipped(message)
    private inline fun expect(cond: Boolean, message: () -> String) { if (!cond) fail(message()) }

    private fun check(id: String, title: String, body: () -> String) {
        val c = try {
            Check(id, title, Outcome.PASS, body())
        } catch (e: Failed) {
            Check(id, title, Outcome.FAIL, e.message!!)
        } catch (e: Skipped) {
            Check(id, title, Outcome.SKIP, e.message!!)
        }
        checks += c
        onCheck?.invoke(c)
    }

    // 收送

    private fun bytes(vararg v: Int) = Bytes(ByteArray(v.size) { v[it].toByte() })
    private fun takeReq(): Int { nextReq = if (nextReq == 0xFF) 0xA0 else nextReq + 1; return nextReq }
    private fun mark(): Int = synchronized(lock) { messages.size }

    private inline fun <reified T : DeviceMessage.Body> DeviceMessage.Response.bodyAs(missing: String): T = body as? T ?: fail(missing)
    private fun status() = request(Command.GetStatus).bodyAs<DeviceMessage.Body.Status>("回應沒有狀態").status

    /** 送出並等回應；[allowError] = false 時結果不是 OK 就算失敗。 */
    private fun request(cmd: Command, allowError: Boolean = false): DeviceMessage.Response {
        val req = takeReq()
        val r = requestRaw(cmd.encode(req), cmd.opcode.raw, req)
        if (!allowError && r.result != Result.OK) fail("${cmd.opcode} 回 ${r.result}")
        return r
    }

    private fun requestRaw(data: Bytes, op: Int, req: Int): DeviceMessage.Response {
        val m = mark()
        send(data)
        return waitMessage(m) { (it as? DeviceMessage.Response)?.takeIf { r -> r.reqId == req && r.rawOpcode == op } }
    }

    private fun <T : Any> waitMessage(since: Int, pick: (DeviceMessage) -> T?): T =
        wait("等不到裝置的回應或事件（${timeoutMs / 1000} s）") {
            (since until messages.size).firstNotNullOfOrNull { pick(messages[it]) }
        }

    private fun frames(session: Long) = synchronized(lock) { collect(packets, session, resend = false) }

    private fun collect(ps: List<StreamPacket>, session: Long, resend: Boolean): Map<Long, Bytes> {
        val out = HashMap<Long, Bytes>()
        for (p in ps) {
            if (p.session != session || (p.flags and ProtocolV2.StreamFlags.RESEND != 0) != resend) continue
            p.frames.forEachIndexed { i, f -> out[p.seq + i] = f }
        }
        return out
    }

    private fun listAll(): List<FileEntry> {
        val all = ArrayList<FileEntry>()
        while (true) {
            val f = request(Command.ListFiles(all.size)).bodyAs<DeviceMessage.Body.Files>("listFiles 回應格式錯誤")
            expect(f.startIndex == all.size) { "start_index ${f.startIndex} ≠ ${all.size}" }
            all += f.entries
            if (f.entries.isEmpty() || all.size >= f.total) return all
        }
    }

    /** readFile 後收集分塊，要求從 offset 起連續。 */
    private fun readFile(session: Long, offset: Int, length: Int, size: Int): Bytes {
        val from = synchronized(lock) { chunks.size }
        val n = request(Command.ReadFile(session, offset.toLong(), length.toLong())).bodyAs<DeviceMessage.Body.ReadFile>("readFile 回應沒有長度").length
        expect(n == size.toLong()) { "回應長度 $n，應為 $size" }
        return wait("檔案分塊沒有收齊") {
            val w = ByteWriter()
            var got = 0
            for (c in chunks.drop(from)) {
                if (c.session != session) continue
                if (c.offset != (offset + got).toLong()) return@wait null
                w.bytes(c.data)
                got += c.data.size
            }
            if (got >= size) w.build() else null
        }
    }

    private fun <T : Any> wait(failure: String, poll: () -> T?): T {
        val deadline = nowMs() + timeoutMs
        while (true) {
            synchronized(lock) { poll() }?.let { return it }
            if (nowMs() > deadline) fail(failure)
            sleep(10)
        }
    }

    private companion object {
        fun one(v: Double): String = "%.1f".format(Locale.ROOT, v)
    }
}
