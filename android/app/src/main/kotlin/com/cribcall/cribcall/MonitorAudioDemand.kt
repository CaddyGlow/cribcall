package com.cribcall.cribcall

internal enum class AudioForegroundMode { IDLE, DISCOVERY, MICROPHONE }

/** Recording and the dashboard's mDNS advertisement have independent lifetimes. */
internal data class MonitorAudioDemand(val capture: Boolean = false, val discovery: Boolean = false) {
    val mode: AudioForegroundMode
        get() = when {
            capture -> AudioForegroundMode.MICROPHONE
            discovery -> AudioForegroundMode.DISCOVERY
            else -> AudioForegroundMode.IDLE
        }

    fun after(action: String): MonitorAudioDemand = when (action) {
        AudioCaptureService.ACTION_START -> copy(capture = true)
        AudioCaptureService.ACTION_ADVERTISE_ONLY -> copy(discovery = true)
        AudioCaptureService.ACTION_STOP_AUDIO -> copy(capture = false)
        AudioCaptureService.ACTION_STOP_ADVERTISING -> copy(discovery = false)
        AudioCaptureService.ACTION_STOP -> MonitorAudioDemand()
        else -> this
    }
}
