package lab.esp32bleaudio.core

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/** 對應 Swift `AudioTests.testBAFWriterFillsGapsAndMatchesEncoder`。 */
class BafTest {
    @Test fun writerFillsGapsAndMatchesEncoder() {
        val file = File.createTempFile("test-", ".baf").also { it.deleteOnExit() }
        val header = RecordingFileHeader(3, 100)
        val w = BafWriter(file, header)
        assertEquals(BafWriter.AppendResult.Appended, w.append(0, Bytes(1, 2)))
        assertEquals(BafWriter.AppendResult.FilledGap(2), w.append(3, Bytes(3)))
        assertEquals(BafWriter.AppendResult.Ignored, w.append(1, Bytes(9)))
        w.padMissing(6)
        w.close()
        assertEquals(6, w.frameCount)
        assertEquals(4, w.lostFrames)

        val data = Bytes(file.readBytes())
        val e = Bytes.EMPTY
        assertEquals(Baf.encode(header, listOf(Bytes(1, 2), e, e, Bytes(3), e, e)), data)
        assertEquals(CRC32.checksum(data), w.crc32)
        assertEquals(data.size.toLong(), w.byteCount)
        val decoded = Baf.decode(data)!!
        assertEquals(header, decoded.header)
        assertEquals(6, decoded.frames.size)
        // 結尾是 [01 03][00][00]：切掉 3 bytes 後只剩 len = 1 卻沒有內容
        assertNull(Baf.decode(data.prefix(data.size - 3)), "最後一個 frame 不完整")
        assertEquals(4, Baf.decode(data.prefix(data.size - 2))?.frames?.size)
    }

    @Test fun decodeRejectsBadHeaderAndKeepsLongFramesCut() {
        assertNull(Baf.decode(Bytes.of("BAF2")))
        val big = Bytes(ByteArray(300) { 7 })
        val d = Baf.decode(Baf.encode(RecordingFileHeader(1, 0), listOf(big)))!!
        assertEquals(255, d.frames.single().size, "超過 255 bytes 截斷")
    }
}
