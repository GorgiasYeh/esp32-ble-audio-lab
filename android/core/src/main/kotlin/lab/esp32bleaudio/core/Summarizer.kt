// 用 Claude 把逐字稿整理成摘要（ADR 0016、ADR 0021 F1）。對應 Swift：NotesKit/Summarizer.swift，同一個模型、prompt 與 schema。
// Kotlin 有官方 SDK，所以不自己打 REST。
package lab.esp32bleaudio.core

import com.anthropic.client.AnthropicClient
import com.anthropic.client.okhttp.AnthropicOkHttpClient
import com.anthropic.core.JsonValue
import com.anthropic.errors.AnthropicException
import com.anthropic.errors.AnthropicIoException
import com.anthropic.errors.AnthropicServiceException
import com.anthropic.models.beta.messages.BetaJsonOutputFormat
import com.anthropic.models.beta.messages.BetaOutputConfig
import com.anthropic.models.beta.messages.BetaStopReason
import com.anthropic.models.beta.messages.MessageCreateParams
import com.anthropic.models.models.ModelListParams
import java.time.Duration
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** 訊息直接給使用者看。 */
sealed class SummarizerError(message: String) : Exception(message) {
    data object MissingApiKey : SummarizerError("沒有設定 Claude API key") { private fun readResolve(): Any = MissingApiKey }
    data object EmptyTranscript : SummarizerError("逐字稿是空的，沒有東西可以摘要") { private fun readResolve(): Any = EmptyTranscript }
    data class Http(val status: Int, val detail: String) : SummarizerError("Claude API 錯誤（HTTP $status）：$detail")
    data class Network(val detail: String) : SummarizerError("連不到 Claude（$detail）")
    /** 安全分類器拒絕（備援模型也拒絕）。 */
    data class Refusal(val category: String?) : SummarizerError("Claude 拒絕產生摘要" + (category?.let { "（$it）" } ?: ""))
    data object Truncated : SummarizerError("摘要太長被截斷（max_tokens）") { private fun readResolve(): Any = Truncated }
    data class BadResponse(val detail: String) : SummarizerError("Claude 回應格式不對：$detail")
}

/** 會擋住呼叫的執行緒（網路），在背景執行緒用。 */
class Summarizer(private val apiKey: String, private val model: String = DEFAULT_MODEL, private val baseUrl: String? = null) {

    fun summarize(t: Transcript, markerFrames: List<Long> = emptyList()): Summary {
        if (apiKey.isEmpty()) throw SummarizerError.MissingApiKey
        if (t.segments.isEmpty()) throw SummarizerError.EmptyTranscript
        val params = MessageCreateParams.builder()
            .model(model)
            .maxTokens(16_000)
            .system(SYSTEM)
            .addUserMessage(userPrompt(t.plainText(markerFrames)))
            .outputConfig(
                BetaOutputConfig.builder()
                    .effort(BetaOutputConfig.Effort.MEDIUM) // 摘要不需要深度推理
                    .format(BetaJsonOutputFormat.builder().schema(
                        BetaJsonOutputFormat.Schema.builder().putAllAdditionalProperties(SCHEMA.mapValues { JsonValue.from(it.value) }).build(),
                    ).build())
                    .build(),
            )
            // 被安全分類器拒絕時，伺服器自動換模型重跑
            .fallbacksDefault()
            .addBeta(FALLBACK_BETA)
            .build()
        val r = call { it.beta().messages().create(params) }
        // 先看 stop_reason 再讀 content
        when (r.stopReason().orElse(null)) {
            BetaStopReason.REFUSAL -> throw SummarizerError.Refusal(r.stopDetails().flatMap { it.category() }.map { it.toString() }.orElse(null))
            BetaStopReason.MAX_TOKENS -> throw SummarizerError.Truncated
            else -> {}
        }
        // 前面可能有 thinking、fallback 等區塊；只取 text
        val text = r.content().mapNotNull { b -> b.text().map { it.text() }.orElse(null) }.joinToString("")
        val content = runCatching { notesJson.decodeFromString(Summary.Content.serializer(), text) }
            .getOrElse { throw SummarizerError.BadResponse("摘要 JSON 不符合格式：${it.message}") }
        return Summary(
            content = content, model = r.model().asString(), createdAt = nowSeconds(), transcriptCreatedAt = t.createdAt,
            inputTokens = r.usage().inputTokens(), outputTokens = r.usage().outputTokens(),
        )
    }

    /** 確認金鑰可用（設定頁的「測試連線」）：列出一個模型，不產生內容、不花錢。 */
    fun verifyKey() {
        if (apiKey.isEmpty()) throw SummarizerError.MissingApiKey
        call { it.models().list(ModelListParams.builder().limit(1).build()) }
    }

    private fun <T> call(block: (AnthropicClient) -> T): T {
        val client = AnthropicOkHttpClient.builder().apiKey(apiKey).timeout(Duration.ofMinutes(5)).maxRetries(1)
            .apply { baseUrl?.let { baseUrl(it) } }.build()
        try {
            return block(client)
        } catch (e: AnthropicServiceException) {
            throw SummarizerError.Http(e.statusCode(), errorDetail(e))
        } catch (e: AnthropicIoException) {
            throw SummarizerError.Network(e.cause?.message ?: e.message ?: "?")
        } catch (e: AnthropicException) {
            throw SummarizerError.BadResponse(e.message ?: "$e")
        } finally {
            client.close()
        }
    }

    /** `{"error":{"type":…,"message":…}}` → `type: message`，跟 iOS 顯示的一樣。 */
    private fun errorDetail(e: AnthropicServiceException): String = runCatching {
        val error: JsonObject = notesJson.parseToJsonElement(com.anthropic.core.jsonMapper().writeValueAsString(e.body())).jsonObject["error"]!!.jsonObject
        "${error["type"]!!.jsonPrimitive.content}: ${error["message"]!!.jsonPrimitive.content}"
    }.getOrElse { (e.message ?: "").take(300) }

    companion object {
        const val DEFAULT_MODEL = "claude-sonnet-5-5"
        const val FALLBACK_BETA = "server-side-fallback-2026-07-01"

        // prompt 跟 Swift 版逐字相同（SummarizerTest 會比對 Summarizer.swift）
        internal val SYSTEM = """
            你負責把錄音的逐字稿整理成摘要。
            - 逐字稿是裝置上的語音辨識產生的：會有同音錯字、外文拼錯、幾乎沒有標點。依上下文理解原意，摘要裡寫正確的字，不要照抄錯字。
            - 一律用繁體中文（台灣用語）。
            - 只根據逐字稿的內容；逐字稿沒說的不要補。聽不清楚、無法判斷的地方就略過，不要猜。
        """.trimIndent()

        internal val USER_TEMPLATE = """
            請整理下面這份逐字稿。每行開頭的 [mm:ss] 是說話的時間。

            欄位說明：
            - title：一句話的標題，20 字以內。
            - overview：2–3 句總結整段在講什麼。
            - sections：依話題分段，每段一個小標（heading）和 2–5 個重點（points）。
              逐字稿裡的「[標記 n @ mm:ss]」是錄音的人按下的標記，代表換話題：標記前後要分成不同段，小標可以寫出標記編號。
              沒有標記時自己依話題分，最多 5 段。
            - decisions：明確講到「決定、確定、就這樣做」的事；沒有就空陣列。
            - todos：明確講到要去做的事（誰、做什麼）；沒有就空陣列。不要把一般的想法當成待辦。

            <transcript>
            \(transcript)
            </transcript>
        """.trimIndent()

        internal fun userPrompt(transcript: String) = USER_TEMPLATE.replace("\\(transcript)", transcript)

        /** structured outputs 的 schema：每個物件都要 additionalProperties: false 和 required。 */
        internal val SCHEMA: Map<String, Any> = run {
            val string = mapOf("type" to "string")
            val strings = mapOf("type" to "array", "items" to string)
            fun obj(vararg p: Pair<String, Any>) =
                mapOf("type" to "object", "properties" to mapOf(*p), "required" to p.map { it.first }, "additionalProperties" to false)
            obj(
                "title" to string, "overview" to string,
                "sections" to mapOf("type" to "array", "items" to obj("heading" to string, "points" to strings)),
                "decisions" to strings, "todos" to strings,
            )
        }
    }
}
