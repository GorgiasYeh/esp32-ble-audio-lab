package lab.esp32bleaudio.core

import java.nio.file.Files
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** 對應 Swift `TranslatedNotesTests`。 */
class TranslatedNotesTest {
    private val t = Transcript(
        locale = "zh-TW", engine = "test", createdAt = Instant.ofEpochSecond(100), audioDuration = 10.0, elapsed = 1.0,
        segments = listOf(Transcript.Segment(0.0, 2.0, "你好"), Transcript.Segment(2.0, 4.0, " "), Transcript.Segment(4.0, 6.0, "再見")),
    )
    private val summary = Summary(
        content = Summary.Content("標題", "總結", listOf(Summary.Section("小標", listOf("重點一", "重點二"))), todos = listOf("待辦"), decisions = emptyList()),
        model = "m", createdAt = Instant.ofEpochSecond(200), transcriptCreatedAt = t.createdAt, inputTokens = 0, outputTokens = 0,
    )

    @Test fun itemsSkipBlankAndPrefixSummaryAndDraft() {
        val ids = TranslatedNotes.items(t, summary, summary).map { it.id }
        assertEquals(listOf("seg.0", "seg.2"), ids.filter { it.startsWith("seg.") })
        assertTrue("sum.s.0.p.1" in ids && "draft.todo.0" in ids)
        assertEquals(ids.size, ids.toSet().size)
    }

    @Test fun everyItemComesBackInItsPlace() {
        val marked = TranslatedNotes.items(t, summary, summary).associate { it.id to "<${it.text}>" }
        val n = TranslatedNotes.assemble(t, summary, summary, "en", marked)
        assertEquals(listOf("<你好>", " ", "<再見>"), n.segments)
        assertEquals(Summary.Content("<標題>", "<總結>", listOf(Summary.Section("<小標>", listOf("<重點一>", "<重點二>"))), listOf("<待辦>"), emptyList()), n.summary)
        assertEquals(n.summary, n.draft)
        val md = n.markdown(t)
        assertTrue("# <標題>（摘要）" in md && "- [ ] <待辦>" in md && "# 逐字稿（zh-TW → en）" in md && "[00:04] <再見>" in md)
    }

    @Test fun missingTranslationsKeepOriginal() {
        val n = TranslatedNotes.assemble(t, summary, null, "en", mapOf("seg.0" to "Hello", "sum.s.0.p.0" to "Point one"))
        assertEquals(listOf("Hello", " ", "再見"), n.segments)
        assertEquals(listOf("Point one", "重點二"), n.summary?.sections?.first()?.points)
        assertNull(n.draft)
    }

    @Test fun staleWhenNotesChange() {
        val n = TranslatedNotes.assemble(t, null, null, "en", emptyMap())
        assertFalse(n.isStale(t, null, null))
        assertTrue(n.isStale(t, summary, null))
        assertTrue(n.isStale(t.copy(createdAt = Instant.ofEpochSecond(999)), null, null))
    }

    @Test fun targetLanguage() {
        fun target(source: String, phone: String) = TranslatedNotes.defaultTarget(source, phone)
        assertEquals("en", target("zh-TW", "zh-Hant-TW"))
        assertEquals("zh-Hant", target("en-US", "zh-Hant-TW"))
        assertEquals("ja", target("zh-TW", "ja-JP"))
        assertEquals("zh-Hant", target("en-US", "en-US"))
        assertEquals(listOf("zh-Hans", "zh-Hant", "zh-Hant"), listOf("zh-Hans-CN", "zh-HK", "zh-TW").map(TranslatedNotes::normalize))
        assertEquals(listOf("en", "ja", "ko"), TranslatedNotes.choices("zh-TW", "zh-Hant-TW"))
        assertEquals(listOf("fr", "en", "ja", "ko"), TranslatedNotes.choices("zh-TW", "fr-FR"))
        assertEquals("法文", TranslatedNotes.displayName("fr"))
    }

    @Test fun fileRoundTrip() {
        val files = RecordingFiles(Files.createTempDirectory("tr").toFile())
        val m = RecordingFiles.newMeta(1, "d", 1_800_000_000, 1_800_000_000_000, 1_800_000_000_000, false)
        files.saveBaf(m, Bytes.EMPTY); files.saveMeta(m)
        val n = TranslatedNotes.assemble(t, summary, null, "en", mapOf("seg.0" to "Hello"))
        NotesFiles(files).save(m, n)
        assertEquals(n, NotesFiles(files).translation(m))
        assertEquals(listOf(m), files.list())
    }

    @Test fun taiwanWording() {
        assertEquals("軟體和網路正在運行；請檢查影片。資料庫", TaiwanWording.fix("軟件和網絡正在運行；請檢查視頻。數據庫"))
        assertEquals("質量", TaiwanWording.fix("質量"), "有歧義的不換")
    }
}
