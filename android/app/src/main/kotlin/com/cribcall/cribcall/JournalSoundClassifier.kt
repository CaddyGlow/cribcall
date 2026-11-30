package com.cribcall.cribcall

import android.content.res.AssetManager
import org.tensorflow.lite.Interpreter
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** YAMNet takes one 15,600-sample window of mono 16 kHz PCM, normalized to floats. */
class JournalSoundClassifier(private val assets: AssetManager) : AutoCloseable {
    private var interpreter: Interpreter? = null
    private val labels by lazy { assets.open("cribcall/labels.txt").bufferedReader().use { it.readLines() } }
    private val categories = mapOf(
        "Speech" to "Speech",
        "Conversation" to "Speech",
        "Baby cry, infant cry" to "Baby crying",
        "Doorbell" to "Doorbell",
        "Knock" to "Knocking",
        "Door" to "Door sound",
        "Sliding door" to "Door sound",
    )

    fun classify(pcm: ByteArray): String? {
        val model = interpreter ?: assets.open("cribcall/yamnet.tflite").use {
            val bytes = it.readBytes()
            val buffer = ByteBuffer.allocateDirect(bytes.size).order(ByteOrder.nativeOrder())
            buffer.put(bytes).rewind()
            Interpreter(buffer, Interpreter.Options().setNumThreads(2)).also { interpreter = it }
        }
        val samples = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        val window = model.getInputTensor(0).numElements()
        val input = ByteBuffer.allocateDirect(window * 4).order(ByteOrder.nativeOrder())
        val scores = arrayOf(FloatArray(labels.size))
        var bestScore = 0.35f
        var bestLabel: String? = null
        var end = samples.limit()
        while (end > 0) {
            input.clear()
            for (i in end - window until end) {
                input.putFloat(if (i < 0) 0f else samples.get(i) / 32768f)
            }
            input.rewind()
            model.run(input, scores)
            for ((i, score) in scores[0].withIndex()) {
                val label = categories[labels[i]] ?: continue
                if (label == "Speech" && score < 0.8f) continue
                if (score > bestScore) {
                    bestScore = score
                    bestLabel = label
                }
            }
            if (end <= window) break
            end -= window / 2
        }
        return bestLabel
    }

    override fun close() { interpreter?.close() }
}
