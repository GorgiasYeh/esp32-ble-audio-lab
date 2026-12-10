package lab.esp32bleaudio.core

data class StatusSnapshot(
    val state: State = State.IDLE,
    /** 0 = 未錄音。 */
    val session: Long = 0,
    /** 本段已錄的 frame 數（× 20 ms = 時長）。 */
    val frames: Long = 0,
    val markers: Int = 0,
    val batteryPercent: Int = 100,
    val charging: Boolean = false,
    val timeValid: Boolean = false,
    val syncing: Boolean = false,
    /** SD 剩餘可錄分鐘數（依目前碼率估算）。 */
    val freeMinutes: Int = 0,
    /** 尚未被 App 確認刪除的檔案數。 */
    val unsyncedFiles: Int = 0,
    /** 最近一次狀態變化的來源。 */
    val source: Source = Source.DEVICE,
) {
    enum class State(override val raw: Int) : RawEnum { IDLE(0), RECORDING(1) }

    internal fun write(w: ByteWriter) {
        w.u8(state.raw)
        w.u8((if (charging) 1 else 0) or (if (timeValid) 2 else 0) or (if (syncing) 4 else 0))
        w.u32(session).u32(frames).u16(markers)
        w.u8(batteryPercent).u16(freeMinutes).u16(unsyncedFiles).u8(source.raw)
    }

    companion object {
        const val SIZE = 18

        internal fun read(r: ByteReader): StatusSnapshot? {
            val st = rawOf<State>(r.u8()) ?: return null
            val fl = r.u8()
            val se = r.u32(); val fr = r.u32(); val mk = r.u16()
            val bat = r.u8(); val free = r.u16(); val un = r.u16()
            val src = rawOf<Source>(r.u8()) ?: return null
            return StatusSnapshot(st, se, fr, mk, bat, fl and 1 != 0, fl and 2 != 0, fl and 4 != 0, free, un, src)
        }
    }
}

data class DeviceInfo(
    val protoMajor: Int = ProtocolV2.VERSION_MAJOR,
    val protoMinor: Int = ProtocolV2.VERSION_MINOR,
    /** bit0 = 支援 setFault（虛擬裝置） */
    val capabilities: Int = 0,
    val firmware: String,
)

data class FileEntry(
    val session: Long,
    /** 開始時間（unix 秒）；裝置未對時為 0。 */
    val startUnix: Long,
    val frames: Long,
    val size: Long,
    val crc32: Long,
    val markers: Int,
    /** 正在錄的那一段（還不能讀）。 */
    val recording: Boolean = false,
)

/** Status Notify 的所有訊息：`[kind u8][內容]`。 */
sealed interface DeviceMessage {
    data class Status(val status: StatusSnapshot) : DeviceMessage
    data class Response(
        /** 原樣帶回請求的 opcode（unknown_opcode 時不在 [Opcode] 列舉內）。 */
        val rawOpcode: Int,
        val reqId: Int,
        val result: Result,
        val body: Body = Body.None,
    ) : DeviceMessage {
        constructor(opcode: Opcode, reqId: Int, result: Result, body: Body = Body.None) :
            this(opcode.raw, reqId, result, body)

        val opcode: Opcode? get() = rawOf<Opcode>(rawOpcode)
    }
    data class SessionStarted(val session: Long, val startUnix: Long, val source: Source) : DeviceMessage
    data class SessionStopped(val session: Long, val frames: Long, val reason: StopReason, val source: Source) : DeviceMessage
    data class Marker(val session: Long, val frame: Long, val index: Int, val source: Source) : DeviceMessage
    data class WarningMessage(val warning: Warning) : DeviceMessage

    enum class Kind(override val raw: Int) : RawEnum {
        STATUS(0x01), RESPONSE(0x02), SESSION_STARTED(0x10), SESSION_STOPPED(0x11), MARKER(0x12), WARNING(0x13),
    }

    /** 回應內容依 opcode 決定；result ≠ OK 時一律 [None]。 */
    sealed interface Body {
        data object None : Body
        data class Info(val info: DeviceInfo) : Body
        /** start / stop */
        data class Session(val session: Long) : Body
        /** getStatus */
        data class Status(val status: StatusSnapshot) : Body
        data class Files(val total: Int, val startIndex: Int, val entries: List<FileEntry>) : Body
        /** 實際會送出的 bytes */
        data class ReadFile(val length: Long) : Body
        data class Markers(val total: Int, val startIndex: Int, val frames: List<Long>) : Body
    }

    fun encode(): Bytes {
        val w = ByteWriter()
        when (this) {
            is Status -> { w.u8(Kind.STATUS.raw); status.write(w) }
            is Response -> {
                w.u8(Kind.RESPONSE.raw).u8(rawOpcode).u8(reqId).u8(result.raw)
                when (val b = body) {
                    Body.None -> {}
                    is Body.Info -> {
                        val fw = Bytes.of(b.info.firmware).prefix(32)
                        w.u8(b.info.protoMajor).u8(b.info.protoMinor).u16(b.info.capabilities).u8(fw.size).bytes(fw)
                    }
                    is Body.Session -> w.u32(b.session)
                    is Body.Status -> b.status.write(w)
                    is Body.Files -> {
                        w.u16(b.total).u16(b.startIndex).u8(b.entries.size)
                        for (e in b.entries) {
                            w.u32(e.session).u32(e.startUnix).u32(e.frames).u32(e.size).u32(e.crc32)
                            w.u16(e.markers).u8(if (e.recording) 1 else 0)
                        }
                    }
                    is Body.ReadFile -> w.u32(b.length)
                    is Body.Markers -> {
                        w.u16(b.total).u16(b.startIndex).u8(b.frames.size)
                        b.frames.forEach { w.u32(it) }
                    }
                }
            }
            is SessionStarted -> w.u8(Kind.SESSION_STARTED.raw).u32(session).u32(startUnix).u8(source.raw)
            is SessionStopped -> w.u8(Kind.SESSION_STOPPED.raw).u32(session).u32(frames).u8(reason.raw).u8(source.raw)
            is Marker -> w.u8(Kind.MARKER.raw).u32(session).u32(frame).u16(index).u8(source.raw)
            is WarningMessage -> w.u8(Kind.WARNING.raw).u8(warning.raw)
        }
        return w.build()
    }

    companion object {
        fun decode(data: Bytes): DeviceMessage? = ByteReader.parse(data) {
            when (rawOf<Kind>(u8())) {
                null -> null
                Kind.STATUS -> StatusSnapshot.read(this)?.let { Status(it) }
                Kind.RESPONSE -> {
                    val raw = u8(); val req = u8()
                    val res = rawOf<Result>(u8())
                    when {
                        res == null -> null
                        res != Result.OK -> Response(raw, req, res)
                        else -> rawOf<Opcode>(raw)?.let { op -> decodeBody(op, this)?.let { Response(op, req, res, it) } }
                    }
                }
                Kind.SESSION_STARTED -> {
                    val s = u32(); val t = u32()
                    rawOf<Source>(u8())?.let { SessionStarted(s, t, it) }
                }
                Kind.SESSION_STOPPED -> {
                    val s = u32(); val f = u32()
                    val reason = rawOf<StopReason>(u8())
                    val src = rawOf<Source>(u8())
                    if (reason != null && src != null) SessionStopped(s, f, reason, src) else null
                }
                Kind.MARKER -> {
                    val s = u32(); val f = u32(); val i = u16()
                    rawOf<Source>(u8())?.let { Marker(s, f, i, it) }
                }
                Kind.WARNING -> rawOf<Warning>(u8())?.let { WarningMessage(it) }
            }
        }

        private fun decodeBody(op: Opcode, r: ByteReader): Body? = with(r) {
            when (op) {
                Opcode.GET_INFO -> {
                    val ma = u8(); val mi = u8(); val cap = u16(); val n = u8()
                    Body.Info(DeviceInfo(ma, mi, cap, String(bytes(n).toByteArray(), Charsets.UTF_8)))
                }
                Opcode.START_RECORDING, Opcode.STOP_RECORDING -> Body.Session(u32())
                Opcode.GET_STATUS -> StatusSnapshot.read(r)?.let { Body.Status(it) }
                Opcode.LIST_FILES -> {
                    val total = u16(); val start = u16(); val n = u8()
                    Body.Files(total, start, List(n) { FileEntry(u32(), u32(), u32(), u32(), u32(), u16(), u8() != 0) })
                }
                Opcode.READ_FILE -> Body.ReadFile(u32())
                Opcode.GET_MARKERS -> {
                    val total = u16(); val start = u16(); val n = u8()
                    Body.Markers(total, start, List(n) { u32() })
                }
                Opcode.SET_TIME, Opcode.ADD_MARKER, Opcode.UNPAIR, Opcode.RESEND, Opcode.DELETE_FILE, Opcode.SET_FAULT -> Body.None
            }
        }

        /** 一則回應最多放幾筆，才能塞進一個 notify（MTU − 3）。 */
        fun maxFileEntries(mtu: Int): Int = maxOf(0, (mtu - 3 - 9) / ProtocolV2.FILE_ENTRY_SIZE)
        fun maxMarkerFrames(mtu: Int): Int = maxOf(0, (mtu - 3 - 9) / 4)
    }
}
