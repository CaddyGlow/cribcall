package com.cribcall.cribcall

import android.media.AudioTrack
import android.os.SystemClock
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ConcurrentPlaybackTest {
    @Test
    fun bothRoomTracksAdvanceAndStoppingOneKeepsTheOtherPlaying() {
        val first = AudioPlaybackService()
        val second = AudioPlaybackService()
        first.setVolume(0f)
        second.setVolume(0f)
        // Use Android's hardware playback clock to verify consumption beyond the app queue.
        val trackField = AudioPlaybackService::class.java.getDeclaredField("audioTrack")
            .apply { isAccessible = true }
        val left = ByteArray(1280) { if (it % 4 == 0) 1 else 0 }
        val right = ByteArray(1280) { if (it % 4 == 2) 2 else 0 }
        try {
            assertTrue(first.start())
            assertTrue(second.start())
            val a = trackField.get(first) as AudioTrack
            val b = trackField.get(second) as AudioTrack
            assertNotEquals(a.audioSessionId, b.audioSessionId)
            repeat(40) {
                first.write(left)
                second.write(right)
                SystemClock.sleep(20)
            }
            assertTrue(a.playbackHeadPosition > 3200)
            val before = b.playbackHeadPosition
            assertTrue(before > 3200)
            first.stop()
            repeat(25) {
                second.write(right)
                SystemClock.sleep(20)
            }
            assertTrue(b.playbackHeadPosition > before + 3200)
        } finally {
            first.stop()
            second.stop()
        }
    }
}
