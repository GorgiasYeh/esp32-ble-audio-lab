package lab.esp32bleaudio.core

import java.io.File
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertTrue

/** A1 起點：確認讀得到三邊共用的位元組範例。協定移植後，每個向量都要跟 Kotlin 編碼結果相同。 */
class GoldenVectorsTest {
    private val vectors = GoldenVectors.parse(File(System.getProperty("vectorsFile")).readText())

    @Test fun parsesAllLines() {
        assertTrue(vectors.size > 50, "只讀到 ${vectors.size} 個向量")
        assertTrue(vectors.map { it.name }.toSet().size == vectors.size, "名稱重複")
    }

    @Test fun getInfoIsOpcodeAndReqId() {
        val v = vectors.single { it.name == "cmd.getInfo" }
        assertContentEquals(byteArrayOf(0x00, 0x01), v.bytes)
    }
}
