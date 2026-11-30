package com.cribcall.cribcall

// flutter_webrtc exposes the capturer by local track ID through its native plugin.
internal fun capturerInfo(track: String): Any {
    val plugin = Class.forName("com.cloudwebrtc.webrtc.FlutterWebRTCPlugin")
        .getField("sharedSingleton").get(null) ?: error("WebRTC is unavailable")
    val gum = field(field(plugin, "methodCallHandler"), "getUserMediaImpl")
    return gum.javaClass.getMethod("getCapturerInfo", String::class.java).invoke(gum, track)
        ?: error("Camera track has ended")
}

internal fun field(instance: Any, name: String): Any =
    cameraFieldOrNull(instance, name) ?: error("Camera is not ready")

internal fun cameraFieldOrNull(instance: Any, name: String): Any? {
    var type: Class<*>? = instance.javaClass
    while (type != null) {
        try {
            return type.getDeclaredField(name).apply { isAccessible = true }.get(instance)
        } catch (_: NoSuchFieldException) { type = type.superclass }
    }
    throw NoSuchFieldException(name)
}
