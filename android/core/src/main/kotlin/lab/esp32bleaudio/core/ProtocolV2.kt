// BLE Audio 協定 v0.2 編解碼（Kotlin 版）。規格：docs/research/ble-gatt.md（v0.2 一節）。
// 對應 Swift：shared/BLEAudioKit/Sources/BLEAudioKit/{Protocol,ProtocolV2}.swift。
// 三邊（Swift、C、Kotlin）用同一份 firmware/components/bap_proto/test/vectors.txt 驗證。
package lab.esp32bleaudio.core

import java.util.UUID

object ProtocolV2 {
    const val VERSION_MAJOR = 0
    const val VERSION_MINOR = 3 // 0.3：加入 unpair（ADR 0012）

    /** 每個 Opus frame 的長度（v0.2 固定）。 */
    const val FRAME_MS = 20
    const val STREAM_HEADER_SIZE = 10
    const val FILE_CHUNK_HEADER_SIZE = 8
    const val FILE_ENTRY_SIZE = 23

    /** v0.2 要求的最小 ATT MTU（每則訊息都要放進一個 notify）。 */
    const val MINIMUM_MTU = 185

    val SERVICE_UUID: UUID = UUID.fromString("1C4854DF-5173-4C5C-A90E-9CE03FB69429")
    val AUDIO_UUID: UUID = UUID.fromString("E01BC75C-CFE0-4002-86A1-CB3443FE13AC")
    val CONTROL_UUID: UUID = UUID.fromString("3ED2127A-8539-4300-94F5-2D99FCF1B173")
    val STATUS_UUID: UUID = UUID.fromString("9AAA06BA-BAC7-4399-B21A-FE46726B4825")
    val FILE_UUID: UUID = UUID.fromString("4233C421-F3CC-4E34-951A-27B8C6A14B35")

    /** getInfo 的 capabilities 位元。 */
    object Capabilities {
        /** 支援 setFault（只有虛擬裝置）。 */
        const val FAULT_INJECTION = 1 shl 0
    }

    object StreamFlags {
        const val RESEND = 1 shl 0
        const val SESSION_START = 1 shl 1
        const val SESSION_END = 1 shl 2
    }
}

/** 有 raw 值的列舉共用的反查。 */
interface RawEnum { val raw: Int }

inline fun <reified E> rawOf(raw: Int): E? where E : Enum<E>, E : RawEnum =
    enumValues<E>().firstOrNull { it.raw == raw }

enum class Opcode(override val raw: Int) : RawEnum {
    GET_INFO(0x00), START_RECORDING(0x01), STOP_RECORDING(0x02), GET_STATUS(0x03), SET_TIME(0x04),
    ADD_MARKER(0x05),
    UNPAIR(0x06), // ADR 0012：刪除這支手機的綁定並斷線
    RESEND(0x10), LIST_FILES(0x20), READ_FILE(0x21), DELETE_FILE(0x22), GET_MARKERS(0x23), SET_FAULT(0x30),
}

enum class Result(override val raw: Int) : RawEnum {
    OK(0x00), UNKNOWN_OPCODE(0x01), BAD_PARAM(0x02), INVALID_STATE(0x03), NOT_FOUND(0x04), NO_SPACE(0x05),
    STORAGE_ERROR(0x06), UNSUPPORTED(0x07), BUSY(0x08),
}

enum class Source(override val raw: Int) : RawEnum {
    DEVICE(0), // 實體按鍵 / 觸控
    APP(1), // Control 指令
    AUTO(2), // 裝置自動（低電量、空間滿）
}

enum class Warning(override val raw: Int) : RawEnum {
    BATTERY_LOW(0x01), STORAGE_NEARLY_FULL(0x02), STORAGE_ERROR(0x03), STORAGE_FULL(0x04),
}

enum class StopReason(override val raw: Int) : RawEnum { USER(0), BATTERY_LOW(1), STORAGE_FULL(2), ERROR(3) }
