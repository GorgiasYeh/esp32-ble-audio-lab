// 裝置端 / App 端共用的錄音檔格式 `.baf`：16 bytes header + 連續的 `[len u8][Opus frame]`。
// len = 0 代表該 frame 遺失（App 端串流收不到時用來佔位，保持時間對齊；解碼時補靜音）。
// 對應 Swift：shared/BLEAudioKit/Sources/BLEAudioKit/BAF.swift。
package lab.esp32bleaudio.core

import java.io.File
import java.io.FileOutputStream

object Baf {
    data class Decoded(val header: RecordingFileHeader, val frames: List<Bytes>)

    /** header + frames；超過 255 bytes 的 frame 截斷。 */
    fun encode(header: RecordingFileHeader, frames: List<Bytes>): Bytes {
        val w = ByteWriter().bytes(header.encode())
        for (f in frames) { val p = f.prefix(255); w.u8(p.size).bytes(p) }
        return w.build()
    }

    /** 最後一個 frame 不完整就回傳 null（檔案被截斷）。 */
    fun decode(data: Bytes): Decoded? {
        val header = RecordingFileHeader.decode(data) ?: return null
        return ByteReader.parse(data) {
            bytes(RecordingFileHeader.SIZE)
            val frames = mutableListOf<Bytes>()
            while (remaining > 0) frames += bytes(u8())
            Decoded(header, frames)
        }
    }
}

/**
 * 邊收邊寫 `.baf`（App 端即時串流存檔）。以 seq 對齊：中間缺的 frame 寫成 len = 0。
 * 每個 frame 直接寫進檔案（不緩衝），App 被系統終止時已收到的部分還在。
 */
class BafWriter(val file: File, val header: RecordingFileHeader) : AutoCloseable {
    sealed interface AppendResult {
        data object Appended : AppendResult
        /** 前面缺了 n 個 frame，已用空 frame 佔位。 */
        data class FilledGap(val missing: Long) : AppendResult
        /** seq 比目前位置小（重複或晚到）。 */
        data object Ignored : AppendResult
    }

    /** 下一個要寫的 seq（= 目前檔案內的 frame 數）。 */
    var frameCount: Long = 0; private set
    var lostFrames: Long = 0; private set
    var byteCount: Long = 0; private set
    var crc32: Long = 0; private set
    private var out: FileOutputStream?

    init {
        file.parentFile?.mkdirs()
        out = FileOutputStream(file)
        write(header.encode())
    }

    fun append(seq: Long, frame: Bytes): AppendResult {
        if (seq < frameCount) return AppendResult.Ignored
        val gap = seq - frameCount
        if (gap > 0) padMissing(seq)
        val p = frame.prefix(255)
        write(ByteWriter().u8(p.size).bytes(p).build())
        frameCount = seq + 1
        return if (gap > 0) AppendResult.FilledGap(gap) else AppendResult.Appended
    }

    /** 把缺的 frame 用 len = 0 補到 `frames` 個（例如段落結束時，裝置說總共有幾個 frame）。 */
    fun padMissing(frames: Long) {
        if (frames <= frameCount) return
        val n = frames - frameCount
        write(Bytes(ByteArray(n.toInt())))
        lostFrames += n
        frameCount = frames
    }

    override fun close() {
        out?.close()
        out = null
    }

    private fun write(d: Bytes) {
        out?.write(d.raw())
        byteCount += d.size
        crc32 = CRC32.update(crc32, d)
    }
}
