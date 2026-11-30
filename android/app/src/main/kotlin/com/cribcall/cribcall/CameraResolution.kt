package com.cribcall.cribcall

import android.content.Context
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.os.Build
import android.os.SystemClock
import android.util.Size
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor

internal class CameraResolution(context: Context) {
    private val cameras = context.getSystemService(CameraManager::class.java)

    private class Lens(track: String) {
        val info = capturerInfo(track)
        val capturer = field(info, "capturer")
        fun session() = cameraFieldOrNull(capturer, "currentSession")
        val active = session() ?: error("Camera is opening")
        val id = (field(active, "cameraDevice") as CameraDevice).id
        fun size(session: Any): Size {
            val format = field(session, "captureFormat")
            return Size(field(format, "width") as Int, field(format, "height") as Int)
        }
        val initial = size(active)
        fun resize(target: Size) {
            val integer = Int::class.javaPrimitiveType
            capturer.javaClass.getMethod("changeCaptureFormat", integer, integer, integer)
                .invoke(capturer, target.width, target.height, 15)
            val deadline = SystemClock.elapsedRealtime() + 3500
            do {
                val current = session()
                if (current != null && size(current) == target &&
                    (field(current, "cameraDevice") as CameraDevice).id == id) {
                    info.javaClass.getField("width").setInt(info,target.width)
                    info.javaClass.getField("height").setInt(info,target.height)
                    return
                }
                Thread.sleep(40)
            } while (SystemClock.elapsedRealtime() < deadline)
            error("Camera could not start at $target")
        }
    }

    private fun encoderLimits(codec: String): List<MediaCodecInfo.VideoCapabilities> {
        val mime = when (codec.lowercase()) {
            "video/vp8" -> "video/x-vnd.on2.vp8"
            "video/vp9" -> "video/x-vnd.on2.vp9"
            "video/h264" -> "video/avc"
            "video/h265" -> "video/hevc"
            "video/av1", "video/av1x" -> "video/av01"
            else -> error("Unknown video encoder")
        }
        val encoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter {
            it.isEncoder && it.supportedTypes.contains(mime)
        }
        val hardware = if (Build.VERSION.SDK_INT >= 29) encoders.filter { it.isHardwareAccelerated } else encoders
        return hardware.ifEmpty { encoders }.mapNotNull { it.getCapabilitiesForType(mime).videoCapabilities }
    }

    private fun concurrent(id: String, size: Size, other: Lens): Boolean {
        if (Build.VERSION.SDK_INT < 30) return false
        fun configuration(s: Size) = SessionConfiguration(
            SessionConfiguration.SESSION_REGULAR, listOf(OutputConfiguration(s, SurfaceTexture::class.java)),
            Executor { it.run() }, object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(session: CameraCaptureSession) {}
                override fun onConfigureFailed(session: CameraCaptureSession) {}
            })
        return try {
            cameras.isConcurrentSessionConfigurationSupported(mapOf(
                id to configuration(size), other.id to configuration(other.initial)))
        } catch (_: UnsupportedOperationException) {
            size.width <= 1280 && size.height <= 720 && other.initial.width <= 1280 && other.initial.height <= 720
        }
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            val lens = Lens(requireNotNull(call.argument<String>("track")))
            val other = call.argument<String>("otherTrack")?.let { Lens(it) }
            val outputs = cameras.getCameraCharacteristics(lens.id)
                .get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: error("Missing camera formats")
            val limits = encoderLimits(requireNotNull(call.argument<String>("codec")))
            val sizes = outputs.getOutputSizes(SurfaceTexture::class.java).filter { size ->
                val duration = outputs.getOutputMinFrameDuration(SurfaceTexture::class.java, size)
                duration <= 1_000_000_000L / 15 &&
                    limits.any { it.areSizeAndRateSupported(size.width,size.height,15.0) } &&
                    (other == null || size == lens.initial || concurrent(lens.id, size, other))
            }.distinct().sortedByDescending { it.width.toLong() * it.height }
            if (call.method == "resize") {
                check(call.argument<String>("cameraId") == lens.id) { "The camera has switched" }
                val target = Size.parseSize(requireNotNull(call.argument<String>("size")))
                require(target in sizes || (call.argument<Boolean>("auto") == true &&
                    target == if(other == null) Size(1280,720) else Size(640,480))) { "Unsupported camera size" }
                if (target != lens.initial) {
                    try { lens.resize(target) }
                    catch (failure: Exception) {
                        lens.resize(lens.initial)
                        throw failure
                    }
                }
            } else require(call.method == "formats")
            result.success(mapOf("cameraId" to lens.id, "sizes" to sizes.map { it.toString() },
                "capture" to (lens.session()?.let(lens::size) ?: lens.initial).toString()))
        } catch (e: Exception) {
            result.error("camera_resolution", e.cause?.message ?: e.message ?: "Resolution unavailable", null)
        }
    }
}
