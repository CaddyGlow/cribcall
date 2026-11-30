package com.cribcall.cribcall

import android.content.Context
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import org.opencv.android.OpenCVLoader
import org.opencv.core.*
import org.opencv.imgcodecs.Imgcodecs
import org.opencv.imgproc.Imgproc
import org.opencv.objdetect.FaceDetectorYN
import org.opencv.objdetect.FaceRecognizerSF
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer

/** Accessed only from the monitor's serial inference worker. */
class JournalIdentityEncoder(private val context: Context) : AutoCloseable {
    private fun model(name: String): String {
        val file = File(context.cacheDir, "cribcall-v1-$name")
        if (!file.isFile) {
            val tmp = File(file.path + ".tmp")
            context.assets.open("cribcall/$name").use { input ->
                tmp.outputStream().use { output -> input.copyTo(output) }
            }
            check(tmp.renameTo(file))
        }
        return file.absolutePath
    }

    private val vision by lazy {
        check(OpenCVLoader.initLocal())
        Pair(FaceDetectorYN.create(model("yunet.onnx"), "", Size(320.0, 320.0), 0.85f),
            FaceRecognizerSF.create(model("sface.onnx"), ""))
    }

    fun faces(jpeg: ByteArray, enrollment: Boolean = false): List<Map<String, Any>> {
        val (detector, encoder) = vision
        val bytes = MatOfByte(*jpeg)
        val image = try { Imgcodecs.imdecode(bytes, Imgcodecs.IMREAD_COLOR) } finally { bytes.release() }
        val faces = Mat()
        try {
            require(!image.empty())
            detector.setScoreThreshold(if (enrollment) 0.7f else 0.85f)
            detector.setInputSize(image.size())
            detector.detect(image, faces)
            return (0 until faces.rows()).map { index ->
                val row = faces.row(index)
                val crop = Mat()
                val feature = Mat()
                val encoded = MatOfByte()
                try {
                    val box = FloatArray(15)
                    row.get(0, 0, box)
                    encoder.alignCrop(image, row, crop)
                    encoder.feature(crop, feature)
                    val vector = FloatArray(feature.total().toInt())
                    feature.get(0, 0, vector)
                    check(Imgcodecs.imencode(".jpg", crop, encoded))
                    mapOf("vector" to vector.map { it.toDouble() }, "crop" to encoded.toArray(),
                        "bounds" to listOf(
                            (box[0] / image.cols()).toDouble(),
                            (box[1] / image.rows()).toDouble(),
                            ((box[0] + box[2]) / image.cols()).toDouble(),
                            ((box[1] + box[3]) / image.rows()).toDouble()),
                        "aspect" to image.cols().toDouble() / image.rows(),
                        "x" to ((box[0] + box[2] / 2) / image.cols()).toDouble(),
                        "y" to ((box[1] + box[3] / 2) / image.rows()).toDouble())
                } finally { row.release(); crop.release(); feature.release(); encoded.release() }
            }
        } finally { faces.release(); image.release() }
    }

    private var speaker: OrtSession? = null
    fun voice(pcm: ByteArray): List<Double> {
        require(pcm.size >= 16000) { "Speak for at least half a second" }
        val env = OrtEnvironment.getEnvironment()
        val session = speaker ?: OrtSession.SessionOptions().use {
            it.setIntraOpNumThreads(2)
            env.createSession(model("speaker.onnx"), it).also { created -> speaker = created }
        }
        val shorts = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        val input = FloatArray(shorts.remaining()) { shorts.get() / 32768f }
        return OnnxTensor.createTensor(env, FloatBuffer.wrap(input), longArrayOf(1L, input.size.toLong())).use { tensor ->
            session.run(mapOf("input_values" to tensor), setOf("embeddings")).use { output ->
                val values = output[0].value as Array<*>
                (values[0] as FloatArray).map { it.toDouble() }
            }
        }
    }
    override fun close() { speaker?.close() }
}
