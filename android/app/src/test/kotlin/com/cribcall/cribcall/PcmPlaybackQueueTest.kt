package com.cribcall.cribcall

import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PcmPlaybackQueueTest {
    @Test
    fun waitsThroughJitterAndFinishesShortWritesInOrder() {
        val queue = PcmPlaybackQueue()
        val output = LinkedBlockingQueue<Byte>()
        val worker = thread {
            try {
                queue.play { data, offset, _ -> output.add(data[offset]); 1 }
            } catch (_: InterruptedException) {
                // The test stops the worker after the last received byte.
            }
        }
        try {
            queue.offer(byteArrayOf(1, 2))
            assertEquals(1.toByte(), output.poll(2, TimeUnit.SECONDS))
            assertEquals(2.toByte(), output.poll(2, TimeUnit.SECONDS))
            assertNull(output.poll(50, TimeUnit.MILLISECONDS))
            queue.offer(byteArrayOf(3, 4))
            assertEquals(3.toByte(), output.poll(2, TimeUnit.SECONDS))
            assertEquals(4.toByte(), output.poll(2, TimeUnit.SECONDS))
            assertEquals(0, queue.droppedPackets)
        } finally {
            worker.interrupt()
            worker.join(2000)
        }
    }
}
