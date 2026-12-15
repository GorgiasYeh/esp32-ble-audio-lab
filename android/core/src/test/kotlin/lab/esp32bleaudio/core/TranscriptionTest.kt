package lab.esp32bleaudio.core

import java.util.concurrent.Executor
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import lab.esp32bleaudio.core.SpeechEngine.Heard
import lab.esp32bleaudio.core.SpeechEngine.Word

class TranscriptionTest {
    /** 一個字一個字、每個相隔 [step] 毫秒。 */
    private fun chars(text: String, from: Long, step: Long = 250) = text.mapIndexed { i, c -> Word("$c", from + i * step) }
    private fun lines(words: List<Word>) = Transcription.sentences(words, 1_000_000).map { it.text }

    @Test fun runsTheEngineAndReportsProgress() {
        val engine = object : SpeechEngine {
            override val name = "fake"
            override fun recognize(decode: ((ShortArray) -> Unit) -> Unit, heard: (Heard) -> Unit) {
                var n = 0
                decode { n += it.size }
                assertEquals(32_000, n, "整段都交給引擎")
                heard(Heard("大家好。", chars("大家好。", 100)))
                heard(Heard("", emptyList()))
                heard(Heard("沒有時間的一批", emptyList()))
            }
        }
        val progress = ArrayList<Float>()
        val t = Transcription.run(engine, "zh-TW", 32_000, { progress += it }) { sink -> repeat(100) { sink(ShortArray(320)) } }
        assertEquals(listOf("大家好。", "沒有時間的一批"), t.segments.map { it.text })
        assertEquals(0.1, t.segments[0].start)
        assertEquals(2.0, t.audioDuration)
        assertEquals(progress.sorted(), progress)
        assertEquals(1f, progress.last())
    }

    @Test fun breaksAtPunctuationAndPauses() {
        val w = chars("今天開會。先講外殼", 0) + chars("再講電池", 4000)
        assertEquals(listOf("今天開會。", "先講外殼", "再講電池"), lines(w))
        assertEquals(listOf(0.0 to 1.25, 1.25 to 2.25, 4.0 to 5.0), Transcription.sentences(w, 1_000_000).map { it.start to it.end })
        assertEquals(4.6, Transcription.sentences(w, 4600).last().end, "不超過錄音長度")
    }

    /** 引擎不給標點時也不能變成一大段。 */
    @Test fun longRunsAreBrokenWithoutPunctuation() {
        val nonstop = lines(chars("話".repeat(350), 0))
        assertTrue(nonstop.all { it.length <= 101 })
        assertEquals(350, nonstop.sumOf { it.length }, "沒有漏字")
        val w = chars("甲".repeat(50), 0) + chars("乙".repeat(10), 50 * 250L + 500)
        assertEquals(listOf(50, 10), lines(w).map { it.length }, "長句在短停頓換句")
        assertEquals(1, lines(chars("甲".repeat(10), 0) + chars("乙", 3000)).size, "短句不在短停頓換句")
    }

    /** 中文引擎把整串話當一個「字」：在標點切開，時間按字數分。 */
    @Test fun longChinesePhrasesAreSplitAtPunctuation() {
        val phrase = "今天先講外殼，蓋子關不起來。" + "電池太厚，".repeat(30) + "所以改成兩毫米高的盒子？"
        val w = listOf(Word(phrase, 10_000), Word("好", 10_000 + phrase.length * 200L))
        val s = Transcription.sentences(w, 1_000_000)
        assertEquals("今天先講外殼，蓋子關不起來。", s[0].text)
        assertEquals(10.0, s[0].start)
        assertTrue(s.size > 3 && s.all { it.text.length <= 101 }, "$s")
        assertEquals(s.map { it.start }.sorted(), s.map { it.start })
        assertEquals(phrase + "好", s.joinToString("") { it.text }, "沒有漏字")
        assertEquals(10.0 + 14 * 0.2, s[1].start, 0.01)
        assertEquals(1, Transcription.sentences(listOf(Word("沒有標點的一長串話".repeat(3), 0)), 1_000_000).size)
        val run = Transcription.sentences(listOf(Word("沒有標點的一長串話".repeat(40), 0)), 1_000_000)
        assertTrue(run.size > 1 && run.all { it.text.length <= 150 }, "${run.map { it.text.length }}")
    }

    @Test fun englishKeepsSpacesAndDecimals() {
        val w = listOf(Word("It", 0), Word(" costs", 200), Word("3.", 600), Word("5", 700), Word("dollars.", 900), Word("OK", 1000), Word("好", 1200))
        assertEquals(listOf("It costs 3. 5 dollars.", "OK好"), lines(w))
    }
}

class JobQueueTest {
    private val tasks = ArrayDeque<Runnable>()
    private val done = ArrayList<String>()
    private val states = ArrayList<String>()
    private var during: (String) -> Unit = {}
    private val q = JobQueue<Pair<String, Int>>(Executor { tasks += it }, { it.first }, { k, s -> states += "$k:$s" }) {
        during(it.first)
        done += "${it.first}${it.second}"
    }

    private fun runAll() { while (tasks.isNotEmpty()) tasks.removeFirst().run() }

    @Test fun oneAtATimeInOrderWithTheLatestContent() {
        q.submit("a" to 1); q.submit("b" to 1); q.submit("b" to 2)
        assertEquals(1, tasks.size, "一次只跑一個")
        runAll()
        assertEquals(listOf("a1", "b2"), done)
        assertEquals("b:null", states.last())
    }

    @Test fun resubmittedWhileRunningRunsAgain() {
        during = { during = {}; q.submit("a" to 2) }
        q.submit("a" to 1); runAll()
        assertEquals(listOf("a1", "a2"), done)
        assertEquals(listOf("a:QUEUED", "a:RUNNING", "a:QUEUED", "a:RUNNING", "a:null"), states)
    }

    @Test fun backgroundBlockWaitsForResumeAndKeepsOrder() {
        during = { throw NeedsForeground() }
        q.submit("a" to 1); q.submit("b" to 1); runAll()
        assertEquals(emptyList(), done)
        q.submit("c" to 1); runAll()
        assertEquals("c:WAITING_FOREGROUND", states.last())
        during = {}
        q.resume(); q.resume(); runAll()
        assertEquals(listOf("a1", "b1", "c1"), done)
    }

    /** 被擋下的同時又送了新的內容：只做新的。 */
    @Test fun blockedJobIsReplacedByNewerContent() {
        during = { q.submit("a" to 2); throw NeedsForeground() }
        q.submit("a" to 1); runAll()
        during = {}
        q.resume(); runAll()
        assertEquals(listOf("a2"), done)
    }
}

class DraftSummarizerTest {
    /** 一個字算一個 token。 */
    private class FakeModel(val size: Int = 4000, val reply: (String) -> String) : LocalModel {
        override val name = "fake"
        val prompts = ArrayList<String>()
        override fun contextSize() = size
        override fun countTokens(text: String) = text.length
        override fun generate(prompt: String, maxOutputTokens: Int): String {
            assertTrue(prompt.length + maxOutputTokens <= size, "超過上下文：${prompt.length}")
            prompts += prompt
            return reply(prompt)
        }
    }

    private fun transcript(vararg texts: String) = Transcript(
        locale = "zh-TW", engine = "test", createdAt = nowSeconds(), audioDuration = 100.0, elapsed = 1.0,
        segments = texts.mapIndexed { i, s -> Transcript.Segment(i * 10.0, i * 10.0 + 9, s) },
    )

    private val good = { p: String ->
        if ("<outline>" in p) "標題：外殼\n總結：討論外殼。\n之後試印。" else "小標：材料\n重點：\n- 用 PETG\n- 壁厚 2 mm"
    }

    @Test fun splitsThenMerges() {
        val m = FakeModel(reply = good)
        val steps = ArrayList<String>()
        val s = DraftSummarizer(m) { i, n -> steps += "$i/$n" }.summarize(transcript(*Array(20) { "話".repeat(90) }))
        assertEquals(m.prompts.size, steps.size)
        assertEquals("${steps.size}/${steps.size}", steps.last())
        assertEquals("外殼", s.content.title)
        assertEquals("討論外殼。之後試印。", s.content.overview)
        assertEquals(steps.size - 1, s.content.sections.size)
        assertEquals(listOf("用 PETG", "壁厚 2 mm"), s.content.sections[0].points)
        assertEquals(emptyList(), s.content.todos + s.content.decisions)
        // 每句都送了剛好一次
        assertEquals(20, m.prompts.sumOf { Regex("話{90}").findAll(it).count() })
        assertTrue("第 1 段：材料\n- 用 PETG" in m.prompts.last())
    }

    @Test fun hugeOutlineFallsBackToHeadings() {
        val m = FakeModel(size = 3000) { p -> if ("<outline>" in p) "標題：A\n總結：B" else "小標：材料\n重點：\n" + "- ${"長".repeat(80)}\n".repeat(8) }
        DraftSummarizer(m).summarize(transcript(*Array(40) { "話".repeat(90) }))
        assertTrue("第 2 段：材料" in m.prompts.last() && "長" !in m.prompts.last())
    }

    @Test fun badInputsAreReported() {
        assertFailsWith<SummarizerError.EmptyTranscript> { DraftSummarizer(FakeModel(reply = good)).summarize(transcript()) }
        assertFailsWith<SummarizerError.BadResponse> { DraftSummarizer(FakeModel(size = 1200, reply = good)).summarize(transcript("話")) }
        assertFailsWith<SummarizerError.BadResponse> { DraftSummarizer(FakeModel { "抱歉，我不能幫忙" }).summarize(transcript("話")) }
    }

    @Test fun splitBreaksAtMarkersAndLongLines() {
        val count = String::length
        assertEquals(listOf("[標記 1 @ 00:00]\na", "[標記 2 @ 00:05]\nb\nc"), DraftSummarizer.split(listOf("[標記 1 @ 00:00]", "a", "[標記 2 @ 00:05]", "b", "c"), 100, count))
        val long = (1..500).joinToString("") { "${it % 10}" }
        val parts = DraftSummarizer.split(listOf("x", long, "y"), 100, count)
        assertTrue(parts.all { it.length <= 100 })
        assertEquals("x${long}y", parts.joinToString("").replace("\n", ""))
    }

    /** 案例來自 Swift 的 AppleSummarizerTests（都是模型真的回過的格式）。 */
    @Test fun parsesWhatSmallModelsReallyReturn() {
        val a = DraftSummarizer.parseChunk("**小標：** 情緒勒索的三個元素\n重點：\n- 壓力、恐懼與罪惡感\n- - 例子：媽媽說「你不聽話我就不管你」\n* （重點）\n決議：\n- 無")
        assertEquals("情緒勒索的三個元素", a.heading)
        assertEquals(listOf("壓力、恐懼與罪惡感", "例子：媽媽說「你不聽話我就不管你」", "重點"), a.points)
        val b = DraftSummarizer.parseChunk("小標：情緒勒索的三元素\n重點：\n- 第一個重點\n包含貶低、罪惡感與剝奪安全感。\n- 第二個重點\n貶低讓人被迫符合對方標準。\n3. 罪惡感讓人照對方要求做事。\n4、剝奪安全感讓對方控制生存環境。")
        assertEquals(listOf("包含貶低、罪惡感與剝奪安全感。", "貶低讓人被迫符合對方標準。", "罪惡感讓人照對方要求做事。", "剝奪安全感讓對方控制生存環境。"), b.points)
    }

    @Test fun promptIsTheSameAsSwift() {
        val swift = java.io.File(System.getProperty("appleSummarizerSwift")).readText()
        val lines = swift.lines().map { it.trim() }.toSet()
        val mine = listOf(DraftSummarizer.INSTRUCTIONS, DraftSummarizer.CHUNK_FORMAT.replace("2 到 8 點", "2 到 \\(maxPoints) 點"), DraftSummarizer.OVERALL_FORMAT, DraftSummarizer.chunkPrompt("\\(chunk)"))
        for (line in mine.flatMap { it.lines() }) assertTrue(line.trim() in lines, "Swift 沒有這行：$line")
        assertTrue(DraftSummarizer.overallPrompt("\\(outline)").replace("\n", "\\n") in swift)
        assertTrue("maxChunkTokens: 800, maxPoints: 8" in swift && "reservedForOutput: Int = 900" in swift)
    }
}
