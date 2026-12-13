// 翻譯結果（ADR 0019）。對應 Swift：NotesKit/TranslatedNotes.swift，JSON 欄位相同。
// 要翻哪些字（items）、翻完怎麼組回去（assemble）、過期判斷都在這裡；真正呼叫 ML Kit 的部分在 :app。
package lab.esp32bleaudio.core

import java.time.Instant
import java.util.Locale
import kotlinx.serialization.Serializable

/** 存成 `<錄音名稱>.translation.json`，一次一種目標語言。 */
@Serializable
data class TranslatedNotes(
    val version: Int = 1,
    /** 來源語言（逐字稿的 locale，例如 zh-TW）。 */
    val source: String,
    /** 目標語言（例如 en、zh-Hant）。 */
    val target: String,
    @Serializable(IsoSeconds::class) val createdAt: Instant,
    /** 翻譯時用的逐字稿／摘要／草稿版本；跟目前的不一樣就是過期。 */
    @Serializable(IsoSeconds::class) val transcriptCreatedAt: Instant,
    @Serializable(IsoSeconds::class) val summaryCreatedAt: Instant? = null,
    @Serializable(IsoSeconds::class) val draftCreatedAt: Instant? = null,
    /** 逐字稿每句的譯文，跟 `Transcript.segments` 一一對應。 */
    val segments: List<String>,
    val summary: Summary.Content? = null,
    val draft: Summary.Content? = null,
) {
    data class Item(val id: String, val text: String)

    /** 逐字稿重轉、摘要或草稿重新產生（或翻譯之後才產生）就算過期。 */
    fun isStale(t: Transcript, summary: Summary?, draft: Summary?): Boolean =
        transcriptCreatedAt != t.createdAt || summaryCreatedAt != summary?.createdAt ||
            draftCreatedAt != draft?.createdAt || segments.size != t.segments.size

    /** 分享用：摘要、草稿、逐字稿（每句前面加時間）。 */
    fun markdown(t: Transcript): String = buildString {
        for ((name, c) in listOf("摘要" to summary, "草稿" to draft)) if (c != null) append(c.markdown("${c.title}（$name）")).append('\n')
        append("# 逐字稿（$source → $target）\n\n")
        t.segments.zip(segments) { s, text -> append("[${Transcript.timestamp(s.start)}] $text\n") }
    }

    companion object {
        /** 常用目標語言。 */
        val TARGETS = listOf("en", "ja", "ko", "zh-Hant")

        /** 選單要列的語言：常用語言＋手機語言 [phone]（不在清單裡時），拿掉跟來源同語言的。 */
        fun choices(source: String, phone: String): List<String> {
            val p = normalize(phone)
            return (if (p in TARGETS) TARGETS else listOf(p) + TARGETS).filter { !sameLanguage(it, source) }
        }

        fun displayName(id: String): String = NAMES[id] ?: Locale.forLanguageTag(id).getDisplayName(Locale.TRADITIONAL_CHINESE).ifEmpty { id }
        private val NAMES = mapOf("en" to "英文", "ja" to "日文", "ko" to "韓文", "zh-Hant" to "繁體中文", "zh-Hans" to "簡體中文")

        /** 系統語言碼 → 翻譯用的語言碼：zh-Hant-TW → zh-Hant、zh-Hans-CN → zh-Hans、en-US → en。 */
        fun normalize(id: String): String {
            val parts = id.split('-')
            val lang = parts.first().lowercase(Locale.ROOT)
            if (lang != "zh") return lang
            return if (parts.any { it == "Hans" || it == "CN" || it == "SG" }) "zh-Hans" else "zh-Hant"
        }

        /** 預設目標：手機的語言；錄音已經是這個語言時改用英文（錄音是英文就用繁體中文）。 */
        fun defaultTarget(source: String, phone: String): String = when {
            !sameLanguage(phone, source) -> normalize(phone)
            sameLanguage(source, "en") -> "zh-Hant"
            else -> "en"
        }

        /** 中文的簡繁也算同一種，不翻。 */
        fun sameLanguage(a: String, b: String): Boolean = a.substringBefore('-').equals(b.substringBefore('-'), ignoreCase = true)

        /** 把逐字稿、摘要、草稿攤平成一串（id, 原文）。空白的不送。 */
        fun items(t: Transcript, summary: Summary?, draft: Summary?): List<Item> = buildList {
            t.segments.forEachIndexed { i, s -> add(Item("seg.$i", s.text)) }
            // 用「記下每個欄位」的方式走一遍，id 就一定跟組回去時相同
            for ((prefix, s) in listOf("sum" to summary, "draft" to draft)) s?.content?.mapText(prefix) { id, text -> add(Item(id, text)); text }
        }.filter { it.text.isNotBlank() }

        /** 用譯文（id → 譯文）組回同樣的結構；缺的留原文。 */
        fun assemble(t: Transcript, summary: Summary?, draft: Summary?, target: String, translated: Map<String, String>, createdAt: Instant = nowSeconds()) =
            TranslatedNotes(
                source = t.locale, target = target, createdAt = createdAt, transcriptCreatedAt = t.createdAt,
                summaryCreatedAt = summary?.createdAt, draftCreatedAt = draft?.createdAt,
                segments = t.segments.mapIndexed { i, s -> translated["seg.$i"] ?: s.text },
                summary = summary?.content?.mapText("sum") { id, text -> translated[id] ?: text },
                draft = draft?.content?.mapText("draft") { id, text -> translated[id] ?: text },
            )

        private fun Summary.Content.mapText(p: String, f: (String, String) -> String) = Summary.Content(
            title = f("$p.title", title),
            overview = f("$p.overview", overview),
            sections = sections.mapIndexed { i, s ->
                Summary.Section(f("$p.s.$i.h", s.heading), s.points.mapIndexed { j, x -> f("$p.s.$i.p.$j", x) })
            },
            todos = todos.mapIndexed { i, x -> f("$p.todo.$i", x) },
            decisions = decisions.mapIndexed { i, x -> f("$p.dec.$i", x) },
        )
    }
}

/**
 * 簡轉繁之後的用詞修正。ICU 只換字（软件 → 軟件），這裡換成台灣用語。
 * 只收不會有歧義的詞：例如「質量」可能是品質也可能是物理的質量，不換。
 */
object TaiwanWording {
    // 長的在前：先換「數據庫」，不會留下半個詞
    private val words = listOf(
        "互聯網" to "網際網路", "數據庫" to "資料庫", "服務器" to "伺服器", "打印機" to "印表機", "軟件" to "軟體", "硬件" to "硬體",
        "網絡" to "網路", "視頻" to "影片", "音頻" to "音訊", "信息" to "資訊", "默認" to "預設", "鼠標" to "滑鼠", "屏幕" to "螢幕",
        "短信" to "簡訊", "打印" to "列印", "甚麼" to "什麼", "重復" to "重複",
    )

    fun fix(text: String): String = words.fold(text) { s, (from, to) -> s.replace(from, to) }
}
