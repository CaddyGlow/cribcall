package com.cribcall.cribcall

import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Test

class FrenchCaptionDecoderTest {
    @Test
    fun recognizesFrenchSpeechFromStreamPackets() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val partials = mutableListOf<String>()
        val completed = mutableListOf<String>()
        // Generated with eSpeak NG's French voice. Trailing silence ends the utterance.
        val speech = instrumentation.context.assets.open("bonjour.pcm").use { it.readBytes() }
        val audio = speech + ByteArray(64000)
        FrenchCaptionDecoder(instrumentation.targetContext).use { decoder ->
            for (offset in audio.indices step 6400) {
                val update = decoder.accept(audio.copyOfRange(offset, minOf(offset + 6400, audio.size)))
                val text = update["text"] as String
                if (text.isNotBlank()) {
                    if (update["final"] == true) completed.add(text) else partials.add(text)
                }
            }
        }
        assertTrue("Expected words while the fixture was still playing", partials.isNotEmpty())
        val text = completed.joinToString(" ")
        assertTrue("Unexpected fixture transcript: $text", "bonjour" in text)
        assertTrue("Unexpected fixture transcript: $text", "trois" in text || "trois" in partials.joinToString(" "))
    }
}
