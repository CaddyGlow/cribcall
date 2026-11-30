/// Control Server Controller for Monitor side (mTLS WebSocket).
///
/// Manages the control server lifecycle, handles client connections,
/// noise subscriptions, and WebRTC streaming coordination.
library;

import '../domain/sound_trigger.dart';
import 'dart:async';

import '../storage/detection_journal.dart';
import '../sound/scene_motion.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../storage/detection_zones.dart';
import '../storage/people_repository.dart';
import '../storage/recognition_snapshot.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:flutter/services.dart' show MethodChannel;

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/build_flags.dart';
import '../domain/models.dart';
import '../domain/noise_subscription.dart';
import '../fcm/fcm_sender.dart';
import '../fcm/webhook_sender.dart';
import '../identity/device_identity.dart';
import '../state/app_state.dart';
import '../util/format_utils.dart';
import '../utils/canonical_json.dart';
import '../utils/logger.dart';
import '../webrtc/monitor_streaming_controller.dart';
import 'android_control_server.dart';
import 'control_connection.dart';
import 'control_messages.dart';
import 'control_server.dart' as server;

const _log = Logger('control_ctrl');

// -----------------------------------------------------------------------------
// State Types
// -----------------------------------------------------------------------------

enum ControlServerStatus { stopped, starting, running, error }

class ControlServerState {
  const ControlServerState._({
    required this.status,
    this.port,
    this.trustedFingerprints = const [],
    this.fingerprint,
    this.deviceId,
    this.error,
    this.activeConnectionsCount = 0,
  });

  const ControlServerState.stopped()
    : this._(status: ControlServerStatus.stopped);

  const ControlServerState.starting({
    required int port,
    required List<String> trustedFingerprints,
    required String fingerprint,
    required String deviceId,
  }) : this._(
         status: ControlServerStatus.starting,
         port: port,
         trustedFingerprints: trustedFingerprints,
         fingerprint: fingerprint,
         deviceId: deviceId,
       );

  const ControlServerState.running({
    required int port,
    required List<String> trustedFingerprints,
    required String fingerprint,
    required String deviceId,
    int activeConnectionsCount = 0,
  }) : this._(
         status: ControlServerStatus.running,
         port: port,
         trustedFingerprints: trustedFingerprints,
         fingerprint: fingerprint,
         deviceId: deviceId,
         activeConnectionsCount: activeConnectionsCount,
       );

  const ControlServerState.error({
    required String error,
    int? port,
    List<String> trustedFingerprints = const [],
    String? fingerprint,
    String? deviceId,
  }) : this._(
         status: ControlServerStatus.error,
         port: port,
         trustedFingerprints: trustedFingerprints,
         fingerprint: fingerprint,
         deviceId: deviceId,
         error: error,
       );

  final ControlServerStatus status;
  final int? port;
  final List<String> trustedFingerprints;
  final String? fingerprint;

  /// Device UUID used for monitor identification.
  final String? deviceId;
  final String? error;

  /// Number of currently connected listeners.
  final int activeConnectionsCount;

  bool get isRunning => status == ControlServerStatus.running;

  /// Creates a copy with updated connection count.
  ControlServerState copyWithConnectionCount(int count) {
    return ControlServerState._(
      status: status,
      port: port,
      trustedFingerprints: trustedFingerprints,
      fingerprint: fingerprint,
      deviceId: deviceId,
      error: error,
      activeConnectionsCount: count,
    );
  }
}

bool _setEquals<T>(Set<T> a, Set<T> b) {
  if (a.length != b.length) return false;
  return a.containsAll(b);
}

// -----------------------------------------------------------------------------
// Controller
// -----------------------------------------------------------------------------

class ControlServerController extends Notifier<ControlServerState> {
  // Dart-only server (iOS and desktop)
  server.ControlServer? _server;
  // Android native server (foreground service)
  AndroidControlServer? _androidServer;

  bool _starting = false;
  final Map<String, ControlConnection> _connections = {};
  // Native connections don't have ControlConnection, track by connectionId->fingerprint
  final Map<String, String> _nativeConnections = {};
  StreamSubscription<server.ControlServerEvent>? _eventSub;
  StreamSubscription<AndroidControlServerEvent>? _androidEventSub;
  FcmSender? _fcmSender;
  WebhookSender? _webhookSender;

  @override
  ControlServerState build() {
    ref.onDispose(_shutdown);
    return const ControlServerState.stopped();
  }

  Future<void> start({
    required DeviceIdentity identity,
    required int port,
    required List<TrustedPeer> trustedPeers,
  }) async {
    if (_starting) return;

    final trustedFingerprints = trustedPeers
        .map((p) => p.certFingerprint)
        .toList();

    // Skip restart if already running with same configuration
    if (state.isRunning &&
        state.port == port &&
        state.fingerprint == identity.certFingerprint &&
        _setEquals(
          state.trustedFingerprints.toSet(),
          trustedFingerprints.toSet(),
        )) {
      _log(
        'Control server already running with same config, skipping restart',
      );
      return;
    }

    _starting = true;

    final platformStr = Platform.isAndroid ? 'android-native' : 'dart';
    _log(
      'Starting control server port=$port '
      'trusted=${trustedFingerprints.length} '
      'fingerprint=${shortFingerprint(identity.certFingerprint)} '
      'platform=$platformStr',
    );

    state = ControlServerState.starting(
      port: port,
      trustedFingerprints: trustedFingerprints,
      fingerprint: identity.certFingerprint,
      deviceId: identity.deviceId,
    );

    try {
      if (Platform.isAndroid) {
        await _startAndroidServer(
          port: port,
          identity: identity,
          trustedPeers: trustedPeers,
        );
      } else {
        await _startDartServer(
          port: port,
          identity: identity,
          trustedPeers: trustedPeers,
        );
      }

      // Set up streaming controller send callback
      ref
          .read(monitorStreamingProvider.notifier)
          .setSendCallback(_sendToConnection);

      final actualPort = Platform.isAndroid
          ? (_androidServer?.boundPort ?? port)
          : (_server?.boundPort ?? port);
      _log(
        'Control server running on port $actualPort '
        'trusted=${trustedFingerprints.length} '
        'fingerprint=${shortFingerprint(identity.certFingerprint)}',
      );

      state = ControlServerState.running(
        port: actualPort,
        trustedFingerprints: trustedFingerprints,
        fingerprint: identity.certFingerprint,
        deviceId: identity.deviceId,
      );
      if (Platform.isAndroid || Platform.isIOS) _startVisualJournal();
    } catch (e) {
      _log('Control server start failed: $e');
      state = ControlServerState.error(
        error: '$e',
        port: port,
        trustedFingerprints: trustedFingerprints,
        fingerprint: identity.certFingerprint,
        deviceId: identity.deviceId,
      );
    } finally {
      _starting = false;
    }
  }

  /// Start the Dart-only control server (non-Android platforms).
  Future<void> _startDartServer({
    required int port,
    required DeviceIdentity identity,
    required List<TrustedPeer> trustedPeers,
  }) async {
    _server ??= server.ControlServer(
      onUnpairRequest: _handleUnpairRequest,
      onNoiseSubscribe: _handleNoiseSubscribeRequest,
      onNoiseUnsubscribe: _handleNoiseUnsubscribeRequest,
    );

    await _server!.start(
      port: port,
      identity: identity,
      trustedPeers: trustedPeers,
    );

    // Listen for server events (new connections, etc.)
    _eventSub?.cancel();
    _eventSub = _server!.events.listen(_handleServerEvent);
  }

  /// Start the Android native control server (foreground service).
  Future<void> _startAndroidServer({
    required int port,
    required DeviceIdentity identity,
    required List<TrustedPeer> trustedPeers,
  }) async {
    _androidServer ??= AndroidControlServer();

    await _androidServer!.start(
      port: port,
      identity: identity,
      trustedPeers: trustedPeers,
    );

    // Listen for server events
    _androidEventSub?.cancel();
    _androidEventSub = _androidServer!.events.listen(_handleAndroidServerEvent);
  }

  void _handleServerEvent(server.ControlServerEvent event) {
    switch (event) {
      case server.ClientConnected(:final connection):
        _log(
          'Client connected: ${connection.connectionId} '
          'peer=${shortFingerprint(connection.peerFingerprint)}',
        );
        _connections[connection.connectionId] = connection;
        _listenToConnection(connection);
        // Update connection count in state
        state = state.copyWithConnectionCount(_connections.length);
        // Send monitor settings to newly connected listener
        unawaited(_sendMonitorSettingsToConnection(connection.connectionId));
      case server.ClientDisconnected(:final connectionId, :final reason):
        _log('Client disconnected: $connectionId reason=$reason');
        _connections.remove(connectionId);
        // Clean up any streaming sessions for this connection
        ref
            .read(monitorStreamingProvider.notifier)
            .endSessionsForConnection(connectionId);
        // Update connection count in state
        state = state.copyWithConnectionCount(_connections.length);
    }
  }

  /// Handle events from the Android native control server.
  void _handleAndroidServerEvent(AndroidControlServerEvent event) {
    switch (event) {
      case AndroidServerStarted(:final port):
        _log('Android server started on port $port');

      case AndroidServerError(:final error):
        _log('Android server error: $error');
        state = ControlServerState.error(
          error: error,
          port: state.port,
          trustedFingerprints: state.trustedFingerprints,
          fingerprint: state.fingerprint,
          deviceId: state.deviceId,
        );

      case AndroidClientConnected(
        :final connectionId,
        :final fingerprint,
        :final remoteAddress,
      ):
        _log(
          'Android client connected: $connectionId '
          'peer=${shortFingerprint(fingerprint)} remote=$remoteAddress',
        );
        _nativeConnections[connectionId] = fingerprint;
        state = state.copyWithConnectionCount(_nativeConnections.length);
        // Send monitor settings to newly connected listener
        unawaited(_sendMonitorSettingsToConnection(connectionId));

      case AndroidClientDisconnected(:final connectionId, :final reason):
        _log('Android client disconnected: $connectionId reason=$reason');
        _nativeConnections.remove(connectionId);
        // Clean up any streaming sessions for this connection
        ref
            .read(monitorStreamingProvider.notifier)
            .endSessionsForConnection(connectionId);
        state = state.copyWithConnectionCount(_nativeConnections.length);

      case AndroidWsMessage(:final connectionId, :final messageJson):
        _handleNativeWsMessage(connectionId, messageJson);

      case AndroidHttpRequest(
        :final requestId,
        :final method,
        :final path,
        :final fingerprint,
        :final bodyJson,
      ):
        unawaited(_handleNativeHttpRequest(
          requestId: requestId,
          method: method,
          path: path,
          fingerprint: fingerprint,
          bodyJson: bodyJson,
        ));
    }
  }

  /// Handle WebSocket messages from native (Android) server.
  void _handleNativeWsMessage(String connectionId, String messageJson) {
    final fingerprint = _nativeConnections[connectionId];
    if (fingerprint == null) {
      _log('WS message from unknown native connection: $connectionId');
      return;
    }

    try {
      final json = jsonDecode(messageJson) as Map<String, dynamic>;
      final message = ControlMessageFactory.fromWireJson(json);
      _log(
        'Native WS received ${message.type.name} from $connectionId',
      );
      _handleNativeMessage(connectionId, fingerprint, message);
    } catch (e) {
      _log('Failed to parse native WS message: $e');
    }
  }

  /// Handle a control message from native (Android) connection.
  void _handleNativeMessage(
    String connectionId,
    String fingerprint,
    ControlMessage message,
  ) {
    switch (message) {
      case FcmTokenUpdateMessage(:final fcmToken, :final deviceId):
        unawaited(
          _handleNativeFcmTokenUpdate(
            connectionId: connectionId,
            fingerprint: fingerprint,
            claimedDeviceId: deviceId,
            fcmToken: fcmToken,
          ),
        );

      // WebRTC signaling messages
      case StartStreamRequestMessage(:final sessionId, :final mediaType):
        _handleStreamRequest(connectionId, sessionId, mediaType);
      case CameraZoneMessage():
        unawaited(_handleZone(connectionId, message));
      case JournalAudio(reply: false):
        unawaited(_sendAudio(connectionId, message));
      case DetectionCommand():
        unawaited(_handlePeople(connectionId, message));
      case JournalRequest():
        unawaited(_sendJournal(connectionId, message));
      case SwitchCameraMessage():
        ref.read(monitorStreamingProvider.notifier).switchCamera(connectionId, message);

      case WebRtcAnswerMessage(:final sessionId, :final sdp):
        _handleWebRtcAnswer(sessionId, sdp);

      case WebRtcIceMessage(:final sessionId, :final candidate):
        _handleWebRtcIce(sessionId, candidate);

      case EndStreamMessage(:final sessionId):
        _handleEndStream(sessionId);

      case GetMonitorSettingsMessage():
        unawaited(_sendMonitorSettingsToConnection(connectionId));
      case SetMicrophoneGain():
        unawaited(_setMicrophoneGain(connectionId, fingerprint, message));

      case UpdateListenerSettingsMessage(
        :final threshold,
        :final cooldownSeconds,
        :final autoStreamType,
        :final autoStreamDurationSec,
      ):
        unawaited(_handleListenerSettingsUpdate(
          fingerprint: fingerprint,
          threshold: threshold,
          cooldownSeconds: cooldownSeconds,
          autoStreamType: autoStreamType,
          autoStreamDurationSec: autoStreamDurationSec,
        ));

      default:
        // Other message types handled as needed
        break;
    }
  }

  /// Handle FCM token update from native (Android) connection.
  Future<void> _handleNativeFcmTokenUpdate({
    required String connectionId,
    required String fingerprint,
    required String fcmToken,
    String? claimedDeviceId,
  }) async {
    final listeners = await ref.read(trustedListenersProvider.future);
    final peer = listeners.firstWhereOrNull(
      (p) => p.certFingerprint == fingerprint,
    );
    if (peer == null) {
      _log(
        'FCM token update rejected: fingerprint not trusted '
        'fp=${shortFingerprint(fingerprint)}',
      );
      return;
    }

    if (claimedDeviceId != null && claimedDeviceId != peer.remoteDeviceId) {
      _log(
        'FCM token update rejected: device mismatch '
        'claimed=$claimedDeviceId derived=${peer.remoteDeviceId}',
      );
      return;
    }

    _log(
      'FCM token update from listener=${peer.remoteDeviceId} '
      'fp=${shortFingerprint(peer.certFingerprint)}',
    );
    await ref
        .read(trustedListenersProvider.notifier)
        .updateFcmToken(peer.remoteDeviceId, fcmToken);
    await ref
        .read(noiseSubscriptionsProvider.notifier)
        .upsert(
          peer: peer,
          fcmToken: fcmToken,
          platform: 'ws',
          leaseSeconds: null,
        );
  }

  /// Handle HTTP request from native (Android) server.
  Future<void> _handleNativeHttpRequest({
    required String requestId,
    required String method,
    required String path,
    String? fingerprint,
    String? bodyJson,
  }) async {
    _log('Native HTTP $method $path requestId=$requestId');

    try {
      switch (path) {
        case '/health':
          await _respondNativeHealth(requestId, fingerprint);

        case '/test':
          await _respondNativeTest(requestId, fingerprint);

        case '/unpair':
          if (method == 'POST') {
            await _respondNativeUnpair(requestId, fingerprint, bodyJson);
          } else {
            await _respondNativeHttp(requestId, 405, null);
          }

        case '/noise/subscribe':
          if (method == 'POST') {
            await _respondNativeNoiseSubscribe(
              requestId,
              fingerprint,
              bodyJson,
            );
          } else {
            await _respondNativeHttp(requestId, 405, null);
          }

        case '/noise/unsubscribe':
          if (method == 'POST') {
            await _respondNativeNoiseUnsubscribe(
              requestId,
              fingerprint,
              bodyJson,
            );
          } else {
            await _respondNativeHttp(requestId, 405, null);
          }

        default:
          await _respondNativeHttp(
            requestId,
            404,
            jsonEncode({'error': 'not_found'}),
          );
      }
    } catch (e) {
      _log('Native HTTP error: $e');
      await _respondNativeHttp(
        requestId,
        500,
        jsonEncode({'error': 'internal_error', 'message': '$e'}),
      );
    }
  }

  /// Send HTTP response via native (Android) server.
  Future<void> _respondNativeHttp(
    String requestId,
    int statusCode,
    String? bodyJson,
  ) async {
    await _androidServer?.respondHttp(requestId, statusCode, bodyJson);
  }

  Future<void> _respondNativeHealth(
    String requestId,
    String? fingerprint,
  ) async {
    final body = canonicalizeJson({
      'status': 'ok',
      'role': 'monitor',
      'protocol': kTransportHttpWs,
      'activeConnections': _nativeConnections.length,
      'mTLS': fingerprint != null,
      'trusted': fingerprint != null,
      if (state.fingerprint != null) 'fingerprint': state.fingerprint,
      if (fingerprint != null) 'clientFingerprint': fingerprint,
    });
    await _respondNativeHttp(requestId, 200, body);
  }

  Future<void> _respondNativeTest(
    String requestId,
    String? fingerprint,
  ) async {
    if (fingerprint == null) {
      await _respondNativeHttp(
        requestId,
        401,
        canonicalizeJson({
          'error': 'client_certificate_required',
          'message': 'This endpoint requires mTLS authentication',
        }),
      );
      return;
    }

    await _respondNativeHttp(
      requestId,
      200,
      canonicalizeJson({
        'status': 'ok',
        'message': 'mTLS authentication successful',
        'clientFingerprint': fingerprint,
        'trusted': true,
      }),
    );
  }

  Future<void> _respondNativeUnpair(
    String requestId,
    String? fingerprint,
    String? bodyJson,
  ) async {
    if (fingerprint == null) {
      await _respondNativeHttp(
        requestId,
        401,
        canonicalizeJson({
          'error': 'client_certificate_required',
          'message': 'This endpoint requires mTLS authentication',
        }),
      );
      return;
    }

    String? deviceId;
    if (bodyJson != null && bodyJson.isNotEmpty) {
      try {
        final payload = jsonDecode(bodyJson);
        if (payload is Map && payload['deviceId'] is String) {
          deviceId = payload['deviceId'] as String;
        }
      } catch (e) {
        await _respondNativeHttp(
          requestId,
          400,
          canonicalizeJson({
            'error': 'invalid_body',
            'message': 'Body must be JSON with optional deviceId',
          }),
        );
        return;
      }
    }

    final unpaired = await _handleUnpairRequest(fingerprint, deviceId);
    await _respondNativeHttp(
      requestId,
      200,
      canonicalizeJson({
        'status': 'ok',
        'unpaired': unpaired,
        if (deviceId != null) 'deviceId': deviceId,
        if (!unpaired) 'reason': 'device_not_found',
      }),
    );
  }

  Future<void> _respondNativeNoiseSubscribe(
    String requestId,
    String? fingerprint,
    String? bodyJson,
  ) async {
    if (fingerprint == null) {
      await _respondNativeHttp(
        requestId,
        401,
        canonicalizeJson({
          'error': 'unauthenticated',
          'message': 'Client certificate required',
        }),
      );
      return;
    }

    if (bodyJson == null || bodyJson.isEmpty) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({'error': 'invalid_json', 'message': 'Body required'}),
      );
      return;
    }

    Map<String, dynamic> body;
    try {
      body = jsonDecode(bodyJson) as Map<String, dynamic>;
    } catch (e) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({'error': 'invalid_json', 'message': '$e'}),
      );
      return;
    }

    final fcmToken = body['fcmToken'];
    final platform = body['platform'];
    final leaseSeconds = body['leaseSeconds'];
    final soundTrigger = SoundTrigger.tryParse(body['soundTrigger']);
    final threshold = body['threshold'];
    final cooldownSeconds = body['cooldownSeconds'];
    final autoStreamTypeName = body['autoStreamType'];
    final autoStreamDurationSec = body['autoStreamDurationSec'];
    final notificationTypeName = body['notificationType'];
    final webhookUrl = body['webhookUrl'];

    final allowedKeys = {
      'fcmToken',
      'platform',
      'leaseSeconds',
      'deviceId',
      'pairingId',
      'subscriptionId',
      'soundTrigger',
      'threshold',
      'cooldownSeconds',
      'autoStreamType',
      'autoStreamDurationSec',
      'notificationType',
      'webhookUrl',
    };
    final unknown = body.keys.where((k) => !allowedKeys.contains(k)).toList();
    if (unknown.isNotEmpty) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'unknown_fields',
          'fields': unknown,
        }),
      );
      return;
    }

    if (body.containsKey('deviceId') || body.containsKey('pairingId')) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'device_id_forbidden',
          'message': 'Server derives deviceId from certificate',
        }),
      );
      return;
    }

    NotificationType notificationType = NotificationType.fcm;
    if (notificationTypeName != null) {
      if (notificationTypeName is! String) {
        await _respondNativeHttp(
          requestId,
          400,
          canonicalizeJson({
            'error': 'invalid_notification_type',
            'message': 'notificationType must be a string',
          }),
        );
        return;
      }
      try {
        notificationType = NotificationType.values.byName(notificationTypeName);
      } catch (_) {
        await _respondNativeHttp(
          requestId,
          400,
          canonicalizeJson({
            'error': 'invalid_notification_type',
            'message': 'notificationType must be one of: fcm, webhook, apns',
          }),
        );
        return;
      }
    }

    switch (notificationType) {
      case NotificationType.fcm:
        if (fcmToken is! String || fcmToken.isEmpty) {
          await _respondNativeHttp(
            requestId,
            400,
            canonicalizeJson({
              'error': 'invalid_fcm_token',
              'message': 'fcmToken is required for FCM notifications',
            }),
          );
          return;
        }
      case NotificationType.webhook:
        if (webhookUrl is! String || webhookUrl.isEmpty) {
          await _respondNativeHttp(
            requestId,
            400,
            canonicalizeJson({
              'error': 'invalid_webhook_url',
              'message': 'webhookUrl is required for webhook notifications',
            }),
          );
          return;
        }
        final validationError = validateWebhookUrl(webhookUrl);
        if (validationError != null) {
          await _respondNativeHttp(
            requestId,
            400,
            canonicalizeJson({
              'error': 'invalid_webhook_url',
              'message': validationError,
            }),
          );
          return;
        }
      case NotificationType.apns:
        await _respondNativeHttp(
          requestId,
          400,
          canonicalizeJson({
            'error': 'unsupported_notification_type',
            'message': 'APNS notifications not yet supported',
          }),
        );
        return;
    }

    if (platform is! String || platform.isEmpty) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'invalid_platform',
          'message': 'platform is required',
        }),
      );
      return;
    }

    if (leaseSeconds != null && leaseSeconds is! int) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'invalid_lease',
          'message': 'leaseSeconds must be an integer if provided',
        }),
      );
      return;
    }

    AutoStreamType? autoStreamType;
    if (autoStreamTypeName != null) {
      if (autoStreamTypeName is! String) {
        await _respondNativeHttp(
          requestId,
          400,
          canonicalizeJson({
            'error': 'invalid_auto_stream_type',
            'message': 'autoStreamType must be a string if provided',
          }),
        );
        return;
      }
      try {
        autoStreamType = AutoStreamType.values.byName(autoStreamTypeName);
      } catch (_) {
        await _respondNativeHttp(
          requestId,
          400,
          canonicalizeJson({
            'error': 'invalid_auto_stream_type',
            'message': 'autoStreamType must be one of: none, audio, audioVideo',
          }),
        );
        return;
      }
    }

    if (body.containsKey('soundTrigger') && soundTrigger == null) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'invalid_sound_trigger',
          'message': 'soundTrigger requires a mode and finite manualDb and marginDb numbers',
        }),
      );
      return;
    }

    if (threshold != null && threshold is! int) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'invalid_threshold',
          'message': 'threshold must be an integer if provided',
        }),
      );
      return;
    }

    if (cooldownSeconds != null && cooldownSeconds is! int) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'invalid_cooldown',
          'message': 'cooldownSeconds must be an integer if provided',
        }),
      );
      return;
    }

    if (autoStreamDurationSec != null && autoStreamDurationSec is! int) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'invalid_auto_stream_duration',
          'message': 'autoStreamDurationSec must be an integer if provided',
        }),
      );
      return;
    }

    try {
      final result = await _handleNoiseSubscribeRequest(
        fingerprint: fingerprint,
        fcmToken: notificationType == NotificationType.webhook
            ? null
            : fcmToken as String?,
        platform: platform,
        leaseSeconds: leaseSeconds as int?,
        remoteAddress: 'native',
        notificationType: notificationType,
        soundTrigger: soundTrigger,
        threshold: threshold as int?,
        cooldownSeconds: cooldownSeconds as int?,
        webhookUrl: webhookUrl as String?,
        autoStreamType: autoStreamType,
        autoStreamDurationSec: autoStreamDurationSec as int?,
      );

      await _respondNativeHttp(
        requestId,
        200,
        canonicalizeJson({
          'subscriptionId': result.subscriptionId,
          'deviceId': result.deviceId,
          'expiresAt': result.expiresAt.toUtc().toIso8601String(),
          'acceptedLeaseSeconds': result.acceptedLeaseSeconds,
        }),
      );
    } catch (e) {
      _log('Native noise subscribe error: $e');
      await _respondNativeHttp(
        requestId,
        500,
        canonicalizeJson({'error': 'internal_error', 'message': '$e'}),
      );
    }
  }

  Future<void> _respondNativeNoiseUnsubscribe(
    String requestId,
    String? fingerprint,
    String? bodyJson,
  ) async {
    if (fingerprint == null) {
      await _respondNativeHttp(
        requestId,
        401,
        canonicalizeJson({
          'error': 'unauthenticated',
          'message': 'Client certificate required',
        }),
      );
      return;
    }

    if (bodyJson == null || bodyJson.isEmpty) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({'error': 'invalid_json', 'message': 'Body required'}),
      );
      return;
    }

    Map<String, dynamic> body;
    try {
      body = jsonDecode(bodyJson) as Map<String, dynamic>;
    } catch (e) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({'error': 'invalid_json', 'message': '$e'}),
      );
      return;
    }

    final fcmToken = body['fcmToken'] as String?;
    final subscriptionId = body['subscriptionId'] as String?;

    if (fcmToken == null && subscriptionId == null) {
      await _respondNativeHttp(
        requestId,
        400,
        canonicalizeJson({
          'error': 'missing_identifier',
          'message': 'fcmToken or subscriptionId required',
        }),
      );
      return;
    }

    try {
      final result = await _handleNoiseUnsubscribeRequest(
        fingerprint: fingerprint,
        fcmToken: fcmToken,
        subscriptionId: subscriptionId,
        remoteAddress: 'native',
      );

      await _respondNativeHttp(
        requestId,
        200,
        canonicalizeJson({
          'deviceId': result.deviceId,
          'unsubscribed': result.removed,
          if (result.subscriptionId != null)
            'subscriptionId': result.subscriptionId,
          if (result.expiresAt != null)
            'expiresAt': result.expiresAt!.toUtc().toIso8601String(),
        }),
      );
    } catch (e) {
      _log('Native noise unsubscribe error: $e');
      await _respondNativeHttp(
        requestId,
        500,
        canonicalizeJson({'error': 'internal_error', 'message': '$e'}),
      );
    }
  }

  /// Send a message to a specific connection.
  Future<void> _sendToConnection(
    String connectionId,
    ControlMessage message,
  ) async {
    if (Platform.isAndroid) {
      // Native: send via platform channel (toWireJson includes 'type' field)
      final messageJson = jsonEncode(message.toWireJson());
      _log('Sending ${message.type.name} to native $connectionId');
      await _androidServer?.sendTo(connectionId, messageJson);
    } else {
      // Dart: send via WebSocket connection
      final connection = _connections[connectionId];
      if (connection == null) {
        _log('Cannot send to unknown connection: $connectionId');
        return;
      }
      _log('Sending ${message.type.name} to $connectionId');
      await connection.send(message);
    }
  }

  void _listenToConnection(ControlConnection connection) {
    connection.messages.listen(
      (message) => _handleMessage(connection, message),
      onError: (e) =>
          _log('Connection error ${connection.connectionId}: $e'),
      onDone: () => _connections.remove(connection.connectionId),
    );
  }

  void _handleMessage(ControlConnection connection, ControlMessage message) {
    _log(
      'Received ${message.type.name} from ${connection.connectionId}',
    );
    // Handle control messages
    switch (message) {
      case FcmTokenUpdateMessage(:final fcmToken, :final deviceId):
        unawaited(
          _handleFcmTokenUpdate(
            connection: connection,
            claimedDeviceId: deviceId,
            fcmToken: fcmToken,
          ),
        );

      // WebRTC signaling messages
      case StartStreamRequestMessage(:final sessionId, :final mediaType):
        _handleStreamRequest(connection.connectionId, sessionId, mediaType);
      case CameraZoneMessage():
        unawaited(_handleZone(connection.connectionId, message));
      case JournalAudio(reply: false):
        unawaited(_sendAudio(connection.connectionId, message));
      case DetectionCommand():
        unawaited(_handlePeople(connection.connectionId, message));
      case JournalRequest():
        unawaited(_sendJournal(connection.connectionId, message));
      case SwitchCameraMessage():
        ref.read(monitorStreamingProvider.notifier).switchCamera(connection.connectionId, message);

      case WebRtcAnswerMessage(:final sessionId, :final sdp):
        _handleWebRtcAnswer(sessionId, sdp);

      case WebRtcIceMessage(:final sessionId, :final candidate):
        _handleWebRtcIce(sessionId, candidate);

      case EndStreamMessage(:final sessionId):
        _handleEndStream(sessionId);

      case GetMonitorSettingsMessage():
        unawaited(_sendMonitorSettingsToConnection(connection.connectionId));
      case SetMicrophoneGain():
        unawaited(_setMicrophoneGain(
          connection.connectionId, connection.peerFingerprint, message,
        ));

      case UpdateListenerSettingsMessage(
        :final threshold,
        :final cooldownSeconds,
        :final autoStreamType,
        :final autoStreamDurationSec,
      ):
        unawaited(_handleListenerSettingsUpdate(
          fingerprint: connection.peerFingerprint,
          threshold: threshold,
          cooldownSeconds: cooldownSeconds,
          autoStreamType: autoStreamType,
          autoStreamDurationSec: autoStreamDurationSec,
        ));

      default:
        // Other message types handled as needed
        break;
    }
  }

  void _handleStreamRequest(
    String connectionId,
    String sessionId,
    String mediaType,
  ) {
    _log('Stream request: session=$sessionId media=$mediaType');
    final streaming = ref.read(monitorStreamingProvider.notifier);
    streaming.handleStreamRequest(
      sessionId: sessionId,
      connectionId: connectionId,
      mediaType: mediaType,
    );
  }

  void _handleWebRtcAnswer(String sessionId, String sdp) {
    _log('WebRTC answer: session=$sessionId');
    final streaming = ref.read(monitorStreamingProvider.notifier);
    streaming.handleAnswer(sessionId: sessionId, sdp: sdp);
  }

  void _handleWebRtcIce(String sessionId, Map<String, dynamic> candidate) {
    _log('WebRTC ICE: session=$sessionId');
    final streaming = ref.read(monitorStreamingProvider.notifier);
    streaming.handleIceCandidate(sessionId: sessionId, candidate: candidate);
  }

  void _handleEndStream(String sessionId) {
    _log('End stream: session=$sessionId');
    final streaming = ref.read(monitorStreamingProvider.notifier);
    streaming.handleEndStream(sessionId: sessionId);
  }

  Future<void> _setMicrophoneGain(
    String connectionId,
    String peerFingerprint,
    SetMicrophoneGain request,
  ) async {
    String? error;
    if (!state.trustedFingerprints.contains(peerFingerprint)) {
      error = 'not_trusted';
    } else if (request.percent < 0 || request.percent > 200) {
      error = 'invalid_gain';
    } else {
      try {
        await ref
            .read(monitorSettingsProvider.notifier)
            .setAudioInputGain(request.percent);
      } catch (e) {
        _log('Microphone gain update failed: $e');
        error = 'update_failed';
      }
    }
    try {
      await _sendToConnection(
        connectionId,
        MicrophoneGainResult(request.requestId, error: error),
      );
    } catch (e) {
      _log('Could not acknowledge microphone gain: $e');
    }
  }

  Future<MonitorSettingsMessage> _monitorSettingsMessage() async {
    final settings = await ref.read(monitorSettingsProvider.future);
    return MonitorSettingsMessage(
      canSetMicrophoneGain: true,
      supportsQuietThresholds: true,
      canSetVideoResolution: Platform.isAndroid,
      threshold: settings.noise.threshold,
      minDurationMs: settings.noise.minDurationMs,
      cooldownSeconds: settings.noise.cooldownSeconds,
      audioInputGain: settings.audioInputGain,
      autoStreamType: settings.autoStreamType.name,
      autoStreamDurationSec: settings.autoStreamDurationSec,
    );
  }

  Future<void> _sendMonitorSettingsToConnection(String connectionId) async {
    await _sendToConnection(connectionId, await _monitorSettingsMessage());
  }

  /// Broadcast updated monitor settings to all connected listeners.
  /// Call this when default monitor settings change so listeners using
  /// default values receive the updates.
  Future<void> broadcastMonitorSettings() async {
    if (!state.isRunning) return;

    await broadcast(await _monitorSettingsMessage());
  }

  /// Handle listener settings update from UPDATE_LISTENER_SETTINGS message.
  /// Updates the subscription with the listener's customized preferences.
  Future<void> _handleListenerSettingsUpdate({
    required String fingerprint,
    int? threshold,
    int? cooldownSeconds,
    String? autoStreamType,
    int? autoStreamDurationSec,
  }) async {
    final listeners = await ref.read(trustedListenersProvider.future);
    final peer = listeners.firstWhereOrNull(
      (p) => p.certFingerprint == fingerprint,
    );
    if (peer == null) {
      _log(
        'Listener settings update rejected: fingerprint not trusted '
        'fp=${shortFingerprint(fingerprint)}',
      );
      return;
    }

    AutoStreamType? autoStreamTypeEnum;
    if (autoStreamType != null) {
      try {
        autoStreamTypeEnum = AutoStreamType.values.byName(autoStreamType);
      } catch (_) {
        _log('Invalid autoStreamType: $autoStreamType');
        return;
      }
    }

    _log(
      'Updating listener settings: device=${peer.remoteDeviceId} '
      'threshold=$threshold cooldown=$cooldownSeconds '
      'autoStream=$autoStreamType duration=$autoStreamDurationSec',
    );

    await ref
        .read(noiseSubscriptionsProvider.notifier)
        .updateListenerSettings(
          fingerprint: fingerprint,
          threshold: threshold,
          cooldownSeconds: cooldownSeconds,
          autoStreamType: autoStreamTypeEnum,
          autoStreamDurationSec: autoStreamDurationSec,
        );
  }

  /// Handle FCM token update from a listener.
  /// Device identity is derived from the mTLS fingerprint to prevent spoofing
  /// another listener's deviceId in the payload.
  Future<void> _handleFcmTokenUpdate({
    required ControlConnection connection,
    required String fcmToken,
    String? claimedDeviceId,
  }) async {
    final listeners = await ref.read(trustedListenersProvider.future);
    final peer = listeners.firstWhereOrNull(
      (p) => p.certFingerprint == connection.peerFingerprint,
    );
    if (peer == null) {
      _log(
        'FCM token update rejected: fingerprint not trusted '
        'fp=${shortFingerprint(connection.peerFingerprint)} '
        'remote=${connection.remoteAddress}',
      );
      return;
    }

    if (claimedDeviceId != null && claimedDeviceId != peer.remoteDeviceId) {
      _log(
        'FCM token update rejected: device mismatch '
        'claimed=$claimedDeviceId derived=${peer.remoteDeviceId} '
        'fp=${shortFingerprint(peer.certFingerprint)} '
        'remote=${connection.remoteAddress}',
      );
      return;
    }

    _log(
      'FCM token update from listener=${peer.remoteDeviceId} '
      'fp=${shortFingerprint(peer.certFingerprint)}',
    );
    await ref
        .read(trustedListenersProvider.notifier)
        .updateFcmToken(peer.remoteDeviceId, fcmToken);
    await ref
        .read(noiseSubscriptionsProvider.notifier)
        .upsert(
          peer: peer,
          fcmToken: fcmToken,
          platform: 'ws',
          leaseSeconds: null,
        );
  }

  /// Handle an authenticated unpair request initiated by a listener.
  Future<bool> _handleUnpairRequest(
    String fingerprint,
    String? deviceId,
  ) async {
    final listeners = await ref.read(trustedListenersProvider.future);
    final peer = listeners.firstWhereOrNull(
      (p) => p.certFingerprint == fingerprint,
    );
    if (peer == null) {
      _log(
        'Unpair request ignored: listener fingerprint not found '
        'fingerprint=${shortFingerprint(fingerprint)} deviceId=$deviceId',
      );
      return false;
    }

    _log(
      'Unpairing listener ${peer.remoteDeviceId} via fingerprint '
      '${shortFingerprint(peer.certFingerprint)} (deviceId=$deviceId ignored)',
    );
    await ref
        .read(trustedListenersProvider.notifier)
        .revoke(peer.remoteDeviceId);
    await ref
        .read(noiseSubscriptionsProvider.notifier)
        .clearForFingerprint(peer.certFingerprint);
    await removeTrustedPeer(peer.certFingerprint);
    return true;
  }

  Future<server.NoiseSubscribeResult> _handleNoiseSubscribeRequest({
    required String fingerprint,
    required String platform,
    required int? leaseSeconds,
    required String remoteAddress,
    NotificationType? notificationType,
    String? fcmToken,
    String? webhookUrl,
    SoundTrigger? soundTrigger,
    int? threshold,
    int? cooldownSeconds,
    AutoStreamType? autoStreamType,
    int? autoStreamDurationSec,
  }) async {
    final listeners = await ref.read(trustedListenersProvider.future);
    final peer = listeners.firstWhereOrNull(
      (p) => p.certFingerprint == fingerprint,
    );
    if (peer == null) {
      throw StateError('Noise subscribe rejected: fingerprint not trusted');
    }

    final result = await ref
        .read(noiseSubscriptionsProvider.notifier)
        .upsert(
          peer: peer,
          platform: platform,
          leaseSeconds: leaseSeconds,
          notificationType: notificationType,
          fcmToken: fcmToken,
          webhookUrl: webhookUrl,
          soundTrigger: soundTrigger,
          threshold: threshold,
          cooldownSeconds: cooldownSeconds,
          autoStreamType: autoStreamType,
          autoStreamDurationSec: autoStreamDurationSec,
        );

    final effectiveType = notificationType ?? NotificationType.fcm;
    final deliveryMode = switch (effectiveType) {
      NotificationType.webhook => 'webhook',
      NotificationType.fcm when fcmToken != null && isWebsocketOnlyNoiseToken(fcmToken) => 'ws-only',
      NotificationType.fcm => 'fcm',
      NotificationType.apns => 'apns',
    };
    _log(
      'Noise subscribe: device=${peer.remoteDeviceId} remote=$remoteAddress '
      'expiresAt=${DateTime.fromMillisecondsSinceEpoch(result.subscription.expiresAtEpochSec * 1000, isUtc: true)} '
      'delivery=$deliveryMode threshold=${result.subscription.threshold} '
      'cooldown=${result.subscription.cooldownSeconds} '
      'autoStream=${result.subscription.autoStreamType?.name ?? 'default'}',
    );

    return (
      deviceId: peer.remoteDeviceId,
      subscriptionId: result.subscription.subscriptionId,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        result.subscription.expiresAtEpochSec * 1000,
        isUtc: true,
      ),
      acceptedLeaseSeconds: result.acceptedLeaseSeconds,
    );
  }

  Future<server.NoiseUnsubscribeResult> _handleNoiseUnsubscribeRequest({
    required String fingerprint,
    String? fcmToken,
    String? subscriptionId,
    required String remoteAddress,
  }) async {
    final listeners = await ref.read(trustedListenersProvider.future);
    final peer = listeners.firstWhereOrNull(
      (p) => p.certFingerprint == fingerprint,
    );
    if (peer == null) {
      throw StateError('Noise unsubscribe rejected: fingerprint not trusted');
    }

    final removed = await ref
        .read(noiseSubscriptionsProvider.notifier)
        .unsubscribe(
          peer: peer,
          fcmToken: fcmToken,
          subscriptionId: subscriptionId,
        );
    _log(
      'Noise unsubscribe: device=${peer.remoteDeviceId} '
      'remote=$remoteAddress removed=${removed != null}',
    );

    return (
      deviceId: peer.remoteDeviceId,
      subscriptionId: subscriptionId ?? removed?.subscriptionId,
      expiresAt: removed == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              removed.expiresAtEpochSec * 1000,
              isUtc: true,
            ),
      removed: removed != null,
    );
  }

  /// Add a newly paired peer to the trusted list.
  /// Uses hot reload to update the server without restart.
  Future<void> addTrustedPeer(TrustedPeer peer) async {
    _log(
      'Adding trusted peer: ${peer.remoteDeviceId} '
      'fingerprint=${shortFingerprint(peer.certFingerprint)}',
    );

    if (Platform.isAndroid) {
      await _androidServer?.addTrustedPeer(peer);
    } else {
      final srv = _server;
      if (srv == null) return;
      await srv.addTrustedPeer(peer);
    }

    // Update state with new trusted list
    final newFingerprints = [
      ...state.trustedFingerprints,
      peer.certFingerprint,
    ];
    state = ControlServerState.running(
      port: state.port ?? kControlDefaultPort,
      trustedFingerprints: newFingerprints,
      fingerprint: state.fingerprint ?? '',
      deviceId: state.deviceId ?? '',
    );
  }

  /// Remove a peer from the trusted list.
  Future<void> removeTrustedPeer(String fingerprint) async {
    _log(
      'Removing trusted peer: fingerprint=${shortFingerprint(fingerprint)}',
    );

    if (Platform.isAndroid) {
      await _androidServer?.removeTrustedPeer(fingerprint);
    } else {
      final srv = _server;
      if (srv == null) return;
      await srv.removeTrustedPeer(fingerprint);
    }

    await ref
        .read(noiseSubscriptionsProvider.notifier)
        .clearForFingerprint(fingerprint);

    // Update state
    final newFingerprints = state.trustedFingerprints
        .where((fp) => fp != fingerprint)
        .toList();
    state = ControlServerState.running(
      port: state.port ?? kControlDefaultPort,
      trustedFingerprints: newFingerprints,
      fingerprint: state.fingerprint ?? '',
      deviceId: state.deviceId ?? '',
    );
  }

  /// Broadcast a message to all connected clients.
  Future<void> broadcast(ControlMessage message) async {
    if (Platform.isAndroid) {
      final count = _nativeConnections.length;
      _log('Broadcasting ${message.type.name} to $count native clients');
      // toWireJson includes 'type' field required for deserialization
      final messageJson = jsonEncode(message.toWireJson());
      await _androidServer?.broadcast(messageJson);
    } else {
      _log(
        'Broadcasting ${message.type.name} to ${_connections.length} clients',
      );
      for (final conn in _connections.values) {
        try {
          await conn.send(message);
        } catch (e) {
          _log('Broadcast to ${conn.connectionId} failed: $e');
        }
      }
    }
  }

  /// Send a message to a specific connection.
  Future<void> sendTo(String connectionId, ControlMessage message) async {
    if (Platform.isAndroid) {
      // toWireJson includes 'type' field required for deserialization
      final messageJson = jsonEncode(message.toWireJson());
      await _androidServer?.sendTo(connectionId, messageJson);
    } else {
      final conn = _connections[connectionId];
      if (conn == null) {
        _log('Cannot send to $connectionId - not connected');
        return;
      }
      await conn.send(message);
    }
  }

  final _people = PeopleRepository.shared;
  bool _capturingFaceSample = false;
  final _enrollmentCandidates = <String, ({String request, List<Map> faces, Timer expiry})>{};

  Future<List<Map<String,dynamic>>> _captureCandidates(String connectionId, String request) async {
    if (_capturingFaceSample) throw StateError('Another camera capture is in progress.');
    _capturingFaceSample = true;
    try {
      _enrollmentCandidates.remove(connectionId)?.expiry.cancel();
      final streams = ref.read(monitorStreamingProvider.notifier);
      for (int attempt = 0; attempt < 3; attempt++) {
        final frame = await streams.captureFaceSample(connectionId);
        final faces = await _faces(frame, enrollment:true);
        if (faces.isNotEmpty) {
          final choices = faces.take(8).toList();
          final expiry = Timer(const Duration(seconds:60), () => _enrollmentCandidates.remove(connectionId));
          _enrollmentCandidates[connectionId] = (request:request, faces:choices, expiry:expiry);
          return [
            for (var i=0; i<choices.length; i++)
              {'token':'$request/$i', 'image':base64Encode(choices[i]['crop'] as Uint8List)},
          ];
        }
        if (attempt < 2) await Future<void>.delayed(const Duration(milliseconds:300));
      }
      throw StateError('No face detected. Face the selected camera, move closer, and capture again.');
    } finally { _capturingFaceSample = false; }
  }

  Future<void> _handlePeople(
    String connectionId,
    DetectionCommand message,
  ) async {
    if (message.operation == 'monitorStatus') {
      late DetectionCommand reply;
      try {
        if (!Platform.isAndroid && !Platform.isIOS) throw StateError('Requires a mobile monitor.');
        final prefs = await SharedPreferences.getInstance();
        final mode=message.fields['motion'];
        final room=message.fields['room'];
        if(mode is bool) {
          await prefs.setBool('motionStandby',mode);
          _motionStandby=mode;
          _motion.clear();
        }
        if(room is String && room.length<=80) await prefs.setString('monitorRoom',room.trim());
        final info=await const MethodChannel('cribcall/monitor_status').invokeMapMethod<String,dynamic>(message.fields['summary']==true?'summary':'snapshot');
        reply=DetectionCommand(message.requestId,'result',{...?info,'motion':_motionStandby,'room':prefs.getString('monitorRoom')??''});
      } catch(error){reply=DetectionCommand(message.requestId,'error',{'reason':error.toString()});}
      await _sendToConnection(connectionId,reply);
      return;
    }
    if (message.operation == 'faceOverlay') {
      final boxes = <Map<String,dynamic>>[];
      try {
        final f = message.fields;
        final frame = (Platform.isAndroid || Platform.isIOS) ? await ref.read(monitorStreamingProvider.notifier)
            .overlayFrame(connectionId, f['sessionId'] as String, f['trackId'] as String) : null;
        if (frame != null) {
          final faces = await _faces(frame);
          final labels = await _people.faceLabels([for (final face in faces) (face['vector'] as List).cast<double>()]);
          for (var i=0; i<faces.length; i++) {
            boxes.add({'bounds':faces[i]['bounds'], 'aspect':faces[i]['aspect'], 'name':labels[i]});
          }
        }
      } catch (error) {
        _log('Face overlay unavailable: $error');
      }
      await _sendToConnection(connectionId,DetectionCommand(message.requestId,'result',{'boxes':boxes}));
      return;
    }
    if (message.operation == 'cameraResolution') {
      late DetectionCommand reply;
      try {
        final fields = message.fields;
        final result = await ref
            .read(monitorStreamingProvider.notifier)
            .cameraResolution(
              connectionId,
              fields['sessionId'] as String,
              fields['trackId'] as String,
              fields['cameraId'] as String?,
              fields['mode'] as String?,
            );
        reply = DetectionCommand(message.requestId, 'result', result);
      } catch (error) {
        reply = DetectionCommand(message.requestId, 'error', {
          'reason': error.toString(),
        });
      }
      await _sendToConnection(connectionId, reply);
      return;
    }
    if (message.operation == 'cameraLight') {
      late DetectionCommand reply;
      try {
        final f = message.fields;
        final result = await ref.read(monitorStreamingProvider.notifier).cameraLight(connectionId,
          f['sessionId'] as String, f['trackId'] as String, f['level'] as int?);
        reply = DetectionCommand(message.requestId,'result',result);
      } catch (error) {
        reply = DetectionCommand(message.requestId,'error',{'reason':error.toString()});
      }
      await _sendToConnection(connectionId,reply);
      return;
    }
    if (message.operation == 'recordCamera') {
      late DetectionCommand reply;
      try {
        final fields = message.fields;
        final path = await ref.read(monitorStreamingProvider.notifier).recordCamera(
          connectionId, fields['sessionId'] as String, fields['trackId'] as String, fields['start'] as bool);
        reply = DetectionCommand(message.requestId,'result',{'path':path});
      } catch (error) {
        reply = DetectionCommand(message.requestId,'error',{'reason':error is StateError ? error.message : 'Could not save the camera recording.'});
      }
      await _sendToConnection(connectionId,reply);
      return;
    }
    if (message.operation == 'profilePage' || message.operation == 'profileImport') {
      late DetectionCommand reply;
      try {
        if(message.fields['format']!=1) throw const FormatException('Unsupported recognition format');
        if(message.operation=='profileImport'){
          final rows=(message.fields['rows'] as List).cast<Map<String,dynamic>>();
          if(rows.length>8) throw const FormatException('Too many profiles');
          await _people.importRecognition(rows);
          reply=DetectionCommand(message.requestId,'result',{});
        } else {
          final snapshot=await RecognitionSnapshot.read(_people);
          final same=message.fields['digest']==snapshot.digest;
          reply=DetectionCommand(message.requestId,'result',{'digest':snapshot.digest,
            'page':same ? [] : snapshot.page(message.fields['after'] as String?)});
        }
      } catch(error){reply=DetectionCommand(message.requestId,'error',{});}
      await _sendToConnection(connectionId,reply);
      return;
    }
    if (message.operation == 'captureFaces') {
      late DetectionCommand reply;
      try {
        final choices = await _captureCandidates(connectionId,message.requestId);
        reply = DetectionCommand(message.requestId,'result',{'choices':choices});
      } catch (error) {
        reply = DetectionCommand(message.requestId,'error',{'reason':error is StateError ? error.message : 'Could not capture the camera frame. Start watching one camera and try again.'});
      }
      await _sendToConnection(connectionId,reply);
      return;
    }
    if (message.operation == 'sounds' || message.operation == 'setSounds') {
      try {
        if (message.operation == 'setSounds') {
          await _zones.setSounds(
            (message.fields['selected'] as List).cast<String>().toSet(),
          );
        }
        final selected = await _zones.enabledSounds();
        await _sendToConnection(
          connectionId,
          DetectionCommand(message.requestId, 'result', {
            'selected': selected.toList(),
          }),
        );
      } catch (error) {
        await _sendToConnection(
          connectionId,
          DetectionCommand(message.requestId, 'error', {}),
        );
      }
      return;
    }
    if (message.operation == 'preview') {
      String? data;
      final camera = message.fields['camera'];
      if (camera == 'front' || camera == 'rear') {
        final streams = ref.read(monitorStreamingProvider.notifier);
        try {
          final frame = await streams.journalFrame(camera as String);
          if (frame != null && frame.length < 320000)
            data = base64Encode(frame);
        } catch (e) {
          _log('Camera preview unavailable: $e');
        } finally {
          if (_activeZones.isEmpty) await streams.stopJournalCamera();
        }
      }
      await _sendToConnection(
        connectionId,
        DetectionCommand(message.requestId, 'frameResult', {'data': data}),
      );
      return;
    }
    if (message.operation == 'frame') {
      String? data;
      try {
        data = base64Encode(
          await _journal.frame(
            message.fields['id'] as String,
            message.fields['index'] as int,
          ),
        );
      } catch (error) {
        _log('Journal frame unavailable: $error');
      }
      await _sendToConnection(
        connectionId,
        DetectionCommand(message.requestId, 'frameResult', {'data': data}),
      );
      return;
    }
    if (!{'list', 'enroll', 'rename', 'merge'}.contains(message.operation))
      return;
    late DetectionCommand reply;
    try {
      String? savedId;
      if (message.operation == 'rename')
        await _people.rename(
          message.fields['personId'] as String,
          message.fields['name'] as String,
        );
      if (message.operation == 'merge')
        await _people.merge(
          message.fields['personId'] as String,
          message.fields['target'] as String,
        );
      if (message.operation == 'enroll') {
        final f = message.fields;
        final kind = f['kind'] as String;
        final excerpt = f['audioId'] as String?;
        final audio = kind == 'voice'
            ? (excerpt == null
                  ? ref.read(audioCaptureProvider.notifier).recentAudio
                  : await _journal.audio(excerpt))
            : null;
        if (kind == 'voice' && (audio == null || audio.isEmpty))
          throw StateError('No microphone audio available.');
        if (kind != 'voice' && kind != 'face')
          throw ArgumentError('Unknown sample type');
        if (kind == 'face' && _capturingFaceSample)
          throw StateError('Camera capture in progress.');
        if (kind == 'face') _capturingFaceSample = true;
        try {
          final clipId = f['clipId'] as String?;
          Map? chosen;
          if (kind == 'face' && f['target'] != null) {
            final pending = _enrollmentCandidates[connectionId];
            final token = f['target'] as String;
            final index = int.tryParse(token.split('/').last);
            if (pending == null || index == null || index < 0 || index >= pending.faces.length || token != '${pending.request}/$index') {
              throw StateError('The captured face expired. Capture it again.');
            }
            chosen = pending.faces[index];
          }
          var sample =
              (chosen?['crop'] as Uint8List?) ?? audio ??
              (clipId != null
                  ? await _journal.frame(clipId, f['index'] as int)
                  : await ref
                        .read(monitorStreamingProvider.notifier)
                        .captureFaceSample(connectionId));
          if (excerpt != null && audio != null) {
            final start = (f['start'] as num).toDouble();
            final end = (f['end'] as num).toDouble();
            if (!(start >= 0 && start < end && end <= 1))
              throw ArgumentError('Invalid audio segment');
            final samples = audio.length ~/ 2;
            sample = audio.sublist(
              2 * (start * samples).floor(),
              2 * (end * samples).ceil(),
            );
          }
          List<double>? vector;
          if (Platform.isAndroid || Platform.isIOS) {
            if (chosen != null) {
              vector = (chosen['vector'] as List).cast<double>();
            } else if (kind == 'face') {
              final faces = await _faces(sample, enrollment:true);
              final x = (f['x'] as num?)?.toDouble();
              final y = (f['y'] as num?)?.toDouble();
              if (x != null && y != null) {
                double distance(Map face) =>
                    (Offset(x, y) -
                            Offset(face['x'] as double, face['y'] as double))
                        .distance;
                faces.sort((a, b) => distance(a).compareTo(distance(b)));
                if (faces.isEmpty || distance(faces.first) > .15)
                  throw StateError('No face at the selected position');
              } else if (faces.length != 1) {
                throw StateError(faces.isEmpty ? 'No face detected. Move closer to the camera and try again.' : 'More than one face detected. Select a face to enroll.');
              }
              sample = faces.first['crop'] as Uint8List;
              vector = (faces.first['vector'] as List).cast<double>();
            } else {
              vector = await _voice(sample);
            }
          }
          savedId = await _people.enroll(
            vector: vector,
            name: f['name'] as String,
            personId: f['personId'] as String?,
            kind: kind,
            data: sample,
          );
          if (chosen != null) _enrollmentCandidates.remove(connectionId)?.expiry.cancel();
          if (f['eventId'] != null) {
            final saved = (await _people.profiles()).firstWhere(
              (p) => p['id'] == savedId,
            );
            await _journal.correct(
              f['eventId'] as String,
              kind,
              savedId,
              saved['name'] as String,
              x: (f['x'] as num?)?.toDouble(),
              y: (f['y'] as num?)?.toDouble(),
            );
          }
        } finally {
          if (kind == 'face') _capturingFaceSample = false;
        }
      }
      reply = DetectionCommand(message.requestId, 'result', {
        'profiles': await _people.profiles(),
        'savedId': savedId,
      });
    } catch (error) {
      _log('Profile request failed: $error');
      reply = DetectionCommand(message.requestId, 'error', {if (error is StateError) 'reason':error.message});
    }
    await _sendToConnection(connectionId, reply);
  }

  final _zones = DetectionZones();
  final _recentFrames = <String, List<JournalFrame>>{};
  final _faceCooldown = <String, int>{};
  final _targetPeople = <String, String?>{};
  final _activeZones = <String, Rect?>{};
  Timer? _visualTimer;
  Future<void>? _visualWork;
  int _frameCounter = 0;
  bool _motionStandby = false;
  int _lastMotionSample = 0;
  final _motion = <String, SceneMotion>{};
  final _motionEvent = <String,int>{};

  void _startVisualJournal() {
    _visualTimer?.cancel();
    _visualWork = _restoreZones().whenComplete(() => _visualWork = null);
    _visualTimer = Timer.periodic(const Duration(milliseconds: 350), (_) {
      if (_visualWork != null || _activeZones.isEmpty) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (_motionStandby && now - _lastMotionSample < 1000) return;
      _lastMotionSample = now;
      _visualWork = _sampleCamera()
          .catchError((Object e) {
            _log('Visual journal: $e');
          })
          .whenComplete(() => _visualWork = null);
    });
  }

  Future<void> _restoreZones() async {
    _motionStandby=(await SharedPreferences.getInstance()).getBool('motionStandby')??false;
    for (final camera in ['front', 'rear']) {
      final rule = await _zones.rule(camera);
      if (rule.enabled) {
        _activeZones[camera] = rule.rect;
        _targetPeople[camera] = rule.personId;
      } else {
        _activeZones.remove(camera);
        _targetPeople.remove(camera);
      }
    }
  }

  List<JournalFrame> _frames(String camera, int now) =>
      (_recentFrames[camera] ?? [])
          .where((f) => now - f.timestamp <= 3000 && f.timestamp <= now)
          .toList();

  Future<void> _sampleCamera() async {
    final cameras = _activeZones.keys.toList();
    final camera = cameras[(_frameCounter++ ~/ 10) % cameras.length];
    final frame = await ref
        .read(monitorStreamingProvider.notifier)
        .journalFrame(camera,lowPower:_motionStandby);
    if (frame == null ||
        _visualTimer == null ||
        !_activeZones.containsKey(camera))
      return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final frames = _recentFrames.putIfAbsent(camera, () => []);
    frames.removeWhere((f) => now - f.timestamp > 3000);
    if (frame.length > 320000) return;
    frames.add((timestamp: now, jpeg: frame));
    if (_motionStandby) {
      final detector = _motion.putIfAbsent(camera,SceneMotion.new);
      if (!await detector.sample(frame,_activeZones[camera]) || _visualTimer==null || _motion[camera]!=detector) return;
      if(now-(_motionEvent[camera]??0)>=10000) {
        _motionEvent[camera]=now;
        await _journal.recordNoise(now,0,kind:'motion',camera:camera,frames:_frames(camera,now),
          classify:() async => {'label':'Motion detected'});
        await broadcast(NoiseEventMessage(deviceId:state.deviceId??'',timestamp:now,peakLevel:0,label:'Motion detected'));
      }
    }
    if ((!_motionStandby && _frameCounter.isOdd) || now - (_faceCooldown[camera] ?? 0) < 5000)
      return;
    final zone = _activeZones[camera];
    final faces = await _faces(frame);
    final people = <Map<String, dynamic>>[];
    for (final face in faces) {
      if (zone != null &&
          !zone.contains(Offset(face['x'] as double, face['y'] as double)))
        continue;
      final person = await _people.identify(
        'face',
        (face['vector'] as List).cast<double>(),
        face['crop'] as Uint8List,
        camera: camera,
        frameTime: now,
      );
      final target = _targetPeople[camera];
      if (target != null && target != person['personId'] &&
          await _people.resolvePersonId(target) != person['personId']) {
        continue;
      }
      people.add({...person, 'x': face['x'], 'y': face['y']});
    }
    if (people.isEmpty || _visualTimer == null) return;
    _faceCooldown[camera] = now;
    await _journal.recordNoise(
      now,
      0,
      kind: 'face',
      camera: camera,
      frames: _frames(camera, now),
      audio: ref.read(audioCaptureProvider.notifier).recentAudio,
      classify: () async => {
        'label': 'Face detected',
        'faces': people,
        'name': people.map((p) => p['name']).join(', '),
      },
    );
    await broadcast(
      NoiseEventMessage(
        deviceId: state.deviceId ?? '',
        timestamp: now,
        peakLevel: 0,
        label: 'Face detected · ${people.map((p) => p['name']).join(', ')}',
      ),
    );
  }

  Future<void> _handleZone(
    String connectionId,
    CameraZoneMessage message,
  ) async {
    if (!{'get', 'set', 'disable'}.contains(message.operation)) return;
    late CameraZoneMessage reply;
    try {
      if (message.operation == 'set') {
        await _zones.set(
          message.camera,
          decodeZone(message.edges),
          personId: message.personId,
        );
        _targetPeople[message.camera] = message.personId;
        _activeZones[message.camera] = decodeZone(message.edges);
      } else if (message.operation == 'disable') {
        await _zones.disable(message.camera);
        _activeZones.remove(message.camera);
        _motion.remove(message.camera);
        _recentFrames.remove(message.camera);
        if (_activeZones.isEmpty) {
          await _visualWork;
          await ref.read(monitorStreamingProvider.notifier).stopJournalCamera();
        }
      }
      final rule = await _zones.rule(message.camera);
      reply = CameraZoneMessage(
        message.requestId,
        message.camera,
        'result',
        encodeZone(rule.rect),
        personId: rule.personId == null ? null : await _people.resolvePersonId(rule.personId!),
        enabled: rule.enabled,
      );
    } catch (error) {
      _log('Camera zone request failed: $error');
      reply = CameraZoneMessage(
        message.requestId,
        message.camera,
        'error',
        null,
      );
    }
    await _sendToConnection(connectionId, reply);
  }

  final _journal = DetectionJournal();

  static const _classifier = MethodChannel('cribcall/sound_classifier');
  Future<List<double>> _voice(Uint8List audio) async =>
      (await _classifier.invokeListMethod<double>('voice', audio))!;
  Future<List<Map>> _faces(Uint8List jpeg, {bool enrollment=false}) async =>
      (await _classifier.invokeListMethod<Map>(enrollment ? 'enrollmentFaces' : 'faces', jpeg))!;

  Future<Map<String, dynamic>> _classifySound(Uint8List audio) async {
    try {
      final label = await _classifier.invokeMethod<String>('classify', audio);
      if (label == 'Speech' && audio.length >= 16000) {
        final person = await _people.identify(
          'voice',
          await _voice(audio),
          audio,
        );
        return {'label': label, ...person};
      }
      return {if (label != null) 'label': label};
    } catch (error) {
      _log('Sound classification unavailable: $error');
      return {};
    }
  }

  Future<void> _sendAudio(String connectionId, JournalAudio request) async {
    String? pcm;
    try {
      pcm = base64Encode(await _journal.audio(request.audioId));
    } catch (error) {
      _log('Journal excerpt unavailable: $error');
    }
    await _sendToConnection(
      connectionId,
      JournalAudio(request.requestId, request.audioId, reply: true, pcm: pcm),
    );
  }

  Future<void> _sendJournal(String connectionId, JournalRequest request) async {
    List<Map<String, dynamic>>? entries;
    try {
      final all = await _journal.recent();
      final index = request.after == null
          ? -1
          : all.indexWhere((e) => e['id'] == request.after);
      entries = request.after != null && index < 0
          ? []
          : all.skip(index + 1).take(30).toList();
      await _people.resolveJournalPeople(entries);
    } catch (error) {
      _log('Journal read failed: $error');
    }
    await _sendToConnection(
      connectionId,
      JournalResult(request.requestId, entries),
    );
  }

  /// Broadcast a noise event to eligible listeners via WebSocket AND FCM.
  /// Filters per subscription based on threshold and cooldown preferences.
  Future<void> broadcastNoiseEvent({
    required int timestampMs,
    required int peakLevel,
    bool Function(int?, SoundTrigger?)? matchesThreshold,
  }) async {
    final excerpt = ref.read(audioCaptureProvider.notifier).recentAudio;
    final camera = _recentFrames.keys
        .where((k) => _frames(k, timestampMs).isNotEmpty)
        .firstOrNull;
    final classification = (Platform.isAndroid || Platform.isIOS) && excerpt != null
        ? _classifySound(excerpt)
        : Future.value(<String, dynamic>{});
    final bufferedFrames = camera == null
        ? <JournalFrame>[]
        : _frames(camera, timestampMs);
    final detection = await classification;
    final sounds = await _zones.enabledSounds();
    if (!sounds.contains(detection['label'] ?? 'Other sounds')) return;
    unawaited(
      _journal
          .recordNoise(
            timestampMs,
            peakLevel,
            camera: camera,
            frames: bufferedFrames,
            audio: excerpt,
            classify: () async => detection,
          )
          .catchError((Object error) {
            _log('Journal write failed: $error');
          }),
    );
    final deviceId = state.deviceId ?? '';
    final message = NoiseEventMessage(
      deviceId: deviceId,
      timestamp: timestampMs,
      peakLevel: peakLevel,
      label: detection['label'] as String?,
    );

    // Get active subscriptions with their preferences
    final subsController = ref.read(noiseSubscriptionsProvider.notifier);
    await subsController.removeExpired();
    final activeSubs = subsController.active();

    // Filter subscriptions based on per-listener threshold and cooldown
    final eligibleSubs = <NoiseSubscription>[];
    for (final sub in activeSubs) {
      // Check threshold
      if (!(matchesThreshold?.call(sub.threshold, sub.soundTrigger) ?? (peakLevel >= sub.effectiveThreshold))) {
        continue;
      }

      // Check cooldown using persisted lastNoiseEventMs
      final lastBroadcast = sub.lastNoiseEventMs ?? 0;
      final cooldownMs = sub.effectiveCooldownSeconds * 1000;
      if (timestampMs - lastBroadcast < cooldownMs) {
        continue;
      }

      // Subscription is eligible
      eligibleSubs.add(sub);
    }

    // Update lastNoiseEventMs for each eligible subscription (persisted)
    for (final sub in eligibleSubs) {
      unawaited(subsController.updateLastNoiseEvent(
        subscriptionId: sub.subscriptionId,
        timestampMs: timestampMs,
      ));
    }

    if (eligibleSubs.isEmpty) {
      _log(
        'No eligible subscriptions for noise event (level=$peakLevel)',
      );
      return;
    }

    _log(
      'Broadcasting noise to ${eligibleSubs.length}/${activeSubs.length} '
      'eligible subscriptions (level=$peakLevel)',
    );

    // Path 1: WebSocket broadcast to connected clients
    // (only to those whose subscription is eligible)
    final eligibleFingerprints = eligibleSubs
        .map((s) => s.certFingerprint)
        .toSet();

    if (Platform.isAndroid) {
      // Native: send to eligible connections via platform channel
      // toWireJson includes 'type' field required for deserialization
      final messageJson = jsonEncode(message.toWireJson());
      for (final entry in _nativeConnections.entries) {
        if (eligibleFingerprints.contains(entry.value)) {
          try {
            await _androidServer?.sendTo(entry.key, messageJson);
          } catch (e) {
            _log('Failed to send to native ${entry.key}: $e');
          }
        }
      }
    } else {
      // Dart: send to eligible connections directly
      for (final conn in _connections.values) {
        if (eligibleFingerprints.contains(conn.peerFingerprint)) {
          try {
            await conn.send(message);
          } catch (e) {
            _log('Failed to send to ${conn.connectionId}: $e');
          }
        }
      }
    }

    // Path 2: Push notifications to eligible listeners (only if no WebSocket connection)
    await _sendNoiseEventViaPush(
      deviceId: deviceId,
      timestamp: timestampMs,
      peakLevel: peakLevel,
      eligibleSubs: eligibleSubs,
    );
  }

  /// Send noise event via push to pre-filtered eligible subscriptions.
  /// Routes to FCM or webhook based on notification type.
  /// Only sends to subscriptions that don't have an active WebSocket connection.
  Future<void> _sendNoiseEventViaPush({
    required String deviceId,
    required int timestamp,
    required int peakLevel,
    required List<NoiseSubscription> eligibleSubs,
  }) async {
    // Filter out subscriptions that have active WebSocket connections
    final connectedFingerprints = Platform.isAndroid
        ? _nativeConnections.values.toSet()
        : _connections.values.map((c) => c.peerFingerprint).toSet();
    final subsWithoutWebSocket = eligibleSubs
        .where((s) => !connectedFingerprints.contains(s.certFingerprint))
        .toList();

    final wsOnlyCount = subsWithoutWebSocket
        .where((s) => s.isWebsocketOnly)
        .length;
    _log(
      'Noise push filter: eligible=${eligibleSubs.length} '
      'noWs=${subsWithoutWebSocket.length} wsOnly=$wsOnlyCount '
      'connectedWs=${connectedFingerprints.length}',
    );

    if (subsWithoutWebSocket.isEmpty) {
      _log('All eligible subs have WebSocket, skipping push');
      return;
    }

    // Filter out ws-only subscriptions
    final subsNeedingPush = subsWithoutWebSocket
        .where((s) => !s.isWebsocketOnly)
        .toList();

    if (subsNeedingPush.isEmpty) {
      _log('Eligible subs without WebSocket are ws-only, skipping push');
      return;
    }

    // Split by notification type
    final fcmSubs = subsNeedingPush
        .where((s) => s.effectiveNotificationType == NotificationType.fcm)
        .toList();
    final webhookSubs = subsNeedingPush
        .where((s) => s.effectiveNotificationType == NotificationType.webhook)
        .toList();

    _log(
      'Push routing: fcm=${fcmSubs.length} webhook=${webhookSubs.length}',
    );

    // Get monitor name for notification
    final appSession = ref.read(appSessionProvider).asData?.value;
    final monitorName = appSession?.deviceName ?? 'Monitor';

    // Send FCM notifications
    if (fcmSubs.isNotEmpty) {
      await _sendNoiseEventViaFcm(
        deviceId: deviceId,
        monitorName: monitorName,
        timestamp: timestamp,
        peakLevel: peakLevel,
        subscriptions: fcmSubs,
      );
    }

    // Send webhook notifications
    if (webhookSubs.isNotEmpty) {
      await _sendNoiseEventViaWebhook(
        deviceId: deviceId,
        monitorName: monitorName,
        timestamp: timestamp,
        peakLevel: peakLevel,
        subscriptions: webhookSubs,
      );
    }
  }

  /// Send noise event via FCM to subscriptions.
  Future<void> _sendNoiseEventViaFcm({
    required String deviceId,
    required String monitorName,
    required int timestamp,
    required int peakLevel,
    required List<NoiseSubscription> subscriptions,
  }) async {
    final fcmTokens = subscriptions
        .map((s) => s.fcmToken)
        .where((t) => t.isNotEmpty)
        .toSet()
        .toList();

    if (fcmTokens.isEmpty) {
      _log('No FCM tokens available, skipping FCM push');
      return;
    }

    try {
      _fcmSender ??= FcmSender();

      if (!_fcmSender!.isEnabled) {
        _log('FCM not configured, skipping push');
        return;
      }

      final result = await _fcmSender!.sendNoiseEvent(
        remoteDeviceId: deviceId,
        monitorName: monitorName,
        timestamp: timestamp,
        peakLevel: peakLevel,
        fcmTokens: fcmTokens,
      );

      _log(
        'FCM sent: success=${result.success} failure=${result.failure}',
      );

      // Clean up invalid tokens
      if (result.invalidTokens.isNotEmpty) {
        final subsController = ref.read(noiseSubscriptionsProvider.notifier);
        await subsController.clearByTokens(result.invalidTokens);
        for (final token in result.invalidTokens) {
          await ref
              .read(trustedListenersProvider.notifier)
              .clearFcmTokenByToken(token);
        }
      }
    } catch (e) {
      _log('FCM send error: $e');
      // Don't throw - WebSocket delivery is primary path
    }
  }

  /// Send noise event via webhook to subscriptions.
  Future<void> _sendNoiseEventViaWebhook({
    required String deviceId,
    required String monitorName,
    required int timestamp,
    required int peakLevel,
    required List<NoiseSubscription> subscriptions,
  }) async {
    if (subscriptions.isEmpty) return;

    // Lazily initialize webhook sender with monitor identity
    if (_webhookSender == null) {
      final identity = ref.read(identityProvider).asData?.value;
      if (identity == null) {
        _log('Cannot send webhooks: identity not available');
        return;
      }
      _webhookSender = WebhookSender(identity: identity);
    }

    _log('Sending webhook noise to ${subscriptions.length} subscribers');

    // Send to each webhook in parallel with individual error handling
    final results = await Future.wait(
      subscriptions.map((sub) async {
        if (sub.webhookUrl == null || sub.webhookUrl!.isEmpty) {
          _log('Skipping webhook for ${sub.subscriptionId}: no URL');
          return null;
        }

        try {
          return await _webhookSender!.sendNoiseEvent(
            webhookUrl: sub.webhookUrl!,
            remoteDeviceId: deviceId,
            monitorName: monitorName,
            timestamp: timestamp,
            peakLevel: peakLevel,
            subscriptionId: sub.subscriptionId,
          );
        } catch (e) {
          _log('Webhook send error for ${sub.subscriptionId}: $e');
          return null;
        }
      }),
    );

    // Log results
    final successCount = results.where((r) => r?.success == true).length;
    final failureCount = results.length - successCount;
    _log('Webhook results: success=$successCount failure=$failureCount');
  }

  Future<void> stop() async {
    final streams = ref.read(monitorStreamingProvider.notifier);
    _visualTimer?.cancel();
    _visualTimer = null;
    await _visualWork;
    await streams.stopJournalCamera();
    for (final id in {..._nativeConnections.keys, ..._connections.keys}) {
      await streams.endSessionsForConnection(id);
    }
    await _shutdown();
  }

  Future<void> _shutdown() async {
    _visualTimer?.cancel();
    _visualTimer = null;
    _recentFrames.clear();
    _motion.clear();
    _motionEvent.clear();
    _faceCooldown.clear();
    for (final pending in _enrollmentCandidates.values) {pending.expiry.cancel();}
    _enrollmentCandidates.clear();
    await _visualWork;
    _log('Stopping control server');
    _eventSub?.cancel();
    _eventSub = null;
    _androidEventSub?.cancel();
    _androidEventSub = null;
    _connections.clear();
    _nativeConnections.clear();
    _fcmSender?.dispose();
    _fcmSender = null;
    _webhookSender?.dispose();
    _webhookSender = null;

    // Stop platform-specific server
    try {
      await _server?.stop();
    } catch (_) {}
    _server = null;

    try {
      await _androidServer?.stop();
      _androidServer?.dispose();
    } catch (_) {}
    _androidServer = null;

    if (ref.mounted && state.status != ControlServerStatus.stopped) {
      state = const ControlServerState.stopped();
    }
  }
}
