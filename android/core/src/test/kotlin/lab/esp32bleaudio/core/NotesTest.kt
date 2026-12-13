package lab.esp32bleaudio.core

import com.sun.net.httpserver.HttpServer
import java.io.File
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.file.Files
import java.time.Instant
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** 對應 Swift `TranscriptTests`。 */
class TranscriptTest {
    private val t = Transcript(
        locale = "zh-TW", engine = "test", createdAt = Instant.ofEpochSecond(1_800_000_000), audioDuration = 75.0, elapsed = 3.5,
        segments = listOf(Transcript.Segment(0.5, 4.0, "大家好"), Transcript.Segment(10.0, 14.0, "今天討論外殼"), Transcript.Segment(70.0, 74.0, "下次再試印")),
    )

    @Test fun markersMergedByTime() {
        val lines = t.lines(listOf(5000, 500, 250))
        assertEquals(listOf(0.5, 5.0, 10.0, 10.0, 70.0, 100.0), lines.map { it.time })
        assertEquals(Transcript.Line.Mark(2, 10.0), lines[2])
        assertEquals(Transcript.Line.Mark(3, 100.0), lines[5])
        assertEquals("[00:00] 大家好\n[標記 1 @ 00:05]\n[00:10] 今天討論外殼\n[01:10] 下次再試印", t.plainText(listOf(250)))
    }

    @Test fun timestamps() = assertEquals(listOf("00:00", "00:59", "1:02:05"), listOf(0.0, 59.9, 3725.0).map(Transcript::timestamp))

    @Test fun filesMatchSwiftFormatAndDisappearWithTheRecording() {
        val files = RecordingFiles(Files.createTempDirectory("notes").toFile())
        val notes = NotesFiles(files)
        val m = RecordingFiles.newMeta(1, "d", 1_800_000_000, 1_800_000_000_000, 1_800_000_000_000, false)
        notes.save(m, t)
        assertNull(notes.transcript(m), "錄音不在（處理期間被刪）就不寫")
        files.saveBaf(m, Bytes.EMPTY); files.saveMeta(m)
        notes.save(m, t)
        assertEquals(t, notes.transcript(m))
        val f = File(files.directory, m.fileName.removeSuffix(".baf") + ".transcript.json")
        val json = Json.parseToJsonElement(f.readText()).jsonObject
        assertEquals("2027-01-15T08:00:00Z", json["createdAt"]!!.jsonPrimitive.content, "Swift .iso8601：沒有小數秒")
        assertEquals("1", json["version"]!!.jsonPrimitive.content, "Swift 的 Codable 要有 version")
        assertEquals(listOf(m), files.list(), "逐字稿不會被當成錄音")
        f.writeText("{壞掉")
        assertNull(notes.transcript(m))
        files.delete(m)
        assertEquals(0, files.directory.listFiles()!!.size)
    }
}

/** 真的 SDK 打本機的假伺服器：不連外網、不花錢。對應 Swift `SummarizerTests`。 */
class SummarizerTest {
    private var status = 200
    private var reply = ""
    private var path = ""
    private var headers: Map<String, List<String>> = emptyMap()
    private var body = ""
    private var requests = 0
    private val server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0).apply {
        createContext("/") { x ->
            requests++
            path = "${x.requestMethod} ${x.requestURI}"
            headers = x.requestHeaders.mapKeys { it.key.lowercase() }
            body = x.requestBody.readBytes().decodeToString()
            val out = reply.toByteArray()
            x.responseHeaders.add("content-type", "application/json")
            x.sendResponseHeaders(status, out.size.toLong())
            x.responseBody.use { it.write(out) }
        }
        start()
    }
    @AfterTest fun stop() = server.stop(0)

    private fun summarizer(key: String = "test-key") = Summarizer(key, baseUrl = "http://127.0.0.1:${server.address.port}")
    private val transcript = Transcript(
        locale = "zh-TW", engine = "test", createdAt = Instant.ofEpochSecond(1_800_000_000), audioDuration = 60.0, elapsed = 1.0,
        segments = listOf(Transcript.Segment(1.0, 5.0, "今天先決定外殼用 PETG"), Transcript.Segment(20.0, 25.0, "我下週去買磁吸環貼片")),
    )
    private val content = Summary.Content(
        "外殼材料", "討論外殼材料與採購。", listOf(Summary.Section("材料", listOf("改用 PETG"))), listOf("下週買磁吸環貼片"), listOf("外殼用 PETG"),
    )

    /** 前面放一個 thinking 區塊，確認只會讀 text。 */
    private fun ok(text: String = Json.encodeToString(Summary.Content.serializer(), content), stop: String = "end_turn", model: String = "claude-sonnet-5-5") = """
        {"id":"msg_1","type":"message","role":"assistant","model":"$model","stop_sequence":null,"stop_reason":"$stop",
         "content":[{"type":"thinking","thinking":"","signature":"x"},{"type":"text","text":${JsonPrimitive(text)}}],
         "usage":{"input_tokens":1234,"output_tokens":210}}"""

    @Test fun requestIsTheSameAsIos() {
        reply = ok()
        summarizer().summarize(transcript, listOf(500))
        assertTrue(path.startsWith("POST /v1/messages"), path)
        assertEquals(listOf("Bearer test-key"), headers["authorization"], "SDK 3.x 用 Bearer 送金鑰（iOS 用 x-api-key）")
        assertEquals(listOf("2026-10-21"), headers["anthropic-version"])
        assertTrue(Summarizer.FALLBACK_BETA in headers["anthropic-beta"]!!.joinToString(","))
        val b = Json.parseToJsonElement(body).jsonObject
        assertEquals(setOf("model", "max_tokens", "system", "messages", "output_config", "fallbacks"), b.keys)
        assertEquals("claude-sonnet-5-5", b["model"]!!.jsonPrimitive.content)
        assertEquals("default", b["fallbacks"]!!.jsonPrimitive.content)
        val oc = b["output_config"]!!.jsonObject
        assertEquals("medium", oc["effort"]!!.jsonPrimitive.content)
        val schema = oc["format"]!!.jsonObject["schema"]!!.jsonObject
        assertEquals("false", schema["additionalProperties"]!!.jsonPrimitive.content)
        val fields = Json.encodeToJsonElement(Summary.Content.serializer(), content).jsonObject.keys
        assertEquals(fields, schema["properties"]!!.jsonObject.keys, "schema 欄位 = Content 欄位")
        assertEquals(fields, schema["required"]!!.jsonArray.map { it.jsonPrimitive.content }.toSet())
        assertTrue("[00:01] 今天先決定外殼用 PETG" in body && "[標記 1 @ 00:10]" in body)
    }

    @Test fun promptIsTheSameAsSwift() {
        val swift = File(System.getProperty("summarizerSwift")).readLines().map { it.trim() }.toSet()
        for (line in (Summarizer.SYSTEM + "\n" + Summarizer.USER_TEMPLATE).lines()) assertTrue(line.trim() in swift, "Swift 沒有這行：$line")
    }

    @Test fun parsesSummary() {
        reply = ok(model = "claude-sonnet-5")
        val s = summarizer().summarize(transcript)
        assertEquals(content, s.content)
        assertEquals("claude-sonnet-5", s.model, "記下實際回答的模型（備援時會不同）")
        assertEquals(1234L to 210L, s.inputTokens to s.outputTokens)
        assertFalse(s.isStale(transcript))
        assertTrue(s.isStale(transcript.copy(createdAt = Instant.ofEpochSecond(1_800_000_001))))
        assertTrue("- [ ] 下週買磁吸環貼片" in s.markdown)
    }

    @Test fun refusalTruncationAndBadJson() {
        reply = """{"id":"m","type":"message","role":"assistant","model":"claude-sonnet-5-5","content":[],"stop_reason":"refusal","stop_sequence":null,
            "stop_details":{"type":"refusal","category":"general_harms","explanation":null},"usage":{"input_tokens":10,"output_tokens":0}}"""
        assertEquals("general_harms", assertFailsWith<SummarizerError.Refusal> { summarizer().summarize(transcript) }.category)
        reply = ok(stop = "max_tokens")
        assertFailsWith<SummarizerError.Truncated> { summarizer().summarize(transcript) }
        reply = ok(text = "不是 JSON")
        assertFailsWith<SummarizerError.BadResponse> { summarizer().summarize(transcript) }
    }

    @Test fun errorsAreReadable() {
        status = 401
        reply = """{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"},"request_id":"r"}"""
        val want = SummarizerError.Http(401, "authentication_error: invalid x-api-key")
        assertEquals<Throwable>(want, assertFailsWith<SummarizerError.Http> { summarizer().summarize(transcript) })
        assertEquals<Throwable>(want, assertFailsWith<SummarizerError.Http> { summarizer().verifyKey() })
        server.stop(0)
        assertFailsWith<SummarizerError.Network> { summarizer().verifyKey() }
    }

    @Test fun verifyKeyListsOneModel() {
        reply = """{"data":[],"has_more":false,"first_id":null,"last_id":null}"""
        summarizer().verifyKey()
        assertTrue(path.startsWith("GET /v1/models") && "limit=1" in path, path)
    }

    @Test fun nothingIsSentWithoutKeyOrText() {
        assertFailsWith<SummarizerError.MissingApiKey> { summarizer("").summarize(transcript) }
        assertFailsWith<SummarizerError.EmptyTranscript> { summarizer().summarize(transcript.copy(segments = emptyList())) }
        assertEquals(0, requests)
    }
}
