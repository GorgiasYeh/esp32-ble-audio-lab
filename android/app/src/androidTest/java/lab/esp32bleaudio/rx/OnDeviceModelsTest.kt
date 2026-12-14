package lab.esp32bleaudio.rx

import androidx.test.platform.app.InstrumentationRegistry
import kotlin.test.Test
import kotlin.test.assertTrue
import lab.esp32bleaudio.core.AudioFormat
import lab.esp32bleaudio.core.PcmLoopSource
import lab.esp32bleaudio.core.Transcription
import org.junit.Assume.assumeTrue

/** 需要手機上已經有語音模型；沒有就略過。 */
class OnDeviceModelsTest {
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val context = inst.targetContext

    @Test fun recognizesTheTaiwaneseMandarinSample() {
        inst.uiAutomation.grantRuntimePermission(context.packageName, MlKitSpeech.PERMISSION)
        val speech = MlKitSpeech(context)
        assumeTrue("語音模型 ${speech.state()}", speech.state() == ModelState.READY)
        val t = transcribe(speech, context.assets.open("demo-zh.wav").use(Wav::readPcm16))
        assertTrue(t.segments.isNotEmpty() && t.segments.all { s -> s.text.any { it.code in 0x4E00..0x9FFF } }, "$t")
    }

    private fun transcribe(speech: MlKitSpeech, pcm: FloatArray) = speech.use({}) { engine ->
        Transcription.run(engine, MlKitSpeech.LOCALE, pcm.size.toLong()) { sink ->
            val src = PcmLoopSource("", pcm)
            repeat(pcm.size / AudioFormat.SAMPLES_PER_FRAME) { sink(ShortArray(AudioFormat.SAMPLES_PER_FRAME).also { o -> src.nextFrame().forEachIndexed { i, v -> o[i] = (v * 32767).toInt().toShort() } }) }
        }
    }
}
