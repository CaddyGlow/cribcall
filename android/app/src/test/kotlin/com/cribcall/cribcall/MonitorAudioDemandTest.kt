package com.cribcall.cribcall

import org.junit.Assert.assertEquals
import org.junit.Test

class MonitorAudioDemandTest {
    @Test
    fun discoveryRefreshKeepsMicrophoneInEitherStartOrder() {
        for (actions in listOf(
            listOf(AudioCaptureService.ACTION_START, AudioCaptureService.ACTION_ADVERTISE_ONLY),
            listOf(AudioCaptureService.ACTION_ADVERTISE_ONLY, AudioCaptureService.ACTION_START)
        )) {
            var state = actions.fold(MonitorAudioDemand()) { current, action -> current.after(action) }
            repeat(2) {
                state = state.after(AudioCaptureService.ACTION_STOP_ADVERTISING)
                assertEquals(AudioForegroundMode.MICROPHONE, state.mode)
                state = state.after(AudioCaptureService.ACTION_ADVERTISE_ONLY)
                assertEquals(AudioForegroundMode.MICROPHONE, state.mode)
            }
            assertEquals(AudioForegroundMode.IDLE, state.after(AudioCaptureService.ACTION_STOP).mode)
            state = state.after(AudioCaptureService.ACTION_STOP_AUDIO)
            assertEquals(AudioForegroundMode.DISCOVERY, state.mode)
            assertEquals(AudioForegroundMode.IDLE, state.after(AudioCaptureService.ACTION_STOP_ADVERTISING).mode)
        }
    }

    @Test
    fun stoppingOnlyConsumerReleasesService() {
        val idle = MonitorAudioDemand()
        val recording = idle.after(AudioCaptureService.ACTION_START)
        assertEquals(AudioForegroundMode.IDLE, recording.after(AudioCaptureService.ACTION_STOP_AUDIO).mode)
        val discovery = idle.after(AudioCaptureService.ACTION_ADVERTISE_ONLY)
        assertEquals(AudioForegroundMode.DISCOVERY, discovery.mode)
        assertEquals(AudioForegroundMode.IDLE, discovery.after(AudioCaptureService.ACTION_STOP_ADVERTISING).mode)
    }
}
