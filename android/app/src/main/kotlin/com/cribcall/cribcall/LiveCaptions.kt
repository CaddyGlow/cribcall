package com.cribcall.cribcall

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.vosk.LibVosk
import org.vosk.LogLevel
import org.vosk.Model
import org.vosk.Recognizer
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors
import java.util.zip.ZipInputStream

/** Decodes the viewer's incoming 16 kHz mono PCM. All calls run on one worker. */
internal class FrenchCaptionDecoder(context: Context) : AutoCloseable {
    private val model: Model
    private val recognizer: Recognizer

    init {
        LibVosk.setLogLevel(LogLevel.WARNINGS)
        model = Model(modelDirectory(context).absolutePath)
        try {
            recognizer = Recognizer(model, 16000f)
        } catch (error: Throwable) {
            model.close()
            throw error
        }
    }

    fun accept(pcm: ByteArray): Map<String, Any> {
        require(pcm.isNotEmpty() && pcm.size % 2 == 0)
        val isFinal = recognizer.acceptWaveForm(pcm, pcm.size)
        val result = JSONObject(if (isFinal) recognizer.result else recognizer.partialResult)
        return mapOf("final" to isFinal, "text" to result.getString(if (isFinal) "text" else "partial"))
    }

    override fun close() {
        recognizer.close()
        model.close()
    }

    companion object {
        private const val MODEL = "vosk-model-small-fr-0.22"

        private fun modelDirectory(context: Context): File {
            val target = File(context.noBackupFilesDir, MODEL)
            if (target.isDirectory) return target
            val staging = File(context.noBackupFilesDir, "$MODEL-${UUID.randomUUID()}")
            try {
                check(staging.mkdir())
                ZipInputStream(context.assets.open("captions/$MODEL.zip").buffered()).use { zip ->
                    while (true) {
                        val entry = zip.nextEntry ?: break
                        require(entry.name.startsWith("$MODEL/"))
                        if (entry.isDirectory) continue
                        val file = File(staging, entry.name.removePrefix("$MODEL/")).canonicalFile
                        require(file.path.startsWith(staging.canonicalPath + File.separator))
                        file.parentFile?.mkdirs()
                        file.outputStream().buffered().use { zip.copyTo(it) }
                    }
                }
                if (!staging.renameTo(target) && !target.isDirectory) {
                    throw IOException("Could not prepare the French speech model")
                }
            } finally {
                staging.deleteRecursively()
            }
            return target
        }
    }
}

internal class LiveCaptions(context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "cribcall/live_captions")
    private val worker = Executors.newSingleThreadExecutor()
    private var owner: String? = null
    private var decoder: FrenchCaptionDecoder? = null

    init {
        channel.setMethodCallHandler { call, reply ->
            worker.execute {
                try {
                    val session = requireNotNull(call.argument<String>("session"))
                    when (call.method) {
                        "start" -> {
                            clear()
                            decoder = FrenchCaptionDecoder(context)
                            owner = session
                            reply.success(null)
                        }
                        "audio" -> {
                            check(session == owner) { "Caption session has ended" }
                            reply.success(decoder!!.accept(requireNotNull(call.argument("pcm"))))
                        }
                        "stop" -> {
                            if (owner == session) clear()
                            reply.success(null)
                        }
                        else -> reply.notImplemented()
                    }
                } catch (error: Exception) {
                    reply.error("captions", error.message ?: "French captions unavailable", null)
                } catch (error: LinkageError) {
                    reply.error("captions", "Speech recognition is unavailable on this device", null)
                }
            }
        }
    }

    private fun clear() {
        owner = null
        decoder?.close()
        decoder = null
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        worker.execute(::clear)
        worker.shutdown()
    }
}
