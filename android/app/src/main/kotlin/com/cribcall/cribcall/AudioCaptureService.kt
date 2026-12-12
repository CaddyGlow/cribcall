package com.cribcall.cribcall

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.concurrent.thread

class AudioCaptureService : Service() {
    private val binder = LocalBinder()
    private var audioRecord: AudioRecord? = null
    @Volatile private var isRecording = false
    private val logTag = "cribcall_audio_svc"
    private val audioSampleRate = 16000
    private val audioChannelConfig = AudioFormat.CHANNEL_IN_MONO
    private val audioFormat = AudioFormat.ENCODING_PCM_16BIT

    // Callback for sending audio data to Flutter
    var onAudioData: ((ByteArray) -> Unit)? = null
    private var packetCount = 0
    private var demand = MonitorAudioDemand()
    private var foregroundMode = AudioForegroundMode.IDLE
    private var monitorName = "Monitor"
    private var pendingCapture: Intent? = null

    // mDNS advertising
    private var nsdManager: NsdManager? = null
    private var registrationListener: NsdManager.RegistrationListener? = null
    private val mdnsLogTag = "cribcall_mdns_svc"
    private val serviceType = "_baby-monitor._tcp."

    companion object {
        @Volatile var soundDirection: String? = null
            private set
        const val NOTIFICATION_ID = 1001
        const val ACTION_START = "com.cribcall.START_CAPTURE"
        const val ACTION_ADVERTISE_ONLY = "com.cribcall.ADVERTISE_ONLY"
        const val ACTION_STOP_AUDIO = "com.cribcall.STOP_AUDIO"
        const val ACTION_STOP_ADVERTISING = "com.cribcall.STOP_ADVERTISING"
        private const val ACTION_RETRY_CAPTURE = "com.cribcall.RETRY_CAPTURE"
        // The notification's Stop button releases both resources.
        const val ACTION_STOP = "com.cribcall.STOP_CAPTURE"
        const val EXTRA_SOUND_DIRECTION = "soundDirectionEnabled"

        // mDNS extras
        const val EXTRA_REMOTE_DEVICE_ID = "remoteDeviceId"
        const val EXTRA_MONITOR_NAME = "monitorName"
        const val EXTRA_MONITOR_CERT_FINGERPRINT = "monitorCertFingerprint"
        const val EXTRA_CONTROL_PORT = "controlPort"
        const val EXTRA_PAIRING_PORT = "pairingPort"
        const val EXTRA_VERSION = "version"
    }

    inner class LocalBinder : Binder() {
        fun getService(): AudioCaptureService = this@AudioCaptureService
    }

    override fun onBind(intent: Intent?): IBinder {
        return binder
    }

    override fun onCreate() {
        super.onCreate()
        NotificationHelper.createNotificationChannels(this)
        nsdManager = getSystemService(Context.NSD_SERVICE) as NsdManager
        Log.i(logTag, "AudioCaptureService created")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action ?: return START_NOT_STICKY
        demand = demand.after(action)
        intent.getStringExtra(EXTRA_MONITOR_NAME)?.let { monitorName = it }
        if (!demand.capture) {
            pendingCapture = null
            stopAudioCapture()
        }
        if (action == ACTION_STOP_ADVERTISING || demand.mode == AudioForegroundMode.IDLE) {
            stopMdnsAdvertise()
        }
        if (!setForegroundMode(demand.mode)) {
            if (action == ACTION_START) pendingCapture = Intent(intent)
            // Keep discovery available if Android requires a visible activity to start the mic.
            if (!demand.discovery || !setForegroundMode(AudioForegroundMode.DISCOVERY)) {
                setForegroundMode(AudioForegroundMode.IDLE)
                stopSelf(startId)
            }
            return START_NOT_STICKY
        }
        if (demand.mode == AudioForegroundMode.IDLE) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        val capture = if (action == ACTION_START) intent else pendingCapture
        if (demand.capture && capture != null) {
            startAudioCapture(capture.getBooleanExtra(EXTRA_SOUND_DIRECTION, false))
            pendingCapture = if (isRecording) null else Intent(capture)
        }
        if (action == ACTION_START || action == ACTION_ADVERTISE_ONLY) {
            intent.getStringExtra(EXTRA_REMOTE_DEVICE_ID)?.let { remoteDeviceId ->
                startMdnsAdvertise(
                    remoteDeviceId = remoteDeviceId,
                    monitorName = monitorName,
                    monitorCertFingerprint = intent.getStringExtra(EXTRA_MONITOR_CERT_FINGERPRINT) ?: "",
                    controlPort = intent.getIntExtra(EXTRA_CONTROL_PORT, 48080),
                    pairingPort = intent.getIntExtra(EXTRA_PAIRING_PORT, 48081),
                    version = intent.getIntExtra(EXTRA_VERSION, 1)
                )
            }
        }
        return START_STICKY
    }

    fun retryCaptureWhileVisible() {
        if (pendingCapture != null && demand.capture) {
            startService(Intent(this, AudioCaptureService::class.java).setAction(ACTION_RETRY_CAPTURE))
        }
    }

    override fun onDestroy() {
        stopMdnsAdvertise()
        stopAudioCapture()
        Log.i(logTag, "AudioCaptureService destroyed")
        super.onDestroy()
    }

    private fun setForegroundMode(mode: AudioForegroundMode): Boolean {
        if (mode == foregroundMode) return true
        if (mode == AudioForegroundMode.IDLE) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            foregroundMode = mode
            return true
        }
        val recording = mode == AudioForegroundMode.MICROPHONE
        val notification = NotificationHelper.buildForegroundNotification(
            context = this,
            channelId = NotificationHelper.CHANNEL_ID_AUDIO_CAPTURE,
            title = "CribCall Monitoring",
            text = if (recording) "$monitorName - Listening for sounds..." else "$monitorName - Available to viewers",
            serviceClass = AudioCaptureService::class.java,
            stopAction = ACTION_STOP,
            notificationId = NOTIFICATION_ID,
            smallIcon = android.R.drawable.ic_btn_speak_now
        )
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val type = if (recording) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                    else ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
                startForeground(NOTIFICATION_ID, notification, type)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            foregroundMode = mode
            Log.i(logTag, "Foreground mode: $mode")
            true
        } catch (error: RuntimeException) {
            Log.w(logTag, "Could not enter $mode foreground mode", error)
            false
        }
    }

    private fun startAudioCapture(soundDirectionEnabled: Boolean) {
        if (isRecording) {
            Log.w(logTag, "Already recording")
            return
        }

        fun open(rate: Int, channels: Int, source: Int): AudioRecord? {
            val minimum = AudioRecord.getMinBufferSize(rate, channels, audioFormat)
            if (minimum <= 0) return null
            val recorder = try {
                AudioRecord(source, rate, channels, audioFormat, maxOf(minimum * 2, 7680))
            } catch (e: RuntimeException) {
                Log.w(logTag, "Cannot open audio input", e)
                return null
            }
            try {
                recorder.startRecording()
                if (recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) return recorder
            } catch (e: RuntimeException) {
                Log.w(logTag, "Cannot start audio input", e)
            }
            recorder.release()
            return null
        }

        val stereo = if (Build.DEVICE == "tegu") {
            open(48000, AudioFormat.CHANNEL_IN_STEREO, MediaRecorder.AudioSource.UNPROCESSED)
        } else null
        val recorder = stereo ?: open(audioSampleRate, audioChannelConfig, MediaRecorder.AudioSource.MIC) ?: return
        audioRecord = recorder
        isRecording = true
        soundDirection = null

        thread(name = "AudioCaptureThread") {
            val buffer = ShortArray(if (stereo != null) 1920 else 320)
            val estimator = if (stereo != null && soundDirectionEnabled) SoundDirection() else null
            var mappedStereo = false
            var block = 0
            var offset = 0
            val handler = Handler(Looper.getMainLooper())

            while (isRecording && audioRecord === recorder) {
                val readResult = recorder.read(buffer, offset, buffer.size - offset)
                if (readResult > 0) {
                    offset += readResult
                    if (offset < buffer.size) continue
                    offset = 0
                    if (stereo != null && block++ % 3 == 0) {
                        val microphones = runCatching { recorder.activeMicrophones }.getOrDefault(emptyList())
                        fun direct(address: String, channel: Int) = microphones.any { mic ->
                            mic.address == address && mic.channelMapping.any { it.first == channel && it.second == 1 }
                        }
                        mappedStereo = direct("bottom", 0) && direct("back", 1)
                        soundDirection = if (mappedStereo) estimator?.estimate(buffer, buffer.size) else null
                    }
                    val byteBuffer = ByteBuffer.allocate(if (mappedStereo) 1281 else 640)
                    if (mappedStereo) byteBuffer.put(2.toByte())
                    byteBuffer.order(ByteOrder.LITTLE_ENDIAN)
                    for (i in 0 until 320) {
                        // Average three successive bottom-mic samples for 16 kHz mono listeners.
                        val sample = if (stereo == null) buffer[i] else
                            ((buffer[6*i].toInt() + buffer[6*i+2] + buffer[6*i+4]) / 3).toShort()
                        if (mappedStereo) {
                            val top = (buffer[6*i+1].toInt() + buffer[6*i+3] + buffer[6*i+5]) / 3
                            byteBuffer.putShort(top.toShort())
                        }
                        byteBuffer.putShort(sample)
                    }
                    val bytes = byteBuffer.array()

                    handler.post {
                        packetCount++
                        if (packetCount == 1 || packetCount % 100 == 0) {
                            Log.i(logTag, "Audio packet #$packetCount (${bytes.size} bytes), callback=${onAudioData != null}")
                        }
                        onAudioData?.invoke(bytes)
                    }
                } else if (readResult < 0) {
                    Log.e(logTag, "AudioRecord read error: $readResult")
                    break
                }
            }
            Log.i(logTag, "Audio capture thread exiting")
        }
    }

    private fun stopAudioCapture() {
        if (!isRecording) return

        isRecording = false
        soundDirection = null
        try {
            audioRecord?.stop()
        } catch (e: Exception) {
            Log.w(logTag, "Error stopping AudioRecord: ${e.message}")
        }
        audioRecord?.release()
        audioRecord = null
        Log.i(logTag, "Stopped audio capture")
    }

    fun isCapturing(): Boolean = isRecording

    // mDNS advertising methods
    private fun startMdnsAdvertise(
        remoteDeviceId: String,
        monitorName: String,
        monitorCertFingerprint: String,
        controlPort: Int,
        pairingPort: Int,
        version: Int
    ) {
        val manager = nsdManager ?: return
        stopMdnsAdvertise() // Stop any existing registration

        val info = NsdServiceInfo().apply {
            serviceName = "$monitorName-$remoteDeviceId"
            serviceType = this@AudioCaptureService.serviceType
            port = controlPort
            setAttribute("remoteDeviceId", remoteDeviceId)
            setAttribute("monitorName", monitorName)
            setAttribute("monitorCertFingerprint", monitorCertFingerprint)
            setAttribute("controlPort", controlPort.toString())
            setAttribute("pairingPort", pairingPort.toString())
            setAttribute("version", version.toString())
        }

        Log.i(mdnsLogTag, "Starting NSD advertise name=${info.serviceName} port=${info.port} remoteDeviceId=$remoteDeviceId")

        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo?) {
                Log.i(mdnsLogTag, "Advertise registered ${serviceInfo?.serviceName ?: "unknown"}")
            }

            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) {
                Log.w(mdnsLogTag, "Advertise failed $errorCode for ${serviceInfo?.serviceName}")
            }

            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo?) {
                Log.i(mdnsLogTag, "Advertise unregistered ${serviceInfo?.serviceName}")
            }

            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo?, errorCode: Int) {
                Log.w(mdnsLogTag, "Advertise unregistration failed $errorCode")
            }
        }

        registrationListener = listener
        manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
    }

    private fun stopMdnsAdvertise() {
        val manager = nsdManager ?: return
        registrationListener?.let { listener ->
            try {
                manager.unregisterService(listener)
                Log.i(mdnsLogTag, "Stopped NSD advertise")
            } catch (e: Exception) {
                Log.w(mdnsLogTag, "Failed to unregister service: ${e.message}")
            }
        }
        registrationListener = null
    }
}
