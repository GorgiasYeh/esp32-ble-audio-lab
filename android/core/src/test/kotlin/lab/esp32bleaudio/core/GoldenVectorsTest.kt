package lab.esp32bleaudio.core

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * 協定 v0.2 的跨語言位元組範例。跟 Swift `GoldenVectorTests.render()` 用同樣的輸入、同樣的格式產生整份文字，
 * 再跟 `firmware/components/bap_proto/test/vectors.txt` **逐字**比對：Swift、C、Kotlin 三邊一致。
 * vectors.txt 由 Swift 產生（`UPDATE_VECTORS=1 swift test --filter GoldenVectorTests`），這裡只讀不寫。
 */
class GoldenVectorsTest {
    private val status = StatusSnapshot(
        state = StatusSnapshot.State.RECORDING, session = 3, frames = 3000, markers = 2, batteryPercent = 81,
        charging = false, timeValid = true, syncing = false, freeMinutes = 600, unsyncedFiles = 2, source = Source.APP,
    )
    private val statusIdle = StatusSnapshot(
        state = StatusSnapshot.State.IDLE, session = 0, frames = 0, markers = 0, batteryPercent = 100,
        charging = true, timeValid = false, syncing = true, freeMinutes = 65535, unsyncedFiles = 0, source = Source.DEVICE,
    )
    private val entry = FileEntry(session = 3, startUnix = 0x6543_2100, frames = 3000, size = 180_016, crc32 = 0xCBF4_3926,
        markers = 2, recording = false)
    private val entryRecording = FileEntry(session = 4, startUnix = 0, frames = 51, size = 3076, crc32 = 0, markers = 0,
        recording = true)

    private fun resp(op: Opcode, req: Int, r: Result = Result.OK, body: DeviceMessage.Body = DeviceMessage.Body.None) =
        DeviceMessage.Response(op, req, r, body).encode()

    private fun le32(x: Long) = ByteWriter().u32(x).build()

    private fun vectors(): List<Pair<String, Bytes>> {
        val v = mutableListOf(
            // Control（App → 裝置）
            "cmd.getInfo" to Command.GetInfo.encode(1),
            "cmd.startRecording" to Command.StartRecording.encode(7),
            "cmd.stopRecording" to Command.StopRecording.encode(8),
            "cmd.getStatus" to Command.GetStatus.encode(2),
            "cmd.setTime" to Command.SetTime(0x0102_0304, 480).encode(4),
            "cmd.setTime.negativeTz" to Command.SetTime(1_793_949_940, -300).encode(5),
            "cmd.addMarker" to Command.AddMarker.encode(3),
            "cmd.unpair" to Command.Unpair.encode(6),
            "cmd.resend" to Command.Resend(5, 100, 149).encode(9),
            "cmd.listFiles" to Command.ListFiles(2).encode(10),
            "cmd.readFile" to Command.ReadFile(3, 0x200, 0x1000).encode(1),
            "cmd.deleteFile" to Command.DeleteFile(3).encode(11),
            "cmd.getMarkers" to Command.GetMarkers(3, 43).encode(12),
            "cmd.setFault" to Command.SetFault(100, 10000, 25).encode(13),

            // 回應（Status kind 0x02）
            "resp.getInfo" to resp(Opcode.GET_INFO, 0, Result.OK, DeviceMessage.Body.Info(DeviceInfo(capabilities = 0, firmware = "esp32-0.1.0"))),
            "resp.getInfo.capFault" to resp(Opcode.GET_INFO, 1, Result.OK, DeviceMessage.Body.Info(DeviceInfo(capabilities = 1, firmware = "virtual-0.2"))),
            "resp.startRecording" to resp(Opcode.START_RECORDING, 7, Result.OK, DeviceMessage.Body.Session(3)),
            "resp.stopRecording" to resp(Opcode.STOP_RECORDING, 8, Result.OK, DeviceMessage.Body.Session(3)),
            "resp.getStatus" to resp(Opcode.GET_STATUS, 2, Result.OK, DeviceMessage.Body.Status(statusIdle)),
            "resp.setTime" to resp(Opcode.SET_TIME, 4),
            "resp.addMarker.invalidState" to resp(Opcode.ADD_MARKER, 3, Result.INVALID_STATE),
            "resp.readFile" to resp(Opcode.READ_FILE, 1, Result.OK, DeviceMessage.Body.ReadFile(0x1000)),
            "resp.readFile.invalidState" to resp(Opcode.READ_FILE, 8, Result.INVALID_STATE),
            "resp.readFile.notFound" to resp(Opcode.READ_FILE, 9, Result.NOT_FOUND),
            "resp.listFiles" to resp(Opcode.LIST_FILES, 10, Result.OK, DeviceMessage.Body.Files(3, 1, listOf(entry, entryRecording))),
            "resp.listFiles.empty" to resp(Opcode.LIST_FILES, 11, Result.OK, DeviceMessage.Body.Files(0, 0, emptyList())),
            "resp.getMarkers" to resp(Opcode.GET_MARKERS, 12, Result.OK, DeviceMessage.Body.Markers(2, 0, listOf(51, 3000))),
            "resp.deleteFile" to resp(Opcode.DELETE_FILE, 11),
            "resp.unpair" to resp(Opcode.UNPAIR, 6),
            "resp.resend" to resp(Opcode.RESEND, 9),
            "resp.setFault.unsupported" to resp(Opcode.SET_FAULT, 13, Result.UNSUPPORTED),
            "resp.startRecording.noSpace" to resp(Opcode.START_RECORDING, 14, Result.NO_SPACE),
            "resp.unknownOpcode" to DeviceMessage.Response(0x7F, 5, Result.UNKNOWN_OPCODE).encode(),
            "resp.tooShort" to DeviceMessage.Response(0x03, 0, Result.BAD_PARAM).encode(),

            // 狀態與事件
            "status" to DeviceMessage.Status(status).encode(),
            "status.idle" to DeviceMessage.Status(statusIdle).encode(),
            "event.sessionStarted" to DeviceMessage.SessionStarted(3, 0x0102_0304, Source.APP).encode(),
            "event.sessionStopped" to DeviceMessage.SessionStopped(3, 3000, StopReason.USER, Source.DEVICE).encode(),
            "event.sessionStopped.storageFull" to DeviceMessage.SessionStopped(9, 12, StopReason.STORAGE_FULL, Source.AUTO).encode(),
            "event.marker" to DeviceMessage.Marker(3, 51, 1, Source.DEVICE).encode(),
            "event.warning" to DeviceMessage.WarningMessage(Warning.STORAGE_NEARLY_FULL).encode(),

            // Audio / File / .baf
            "audio" to StreamPacket(3, 50, 0, listOf(Bytes(0xAA, 0xBB), Bytes(0xCC))).encode(),
            "audio.start" to StreamPacket(1, 0, ProtocolV2.StreamFlags.SESSION_START, listOf(Bytes(0x01, 0x02, 0x03))).encode(),
            "audio.end.empty" to StreamPacket(1, 154, ProtocolV2.StreamFlags.SESSION_END, emptyList()).encode(),
            "audio.resend" to StreamPacket(0x0102_0304, 0x0001_0000, ProtocolV2.StreamFlags.RESEND,
                listOf(Bytes(0x10), Bytes.EMPTY, Bytes(0x20, 0x21))).encode(),
            "file" to FileChunk(3, 0x1234, Bytes(1, 2, 3)).encode(),
            "file.empty" to FileChunk(7, 0, Bytes.EMPTY).encode(),
            "baf.header" to RecordingFileHeader(3, 0x0102_0304).encode(),
        )
        // CRC32：4 bytes little-endian
        v += "crc32.check" to le32(CRC32.checksum(Bytes.of("123456789")))
        v += "crc32.bytes0to255" to le32(CRC32.checksum(Bytes(*IntArray(256) { it })))
        v += "crc32.empty" to le32(CRC32.checksum(Bytes.EMPTY))
        // 一個完整的小 .baf：header + 3 個 frame（第二個是 len = 0 的佔位）
        val baf = Baf.encode(RecordingFileHeader(2, 0), listOf(Bytes(0x11, 0x22), Bytes.EMPTY, Bytes(0x33)))
        v += "baf.file" to baf
        v += "baf.file.crc32" to le32(CRC32.checksum(baf))
        // 分頁上限（u8 一筆）
        for (mtu in listOf(185, 247, 515)) {
            v += "page.fileEntries.mtu$mtu" to Bytes(DeviceMessage.maxFileEntries(mtu))
            v += "page.markerFrames.mtu$mtu" to Bytes(DeviceMessage.maxMarkerFrames(mtu))
        }
        return v
    }

    /** 裝置端解碼的判定：輸入 → ok / too_short / unknown_opcode / bad_param（帶 opcode、req_id）。 */
    private val decodeCases: List<Pair<String, IntArray>> = listOf(
        "decode.empty" to intArrayOf(),
        "decode.oneByte" to intArrayOf(0x03),
        "decode.getStatus" to intArrayOf(0x03, 0x02),
        "decode.getStatus.extraBytes" to intArrayOf(0x03, 0x02, 0xFF),
        "decode.unknown" to intArrayOf(0x7F, 0x05),
        "decode.setTime.short" to intArrayOf(0x04, 0x06, 0x01),
        "decode.setTime.ok" to intArrayOf(0x04, 0x04, 0x04, 0x03, 0x02, 0x01, 0xE0, 0x01),
        "decode.resend.fromGreaterThanTo" to intArrayOf(0x10, 0x09, 5, 0, 0, 0, 10, 0, 0, 0, 9, 0, 0, 0),
        "decode.resend.ok" to intArrayOf(0x10, 0x09, 5, 0, 0, 0, 9, 0, 0, 0, 9, 0, 0, 0),
        "decode.readFile.short" to intArrayOf(0x21, 0x01, 3, 0, 0, 0, 0, 2, 0, 0),
        "decode.listFiles.ok" to intArrayOf(0x20, 0x0A, 0x02, 0x00),
        "decode.getMarkers.short" to intArrayOf(0x23, 0x0C, 3, 0, 0, 0, 43),
        "decode.deleteFile.ok" to intArrayOf(0x22, 0x0B, 3, 0, 0, 0),
        "decode.setFault.dropTooLarge" to intArrayOf(0x30, 0x0D, 0xE9, 0x03, 0, 0, 0, 0, 0), // 1001‰
        "decode.setFault.throttleTooLarge" to intArrayOf(0x30, 0x0D, 0, 0, 0, 0, 0, 0, 101),
        "decode.setFault.ok" to intArrayOf(0x30, 0x0D, 0xE8, 0x03, 0x10, 0x27, 0, 0, 100),
    )

    private fun decodeLine(input: IntArray): String = when (val d = Command.decode(Bytes(*input))) {
        is Command.Decoded.Ok -> "ok op=%02X req=%02X".format(d.command.opcode.raw, d.reqId)
        Command.Decoded.TooShort -> "bad_param op=%02X req=00".format(input.firstOrNull() ?: 0)
        is Command.Decoded.UnknownOpcode -> "unknown_opcode op=%02X req=%02X".format(d.opcode, d.reqId)
        is Command.Decoded.BadParam -> "bad_param op=%02X req=%02X".format(d.opcode.raw, d.reqId)
    }

    private fun render(): String {
        val lines = mutableListOf(
            "# 協定 v0.2 位元組範例（由 shared/BLEAudioKit/Tests/BLEAudioKitTests/GoldenVectorTests.swift 產生，勿手改）",
            "# 更新：UPDATE_VECTORS=1 swift test --filter GoldenVectorTests",
            "# 格式：<名稱> = <hex>；解碼判定：<名稱> = <輸入 hex> -> <結果>",
            "",
        )
        for ((name, data) in vectors()) lines += "$name = ${data.hex()}"
        lines += ""
        for ((name, input) in decodeCases) lines += "$name = ${Bytes(*input).hex()} -> ${decodeLine(input)}"
        return lines.joinToString("\n") + "\n"
    }

    @Test fun vectorsFileMatchesKotlinImplementation() {
        val onDisk = File(System.getProperty("vectorsFile")).readText()
        val expected = onDisk.lines()
        val actual = render().lines()
        // 先逐行比，失敗時直接看到哪一個向量不同
        for ((i, line) in expected.withIndex()) assertEquals(line, actual.getOrNull(i), "第 ${i + 1} 行")
        assertEquals(onDisk, render())
    }

    @Test fun parserReadsEveryVector() {
        val parsed = GoldenVectors.parse(File(System.getProperty("vectorsFile")).readText())
        assertEquals(vectors().size + decodeCases.size, parsed.size)
    }
}
