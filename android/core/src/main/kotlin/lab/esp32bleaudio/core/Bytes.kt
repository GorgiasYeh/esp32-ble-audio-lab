package lab.esp32bleaudio.core

/**
 * 以內容比較的位元組（Swift `Data` 的對應）。Kotlin 的 `ByteArray` 在 data class 裡是比參考，
 * 直接用會讓 `StreamPacket == StreamPacket` 永遠是 false。
 */
class Bytes(private val b: ByteArray) {
    constructor(vararg v: Int) : this(ByteArray(v.size) { v[it].toByte() })

    val size: Int get() = b.size
    operator fun get(i: Int): Int = b[i].toInt() and 0xFF
    fun toByteArray(): ByteArray = b.copyOf()
    fun prefix(n: Int): Bytes = if (n >= b.size) this else Bytes(b.copyOf(n))
    operator fun plus(o: Bytes): Bytes = Bytes(b + o.b)

    /** 大寫 hex、空格分隔，跟 vectors.txt 相同。 */
    fun hex(): String = b.joinToString(" ") { "%02X".format(it.toInt() and 0xFF) }

    override fun equals(other: Any?): Boolean = other is Bytes && b.contentEquals(other.b)
    override fun hashCode(): Int = b.contentHashCode()
    override fun toString(): String = "Bytes(${hex()})"

    internal fun raw(): ByteArray = b

    companion object {
        val EMPTY = Bytes(ByteArray(0))
        fun of(s: String): Bytes = Bytes(s.toByteArray(Charsets.UTF_8))
    }
}

/** Little-endian 寫入。每個值都檢查範圍：寫錯會立刻丟例外，不會默默截斷。 */
class ByteWriter {
    private val out = java.io.ByteArrayOutputStream()

    fun u8(v: Int) = apply { require(v in 0..0xFF) { "u8 超出範圍：$v" }; out.write(v) }
    fun u16(v: Int) = apply { require(v in 0..0xFFFF) { "u16 超出範圍：$v" }; out.write(v and 0xFF); out.write(v ushr 8) }
    fun i16(v: Int) = apply { require(v in Short.MIN_VALUE..Short.MAX_VALUE) { "i16 超出範圍：$v" }; u16(v and 0xFFFF) }
    fun u32(v: Long) = apply {
        require(v in 0..0xFFFF_FFFFL) { "u32 超出範圍：$v" }
        for (s in 0 until 32 step 8) out.write(((v ushr s) and 0xFF).toInt())
    }
    fun bytes(d: Bytes) = apply { out.write(d.raw()) }
    fun build(): Bytes = Bytes(out.toByteArray())
}

/** Little-endian 讀取。長度不夠時丟 [Underflow]；用 [parse] 包起來就變成回傳 null。 */
class ByteReader(private val b: Bytes) {
    object Underflow : RuntimeException() { private fun readResolve(): Any = Underflow }

    private var i = 0
    private fun need(n: Int) { if (n < 0 || i + n > b.size) throw Underflow }

    fun u8(): Int { need(1); return b[i++] }
    fun u16(): Int { need(2); return (b[i] or (b[i + 1] shl 8)).also { i += 2 } }
    fun i16(): Int = u16().toShort().toInt()
    fun u32(): Long {
        need(4)
        var v = 0L
        for (k in 0 until 4) v = v or (b[i + k].toLong() shl (8 * k))
        i += 4
        return v
    }
    fun bytes(n: Int): Bytes { need(n); return Bytes(b.raw().copyOfRange(i, i + n)).also { i += n } }
    fun rest(): Bytes = bytes(b.size - i)
    val remaining: Int get() = b.size - i

    companion object {
        /** 讀到一半不夠長就回傳 null（Swift 版的 `guard let ... else { return nil }`）。 */
        fun <T> parse(data: Bytes, block: ByteReader.() -> T?): T? =
            try { ByteReader(data).block() } catch (_: Underflow) { null }
    }
}

/** IEEE 802.3 CRC32（跟 zlib 相同）。 */
object CRC32 {
    private val table = LongArray(256) { n ->
        var c = n.toLong()
        repeat(8) { c = if (c and 1L != 0L) 0xEDB8_8320L xor (c ushr 1) else c ushr 1 }
        c
    }

    fun update(crc: Long, data: Bytes): Long {
        var c = crc.inv() and 0xFFFF_FFFFL
        for (k in 0 until data.size) c = table[((c xor data[k].toLong()) and 0xFF).toInt()] xor (c ushr 8)
        return c.inv() and 0xFFFF_FFFFL
    }

    fun checksum(data: Bytes): Long = update(0, data)
}
