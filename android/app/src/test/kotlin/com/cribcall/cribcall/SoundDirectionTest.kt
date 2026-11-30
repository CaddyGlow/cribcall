package com.cribcall.cribcall

import java.util.Random
import org.junit.Assert.assertEquals
import org.junit.Test

class SoundDirectionTest {
    @Test fun signedDelaysNeedConsensusAndExpireDuringSilence() {
        for ((lag, expected) in listOf(9 to "bottom", -5 to "top", 0 to "uncertain")) {
            val estimator = SoundDirection()
            val random = Random(37)
            val signal = ShortArray(1100) { (random.nextInt(2001) - 1000).toShort() }
            val stereo = ShortArray(1920) { i -> signal[32 + i / 2 - (if (i % 2 == 1) lag else 0)] }
            repeat(2) { assertEquals("uncertain", estimator.estimate(stereo, stereo.size)) }
            assertEquals(expected, estimator.estimate(stereo, stereo.size))
            stereo.fill(0)
            repeat(5) { estimator.estimate(stereo, stereo.size) }
            assertEquals("uncertain", estimator.estimate(stereo, stereo.size))
        }
    }
}
