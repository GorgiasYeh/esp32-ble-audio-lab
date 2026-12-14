// 用手機上的小模型產生摘要草稿（ADR 0018、ADR 0021 G1）：免費、離線、逐字稿不離開手機。
// 對應 Swift：NotesKit/AppleSummarizer.swift 的 `draft()` 設定（純文字格式、每段 800 tokens、8 點、不產生決議與待辦），prompt 逐字相同。
// 上下文很小（Gemini Nano 約 4,000 tokens），所以先分段各自整理，再用各段重點寫標題與總結。
package lab.esp32bleaudio.core

/** 手機上的文字模型。都會擋住呼叫的執行緒。 */
interface LocalModel {
    val name: String
    /** 上下文上限（tokens，輸入與輸出共用）。 */
    fun contextSize(): Int
    fun countTokens(text: String): Int
    fun generate(prompt: String, maxOutputTokens: Int): String
}

class DraftSummarizer(private val model: LocalModel, private val progress: (step: Int, total: Int) -> Unit = { _, _ -> }) {
    private var input = 0L
    private var output = 0L

    fun summarize(t: Transcript, markerFrames: List<Long> = emptyList()): Summary {
        if (t.segments.isEmpty()) throw SummarizerError.EmptyTranscript
        input = 0
        output = 0
        val budget = model.contextSize()
        val room = budget - model.countTokens(full(chunkPrompt("") + "\n\n" + CHUNK_FORMAT)) - RESERVED
        val perChunk = minOf(room, MAX_CHUNK)
        if (perChunk <= 200) throw SummarizerError.BadResponse("上下文預算 $budget 太小，放不下逐字稿")
        val chunks = split(t.plainText(markerFrames).lines().filter { it.isNotBlank() }, perChunk, model::countTokens)

        val sections = chunks.mapIndexed { i, chunk ->
            progress(i + 1, chunks.size + 1)
            parseChunk(ask(chunkPrompt(chunk) + "\n\n" + CHUNK_FORMAT))
        }.filter { it.heading.isNotEmpty() || it.points.isNotEmpty() }
        if (sections.isEmpty()) throw SummarizerError.BadResponse("模型的回答讀不出重點")

        progress(chunks.size + 1, chunks.size + 1)
        var outline = outline(sections, points = true)
        val fixed = model.countTokens(full(overallPrompt("") + "\n\n" + OVERALL_FORMAT)) + 300
        if (model.countTokens(outline) > budget - fixed) outline = outline(sections, points = false) // 還是太長：只給小標
        val (title, overview) = parseOverall(ask(overallPrompt(outline) + "\n\n" + OVERALL_FORMAT))
        return Summary(
            content = Summary.Content(title.ifEmpty { sections.first().heading }, overview, sections, emptyList(), emptyList()),
            model = "${model.name} (budget $budget)", createdAt = nowSeconds(), transcriptCreatedAt = t.createdAt,
            inputTokens = input, outputTokens = output,
        )
    }

    private fun ask(prompt: String): String {
        val p = full(prompt)
        input += model.countTokens(p)
        return model.generate(p, RESERVED).also { if (it.isNotEmpty()) output += model.countTokens(it) }
    }

    /** 不是每支手機的模型都支援 system 指示，所以直接放在前面。 */
    private fun full(prompt: String) = "$INSTRUCTIONS\n\n$prompt"

    private fun outline(s: List<Summary.Section>, points: Boolean) =
        s.mapIndexed { i, x -> "第 ${i + 1} 段：${x.heading}" + if (points) x.points.joinToString("") { "\n- $it" } else "" }
            .joinToString(if (points) "\n\n" else "\n")

    companion object {
        private const val RESERVED = 900
        private const val MAX_CHUNK = 800
        private const val MAX_POINTS = 8

        // 下面四段跟 Swift 版逐字相同（DraftSummarizerTest 會比對 AppleSummarizer.swift）
        internal val INSTRUCTIONS = """
            你負責整理錄音的逐字稿。
            - 逐字稿是語音辨識產生的，會有同音錯字、幾乎沒有標點。依上下文理解原意，寫正確的字。
            - 一律用繁體中文（台灣用語）。
            - 只根據逐字稿的內容；沒說的不要補，聽不清楚的地方就略過。
        """.trimIndent()

        internal val CHUNK_FORMAT = """
            請完全照下面的格式回答，不要加其他文字：
            小標：這一段的小標
            重點：
            - 第一個重點
            - 第二個重點
            規則：小標 15 字以內；重點 2 到 $MAX_POINTS 點，每點一句話、40 字以內，用自己的話濃縮，不要照抄逐字稿；例子、比喻、結論都要寫到。
        """.trimIndent()

        internal val OVERALL_FORMAT = """
            請完全照下面的格式回答，不要加其他文字：
            標題：（一句話，20 字以內）
            總結：（2 到 3 句話）
        """.trimIndent()

        internal fun chunkPrompt(chunk: String) =
            "請整理下面這段逐字稿。每行開頭的 [mm:ss] 是說話的時間；「[標記 n @ mm:ss]」是錄音的人按下的標記。\n\n<transcript>\n$chunk\n</transcript>"

        internal fun overallPrompt(outline: String) =
            "下面是一段錄音各段的重點。請寫出整份的標題與總結。\n\n<outline>\n$outline\n</outline>"

        /** 依行切段：遇到標記一定換段；每段不超過 [maxTokens]。單行太長就再依字數切。 */
        internal fun split(lines: List<String>, maxTokens: Int, count: (String) -> Int): List<String> {
            val chunks = ArrayList<String>()
            val cur = ArrayList<String>()
            var tokens = 0
            fun flush() { if (cur.isNotEmpty()) chunks += cur.joinToString("\n"); cur.clear(); tokens = 0 }
            for (line in lines) {
                if (line.startsWith(MARK) && cur.any { !it.startsWith(MARK) }) flush()
                val n = count(line) + 1
                val pieces = if (n <= maxTokens) listOf(line to n)
                else line.chunked(line.length / ((n + maxTokens - 1) / maxTokens + 1) + 1).map { it to count(it) + 1 }
                for ((text, size) in pieces) {
                    if (tokens + size > maxTokens) flush()
                    cur += text
                    tokens += size
                }
            }
            flush()
            return chunks
        }

        /** 「小標：xxx」→ "xxx"（全形、半形冒號都接受）。 */
        private fun value(line: String, key: String): String? =
            if (line.startsWith("$key：") || line.startsWith("$key:")) line.drop(key.length + 1).trim() else null

        private fun clean(text: String) = text.lines().map { it.trim().replace("**", "") }.filter { it.isNotEmpty() }

        internal fun parseChunk(text: String): Summary.Section {
            var heading = ""
            var inPoints = false
            val points = ArrayList<String>()
            fun add(raw: String) {
                var v = raw.trimStart('-', '•', '*', ' ').trim().replace(Regex("""^（\d+）\s*"""), "")
                if (v.startsWith("（") && v.endsWith("）")) v = v.drop(1).dropLast(1) // 照抄格式說明的括號
                if (v.isEmpty() || v == "無" || PLACEHOLDER.matches(v)) return
                points += v
            }
            for (line in clean(text)) {
                val h = value(line, "小標")
                val p = value(line, "重點")
                when {
                    h != null -> { heading = h; inPoints = false }
                    p != null -> { inPoints = true; add(p) }
                    // 沒有要求的欄位：小模型有時會自己加
                    value(line, "決議") != null || value(line, "待辦") != null -> inPoints = false
                    // 模型有時把重點寫在項目符號的下一行，所以沒有符號的也收
                    inPoints -> add(line.replace(BULLET, ""))
                }
            }
            return Summary.Section(heading, points)
        }

        internal fun parseOverall(text: String): Pair<String, String> {
            var title = ""
            var overview = ""
            for (line in clean(text)) {
                val t = value(line, "標題")
                val o = value(line, "總結")
                when {
                    t != null -> title = t
                    o != null -> overview = o
                    overview.isNotEmpty() -> overview += line
                }
            }
            return title to overview
        }

        private const val MARK = "[標記"
        private val BULLET = Regex("""^(?:[-•*]|\d+[.、)）])\s*""")
        /** 照抄格式說明的佔位文字：「第一個重點」「第 2 點」。 */
        private val PLACEHOLDER = Regex("""^第\s*[一二三四五六七八九十\d]+\s*個?(重點|點)$""")
    }
}
