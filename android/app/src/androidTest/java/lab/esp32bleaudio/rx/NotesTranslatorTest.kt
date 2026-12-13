package lab.esp32bleaudio.rx

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import lab.esp32bleaudio.core.TranslatedNotes.Item
import org.junit.Test
import org.junit.runner.RunWith

/** 真的 ML Kit。第一次跑要網路（下載中文模型約 30 MB）。 */
@RunWith(AndroidJUnit4::class)
class NotesTranslatorTest {
    private val translator = NotesTranslator(InstrumentationRegistry.getInstrumentation().targetContext)

    @Test fun englishToTraditionalChineseWithTaiwanWording() {
        val progress = ArrayList<Float?>()
        val out = translator.translate(listOf(Item("a", "The software and the network are running."), Item("b", "Please check the video.")), "en-US", "zh-Hant") { progress += it }
        assertTrue("軟體" in out.getValue("a") && "網路" in out.getValue("a"), "$out")
        assertTrue("影片" in out.getValue("b"), "$out")
        assertEquals(listOf<Float?>(0f, 0.5f), progress.filterNotNull())
        assertTrue(translator.isReady(translator.downloaded(), "zh-TW", "en"))
    }

    @Test fun traditionalChineseToEnglish() {
        val out = translator.translate(listOf(Item("a", "討論外殼材料與採購。")), "zh-TW", "en") {}
        assertTrue("material" in out.getValue("a"), "$out")
    }
}
