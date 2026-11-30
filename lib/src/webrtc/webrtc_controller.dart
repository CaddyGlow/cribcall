import '../sound/stereo_pcm.dart';
import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:uuid/uuid.dart';

import '../control/control_messages.dart';
import '../control/control_service.dart';
import '../state/app_state.dart';
import 'webrtc_session.dart';

/// State of the WebRTC streaming session.
enum StreamingStatus { idle, connecting, connected, disconnected, error }

/// State for the WebRTC streaming controller.
class StreamingState {
  const StreamingState({
    this.status = StreamingStatus.idle,
    this.sessionId,
    this.monitorName,
    this.error,
    this.mediaType = 'audio',
    this.remoteStream,
    this.otherStream,
    this.canSwitchCamera = false,
    this.canWatchBoth = false,
  });

  final StreamingStatus status;
  final String? sessionId;
  final String? monitorName;
  final String? error;
  final String mediaType;
  final MediaStream? remoteStream;
  final MediaStream? otherStream;
  final bool canSwitchCamera;
  final bool canWatchBoth;

  StreamingState copyWith({
    StreamingStatus? status,
    String? sessionId,
    String? monitorName,
    String? error,
    MediaStream? remoteStream,
    MediaStream? otherStream,
    bool? canSwitchCamera,
    bool? canWatchBoth,
  }) {
    return StreamingState(
      status: status ?? this.status,
      sessionId: sessionId ?? this.sessionId,
      monitorName: monitorName ?? this.monitorName,
      error: error,
      mediaType: mediaType,
      remoteStream: remoteStream ?? this.remoteStream,
      otherStream: otherStream ?? this.otherStream,
      canSwitchCamera: canSwitchCamera ?? this.canSwitchCamera,
      canWatchBoth: canWatchBoth ?? this.canWatchBoth,
    );
  }
}

/// Controller for WebRTC streaming.
/// Manages the peer connection and coordinates with the control client.
class StreamingController extends Notifier<StreamingState> {
  WebRtcSession? _session;
  Timer? _startTimeout;
  final _pendingIce = <Map<String, dynamic>>[];
  bool _offerApplied = false;
  Completer<bool>? _cameraResult;
  String? _cameraRequestId;
  StreamSubscription<ControlMessage>? _signalingSubscription;

  /// Stream of audio data received via data channel (for Android monitors).
  final _directions = StreamController<String>.broadcast();
  Stream<String> get directions => _directions.stream;
  final _audioDataController = StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get audioDataStream => _audioDataController.stream;

  /// Whether receiving audio via data channel (instead of media track).
  bool get usesDataChannelAudio => _session?.usesDataChannelAudio ?? false;

  @override
  StreamingState build() {
    ref.onDispose(_cleanup);
    _subscribeToSignaling();
    ref.listen(controlClientProvider, (previous, next) {
      if (previous?.status == ControlClientStatus.connected &&
          previous?.connectionId != next.connectionId) {
        _closeSession();
        state = const StreamingState();
      }
    });
    return const StreamingState();
  }

  void _subscribeToSignaling() {
    final controlClient = ref.read(controlClientProvider.notifier);
    _signalingSubscription?.cancel();
    _signalingSubscription = controlClient.webrtcSignaling.listen(
      _handleSignalingMessage,
      onError: (e) => _log('Signaling error: $e'),
    );
  }

  void _handleSignalingMessage(ControlMessage message) {
    _log('Signaling message: ${message.type.name}');

    switch (message) {
      case StartStreamResponseMessage(
        :final sessionId,
        :final accepted,
        :final reason,
        :final canSwitchCamera,
        :final canWatchBoth,
      ):
        _handleStreamResponse(
          sessionId,
          accepted,
          reason,
          canSwitchCamera,
          canWatchBoth,
        );

      case CameraSwitchedMessage(
        :final sessionId,
        :final requestId,
        :final success,
      ):
        if (state.sessionId == sessionId &&
            requestId == _cameraRequestId &&
            _cameraResult?.isCompleted == false) {
          _cameraResult!.complete(success);
        }

      case WebRtcOfferMessage(:final sessionId, :final sdp):
        _handleOffer(sessionId, sdp);

      case WebRtcIceMessage(:final sessionId, :final candidate):
        _handleIceCandidate(sessionId, candidate);

      case EndStreamMessage(:final sessionId):
        _handleStreamEnded(sessionId);

      default:
        break;
    }
  }

  void _handleStreamResponse(
    String sessionId,
    bool accepted,
    String? reason,
    bool canSwitchCamera,
    bool canWatchBoth,
  ) {
    if (sessionId != state.sessionId) return;
    if (!accepted) {
      _startTimeout?.cancel();
      _log('Stream request rejected: $reason');
      state = state.copyWith(
        status: StreamingStatus.error,
        error: reason ?? 'Stream request rejected',
      );
      return;
    }

    _log('Stream request accepted: $sessionId');
    state = state.copyWith(
      status: StreamingStatus.connecting,
      sessionId: sessionId,
      canSwitchCamera: canSwitchCamera,
      canWatchBoth: canWatchBoth,
    );
  }

  Future<void> _handleOffer(String sessionId, String sdp) async {
    if (state.sessionId != sessionId ||
        state.status != StreamingStatus.connecting) {
      _log('Ignoring offer for different session: $sessionId');
      return;
    }

    _log('Handling WebRTC offer');
    final requestedMediaType = state.mediaType;

    try {
      if (state.mediaType == 'audio_video' &&
          !RegExp(r'^m=video [1-9]\d* ', multiLine: true).hasMatch(sdp)) {
        throw StateError('Update CribCall on the monitor to enable video.');
      }
      // Create session if not exists
      final session = _session = WebRtcSession(
        sessionId: sessionId,
        onIceCandidate: _sendIceCandidate,
        onRemoteStream: _onRemoteStream,
        onConnectionState: (next) {
          if (state.sessionId == sessionId) _onConnectionState(next);
        },
        onDirection: (value) {
          if (!_directions.isClosed) _directions.add(value);
        },
        onAudioData: _onAudioData,
      );

      await session.initialize();
      if (state.sessionId != sessionId) return;
      final answerSdp = await session.handleOffer(sdp);
      if (state.sessionId != sessionId) return;
      _offerApplied = true;
      for (final candidate in _pendingIce.toList()) {
        await session.addIceCandidate(candidate);
      }
      if (state.sessionId != sessionId) return;
      _pendingIce.clear();

      // Send answer to monitor
      await ref
          .read(controlClientProvider.notifier)
          .sendWebRtcAnswer(sessionId: sessionId, sdp: answerSdp);
    } catch (e) {
      if (state.sessionId != sessionId) return;
      _startTimeout?.cancel();
      _log('Error handling offer: $e');
      await endStream();
      if (state.sessionId == null) {
        state = StreamingState(
          status: StreamingStatus.error,
          error: e.toString(),
          mediaType: requestedMediaType,
        );
      }
    }
  }

  Future<void> _handleIceCandidate(
    String sessionId,
    Map<String, dynamic> candidate,
  ) async {
    if (state.sessionId != sessionId) {
      _log('Ignoring ICE candidate for different/no session');
      return;
    }

    if (!_offerApplied) {
      _pendingIce.add(candidate);
      return;
    }
    try {
      await _session!.addIceCandidate(candidate);
    } catch (e) {
      _log('Error adding ICE candidate: $e');
    }
  }

  void _handleStreamEnded(String sessionId) {
    if (state.sessionId != sessionId) return;

    _log('Stream ended by monitor');
    _closeSession();
    state = StreamingState(
      status: StreamingStatus.disconnected,
      mediaType: state.mediaType,
    );
  }

  void _sendIceCandidate(Map<String, dynamic> candidate) {
    final sessionId = state.sessionId;
    if (sessionId == null) return;

    ref
        .read(controlClientProvider.notifier)
        .sendWebRtcIce(sessionId: sessionId, candidate: candidate);
  }

  void _onRemoteStream(MediaStream stream) {
    _log('Remote stream received');
    if (state.mediaType == 'audio_dual_video' &&
        state.remoteStream != null &&
        state.remoteStream!.id != stream.id) {
      state = state.copyWith(otherStream: stream);
    } else {
      state = state.copyWith(remoteStream: stream);
    }
  }

  bool swapAudioChannels = false;
  int _audioDataCount = 0;

  void _onAudioData(Uint8List data) {
    _audioDataCount++;
    if (_audioDataCount == 1 || _audioDataCount % 100 == 0) {
      _log(
        '_onAudioData #$_audioDataCount (${data.length} bytes, hasListeners=${_audioDataController.hasListener})',
      );
    }
    if (!_audioDataController.isClosed) {
      _audioDataController.add(swapAudioChannels && StereoPcm.matches(data) ? StereoPcm.swapped(data) : data);
    }
  }

  void _onConnectionState(RTCPeerConnectionState connectionState) {
    _log('Peer connection state: $connectionState');

    switch (connectionState) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        _startTimeout?.cancel();
        state = state.copyWith(status: StreamingStatus.connected);
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
      case RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        state = state.copyWith(status: StreamingStatus.disconnected);
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
        state = state.copyWith(
          status: StreamingStatus.error,
          error: 'Connection failed',
        );
      default:
        break;
    }
  }

  /// Request a stream from the connected monitor.
  Future<void> requestStream({String mediaType = 'audio'}) async {
    final controlClient = ref.read(controlClientProvider);
    if (controlClient.status != ControlClientStatus.connected) {
      state = state.copyWith(
        status: StreamingStatus.error,
        error: 'Not connected to monitor',
      );
      return;
    }

    if (state.status == StreamingStatus.connecting ||
        state.status == StreamingStatus.connected) {
      return;
    }
    if (state.sessionId != null) await endStream();
    if (ref.read(controlClientProvider).connectionId !=
        controlClient.connectionId) {
      return;
    }
    final sessionId = const Uuid().v4();
    state = StreamingState(
      status: StreamingStatus.connecting,
      monitorName: controlClient.monitorName,
      sessionId: sessionId,
      mediaType: mediaType,
    );
    _startTimeout = Timer(Duration(seconds: mediaType != 'audio' ? 60 : 20), () {
      if (state.sessionId == sessionId &&
          state.status == StreamingStatus.connecting) {
        ref.read(controlClientProvider.notifier).endStream(sessionId);
        _closeSession();
        state = StreamingState(
          status: StreamingStatus.error,
          mediaType: mediaType,
          error: mediaType == 'audio_video'
              ? 'Video timed out. Open CribCall on the monitor and check camera access.'
              : 'Audio connection timed out',
        );
      }
    });

    try {
      await ref
          .read(controlClientProvider.notifier)
          .requestStream(sessionId: sessionId, mediaType: mediaType);
    } catch (e) {
      if (state.sessionId != sessionId) return;
      _startTimeout?.cancel();
      _log('Error requesting stream: $e');
      state = state.copyWith(
        status: StreamingStatus.error,
        error: 'Failed to request stream: $e',
      );
    }
  }

  Future<bool> switchCamera() async {
    final id = state.sessionId;
    if (id == null ||
        !state.canSwitchCamera ||
        state.status != StreamingStatus.connected ||
        _cameraResult != null) {
      return false;
    }
    final result = _cameraResult = Completer<bool>();
    final requestId = _cameraRequestId = const Uuid().v4();
    try {
      await ref
          .read(controlClientProvider.notifier)
          .send(SwitchCameraMessage(id, requestId));
      return await result.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => false,
      );
    } catch (_) {
      return false;
    } finally {
      if (identical(_cameraResult, result)) _cameraResult = null;
    }
  }

  Future<void> endStream() async {
    final sessionId = state.sessionId;
    if (sessionId == null) return;

    _log('Ending stream');
    _closeSession();
    state = const StreamingState();

    try {
      await ref.read(controlClientProvider.notifier).endStream(sessionId);
    } catch (e) {
      _log('Error ending stream: $e');
    }
  }

  /// Pin the current stream to keep it alive.
  Future<void> pinStream() async {
    final sessionId = state.sessionId;
    if (sessionId == null) return;

    try {
      await ref.read(controlClientProvider.notifier).pinStream(sessionId);
    } catch (e) {
      _log('Error pinning stream: $e');
    }
  }

  void _closeSession() {
    if (_cameraResult?.isCompleted == false) _cameraResult!.complete(false);
    _cameraResult = null;
    _startTimeout?.cancel();
    _pendingIce.clear();
    _offerApplied = false;
    _session?.dispose();
    _session = null;
  }

  Future<void> _cleanup() async {
    _signalingSubscription?.cancel();
    _signalingSubscription = null;
    _closeSession();
    await _directions.close();
    await _audioDataController.close();
  }

  void _log(String message) {
    developer.log(message, name: 'streaming_ctrl');
    debugPrint('[streaming_ctrl] $message');
  }
}

/// Provider for the streaming controller.
final streamingProvider = NotifierProvider<StreamingController, StreamingState>(
  StreamingController.new,
);
