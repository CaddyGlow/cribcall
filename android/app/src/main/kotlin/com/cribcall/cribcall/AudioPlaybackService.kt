package com.cribcall.cribcall

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Process
import android.util.Log
import kotlin.concurrent.thread

/**
 * Service for playing raw PCM audio received via WebRTC data channel.
 * Audio format: 16-bit signed little-endian stereo at 16kHz.
 */
class AudioPlaybackService {
    companion object {
        private const val TAG = "AudioPlayback"
        private const val SAMPLE_RATE = 16000
        private const val CHANNEL_CONFIG = AudioFormat.CHANNEL_OUT_STEREO
        private const val AUDIO_FORMAT = AudioFormat.ENCODING_PCM_16BIT
        private const val FRAME_BYTES = 4 // Two 16-bit channels per sample frame.
    }

    private var audioTrack: AudioTrack? = null
    private var playbackThread: Thread? = null
    private var audioQueue: PcmPlaybackQueue? = null
    private var volume = 1.0f

    fun start(): Boolean {
        if (playbackThread?.isAlive == true) return true

        try {
            val bufferSize = AudioTrack.getMinBufferSize(SAMPLE_RATE, CHANNEL_CONFIG, AUDIO_FORMAT)
            if (bufferSize == AudioTrack.ERROR || bufferSize == AudioTrack.ERROR_BAD_VALUE) {
                Log.e(TAG, "Failed to get min buffer size")
                return false
            }

            val audioAttributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()

            val audioFormat = AudioFormat.Builder()
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(CHANNEL_CONFIG)
                .setEncoding(AUDIO_FORMAT)
                .build()

            // AudioTrack primes its streaming buffer before starting playback.
            val targetBytes = SAMPLE_RATE / 10 * FRAME_BYTES // 100 ms
            val track = AudioTrack.Builder()
                .setAudioAttributes(audioAttributes)
                .setAudioFormat(audioFormat)
                .setBufferSizeInBytes(maxOf(bufferSize, targetBytes))
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()

            audioTrack = track
            track.setVolume(volume)
            track.play()

            val queue = PcmPlaybackQueue()
            audioQueue = queue
            playbackThread = thread(start = true, name = "AudioPlaybackThread") {
                playbackLoop(track, queue)
            }

            Log.d(TAG, "Audio playback started")
            return true
        } catch (e: Exception) {
            Log.e(TAG, "Failed to start audio playback: ${e.message}")
            audioQueue = null
            audioTrack?.release()
            audioTrack = null
            return false
        }
    }

    fun stop() {
        audioQueue = null
        try {
            audioTrack?.pause() // Unblock a native write before interrupting the worker.
        } catch (e: Exception) {
            Log.w(TAG, "Error pausing audio track: ${e.message}")
        }
        playbackThread?.interrupt()
        playbackThread = null
        audioTrack = null

        Log.d(TAG, "Audio playback stopped")
    }

    fun setVolume(volume: Float) {
        this.volume = volume.coerceIn(0f, 2f)
        audioTrack?.setVolume(this.volume)
    }

    fun write(data: ByteArray) {
        audioQueue?.offer(data)
    }

    private fun playbackLoop(track: AudioTrack, queue: PcmPlaybackQueue) {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
            var packets = 0
            queue.play { data, offset, size ->
                val written = track.write(data, offset, size, AudioTrack.WRITE_BLOCKING)
                if (written == size && ++packets % 500 == 0) {
                    Log.d(TAG, "Played $packets packets, dropped=${queue.droppedPackets}, underruns=${track.underrunCount}")
                }
                written
            }
        } catch (_: InterruptedException) {
            // stop() interrupted a worker waiting for its next packet.
        } catch (e: Exception) {
            Log.e(TAG, "Audio playback failed", e)
        } finally {
            track.release()
        }
    }
}
