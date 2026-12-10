package lab.esp32bleaudio.core

/** Control 寫入（App → 裝置，Write With Response）：`[opcode u8][req_id u8][參數]`。 */
sealed interface Command {
    val opcode: Opcode

    data object GetInfo : Command { override val opcode = Opcode.GET_INFO }
    data object StartRecording : Command { override val opcode = Opcode.START_RECORDING }
    data object StopRecording : Command { override val opcode = Opcode.STOP_RECORDING }
    data object GetStatus : Command { override val opcode = Opcode.GET_STATUS }
    data class SetTime(val unix: Long, val tzOffsetMin: Int) : Command { override val opcode = Opcode.SET_TIME }
    data object AddMarker : Command { override val opcode = Opcode.ADD_MARKER }
    data object Unpair : Command { override val opcode = Opcode.UNPAIR }
    data class Resend(val session: Long, val fromSeq: Long, val toSeq: Long) : Command { override val opcode = Opcode.RESEND }
    data class ListFiles(val startIndex: Int) : Command { override val opcode = Opcode.LIST_FILES }
    data class ReadFile(val session: Long, val offset: Long, val length: Long) : Command { override val opcode = Opcode.READ_FILE }
    data class DeleteFile(val session: Long) : Command { override val opcode = Opcode.DELETE_FILE }
    data class GetMarkers(val session: Long, val startIndex: Int) : Command { override val opcode = Opcode.GET_MARKERS }

    /** 只有虛擬裝置支援；韌體回 `UNSUPPORTED`。dropPermille：每千個封包丟幾個。 */
    data class SetFault(val dropPermille: Int, val disconnectAfterMs: Long, val throttlePercent: Int) : Command {
        override val opcode = Opcode.SET_FAULT
    }

    fun encode(reqId: Int): Bytes {
        val w = ByteWriter().u8(opcode.raw).u8(reqId)
        when (this) {
            GetInfo, StartRecording, StopRecording, GetStatus, AddMarker, Unpair -> {}
            is SetTime -> w.u32(unix).i16(tzOffsetMin)
            is Resend -> w.u32(session).u32(fromSeq).u32(toSeq)
            is ListFiles -> w.u16(startIndex)
            is ReadFile -> w.u32(session).u32(offset).u32(length)
            is DeleteFile -> w.u32(session)
            is GetMarkers -> w.u32(session).u16(startIndex)
            is SetFault -> w.u16(dropPermille).u32(disconnectAfterMs).u8(throttlePercent)
        }
        return w.build()
    }

    /** 裝置端解碼的結果。失敗時帶回 opcode / req_id，方便回錯誤碼。 */
    sealed interface Decoded {
        data class Ok(val reqId: Int, val command: Command) : Decoded
        data object TooShort : Decoded
        data class UnknownOpcode(val opcode: Int, val reqId: Int) : Decoded
        data class BadParam(val opcode: Opcode, val reqId: Int) : Decoded
    }

    companion object {
        fun decode(data: Bytes): Decoded {
            if (data.size < 2) return Decoded.TooShort
            val op = data[0]
            val reqId = data[1]
            val opcode = rawOf<Opcode>(op) ?: return Decoded.UnknownOpcode(op, reqId)
            val cmd: Command? = ByteReader.parse(data) {
                u8(); u8()
                when (opcode) {
                    Opcode.GET_INFO -> GetInfo
                    Opcode.START_RECORDING -> StartRecording
                    Opcode.STOP_RECORDING -> StopRecording
                    Opcode.GET_STATUS -> GetStatus
                    Opcode.ADD_MARKER -> AddMarker
                    Opcode.UNPAIR -> Unpair
                    Opcode.SET_TIME -> SetTime(u32(), i16())
                    Opcode.RESEND -> Resend(u32(), u32(), u32()).takeIf { it.fromSeq <= it.toSeq }
                    Opcode.LIST_FILES -> ListFiles(u16())
                    Opcode.READ_FILE -> ReadFile(u32(), u32(), u32())
                    Opcode.DELETE_FILE -> DeleteFile(u32())
                    Opcode.GET_MARKERS -> GetMarkers(u32(), u16())
                    Opcode.SET_FAULT -> SetFault(u16(), u32(), u8())
                        .takeIf { it.dropPermille <= 1000 && it.throttlePercent <= 100 }
                }
            }
            return if (cmd != null) Decoded.Ok(reqId, cmd) else Decoded.BadParam(opcode, reqId)
        }
    }
}
