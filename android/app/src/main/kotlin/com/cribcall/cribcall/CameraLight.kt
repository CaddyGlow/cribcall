package com.cribcall.cribcall

import android.app.Activity
import android.app.Dialog
import android.content.Context
import android.graphics.Color
import android.hardware.camera2.*
import android.os.Build
import android.os.Handler
import android.util.Range
import android.view.Surface
import android.view.View
import android.view.WindowManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class CameraLight(private val activity: Activity) {
    fun clear() = ScreenLightActivity.clear()

    fun handle(call: MethodCall, reply: MethodChannel.Result) {
        try {
            val session = call.argument<String>("session")!!
            if (call.method == "clear") {
                ScreenLightActivity.clear(session)
                reply.success(null)
                return
            }
            val level = call.argument<Int>("level")
            if (call.method == "screen") {
                ScreenLightActivity.request(activity, session, level, reply)
                return
            }
            require(call.method == "torch")
            // Use the capturer already streaming this track. Opening another camera
            // or enabling CameraManager's standalone torch can interrupt WebRTC.
            val info = capturerInfo(requireNotNull(call.argument<String>("track")))
            val capturer = field(info, "capturer")
            val active = field(capturer, "currentSession")
            val handler = field(active, "cameraThreadHandler") as Handler
            check(handler.post {
                try {
                    check(field(capturer, "currentSession") === active)
                    val device = field(active, "cameraDevice") as CameraDevice
                    val manager = activity.getSystemService(Context.CAMERA_SERVICE) as CameraManager
                    val caps = manager.getCameraCharacteristics(device.id)
                    check(caps[CameraCharacteristics.FLASH_INFO_AVAILABLE] == true) { "This camera has no flashlight." }
                    val max = if (Build.VERSION.SDK_INT >= 35) caps[CameraCharacteristics.FLASH_TORCH_STRENGTH_MAX_LEVEL] ?: 1 else 1
                    if (level != null) {
                        require(level in 0..max)
                        val request = device.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
                        request.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
                        request.set(CaptureRequest.FLASH_MODE, if (level == 0) CaptureRequest.FLASH_MODE_OFF else CaptureRequest.FLASH_MODE_TORCH)
                        if (Build.VERSION.SDK_INT >= 35 && level > 0 && max > 1) request.set(CaptureRequest.FLASH_STRENGTH_LEVEL, level)
                        val rate = field(field(active, "captureFormat"), "framerate")
                        val unit = field(active, "fpsUnitFactor") as Int
                        request.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, Range((field(rate,"min") as Int)/unit, (field(rate,"max") as Int)/unit))
                        request.addTarget(field(active, "surface") as Surface)
                        (field(active, "captureSession") as CameraCaptureSession).setRepeatingRequest(request.build(), null, handler)
                    }
                    reply.success(mapOf("max" to max))
                } catch (e: Exception) { reply.error("torch", e.message ?: "Flashlight unavailable.", null) }
            })
        } catch (e: Exception) { reply.error("light", e.message ?: "Camera light unavailable.", null) }
    }

}
