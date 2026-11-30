package com.cribcall.cribcall

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle

/**
 * Main activity for CribCall Flutter application.
 *
 * Handles platform channel communication between Flutter and Android native code,
 * including mDNS discovery, audio capture, and monitor server services.
 */
class MainActivity : FlutterActivity() {
    private var liveCaptions: LiveCaptions? = null

    // -----------------------------------------------------------------------------
    // Channel names
    // -----------------------------------------------------------------------------
    private val cameraLight by lazy { CameraLight(this) }
    private val mdnsChannel = "cribcall/mdns"
    private val mdnsEvents = "cribcall/mdns_events"
    private val deviceInfoChannel = "cribcall/device_info"
    private val audioChannel = "cribcall/audio"
    private val audioEvents = "cribcall/audio_events"
    private val listenerChannel = "cribcall/listener"
    private val audioPlaybackChannel = "cribcall/audio_playback"
    private val monitorServerChannel = "cribcall/monitor_server"
    private val monitorEventsChannel = "cribcall/monitor_events"

    // -----------------------------------------------------------------------------
    // Event sinks
    // -----------------------------------------------------------------------------
    private var mdnsEventSink: EventChannel.EventSink? = null
    private var audioEventSink: EventChannel.EventSink? = null
    private var monitorEventSink: EventChannel.EventSink? = null

    // -----------------------------------------------------------------------------
    // Managers and services
    // -----------------------------------------------------------------------------
    private var mdnsDiscoveryManager: MdnsDiscoveryManager? = null
    private val audioOutputs = mutableMapOf<String?, AudioPlaybackService>()
    private var audioCaptureService: AudioCaptureService? = null
    private var monitorService: MonitorService? = null

    // -----------------------------------------------------------------------------
    // Service binding state
    // -----------------------------------------------------------------------------
    private var audioServiceBound = false
    private var monitorServiceBound = false
    private var pendingMdnsParams: Map<*, *>? = null
    private var pendingAdvertiseStart = false

    // -----------------------------------------------------------------------------
    // Permission codes
    // -----------------------------------------------------------------------------
    private var pendingAudioPermission: MethodChannel.Result? = null
    private val RECORD_AUDIO_PERMISSION_CODE = 1001
    private val POST_NOTIFICATIONS_PERMISSION_CODE = 1002

    // -----------------------------------------------------------------------------
    // Logging
    // -----------------------------------------------------------------------------
    private val logTag = "cribcall_main"
    private val audioLogTag = "cribcall_audio"
    private val monitorLogTag = "cribcall_monitor"
    private val listenerLogTag = "cribcall_listener"

    // -----------------------------------------------------------------------------
    // Service connections
    // -----------------------------------------------------------------------------
    private val audioServiceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            val binder = service as AudioCaptureService.LocalBinder
            audioCaptureService = binder.getService()
            audioServiceBound = true
            Log.i(audioLogTag, "AudioCaptureService bound")

            // Forward audio data to Flutter
            audioCaptureService?.onAudioData = { bytes ->
                audioEventSink?.success(bytes)
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            audioCaptureService = null
            audioServiceBound = false
            Log.i(audioLogTag, "AudioCaptureService unbound")
        }
    }

    private val monitorServiceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            val binder = service as MonitorService.LocalBinder
            monitorService = binder.getService()
            monitorServiceBound = true
            Log.i(monitorLogTag, "MonitorService bound")
            setupMonitorServiceCallbacks()
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            monitorService = null
            monitorServiceBound = false
            Log.i(monitorLogTag, "MonitorService unbound")
        }
    }

    // -----------------------------------------------------------------------------
    // Flutter engine configuration
    // -----------------------------------------------------------------------------
    private val journalWorker = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val identityEncoder by lazy { JournalIdentityEncoder(this) }
    private val journalClassifier by lazy { JournalSoundClassifier(assets) }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        liveCaptions = LiveCaptions(applicationContext, messenger)
        MethodChannel(messenger, "cribcall/monitor_status").setMethodCallHandler { call, reply -> monitorStatus(this, reply, call.method != "summary") }
        MethodChannel(messenger, "cribcall/camera_resolution",
            io.flutter.plugin.common.StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue())
            .setMethodCallHandler(CameraResolution(this)::handle)
        MethodChannel(messenger, "cribcall/camera_light").setMethodCallHandler(cameraLight::handle)
        MethodChannel(messenger, "cribcall/sound_classifier").setMethodCallHandler { call, result ->
            val pcm = call.arguments as? ByteArray
            if (call.method !in setOf("classify", "voice", "faces", "enrollmentFaces") || pcm == null) {
                result.notImplemented()
            } else {
                journalWorker.execute {
                    try {
                        val label: Any? = when (call.method) {
                            "voice" -> identityEncoder.voice(pcm)
                            "faces" -> identityEncoder.faces(pcm)
                            "enrollmentFaces" -> identityEncoder.faces(pcm, enrollment = true)
                            else -> journalClassifier.classify(pcm)
                        }
                        runOnUiThread { result.success(label) }
                    } catch (error: Exception) {
                        runOnUiThread { result.error("classification", error.message, null) }
                    }
                }
            }
        }

        // Create notification channels
        NotificationHelper.createNotificationChannels(this)

        // Initialize mDNS discovery manager
        mdnsDiscoveryManager = MdnsDiscoveryManager(this) { event ->
            mdnsEventSink?.success(event)
        }

        // Bind to audio service early
        bindAudioService()

        // Set up all platform channels
        setupMdnsChannel(messenger)
        setupDeviceInfoChannel(messenger)
        setupAudioChannel(messenger)
        setupAudioEventsChannel(messenger)
        setupListenerChannel(messenger)
        setupAudioPlaybackChannel(messenger)
        setupMonitorServerChannel(messenger)
        setupMonitorEventsChannel(messenger)
    }

    // -----------------------------------------------------------------------------
    // Channel setup methods
    // -----------------------------------------------------------------------------

    private fun setupMdnsChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, mdnsChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "startAdvertise" -> {
                    val args = call.arguments as? Map<*, *>
                    if (args != null) {
                        pendingMdnsParams = args
                        when (startAdvertiseService()) {
                            AdvertiseStartResult.STARTED -> result.success(null)
                            AdvertiseStartResult.DEFERRED -> result.error(
                                "foreground_service_not_allowed",
                                "Cannot start while app is in background.",
                                null
                            )
                            AdvertiseStartResult.FAILED -> result.error(
                                "service_start_failed",
                                "Failed to start advertise service.",
                                null
                            )
                        }
                    } else {
                        result.success(null)
                    }
                }
                "stop" -> {
                    stopMdns()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, mdnsEvents).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                mdnsEventSink = events
                mdnsDiscoveryManager?.startDiscovery()
            }
            override fun onCancel(arguments: Any?) {
                mdnsEventSink = null
                mdnsDiscoveryManager?.stopDiscovery()
            }
        })
    }

    private fun setupDeviceInfoChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, deviceInfoChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "indexRecording" -> {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.error("invalid_args", "Missing recording path", null)
                    } else {
                        Thread {
                            // The plugin finalizes the MP4 on its encoder thread.
                            // Wait for the duration metadata before indexing it.
                            var ready = false
                            for (attempt in 1..30) {
                                val reader = android.media.MediaMetadataRetriever()
                                try {
                                    reader.setDataSource(path)
                                    ready = (reader.extractMetadata(android.media.MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0) > 0
                                } catch (_: RuntimeException) {
                                } finally {
                                    reader.release()
                                }
                                if (ready) break
                                Thread.sleep(100)
                            }
                            if (ready) {
                                android.media.MediaScannerConnection.scanFile(applicationContext, arrayOf(path), arrayOf("video/mp4"), null)
                            }
                            runOnUiThread {
                                if (ready) result.success(null)
                                else result.error("invalid_recording", "The recording contains no playable video.", null)
                            }
                        }.start()
                    }
                }
                "moviesDirectory" -> result.success(android.os.Environment.getExternalStoragePublicDirectory(android.os.Environment.DIRECTORY_MOVIES).absolutePath)
                "concurrentCameraPair" -> {
                    val cameras = getSystemService(android.hardware.camera2.CameraManager::class.java)
                    val pair = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        cameras.concurrentCameraIds.firstNotNullOfOrNull { ids ->
                            val facing = ids.associateBy { id ->
                                cameras.getCameraCharacteristics(id)[android.hardware.camera2.CameraCharacteristics.LENS_FACING]
                            }
                            val rear = facing[android.hardware.camera2.CameraCharacteristics.LENS_FACING_BACK]
                            val front = facing[android.hardware.camera2.CameraCharacteristics.LENS_FACING_FRONT]
                            if (rear != null && front != null) listOf(rear, front) else null
                        }
                    } else null
                    result.success(pair)
                }
                "getSoundDirection" -> result.success(AudioCaptureService.soundDirection)
                "getDeviceName" -> result.success(resolveDeviceName())
                else -> result.notImplemented()
            }
        }
    }

    private fun setupAudioChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, audioChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> handleAudioStart(call, result)
                "stop" -> {
                    stopAudioCaptureService()
                    result.success(null)
                }
                "hasPermission" -> result.success(checkAudioPermission())
                "requestPermission" -> {
                    if (checkAudioPermission()) {
                        result.success(true)
                    } else if (pendingAudioPermission != null) {
                        result.error("permission_pending", "Microphone permission is already requested", null)
                    } else {
                        pendingAudioPermission = result
                        requestAudioPermission()
                    }
                }
                "isRunning" -> result.success(audioCaptureService?.isCapturing() == true)
                else -> result.notImplemented()
            }
        }
    }

    private fun setupAudioEventsChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        EventChannel(messenger, audioEvents).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                Log.i(audioLogTag, "Audio event channel onListen: sink=${events != null}")
                audioEventSink = events
                audioCaptureService?.onAudioData = { bytes ->
                    audioEventSink?.success(bytes)
                }
            }
            override fun onCancel(arguments: Any?) {
                Log.i(audioLogTag, "Audio event channel onCancel")
                audioEventSink = null
            }
        })
    }

    private fun setupListenerChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, listenerChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val monitorName = call.argument<String>("monitorName") ?: "Monitor"
                    ensureNotificationPermission()
                    startListenerService(monitorName)
                    result.success(null)
                }
                "stop" -> {
                    stopListenerService()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun setupAudioPlaybackChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, audioPlaybackChannel).setMethodCallHandler { call, result ->
            val outputId = call.argument<String>("outputId")
            when (call.method) {
                "start" -> {
                    val output = audioOutputs.getOrPut(outputId) { AudioPlaybackService() }
                    val started = output.start()
                    if (!started) audioOutputs.remove(outputId)?.stop()
                    result.success(started)
                }
                "stop" -> {
                    audioOutputs.remove(outputId)?.stop()
                    result.success(null)
                }
                "write" -> {
                    val data = call.argument<ByteArray>("data")
                    if (data != null) {
                        audioOutputs[outputId]?.write(data)
                        result.success(null)
                    } else {
                        result.error("invalid_args", "Missing audio data", null)
                    }
                }
                "setVolume" -> {
                    val volume = call.argument<Double>("volume") ?: 1.0
                    audioOutputs[outputId]?.setVolume(volume.toFloat())
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun setupMonitorServerChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        MethodChannel(messenger, monitorServerChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> handleMonitorServerStart(call, result)
                "stop" -> {
                    stopMonitorService()
                    result.success(null)
                }
                "addTrustedPeer" -> {
                    val peerJson = call.argument<String>("peerJson")
                    if (peerJson != null) {
                        monitorService?.addTrustedPeer(peerJson)
                        result.success(null)
                    } else {
                        result.error("invalid_args", "Missing peerJson", null)
                    }
                }
                "removeTrustedPeer" -> {
                    val fingerprint = call.argument<String>("fingerprint")
                    if (fingerprint != null) {
                        monitorService?.removeTrustedPeer(fingerprint)
                        result.success(null)
                    } else {
                        result.error("invalid_args", "Missing fingerprint", null)
                    }
                }
                "broadcast" -> {
                    val messageJson = call.argument<String>("messageJson")
                    if (messageJson != null) {
                        monitorService?.broadcast(messageJson)
                        result.success(null)
                    } else {
                        result.error("invalid_args", "Missing messageJson", null)
                    }
                }
                "sendTo" -> {
                    val connectionId = call.argument<String>("connectionId")
                    val messageJson = call.argument<String>("messageJson")
                    if (connectionId != null && messageJson != null) {
                        monitorService?.sendTo(connectionId, messageJson)
                        result.success(null)
                    } else {
                        result.error("invalid_args", "Missing connectionId or messageJson", null)
                    }
                }
                "respondHttp" -> {
                    val requestId = call.argument<String>("requestId")
                    val statusCode = call.argument<Int>("statusCode") ?: 200
                    val bodyJson = call.argument<String>("bodyJson")
                    if (requestId != null) {
                        monitorService?.respondHttp(requestId, statusCode, bodyJson)
                        result.success(null)
                    } else {
                        result.error("invalid_args", "Missing requestId", null)
                    }
                }
                "isRunning" -> result.success(monitorService?.isRunning() == true)
                "getPort" -> result.success(monitorService?.getPort())
                else -> result.notImplemented()
            }
        }
    }

    private fun setupMonitorEventsChannel(messenger: io.flutter.plugin.common.BinaryMessenger) {
        EventChannel(messenger, monitorEventsChannel).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                monitorEventSink = events
                if (monitorServiceBound) {
                    setupMonitorServiceCallbacks()
                }
            }
            override fun onCancel(arguments: Any?) {
                monitorEventSink = null
            }
        })
    }

    // -----------------------------------------------------------------------------
    // Handler methods
    // -----------------------------------------------------------------------------

    private fun handleAudioStart(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        if (!checkAudioPermission()) {
            requestAudioPermission()
            result.error("permission_denied", "RECORD_AUDIO permission required", null)
            return
        }
        ensureNotificationPermission()

        val args = call.arguments as? Map<*, *>
        if (args != null && args.containsKey(AudioCaptureService.EXTRA_REMOTE_DEVICE_ID)) {
            pendingMdnsParams = args
        }

        try {
            startAudioCaptureService(args?.get(AudioCaptureService.EXTRA_SOUND_DIRECTION) == true)
            result.success(null)
        } catch (e: android.app.ForegroundServiceStartNotAllowedException) {
            result.error(
                "foreground_service_not_allowed",
                "Cannot start while app is in background.",
                e.message
            )
        } catch (e: Exception) {
            result.error("service_start_failed", e.message, null)
        }
    }

    private fun handleMonitorServerStart(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        val port = call.argument<Int>("port") ?: 48080
        val identityJson = call.argument<String>("identityJson")
        val trustedPeersJson = call.argument<String>("trustedPeersJson") ?: "[]"

        if (identityJson == null) {
            result.error("invalid_args", "Missing identityJson", null)
            return
        }

        ensureNotificationPermission()

        try {
            startMonitorService(port, identityJson, trustedPeersJson)
            result.success(null)
        } catch (e: android.app.ForegroundServiceStartNotAllowedException) {
            result.error(
                "foreground_service_not_allowed",
                "Cannot start while app is in background.",
                e.message
            )
        } catch (e: Exception) {
            result.error("service_start_failed", e.message, null)
        }
    }

    // -----------------------------------------------------------------------------
    // Monitor service callbacks
    // -----------------------------------------------------------------------------

    private fun setupMonitorServiceCallbacks() {
        val handler = Handler(Looper.getMainLooper())

        monitorService?.onServerStarted = { port ->
            handler.post {
                monitorEventSink?.success(mapOf("event" to "serverStarted", "port" to port))
            }
        }

        monitorService?.onServerError = { error ->
            handler.post {
                monitorEventSink?.success(mapOf("event" to "serverError", "error" to error))
            }
        }

        monitorService?.onClientConnected = { connectionId, fingerprint, remoteAddress ->
            handler.post {
                monitorEventSink?.success(mapOf(
                    "event" to "clientConnected",
                    "connectionId" to connectionId,
                    "fingerprint" to fingerprint,
                    "remoteAddress" to remoteAddress
                ))
            }
        }

        monitorService?.onClientDisconnected = { connectionId, reason ->
            handler.post {
                monitorEventSink?.success(mapOf(
                    "event" to "clientDisconnected",
                    "connectionId" to connectionId,
                    "reason" to reason
                ))
            }
        }

        monitorService?.onWsMessage = { connectionId, messageJson ->
            handler.post {
                monitorEventSink?.success(mapOf(
                    "event" to "wsMessage",
                    "connectionId" to connectionId,
                    "message" to messageJson
                ))
            }
        }

        monitorService?.onHttpRequest = { requestId, method, path, fingerprint, bodyJson ->
            handler.post {
                monitorEventSink?.success(mapOf(
                    "event" to "httpRequest",
                    "requestId" to requestId,
                    "method" to method,
                    "path" to path,
                    "fingerprint" to fingerprint,
                    "body" to bodyJson
                ))
            }
        }
    }

    // -----------------------------------------------------------------------------
    // Service lifecycle methods
    // -----------------------------------------------------------------------------

    private fun bindAudioService() {
        val intent = Intent(this, AudioCaptureService::class.java)
        bindService(intent, audioServiceConnection, Context.BIND_AUTO_CREATE)
    }

    private fun startAudioCaptureService(soundDirectionEnabled: Boolean) {
        Log.i(audioLogTag, "Starting audio capture foreground service")
        val intent = buildMdnsIntent(AudioCaptureService.ACTION_START)
        intent.putExtra(AudioCaptureService.EXTRA_SOUND_DIRECTION, soundDirectionEnabled)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    private fun stopAudioCaptureService() {
        Log.i(audioLogTag, "Stopping audio capture service")
        val intent = Intent(this, AudioCaptureService::class.java).apply {
            action = AudioCaptureService.ACTION_STOP_AUDIO
        }
        startService(intent)
    }

    private enum class AdvertiseStartResult { STARTED, DEFERRED, FAILED }

    private fun startAdvertiseService(): AdvertiseStartResult {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
            pendingAdvertiseStart = true
            return AdvertiseStartResult.DEFERRED
        }

        val intent = buildMdnsIntent(AudioCaptureService.ACTION_ADVERTISE_ONLY)
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            pendingAdvertiseStart = false
            AdvertiseStartResult.STARTED
        } catch (e: android.app.ForegroundServiceStartNotAllowedException) {
            pendingAdvertiseStart = true
            AdvertiseStartResult.DEFERRED
        } catch (e: Exception) {
            pendingAdvertiseStart = false
            AdvertiseStartResult.FAILED
        }
    }

    private fun startMonitorService(port: Int, identityJson: String, trustedPeersJson: String) {
        Log.i(monitorLogTag, "Starting monitor service on port $port")
        val intent = Intent(this, MonitorService::class.java).apply {
            action = MonitorService.ACTION_START
            putExtra(MonitorService.EXTRA_PORT, port)
            putExtra(MonitorService.EXTRA_IDENTITY_JSON, identityJson)
            putExtra(MonitorService.EXTRA_TRUSTED_PEERS_JSON, trustedPeersJson)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
        bindMonitorService()
    }

    private fun stopMonitorService() {
        Log.i(monitorLogTag, "Stopping monitor service")
        val intent = Intent(this, MonitorService::class.java).apply {
            action = MonitorService.ACTION_STOP
        }
        startService(intent)
        unbindMonitorService()
    }

    private fun bindMonitorService() {
        if (!monitorServiceBound) {
            val intent = Intent(this, MonitorService::class.java)
            bindService(intent, monitorServiceConnection, Context.BIND_AUTO_CREATE)
        }
    }

    private fun unbindMonitorService() {
        if (monitorServiceBound) {
            unbindService(monitorServiceConnection)
            monitorServiceBound = false
            monitorService = null
        }
    }

    private fun startListenerService(monitorName: String) {
        Log.i(listenerLogTag, "Starting listener service for: $monitorName")
        val intent = Intent(this, ListenerService::class.java).apply {
            action = ListenerService.ACTION_START
            putExtra("monitorName", monitorName)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(intent)
        } else {
            startService(intent)
        }
    }

    private fun stopListenerService() {
        Log.i(listenerLogTag, "Stopping listener service")
        val intent = Intent(this, ListenerService::class.java).apply {
            action = ListenerService.ACTION_STOP
        }
        startService(intent)
    }

    private fun stopMdns() {
        pendingMdnsParams = null
        pendingAdvertiseStart = false
        val intent = Intent(this, AudioCaptureService::class.java).apply {
            action = AudioCaptureService.ACTION_STOP_ADVERTISING
        }
        startService(intent)
    }

    // -----------------------------------------------------------------------------
    // Helper methods
    // -----------------------------------------------------------------------------

    private fun buildMdnsIntent(action: String): Intent {
        return Intent(this, AudioCaptureService::class.java).apply {
            this.action = action
            pendingMdnsParams?.let { params ->
                putExtra(AudioCaptureService.EXTRA_REMOTE_DEVICE_ID, params["remoteDeviceId"]?.toString())
                putExtra(AudioCaptureService.EXTRA_MONITOR_NAME, params["monitorName"]?.toString() ?: "Monitor")
                putExtra(AudioCaptureService.EXTRA_MONITOR_CERT_FINGERPRINT, params["certFingerprint"]?.toString() ?: "")
                putExtra(AudioCaptureService.EXTRA_CONTROL_PORT, (params["controlPort"] as? Int) ?: 48080)
                putExtra(AudioCaptureService.EXTRA_PAIRING_PORT, (params["pairingPort"] as? Int) ?: 48081)
                putExtra(AudioCaptureService.EXTRA_VERSION, (params["version"] as? Int) ?: 1)
            }
        }
    }

    private fun resolveDeviceName(): String {
        val resolver = applicationContext.contentResolver
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N_MR1) {
            val globalName = Settings.Global.getString(resolver, Settings.Global.DEVICE_NAME)
            if (!globalName.isNullOrBlank()) {
                return globalName.trim()
            }
        }

        val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        if (manufacturer.isNotEmpty() && model.isNotEmpty()) {
            val combined = if (model.startsWith(manufacturer, ignoreCase = true)) {
                model
            } else {
                manufacturer.replaceFirstChar { it.uppercase() } + " " + model
            }
            if (combined.isNotBlank()) return combined.trim()
        } else if (model.isNotEmpty()) {
            return model
        } else if (manufacturer.isNotEmpty()) {
            return manufacturer.replaceFirstChar { it.uppercase() }
        }

        return Build.DEVICE?.trim()?.takeIf { it.isNotEmpty() } ?: "Android device"
    }

    // -----------------------------------------------------------------------------
    // Permission handling
    // -----------------------------------------------------------------------------

    private fun checkAudioPermission(): Boolean {
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun requestAudioPermission() {
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.RECORD_AUDIO),
            RECORD_AUDIO_PERMISSION_CODE
        )
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == RECORD_AUDIO_PERMISSION_CODE) {
            pendingAudioPermission?.success(checkAudioPermission())
            pendingAudioPermission = null
        }
    }

    private fun ensureNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.POST_NOTIFICATIONS
                ) != PackageManager.PERMISSION_GRANTED) {
                ActivityCompat.requestPermissions(
                    this,
                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                    POST_NOTIFICATIONS_PERMISSION_CODE
                )
            }
        }
    }

    // -----------------------------------------------------------------------------
    // Activity lifecycle
    // -----------------------------------------------------------------------------

    override fun onResume() {
        super.onResume()
        monitorService?.refreshCameraPermission()
        audioCaptureService?.retryCaptureWhileVisible()
        if (pendingAdvertiseStart) {
            pendingAdvertiseStart = false
            // Let Flutter handle restart based on monitoring state
        }
    }

    override fun onDestroy() {
        liveCaptions?.dispose()
        liveCaptions = null
        cameraLight.clear()
        audioOutputs.values.forEach { it.stop() }
        audioOutputs.clear()

        if (audioServiceBound) {
            unbindService(audioServiceConnection)
            audioServiceBound = false
        }

        if (monitorServiceBound) {
            unbindService(monitorServiceConnection)
            monitorServiceBound = false
        }

        mdnsDiscoveryManager?.stopDiscovery()
        journalWorker.execute { journalClassifier.close(); identityEncoder.close() }
        journalWorker.shutdown()
        super.onDestroy()
    }
}
