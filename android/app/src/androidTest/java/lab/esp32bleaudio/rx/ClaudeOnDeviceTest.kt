package lab.esp32bleaudio.rx

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.net.ServerSocket
import java.time.Instant
import kotlin.concurrent.thread
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import lab.esp32bleaudio.core.Summarizer
import lab.esp32bleaudio.core.Transcript
import org.junit.Test
import org.junit.runner.RunWith

/** SDK（OkHttp、Jackson）與 Keystore 在 Android 上能不能用。伺服器是假的，不連外網（debug 版才允許明文連 127.0.0.1）。 */
@RunWith(AndroidJUnit4::class)
class ClaudeOnDeviceTest {
    @Test fun sdkParsesSummaryOnAndroid() {
        val text = """{\"title\":\"外殼\",\"overview\":\"o\",\"sections\":[{\"heading\":\"h\",\"points\":[\"p\"]}],\"decisions\":[],\"todos\":[]}"""
        val body = """{"id":"m","type":"message","role":"assistant","model":"claude-sonnet-5-5","stop_reason":"end_turn","stop_sequence":null,
            "content":[{"type":"text","text":"$text"}],"usage":{"input_tokens":12,"output_tokens":3}}""".toByteArray()
        ServerSocket(0).use { server ->
            thread {
                server.accept().use { c ->
                    val r = c.getInputStream().buffered()
                    var length = 0
                    while (true) { // 標頭逐行讀到空行
                        val line = buildString { while (true) { val b = r.read(); if (b < 0 || b == '\n'.code) break; if (b != '\r'.code) append(b.toChar()) } }
                        if (line.isEmpty()) break
                        if (line.startsWith("content-length:", ignoreCase = true)) length = line.substringAfter(':').trim().toInt()
                    }
                    repeat(length) { r.read() }
                    c.getOutputStream().apply {
                        write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.size}\r\nConnection: close\r\n\r\n".toByteArray())
                        write(body); flush()
                    }
                }
            }
            val t = Transcript(locale = "zh-TW", engine = "test", createdAt = Instant.EPOCH, audioDuration = 1.0, elapsed = 0.0,
                segments = listOf(Transcript.Segment(0.0, 1.0, "外殼用 PETG")))
            val s = Summarizer("test-key", baseUrl = "http://127.0.0.1:${server.localPort}").summarize(t)
            assertEquals("外殼", s.content.title)
            assertEquals(12L, s.inputTokens)
        }
    }

    @Test fun keyIsStoredEncrypted() {
        val c = InstrumentationRegistry.getInstrumentation().targetContext
        val k = ApiKeyStore(c, "test-only-key") // 不動使用者存的金鑰
        k.delete()
        assertNull(k.load())
        k.save("sk-ant-test")
        assertEquals("sk-ant-test", ApiKeyStore(c, "test-only-key").load())
        val stored = c.getSharedPreferences("secrets", 0).getString("test-only-key", "")!!
        assertFalse("sk-ant" in String(android.util.Base64.decode(stored, 0), Charsets.ISO_8859_1))
        k.delete()
        assertFalse(k.exists)
        assertTrue(k.load() == null)
    }
}
