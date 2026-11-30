package com.cribcall.cribcall

import java.util.concurrent.ArrayBlockingQueue

/** Holds short arrival bursts while AudioTrack consumes previously queued PCM. */
internal class PcmPlaybackQueue {
    private val packets = ArrayBlockingQueue<ByteArray>(12) // 240 ms at 20 ms per packet.
    @Volatile var droppedPackets = 0
        private set

    fun offer(data: ByteArray) {
        if (!packets.offer(data)) {
            if (packets.poll() != null) droppedPackets++
            packets.offer(data)
        }
    }

    fun play(write: (ByteArray, Int, Int) -> Int) {
        val worker = Thread.currentThread()
        while (!worker.isInterrupted) {
            val packet = packets.take()
            var offset = 0
            while (offset < packet.size && !worker.isInterrupted) {
                val written = write(packet, offset, packet.size - offset)
                if (written == 0) return // AudioTrack was paused during shutdown.
                check(written > 0) { "AudioTrack write returned $written" }
                offset += written
            }
        }
    }
}
