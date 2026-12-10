package lab.esp32bleaudio.core

/**
 * v0.2 串流封包（Audio Notify）：`[session u32][seq u32][flags u8][count u8]` + count 個 `[len u8][Opus frame]`。
 * seq 是第一個 frame 在本段的 frame 序號（每 frame 20 ms），所以缺口以 frame 計。
 */
data class StreamPacket(val session: Long, val seq: Long, val flags: Int = 0, val frames: List<Bytes>) {
    /** 下一個封包預期的 seq（u32 會繞回）。 */
    val nextSeq: Long get() = (seq + frames.size) and 0xFFFF_FFFFL
    /** 本封包第一個 frame 距本段開始的毫秒數。 */
    val offsetMs: Long get() = seq * ProtocolV2.FRAME_MS

    fun encode(): Bytes {
        val w = ByteWriter().u32(session).u32(seq).u8(flags).u8(frames.size)
        for (f in frames) w.u8(f.size).bytes(f)
        return w.build()
    }

    companion object {
        fun decode(data: Bytes): StreamPacket? = ByteReader.parse(data) {
            val s = u32(); val q = u32(); val fl = u8(); val n = u8()
            StreamPacket(s, q, fl, List(n) { bytes(u8()) })
        }

        /** 每個 frame 長度不超過 255，且能放進 MTU（frame 數不同時封包大小也不同）。 */
        fun encodedSize(frameSizes: List<Int>): Int = ProtocolV2.STREAM_HEADER_SIZE + frameSizes.sumOf { 1 + it }
    }
}

/** 檔案分塊（File Notify）：`[session u32][offset u32][data]`，長度由 notify 長度決定。 */
data class FileChunk(val session: Long, val offset: Long, val data: Bytes) {
    fun encode(): Bytes = ByteWriter().u32(session).u32(offset).bytes(data).build()

    companion object {
        fun decode(data: Bytes): FileChunk? = ByteReader.parse(data) { FileChunk(u32(), u32(), rest()) }
    }
}

/**
 * 裝置端檔案格式（.baf）：16 bytes header + 連續的 `[len u8][Opus frame]`。
 * CRC32 算整個檔案（IEEE 802.3，與 zlib 相同）。
 */
data class RecordingFileHeader(
    val session: Long,
    val startUnix: Long,
    val sampleRate: Int = 16000,
    val channels: Int = 1,
    val frameMs: Int = ProtocolV2.FRAME_MS,
) {
    fun encode(): Bytes =
        ByteWriter().bytes(MAGIC).u32(session).u32(startUnix).u16(sampleRate).u8(channels).u8(frameMs).build()

    companion object {
        val MAGIC = Bytes.of("BAF1")
        const val SIZE = 16

        fun decode(data: Bytes): RecordingFileHeader? = ByteReader.parse(data) {
            if (bytes(4) != MAGIC) null else RecordingFileHeader(u32(), u32(), u16(), u8(), u8())
        }
    }
}

object Baf {
    /** header + frames；超過 255 bytes 的 frame 截斷（跟 Swift `BAF.encode` 相同）。 */
    fun encode(header: RecordingFileHeader, frames: List<Bytes>): Bytes {
        val w = ByteWriter().bytes(header.encode())
        for (f in frames) { val p = f.prefix(255); w.u8(p.size).bytes(p) }
        return w.build()
    }
}
