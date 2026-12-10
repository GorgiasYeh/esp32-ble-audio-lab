package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** 對應 Swift `ProtocolV2Tests`：編碼後再解碼要回到原值；截斷與未知值要被拒絕。 */
class ProtocolV2Test {
    @Test fun commandRoundTrip() {
        val all = listOf(
            Command.GetInfo, Command.StartRecording, Command.StopRecording, Command.GetStatus,
            Command.SetTime(1_793_949_940, -300), Command.AddMarker, Command.Unpair,
            Command.Resend(0xFFFF_FFFF, 0, 0xFFFF_FFFF), Command.ListFiles(65535), Command.ReadFile(1, 2, 3),
            Command.DeleteFile(9), Command.GetMarkers(3, 43), Command.SetFault(1000, 0, 100),
        )
        assertEquals(Opcode.entries.size, all.map { it.opcode }.toSet().size, "每個 opcode 都要測到")
        for ((i, c) in all.withIndex()) assertEquals(Command.Decoded.Ok(i, c), Command.decode(c.encode(i)))
    }

    @Test fun commandDecodeErrorsKeepRequestId() {
        assertEquals(Command.Decoded.TooShort, Command.decode(Bytes(0x03)))
        assertEquals(Command.Decoded.UnknownOpcode(0x7F, 9), Command.decode(Bytes(0x7F, 9)))
        assertEquals(Command.Decoded.BadParam(Opcode.READ_FILE, 4), Command.decode(Bytes(0x21, 4, 1)))
    }

    @Test fun deviceMessageRoundTrip() {
        val msgs = listOf(
            DeviceMessage.Status(StatusSnapshot(state = StatusSnapshot.State.RECORDING, session = 7, charging = true, syncing = true)),
            DeviceMessage.Response(Opcode.GET_INFO, 1, Result.OK, DeviceMessage.Body.Info(DeviceInfo(capabilities = 1, firmware = "virtual-0.2"))),
            DeviceMessage.Response(Opcode.LIST_FILES, 2, Result.OK, DeviceMessage.Body.Files(1, 0,
                listOf(FileEntry(3, 0x6543_2100, 3000, 180_016, 0xCBF4_3926, 2, recording = true)))),
            DeviceMessage.Response(Opcode.GET_MARKERS, 3, Result.OK, DeviceMessage.Body.Markers(2, 0, listOf(51, 0xFFFF_FFFF))),
            DeviceMessage.Response(Opcode.GET_STATUS, 4, Result.OK, DeviceMessage.Body.Status(StatusSnapshot())),
            DeviceMessage.Response(Opcode.SET_TIME, 5, Result.OK),
            DeviceMessage.Response(0x7F, 6, Result.UNKNOWN_OPCODE),
            DeviceMessage.SessionStarted(3, 0x0102_0304, Source.APP),
            DeviceMessage.SessionStopped(3, 3000, StopReason.BATTERY_LOW, Source.AUTO),
            DeviceMessage.Marker(3, 51, 1, Source.DEVICE),
            DeviceMessage.WarningMessage(Warning.STORAGE_FULL),
        )
        for (m in msgs) assertEquals(m, DeviceMessage.decode(m.encode()))
    }

    @Test fun deviceMessageRejectsTruncatedAndUnknown() {
        val status = DeviceMessage.Status(StatusSnapshot()).encode()
        assertNull(DeviceMessage.decode(status.prefix(status.size - 1)))
        assertNull(DeviceMessage.decode(Bytes(0x55)))
        assertNull(DeviceMessage.decode(Bytes.EMPTY))
        assertNull(DeviceMessage.decode(Bytes(0x13, 0x09)), "未知的 warning")
    }

    @Test fun firmwareNameIsCutAt32Bytes() {
        val long = "x".repeat(40)
        val m = DeviceMessage.Response(Opcode.GET_INFO, 0, Result.OK, DeviceMessage.Body.Info(DeviceInfo(firmware = long)))
        val info = (DeviceMessage.decode(m.encode()) as DeviceMessage.Response).body as DeviceMessage.Body.Info
        assertEquals("x".repeat(32), info.info.firmware)
    }

    @Test fun pagingFitsMtu() {
        for (mtu in listOf(185, 247, 515)) {
            val n = DeviceMessage.maxFileEntries(mtu)
            val entries = List(n) { FileEntry(it.toLong(), 0, 0, 0, 0, 0) }
            val m = DeviceMessage.Response(Opcode.LIST_FILES, 0, Result.OK, DeviceMessage.Body.Files(n, 0, entries)).encode()
            assertTrue(m.size <= mtu - 3, "mtu $mtu：${m.size} bytes")
        }
    }

    @Test fun streamPacketAndFileChunk() {
        val p = StreamPacket(0xFFFF_FFFF, 0xFFFF_FFFE, ProtocolV2.StreamFlags.RESEND, listOf(Bytes(1), Bytes.EMPTY, Bytes(2, 3)))
        assertEquals(p, StreamPacket.decode(p.encode()))
        assertEquals(1, p.nextSeq, "u32 繞回")
        assertEquals(StreamPacket.encodedSize(listOf(1, 0, 2)), p.encode().size)
        assertNull(StreamPacket.decode(p.encode().prefix(12)))
        val c = FileChunk(3, 0x1234, Bytes(9, 8, 7))
        assertEquals(c, FileChunk.decode(c.encode()))
    }

    @Test fun recordingFileHeader() {
        val h = RecordingFileHeader(3, 0x0102_0304)
        assertEquals(RecordingFileHeader.SIZE, h.encode().size)
        assertEquals(h, RecordingFileHeader.decode(h.encode()))
        assertNull(RecordingFileHeader.decode(Bytes.of("BAF2") + Bytes(*IntArray(12))), "magic 不對")
    }

    @Test fun writerRejectsOutOfRange() {
        assertFailsWith<IllegalArgumentException> { Command.ListFiles(65536).encode(0) }
        assertFailsWith<IllegalArgumentException> { Command.DeleteFile(-1).encode(0) }
        assertFailsWith<IllegalArgumentException> { Command.GetInfo.encode(256) }
    }
}
