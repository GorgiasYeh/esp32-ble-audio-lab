package lab.esp32bleaudio.core

/**
 * 讀 `firmware/components/bap_proto/test/vectors.txt`（由 Swift `GoldenVectorTests` 產生）。
 * 格式：`<名稱> = <hex>`；解碼判定：`<名稱> = <輸入 hex> -> <結果>`；`#` 開頭是註解。
 */
object GoldenVectors {
    data class Vector(val name: String, val bytes: ByteArray, val expect: String?)

    fun parse(text: String): List<Vector> = text.lineSequence()
        .map { it.trim() }
        .filter { it.isNotEmpty() && !it.startsWith("#") }
        .map { line ->
            val (name, rest) = line.split(" = ", limit = 2).also {
                require(it.size == 2) { "格式錯誤：$line" }
            }
            val parts = rest.split(" -> ", limit = 2)
            Vector(name.trim(), hex(parts[0]), parts.getOrNull(1)?.trim())
        }
        .toList()

    fun hex(s: String): ByteArray {
        val t = s.trim()
        if (t.isEmpty() || t == "(empty)") return ByteArray(0)
        return t.split(Regex("\\s+")).map { it.toInt(16).toByte() }.toByteArray()
    }
}
