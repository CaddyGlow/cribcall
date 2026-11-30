/// Control Client Controller for Listener side.
///
/// Manages WebSocket connection to monitor, handles noise events,
/// and coordinates WebRTC streaming.
library;

import '../domain/sound_trigger.dart';
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import '../storage/detection_zones.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../background/background_service.dart';
import '../domain/models.dart';
import '../domain/noise_subscription.dart';
import '../fcm/fcm_service.dart';
import '../identity/device_identity.dart';
import '../state/app_state.dart';
import '../state/connected_monitor_settings.dart';
import '../util/format_utils.dart';
import '../utils/logger.dart';
import '../webhook/webhook_server.dart';
import 'control_client.dart' as client;
import 'control_connection.dart';
import 'control_messages.dart';

const _log = Logger('client_ctrl');

// -----------------------------------------------------------------------------
// State Types
// -----------------------------------------------------------------------------

enum ControlClientStatus { idle, connecting, connected, error }

class ControlClientState {
  const ControlClientState._({
    required this.status,
    this.remoteDeviceId,
    this.monitorName,
    this.connectionId,
    this.peerFingerprint,
    this.error,
    this.monitorSettings,
  });

  const ControlClientState.idle() : this._(status: ControlClientStatus.idle);

  const ControlClientState.connecting({
    required String remoteDeviceId,
    required String monitorName,
    required String peerFingerprint,
  }) : this._(
         status: ControlClientStatus.connecting,
         remoteDeviceId: remoteDeviceId,
         monitorName: monitorName,
         peerFingerprint: peerFingerprint,
       );

  const ControlClientState.connected({
    required String remoteDeviceId,
    required String monitorName,
    required String connectionId,
    required String peerFingerprint,
    MonitorSettingsMessage? monitorSettings,
  }) : this._(
         status: ControlClientStatus.connected,
         remoteDeviceId: remoteDeviceId,
         monitorName: monitorName,
         connectionId: connectionId,
         monitorSettings: monitorSettings,
         peerFingerprint: peerFingerprint,
       );

  const ControlClientState.error({
    required String remoteDeviceId,
    required String monitorName,
    required String error,
  }) : this._(
         status: ControlClientStatus.error,
         remoteDeviceId: remoteDeviceId,
         monitorName: monitorName,
         error: error,
       );

  final ControlClientStatus status;
  final String? remoteDeviceId;
  final String? monitorName;
  final String? connectionId;
  final String? peerFingerprint;
  final String? error;
  final MonitorSettingsMessage? monitorSettings;
}

// -----------------------------------------------------------------------------
// Controller
// -----------------------------------------------------------------------------

class ControlClientController extends Notifier<ControlClientState> {
  client.ControlClient? _client;

  Future<void> setMicrophoneGain(String monitorId, int percent) async {
    if (_disposed ||
        state.status != ControlClientStatus.connected ||
        state.remoteDeviceId != monitorId ||
        state.monitorSettings?.canSetMicrophoneGain != true) {
      throw StateError('Microphone gain is unavailable for this monitor');
    }
    RangeError.checkValueInInterval(percent, 0, 200, 'percent');
    final request = SetMicrophoneGain(_uuid.v4(), percent);
    final reply = await _request<MicrophoneGainResult>(
      request,
      (message) => message.requestId == request.requestId,
    );
    if (reply.error != null) throw StateError('Monitor rejected the gain update');
  }
  Future<T> _request<T extends ControlMessage>(
    ControlMessage request,
    bool Function(T) matches,
  ) async {
    final connection = _connection;
    if (connection == null) throw StateError('Monitor disconnected');
    final result = Completer<T>();
    final sub = connection.messages.listen(
      (message) {
        if (!result.isCompleted && message is T && matches(message))
          result.complete(message);
      },
      onDone: () {
        if (!result.isCompleted)
          result.completeError(StateError('Monitor disconnected'));
      },
      onError: (Object error) {
        if (!result.isCompleted) result.completeError(error);
      },
    );
    try {
      late T response;
      await Future.wait<void>([
        result.future.timeout(const Duration(seconds: 15)).then((value) {
          response = value;
        }),
        connection.send(request),
      ], eagerError: true);
      return response;
    } finally {
      await sub.cancel();
    }
  }

  Future<({Rect? rect, String? personId, bool enabled})> cameraZone(
    String camera, {
    bool save = false,
    bool disable = false,
    Rect? zone,
    String? personId,
  }) async {
    final request = CameraZoneMessage(
      _uuid.v4(),
      camera,
      disable
          ? 'disable'
          : save
          ? 'set'
          : 'get',
      encodeZone(zone),
      personId: personId,
    );
    final reply = await _request<CameraZoneMessage>(
      request,
      (m) => m.requestId == request.requestId && m.camera == camera,
    );
    if (reply.operation != 'result')
      throw StateError('Camera zone unavailable');
    return (
      rect: decodeZone(reply.edges),
      personId: reply.personId,
      enabled: reply.enabled ?? false,
    );
  }

  Future<List<Map<String, dynamic>>> people({
    String? kind,
    String name = '',
    String? personId,
    String? audioId,
    String? eventId,
    String? clipId,
    int index = 0,
    Offset? point,
    String? operation,
    String? target,
    double start = 0,
    double end = 1,
  }) async {
    final request = DetectionCommand(
      _uuid.v4(),
      operation ?? (kind == null ? 'list' : 'enroll'),
      {
        'eventId': eventId,
        'clipId': clipId,
        'index': index,
        'x': point?.dx,
        'y': point?.dy,
        'target': target,
        'kind': kind,
        'name': name,
        'personId': personId,
        'audioId': audioId,
        'start': start,
        'end': end,
      },
    );
    final reply = await _request<DetectionCommand>(
      request,
      (m) => m.requestId == request.requestId,
    );
    if (reply.operation != 'result')
      throw StateError(reply.fields['reason'] as String? ?? 'Could not access the requested sample or profile.');
    if (operation == 'captureFaces') return (reply.fields['choices'] as List).cast<Map<String,dynamic>>();
    final profiles = (reply.fields['profiles'] as List)
        .cast<Map<String, dynamic>>()
        .toList();
    final indexSaved = profiles.indexWhere(
      (p) => p['id'] == reply.fields['savedId'],
    );
    if (indexSaved >= 0) profiles.add(profiles.removeAt(indexSaved));
    return profiles;
  }

  Future<Set<String>> soundRules([Set<String>? selected]) async {
    final request = DetectionCommand(
      _uuid.v4(),
      selected == null ? 'sounds' : 'setSounds',
      {'selected': selected?.toList()},
    );
    final reply = await _request<DetectionCommand>(
      request,
      (m) => m.requestId == request.requestId,
    );
    return (reply.fields['selected'] as List).cast<String>().toSet();
  }

  Future<Uint8List> journalImage({
    String? clipId,
    int index = 0,
    String? camera,
  }) async {
    final request = DetectionCommand(
      _uuid.v4(),
      camera == null ? 'frame' : 'preview',
      {'id': clipId, 'index': index, 'camera': camera},
    );
    final reply = await _request<DetectionCommand>(
      request,
      (m) => m.requestId == request.requestId,
    );
    return base64Decode(reply.fields['data'] as String);
  }

  Future<Uint8List> loadExcerpt(String audioId) async {
    final request = JournalAudio(_uuid.v4(), audioId);
    final response = await _request<JournalAudio>(
      request,
      (m) => m.reply && m.requestId == request.requestId,
    );
    if (response.pcm == null) throw StateError('Excerpt unavailable');
    return base64Decode(response.pcm!);
  }

  Future<List<Map<String,dynamic>>> faceOverlay(String sessionId,String trackId) async {
    final request = DetectionCommand(_uuid.v4(),'faceOverlay',{'sessionId':sessionId,'trackId':trackId});
    final reply = await _request<DetectionCommand>(request,(m)=>m.requestId==request.requestId);
    return (reply.fields['boxes'] as List? ?? []).cast<Map<String,dynamic>>();
  }

  Future<Map<String, dynamic>> cameraResolution(
    String sessionId,
    String trackId,
    String? cameraId,
    String? mode,
  ) async {
    final request = DetectionCommand(_uuid.v4(), 'cameraResolution', {
      'sessionId': sessionId,
      'trackId': trackId,
      if (cameraId != null) 'cameraId': cameraId,
      if (mode != null) 'mode': mode,
    });
    final reply = await _request<DetectionCommand>(
      request,
      (m) => m.requestId == request.requestId,
    );
    if (reply.operation != 'result')
      throw StateError(
        reply.fields['reason'] as String? ?? 'Resolution unavailable',
      );
    return reply.fields;
  }

  Future<Map<String,dynamic>> cameraLight(String sessionId,String trackId,int? level) async {
    final request = DetectionCommand(_uuid.v4(),'cameraLight',{'sessionId':sessionId,'trackId':trackId,'level':level});
    final reply = await _request<DetectionCommand>(request,(m)=>m.requestId==request.requestId);
    if(reply.operation!='result' || reply.fields['max'] is! int) throw StateError(reply.fields['reason'] as String? ?? 'Camera lighting unavailable.');
    return reply.fields;
  }

  Future<Map<String,dynamic>> monitorStatus({bool? motion,String? room}) async {
    final request=DetectionCommand(_uuid.v4(),'monitorStatus',{if(motion!=null)'motion':motion,if(room!=null)'room':room});
    final reply=await _request<DetectionCommand>(request,(m)=>m.requestId==request.requestId);
    if(reply.operation!='result' || reply.fields['motion'] is! bool) throw StateError('Monitor status unavailable. Update the Android monitor.');
    return reply.fields;
  }

  Future<String> recordCamera(String sessionId,String trackId,bool start) async {
    final request = DetectionCommand(_uuid.v4(),'recordCamera',{'sessionId':sessionId,'trackId':trackId,'start':start});
    final reply = await _request<DetectionCommand>(request,(m)=>m.requestId==request.requestId);
    if(reply.operation!='result') throw StateError(reply.fields['reason'] as String? ?? 'Recording unavailable.');
    return reply.fields['path'] as String;
  }

  Future<List<Map<String,dynamic>>> recentWallEvents() async {
    final request = JournalRequest(_uuid.v4(),null);
    final reply = await _request<JournalResult>(request,(m)=>m.requestId==request.requestId);
    return reply.entries ?? (throw StateError('Journal unavailable'));
  }

  Future<List<Map<String, dynamic>>> loadJournal() async {
    final connection = _connection;
    final entries = <Map<String, dynamic>>[];
    while (identical(connection, _connection)) {
      final request = JournalRequest(
        _uuid.v4(),
        entries.lastOrNull?['id'] as String?,
      );
      final reply = await _request<JournalResult>(
        request,
        (m) => m.requestId == request.requestId,
      );
      final page = reply.entries;
      if (page == null) throw StateError('Monitor could not read its journal');
      entries.addAll(page);
      if (page.length < 30 || entries.length >= 1000) return entries;
    }
    throw StateError('Monitor disconnected');
  }

  ControlConnection? _connection;
  StreamSubscription<ControlMessage>? _messageSub;
  ListenerServiceManager? _listenerService;
  final _uuid = const Uuid();
  bool _disposed = false;
  String? _currentHost;
  int? _currentPort;
  String? _expectedFingerprint;
  String? _activeSubscriptionId;
  DateTime? _activeSubscriptionExpiry;
  String? _lastSubscribedToken;
  Timer? _leaseRenewTimer;
  String? _listenerDeviceId;

  // Webhook server for Linux (receives noise events via HTTP POST)
  WebhookServer? _webhookServer;
  StreamSubscription<WebhookNoiseEvent>? _webhookEventSub;
  String? _webhookUrl;

  /// Stream controller for noise events - UI can subscribe to receive alerts.
  final _noiseEventController = StreamController<NoiseEventData>.broadcast();

  /// Stream of noise events for UI to listen to.
  Stream<NoiseEventData> get noiseEvents => _noiseEventController.stream;

  /// Stream controller for WebRTC signaling messages.
  final _webrtcSignalingController =
      StreamController<ControlMessage>.broadcast();

  /// Stream of WebRTC signaling messages for UI/WebRTC layer.
  Stream<ControlMessage> get webrtcSignaling =>
      _webrtcSignalingController.stream;

  @override
  ControlClientState build() {
    _disposed = false;
    ref.onDispose(_shutdown);

    return const ControlClientState.idle();
  }

  /// Connect to a monitor's control server.
  Future<String?> connectToMonitor({
    required MdnsAdvertisement advertisement,
    required TrustedMonitor monitor,
    required DeviceIdentity identity,
  }) async {
    await disconnect();
    _disposed = false; // Reset after disconnect cleanup
    // Wire up FCM noise events to be processed through our handler
    FcmService.instance.onNoiseEvent = _handleFcmNoiseEvent;
    FcmService.instance.addTokenRefreshListener(_onTokenRefresh);

    _clearLeaseState();
    _listenerDeviceId = identity.deviceId;

    final hosts = monitor.connectionHosts(advertisement);
    if (hosts.isEmpty) {
      const error = 'Monitor is offline or missing IP address';
      state = ControlClientState.error(
        remoteDeviceId: monitor.remoteDeviceId,
        monitorName: monitor.monitorName,
        error: error,
      );
      return error;
    }

    _currentPort = advertisement.controlPort;
    _expectedFingerprint = monitor.certFingerprint;

    state = ControlClientState.connecting(
      remoteDeviceId: monitor.remoteDeviceId,
      monitorName: monitor.monitorName,
      peerFingerprint: monitor.certFingerprint,
    );

    _log(
      'Connecting to monitor=${monitor.remoteDeviceId} '
      'name=${monitor.monitorName} '
      'hosts=$hosts port=${advertisement.controlPort} '
      'expectedFp=${shortFingerprint(monitor.certFingerprint)}',
    );

    try {
      _client ??= client.ControlClient(identity: identity);

      _connection = await _client!.connect(
        host: hosts.first,
        alternateHosts: hosts.skip(1),
        port: advertisement.controlPort,
        expectedFingerprint: monitor.certFingerprint,
      );
      _currentHost = _connection!.remoteHost;

      _log(
        'Connected to monitor: connectionId=${_connection!.connectionId} '
        'peer=${shortFingerprint(_connection!.peerFingerprint)}',
      );

      // Listen for messages
      _messageSub = _connection!.messages.listen(
        _handleMessage,
        onError: (e) {
          _log('Connection error: $e');
          state = ControlClientState.error(
            remoteDeviceId: monitor.remoteDeviceId,
            monitorName: monitor.monitorName,
            error: '$e',
          );
        },
        onDone: () {
          _log('Connection closed');
          state = ControlClientState.error(
            remoteDeviceId: monitor.remoteDeviceId,
            monitorName: monitor.monitorName,
            error: 'Connection closed',
          );
        },
      );

      state = ControlClientState.connected(
        remoteDeviceId: monitor.remoteDeviceId,
        monitorName: monitor.monitorName,
        connectionId: _connection!.connectionId,
        peerFingerprint: _connection!.peerFingerprint,
      );
      // The initial server broadcast may arrive before our stream subscription.
      await requestMonitorSettings();

      // Persist connection for session restore
      ref
          .read(appSessionProvider.notifier)
          .setLastConnectedRemoteDeviceId(monitor.remoteDeviceId);

      // Start foreground service to keep connection alive
      _listenerService ??= createListenerServiceManager();
      await _listenerService!.startListening(monitorName: monitor.monitorName);

      // Start webhook server for Linux (must happen before subscribe)
      await _startWebhookServerIfNeeded(identity);

      // Send FCM token to monitor (if available)
      await _sendFcmTokenToMonitor(identity.deviceId);
      await _subscribeNoiseLease();

      return null; // Success
    } catch (e) {
      _log('Connection failed: $e');
      final error = '$e';
      state = ControlClientState.error(
        remoteDeviceId: monitor.remoteDeviceId,
        monitorName: monitor.monitorName,
        error: error,
      );
      return error;
    }
  }

  void _handleMessage(ControlMessage message) {
    _log('Received ${message.type.name}');

    switch (message) {
      case NoiseEventMessage(
        :final deviceId,
        :final timestamp,
        :final peakLevel,
      ):
        _handleNoiseEvent(deviceId, timestamp, peakLevel, message.label);

      // WebRTC signaling messages - forward to UI/WebRTC layer
      case StartStreamResponseMessage():
      case CameraSwitchedMessage():
      case WebRtcOfferMessage():
      case WebRtcAnswerMessage():
      case WebRtcIceMessage():
      case EndStreamMessage():
        _webrtcSignalingController.add(message);

      case PingMessage(:final timestamp):
        // Respond to ping with pong
        send(PongMessage(timestamp: timestamp));

      case MonitorSettingsMessage(
        :final threshold,
        :final minDurationMs,
        :final cooldownSeconds,
        :final audioInputGain,
        :final autoStreamType,
        :final autoStreamDurationSec,
      ):
        if (state.status != ControlClientStatus.connected || _disposed) return;
        final previous = state.monitorSettings;
        state = ControlClientState.connected(
          remoteDeviceId: state.remoteDeviceId!,
          monitorName: state.monitorName!,
          connectionId: state.connectionId!,
          peerFingerprint: state.peerFingerprint!,
          monitorSettings: message,
        );
        _handleMonitorSettings(
          threshold: threshold,
          minDurationMs: minDurationMs,
          cooldownSeconds: cooldownSeconds,
          audioInputGain: audioInputGain,
          autoStreamType: autoStreamType,
          autoStreamDurationSec: autoStreamDurationSec,
        );
        if (previous == null ||
            previous.supportsQuietThresholds != message.supportsQuietThresholds ||
            previous.threshold != threshold ||
            previous.cooldownSeconds != cooldownSeconds ||
            previous.autoStreamType != autoStreamType ||
            previous.autoStreamDurationSec != autoStreamDurationSec) {
          unawaited(_subscribeNoiseLease(force: true));
        }

      default:
        // Other message types handled as needed
        break;
    }
  }

  /// Handle incoming noise event with deduplication.
  void _handleNoiseEvent(
    String remoteDeviceId,
    int timestamp,
    int peakLevel,
    String? label,
  ) {
    _log(
      'Noise event: remoteDeviceId=$remoteDeviceId peakLevel=$peakLevel timestamp=$timestamp',
    );

    // Create event data for deduplication
    final event = NoiseEventData(
      remoteDeviceId: remoteDeviceId,
      monitorName: state.monitorName ?? 'Monitor',
      timestamp: timestamp,
      peakLevel: peakLevel,
      label: label,
    );

    // Check if already received via FCM
    _log('Checking dedup for event: ${event.eventId}');
    final dedup = ref.read(noiseEventDeduplicationProvider.notifier);
    final isNew = dedup.processEvent(event);
    _log('Dedup result: isNew=$isNew');
    if (!isNew) {
      _log('Duplicate noise event ignored (already received via FCM)');
      return;
    }

    _processNewNoiseEvent(event);
  }

  /// Handle noise event received via FCM (background/foreground).
  void _handleFcmNoiseEvent(NoiseEventData event) {
    _log(
      'FCM noise event: remoteDeviceId=${event.remoteDeviceId} peakLevel=${event.peakLevel}',
    );

    // Check if already received via WebSocket
    final dedup = ref.read(noiseEventDeduplicationProvider.notifier);
    if (!dedup.processEvent(event)) {
      _log('Duplicate noise event ignored (already received via WebSocket)');
      return;
    }

    _processNewNoiseEvent(event);
  }

  /// Process a new (non-duplicate) noise event.
  void _processNewNoiseEvent(NoiseEventData event) {
    _log('Processing noise event: ${event.eventId} disposed=$_disposed');

    if (_disposed) {
      _log('Noise event ignored: controller disposed');
      return;
    }

    // Record the noise event for this monitor
    ref
        .read(trustedMonitorsProvider.notifier)
        .recordNoiseEvent(
          remoteDeviceId: event.remoteDeviceId,
          timestampMs: event.timestamp,
        );

    // Emit to stream for UI listeners (guard against closed controller)
    _log('Emitting noise event to stream');
    _noiseEventController.add(event);


  }

  /// Handle monitor settings received via MONITOR_SETTINGS message.
  void _handleMonitorSettings({
    required int threshold,
    required int minDurationMs,
    required int cooldownSeconds,
    required int audioInputGain,
    required String autoStreamType,
    required int autoStreamDurationSec,
  }) {
    final remoteDeviceId = state.remoteDeviceId;
    if (remoteDeviceId == null) {
      _log('Cannot store monitor settings: no remoteDeviceId');
      return;
    }

    _log(
      'Received MONITOR_SETTINGS: threshold=$threshold '
      'cooldown=$cooldownSeconds autoStream=$autoStreamType '
      'gain=$audioInputGain',
    );

    AutoStreamType autoStreamTypeEnum;
    try {
      autoStreamTypeEnum = AutoStreamType.values.byName(autoStreamType);
    } catch (_) {
      _log('Invalid autoStreamType: $autoStreamType, defaulting to audio');
      autoStreamTypeEnum = AutoStreamType.audio;
    }

    // Store in ConnectedMonitorSettings
    ref
        .read(connectedMonitorSettingsProvider.notifier)
        .updateFromMonitor(
          monitorDeviceId: remoteDeviceId,
          threshold: threshold,
          cooldownSeconds: cooldownSeconds,
          autoStreamType: autoStreamTypeEnum,
          autoStreamDurationSec: autoStreamDurationSec,
          audioInputGain: audioInputGain,
        );

  }

  /// Request current settings from the connected monitor.
  Future<void> requestMonitorSettings() async {
    if (state.status != ControlClientStatus.connected) {
      _log('Cannot request monitor settings: not connected');
      return;
    }

    final message = GetMonitorSettingsMessage();
    _log('Requesting monitor settings');
    await send(message);
  }

  /// Send customized settings to the connected monitor.
  /// These override the monitor's defaults for this listener.
  Future<void> sendCustomizedSettings({
    int? threshold,
    int? cooldownSeconds,
    AutoStreamType? autoStreamType,
    int? autoStreamDurationSec,
  }) async {
    if (state.status != ControlClientStatus.connected) {
      _log('Cannot send customized settings: not connected');
      return;
    }

    final message = UpdateListenerSettingsMessage(
      threshold: threshold,
      cooldownSeconds: cooldownSeconds,
      autoStreamType: autoStreamType?.name,
      autoStreamDurationSec: autoStreamDurationSec,
    );

    _log(
      'Sending UPDATE_LISTENER_SETTINGS: threshold=$threshold '
      'cooldown=$cooldownSeconds autoStream=${autoStreamType?.name}',
    );
    await send(message);

    // Also refresh the HTTP subscription to keep it in sync
    unawaited(_subscribeNoiseLease(force: true));
  }

  void _onTokenRefresh(String token) {
    if (_disposed) return;
    _log('FCM token refreshed, renewing noise subscription');
    unawaited(_subscribeNoiseLease(force: true));
  }

  /// Start webhook server for Linux to receive noise events via HTTP POST.
  Future<void> _startWebhookServerIfNeeded(DeviceIdentity identity) async {
    if (!Platform.isLinux) {
      _log('Webhook server: skipped (not Linux)');
      return;
    }
    if (_webhookServer?.isRunning == true) {
      _log('Webhook server: already running');
      return;
    }

    _log('Starting webhook server for Linux listener...');

    // Get trusted monitors to allow their certificates
    final monitors = ref.read(trustedMonitorsProvider).asData?.value ?? [];
    _log('Webhook server: ${monitors.length} trusted monitors');

    try {
      _webhookServer = WebhookServer();
      await _webhookServer!.start(
        port: kWebhookDefaultPort,
        identity: identity,
        trustedMonitors: monitors,
      );

      // Subscribe to webhook events
      _webhookEventSub = _webhookServer!.events.listen(
        _handleWebhookNoiseEvent,
      );

      // Determine webhook URL from local IP (use monitor's IP as hint)
      final localIp = await _getLocalIpForMonitor(_currentHost);
      if (localIp != null) {
        _webhookUrl =
            'https://$localIp:${_webhookServer!.boundPort}/api/noise-event';
        _log('Webhook server ready: $_webhookUrl');
      } else {
        _log('Warning: Could not determine local IP for webhook URL');
      }
    } catch (e, stack) {
      _log('Failed to start webhook server: $e');
      _log('Stack: $stack');
      // Don't fail connection - fall back to ws-only mode
      _webhookServer = null;
      _webhookUrl = null;
    }
  }

  /// Get local IP address that can reach the monitor.
  Future<String?> _getLocalIpForMonitor(String? monitorHost) async {
    if (monitorHost == null) return null;

    try {
      // Connect to monitor to determine which interface we're using
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      try {
        // Parse the monitor host address
        final addresses = await InternetAddress.lookup(monitorHost);
        if (addresses.isEmpty) return null;

        // Connect to determine local address (doesn't actually send anything)
        socket.send([], addresses.first, 9999);

        // Get local address
        final localAddress = socket.address.address;
        if (localAddress != '0.0.0.0') {
          return localAddress;
        }
      } finally {
        socket.close();
      }

      // Fallback: enumerate network interfaces
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback) {
            return addr.address;
          }
        }
      }
    } catch (e) {
      _log('Failed to determine local IP: $e');
    }
    return null;
  }

  /// Handle noise event received via webhook.
  void _handleWebhookNoiseEvent(WebhookNoiseEvent event) {
    _log(
      'Webhook noise event: remoteDeviceId=${event.remoteDeviceId} '
      'peakLevel=${event.peakLevel}',
    );

    final noiseEvent = NoiseEventData(
      remoteDeviceId: event.remoteDeviceId,
      monitorName: event.monitorName,
      timestamp: event.timestamp,
      peakLevel: event.peakLevel,
    );

    // Check for duplicates (may also arrive via WebSocket)
    final dedup = ref.read(noiseEventDeduplicationProvider.notifier);
    if (!dedup.processEvent(noiseEvent)) {
      _log('Duplicate noise event ignored (already received via WebSocket)');
      return;
    }

    _processNewNoiseEvent(noiseEvent);
  }

  Future<void> _stopWebhookServer() async {
    _webhookEventSub?.cancel();
    _webhookEventSub = null;
    await _webhookServer?.stop();
    _webhookServer = null;
    _webhookUrl = null;
  }

  Future<void> _leaseUpdates = Future.value();

  Future<void> _subscribeNoiseLease({bool force = false}) {
    final update = _leaseUpdates.then((_) => _applyNoiseLease(force: force));
    _leaseUpdates = update.catchError((Object e) { _log('Lease update failed: $e'); });
    return update;
  }

  Future<void> _applyNoiseLease({required bool force}) async {
    if (_disposed || state.status != ControlClientStatus.connected) return;
    if (_currentHost == null ||
        _currentPort == null ||
        _expectedFingerprint == null) {
      _log('Noise subscribe skipped: missing monitor address');
      return;
    }
    if (_client == null) {
      _log('Noise subscribe skipped: client not initialized');
      return;
    }

    final platform = _platformLabel();
    final useWebhook = Platform.isLinux && _webhookUrl != null;
    _log(
      'Noise subscribe: platform=$platform isLinux=${Platform.isLinux} '
      'webhookUrl=$_webhookUrl useWebhook=$useWebhook',
    );

    // For webhook, check URL; for FCM, check token
    String? token;
    if (!useWebhook) {
      token = _resolveNoiseToken();
      if (token == null || token.isEmpty) {
        _log('Noise subscribe skipped: no push token');
        return;
      }
    }

    final cacheKey = useWebhook ? _webhookUrl : token;
    final now = DateTime.now().toUtc();
    if (!force &&
        _activeSubscriptionExpiry != null &&
        _activeSubscriptionExpiry!.isAfter(
          now.add(const Duration(minutes: 5)),
        ) &&
        _lastSubscribedToken == cacheKey) {
      _log('Noise subscription still valid, skipping renew');
      return;
    }

    try {
      // Get effective settings from ConnectedMonitorSettings
      // These include monitor's base settings with listener's customizations
      final connectedDeviceId = state.remoteDeviceId;
      SoundTrigger? soundTrigger;
      int effectiveThreshold = MonitorSettings.defaults.noise.threshold;
      int effectiveCooldown = MonitorSettings.defaults.noise.cooldownSeconds;
      AutoStreamType effectiveAutoStreamType =
          MonitorSettings.defaults.autoStreamType;
      int effectiveAutoStreamDuration =
          MonitorSettings.defaults.autoStreamDurationSec;

      if (connectedDeviceId != null) {
        await ref.read(connectedMonitorSettingsProvider.future);
        final settingsController = ref.read(
          connectedMonitorSettingsProvider.notifier,
        );
        final monitorSettings = settingsController.getOrDefault(
          connectedDeviceId,
        );
        effectiveThreshold = monitorSettings.effectiveThreshold.clamp(10, 100);
        if (state.monitorSettings?.supportsQuietThresholds == true) {
          soundTrigger = monitorSettings.soundTrigger ??
              SoundTrigger(manualDb: -60 + 0.6 * effectiveThreshold);
        }
        effectiveCooldown = monitorSettings.effectiveCooldownSeconds;
        effectiveAutoStreamType = monitorSettings.effectiveAutoStreamType;
        effectiveAutoStreamDuration =
            monitorSettings.effectiveAutoStreamDurationSec;
      }

      final response = await _client!.subscribeNoise(
        host: _currentHost!,
        port: _currentPort!,
        expectedFingerprint: _expectedFingerprint!,
        notificationType: useWebhook ? 'webhook' : null,
        fcmToken: useWebhook ? null : token,
        webhookUrl: useWebhook ? _webhookUrl : null,
        platform: platform,
        leaseSeconds: null,
        soundTrigger: soundTrigger,
        threshold: effectiveThreshold,
        cooldownSeconds: effectiveCooldown,
        autoStreamType: effectiveAutoStreamType.name,
        autoStreamDurationSec: effectiveAutoStreamDuration,
      );
      _activeSubscriptionId = response.subscriptionId;
      _activeSubscriptionExpiry = response.expiresAt;
      _lastSubscribedToken = cacheKey;
      _scheduleLeaseRenewal(response.expiresAt);
      _log(
        'Noise subscription updated: subId=${response.subscriptionId} '
        'expiresAt=${response.expiresAt.toIso8601String()} '
        'lease=${response.acceptedLeaseSeconds}s '
        'threshold=$effectiveThreshold cooldown=$effectiveCooldown '
        'autoStream=${effectiveAutoStreamType.name} '
        'delivery=${useWebhook ? 'webhook' : (isWebsocketOnlyNoiseToken(token ?? '') ? 'ws-only' : 'fcm')}',
      );
    } catch (e) {
      _log('Noise subscribe failed: $e');
    }
  }

  Future<void> _unsubscribeNoiseLease() async {
    if (_currentHost == null ||
        _currentPort == null ||
        _expectedFingerprint == null) {
      return;
    }
    if (_client == null) return;
    final subId = _activeSubscriptionId;
    final token = _lastSubscribedToken;
    if (subId == null && token == null) return;
    try {
      await _client!.unsubscribeNoise(
        host: _currentHost!,
        port: _currentPort!,
        expectedFingerprint: _expectedFingerprint!,
        fcmToken: subId == null ? token : null,
        subscriptionId: subId,
      );
      _log('Noise subscription cleared');
    } catch (e) {
      _log('Noise unsubscribe failed (ignored): $e');
    }
  }

  void _scheduleLeaseRenewal(DateTime expiresAt) {
    _leaseRenewTimer?.cancel();
    final now = DateTime.now().toUtc();
    final remaining = expiresAt.difference(now);
    var renewSeconds = remaining.inSeconds ~/ 2;
    if (renewSeconds < 1) renewSeconds = 1;
    if (renewSeconds > 86400) renewSeconds = 86400;
    final renewAfter = Duration(seconds: renewSeconds);
    _leaseRenewTimer = Timer(renewAfter, () {
      _log('Noise lease renewal timer fired');
      unawaited(_subscribeNoiseLease(force: true));
    });
  }

  void _clearLeaseState() {
    _activeSubscriptionExpiry = null;
    _activeSubscriptionId = null;
    _lastSubscribedToken = null;
    _leaseRenewTimer?.cancel();
    _leaseRenewTimer = null;
  }

  String? _resolveNoiseToken() {
    final fcmToken = FcmService.instance.currentToken;
    if (fcmToken != null && fcmToken.isNotEmpty) {
      return fcmToken;
    }

    if (Platform.isLinux || Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
      final deviceId =
          _listenerDeviceId ??
          ref.read(identityProvider).asData?.value.deviceId;
      if (deviceId != null && deviceId.isNotEmpty) {
        return websocketOnlyNoiseToken(deviceId);
      }
    }

    return null;
  }

  String _platformLabel() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  /// Request a WebRTC stream from the connected monitor.
  /// [mediaType] can be "audio" or "audio_video".
  Future<String> requestStream({String mediaType = 'audio', String? sessionId}) async {
    if (state.status != ControlClientStatus.connected) {
      throw StateError('Not connected to monitor');
    }

    sessionId ??= _uuid.v4();
    final message = StartStreamRequestMessage(
      sessionId: sessionId,
      mediaType: mediaType,
    );

    _log('Requesting stream: sessionId=$sessionId mediaType=$mediaType');
    await send(message);

    return sessionId;
  }

  /// End an active WebRTC stream session.
  Future<void> endStream(String sessionId) async {
    if (state.status != ControlClientStatus.connected) {
      _log('Cannot end stream: not connected');
      return;
    }

    final message = EndStreamMessage(sessionId: sessionId);
    _log('Ending stream: sessionId=$sessionId');
    await send(message);
  }

  /// Send WebRTC answer SDP to the monitor.
  Future<void> sendWebRtcAnswer({
    required String sessionId,
    required String sdp,
  }) async {
    if (state.status != ControlClientStatus.connected) {
      throw StateError('Not connected to monitor');
    }

    final message = WebRtcAnswerMessage(sessionId: sessionId, sdp: sdp);
    _log('Sending WebRTC answer: sessionId=$sessionId');
    await send(message);
  }

  /// Send WebRTC ICE candidate to the monitor.
  Future<void> sendWebRtcIce({
    required String sessionId,
    required Map<String, dynamic> candidate,
  }) async {
    if (state.status != ControlClientStatus.connected) {
      throw StateError('Not connected to monitor');
    }

    final message = WebRtcIceMessage(
      sessionId: sessionId,
      candidate: candidate,
    );
    _log('Sending WebRTC ICE: sessionId=$sessionId');
    await send(message);
  }

  /// Pin the current stream to prevent auto-timeout.
  Future<void> pinStream(String sessionId) async {
    if (state.status != ControlClientStatus.connected) {
      _log('Cannot pin stream: not connected');
      return;
    }

    final message = PinStreamMessage(sessionId: sessionId);
    _log('Pinning stream: sessionId=$sessionId');
    await send(message);
  }

  /// Send FCM token to the connected monitor.
  Future<void> _sendFcmTokenToMonitor(String deviceId) async {
    final fcmService = FcmService.instance;
    final fcmToken = fcmService.currentToken;

    if (fcmToken == null || fcmToken.isEmpty) {
      _log('No FCM token available, skipping token sync');
      return;
    }

    try {
      final message = FcmTokenUpdateMessage(
        fcmToken: fcmToken,
        deviceId: deviceId,
      );
      await send(message);
      _log('Sent FCM token to monitor');
    } catch (e) {
      _log('Failed to send FCM token: $e');
    }
  }

  /// Update FCM token with the connected monitor (call when token refreshes).
  Future<void> updateFcmToken(String deviceId, String newToken) async {
    if (state.status != ControlClientStatus.connected) {
      _log('Not connected, cannot update FCM token');
      return;
    }

    try {
      final message = FcmTokenUpdateMessage(
        fcmToken: newToken,
        deviceId: deviceId,
      );
      await send(message);
      _log('Sent updated FCM token to monitor');
    } catch (e) {
      _log('Failed to send updated FCM token: $e');
    }
  }

  /// Send a message to the connected monitor.
  Future<void> send(ControlMessage message) async {
    final conn = _connection;
    if (conn == null) {
      throw StateError('Not connected to monitor');
    }
    await conn.send(message);
  }

  Future<void> disconnect() => _shutdown();

  /// Refresh the noise subscription with current preferences.
  /// Call this when listener or per-monitor settings change.
  Future<void> refreshNoiseSubscription() async {
    if (state.status != ControlClientStatus.connected) {
      _log('refreshNoiseSubscription skipped: not connected');
      return;
    }
    await _subscribeNoiseLease(force: true);
  }

  /// Disconnect and clear persisted session (explicit user disconnect).
  Future<void> disconnectAndClearSession() async {
    await _shutdown();
    // Clear persisted connection so we don't auto-reconnect on next launch
    await ref.read(appSessionProvider.notifier).setLastConnectedRemoteDeviceId(null);
  }

  Future<void> _shutdown() async {
    _disposed = true;
    _log('Disconnecting');
    _messageSub?.cancel();
    _messageSub = null;

    // Clear FCM callback to avoid handling events when not connected
    FcmService.instance.onNoiseEvent = null;
    FcmService.instance.removeTokenRefreshListener(_onTokenRefresh);

    // Stop foreground service
    try {
      await _listenerService?.stopListening();
    } catch (_) {}

    // Stop webhook server (Linux)
    try {
      await _stopWebhookServer();
    } catch (_) {}

    try {
      await _connection?.close();
    } catch (_) {}
    _connection = null;
    await _unsubscribeNoiseLease();
    _client = null;
    _clearLeaseState();

    // Note: Don't close broadcast stream controllers - they can't be reused after close,
    // and they don't hold resources that need cleanup. The _disposed flag guards against
    // adding events after shutdown.

    if (state.status != ControlClientStatus.idle) {
      state = const ControlClientState.idle();
    }
  }
}


/// Independent media-only control connection for a tile in the camera wall.
class WallControlClient extends ControlClientController {
  bool _closed = false;
  @override
  ControlClientState build() {
    ref.onDispose(() {
      _closed = true;
      _messageSub?.cancel();
      _connection?.close();
      _client?.close();
      _webrtcSignalingController.close();
    });
    return const ControlClientState.idle();
  }

  Future<bool> open(TrustedMonitor monitor, List<String> hosts, int port, DeviceIdentity identity) async {
    _client = client.ControlClient(identity:identity);
    try {
      final connection = await _client!.connect(
        host: hosts.first, alternateHosts: hosts.skip(1),
        port: port, expectedFingerprint: monitor.certFingerprint,
      );
      if (_closed) {await connection.close();return false;}
      _connection = connection;
      void lost() {
        if (!_closed) state=ControlClientState.error(remoteDeviceId:monitor.remoteDeviceId,monitorName:monitor.monitorName,error:'Connection lost');
      }
      _messageSub = connection.messages.listen((message) {
        if(message is PingMessage) {
          connection.send(PongMessage(timestamp:message.timestamp));
        } else if (!_closed) {
          _webrtcSignalingController.add(message);
        }
      },onDone:lost,onError:(Object _) => lost());
      state=ControlClientState.connected(remoteDeviceId:monitor.remoteDeviceId, monitorName:monitor.monitorName,connectionId:connection.connectionId,peerFingerprint:connection.peerFingerprint);
      return true;
    } catch (error) {
      if (!_closed) state=ControlClientState.error(remoteDeviceId:monitor.remoteDeviceId,monitorName:monitor.monitorName,error:'Monitor unavailable');
      return false;
    }
  }
}
