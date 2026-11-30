package com.cribcall.cribcall

import kotlin.math.abs
import kotlin.math.sqrt

/** Positive lag means channel zero (bottom mic) received the wave first. */
internal class SoundDirection {
    private val votes = IntArray(5)
    private var next = 0

    fun estimate(samples: ShortArray, count: Int): String {
        val frames = count / 2
        var peak = 0
        for (i in 0 until count) peak = maxOf(peak, abs(samples[i].toInt()))
        var best = 0.0
        var bestLag = 0
        if (peak >= 32 && frames >= 128) {
            for (lag in -20..20) {
                var xy = 0.0
                var xx = 0.0
                var yy = 0.0
                for (i in 20 until frames - 20) {
                    val x = samples[2*i].toDouble()
                    val y = samples[2*(i+lag)+1].toDouble()
                    xy += x*y
                    xx += x*x
                    yy += y*y
                }
                val score = xy / sqrt(xx*yy + 1.0)
                if (score > best) {
                    best = score
                    bestLag = lag
                }
            }
        }
        votes[next] = if (best < 0.55 || abs(bestLag) < 3) 0 else bestLag.compareTo(0)
        next = (next + 1) % votes.size
        return when {
            votes.count { it > 0 } >= 3 -> "bottom"
            votes.count { it < 0 } >= 3 -> "top"
            else -> "uncertain"
        }
    }
}
