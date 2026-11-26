import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'package:flutter/services.dart';

import 'webrtc_config.dart';

/// Callback for ICE candidates to send to remote peer.
typedef OnIceCandidate = void Function(Map<String, dynamic> candidate);

/// Callback when connection state changes.
typedef OnConnectionState = void Function(RTCPeerConnectionState state);

/// Callback to provide audio data for streaming.
typedef AudioDataProvider = Stream<Uint8List> Function();

/// WebRTC session for streaming audio/video from monitor to listener.
/// This is the Monitor-side implementation (creates offer, captures local media).
///
/// On Android, uses data channel to stream audio from the foreground service
/// instead of getUserMedia to avoid mic conflicts.
class MonitorWebRtcSession {
  MonitorWebRtcSession({
    required this.sessionId,
    required this.onIceCandidate,
    this.onConnectionState,
    this.mediaType = 'audio',
    this.audioDataProvider,
    WebRtcConfig? config,
  }) : _config = config ?? const WebRtcConfig();

  final String sessionId;
  final OnIceCandidate onIceCandidate;
  final OnConnectionState? onConnectionState;
  final String mediaType;
  final WebRtcConfig _config;

  /// Provider for audio data (used on Android to get data from AudioCaptureService).
  final AudioDataProvider? audioDataProvider;

  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  MediaStream? _switchedVideo;
  RTCRtpSender? _videoSender;
  List<MediaDeviceInfo> _cameras = [];
  bool _switching = false;
  bool get canSwitchCamera => !dual && _cameras.length > 1;
  bool get dual => mediaType == 'audio_dual_video';
  List<String> _pair = [];
  bool get canWatchBoth => _pair.length == 2;
  MediaStream? _frontStream;
  RTCDataChannel? _audioDataChannel;
  StreamSubscription<Uint8List>? _audioSubscription;
  bool _disposed = false;
  bool _answerApplied = false;
  final _pendingIce = <Map<String, dynamic>>[];

  /// Whether this session has been disposed.
  bool get isDisposed => _disposed;

  /// Current local stream (if any).
  MediaStream? get localStream => _localStream;

  /// Whether using data channel for audio (Android).
  bool get usesDataChannelAudio =>
      !kIsWeb && Platform.isAndroid && audioDataProvider != null;

  /// Initialize the peer connection and capture local media.
  Future<void> initialize() async {
    if (_disposed) return;

    _log(
      'Initializing monitor WebRTC session (dataChannel=$usesDataChannelAudio)',
    );

    final configuration = {
      'iceServers': _config.iceServers.isEmpty
          ? [
              // LAN-only: empty ice servers for host candidates only
            ]
          : _config.iceServers,
      'sdpSemantics': 'unified-plan',
    };

    final peer = await createPeerConnection(configuration);
    if (_disposed) {
      await peer.close();
      return;
    }
    _peerConnection = peer;

    _peerConnection!.onIceCandidate = (candidate) {
      if (_disposed || candidate.candidate == null) return;
      _log('ICE candidate: ${candidate.candidate}');
      onIceCandidate({
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    };

    _peerConnection!.onIceConnectionState = (state) {
      _log('ICE connection state: $state');
    };

    _peerConnection!.onConnectionState = (state) {
      if (_disposed) return;
      _log('Connection state: $state');
      onConnectionState?.call(state);

      // Start sending audio data when connected (for data channel mode)
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected &&
          usesDataChannelAudio) {
        _startAudioDataStream();
      }
    };

    // On Android with audio provider, use data channel instead of getUserMedia
    if (usesDataChannelAudio) {
      await _createAudioDataChannel();
    }
    if (!_disposed && (!usesDataChannelAudio || mediaType != 'audio')) {
      await _captureLocalMedia();
    }

    _log('Monitor WebRTC session initialized');
  }

  /// Create a data channel for streaming audio (Android).
  Future<void> _createAudioDataChannel() async {
    _log('Creating audio data channel');

    final channelInit = RTCDataChannelInit()
      ..ordered = true
      ..maxRetransmits = 1;

    final channel = await _peerConnection!.createDataChannel(
      'audio',
      channelInit,
    );

    if (_disposed) {
      await channel.close();
      return;
    }
    _audioDataChannel = channel;
    channel.onDataChannelState = (state) {
      _log('Audio data channel state: $state');
    };

    _log('Audio data channel created');
  }

  /// Start streaming audio data through the data channel.
  void _startAudioDataStream() {
    if (_audioDataChannel == null || audioDataProvider == null) {
      _log(
        'Cannot start audio stream: channel=${_audioDataChannel != null}, provider=${audioDataProvider != null}',
      );
      return;
    }

    _log('Starting audio data stream');

    int packetCount = 0;
    bool sending = false;
    _audioSubscription?.cancel();
    _audioSubscription = audioDataProvider!().listen(
      (data) async {
        final channel = _audioDataChannel;
        if (_disposed ||
            sending ||
            channel == null ||
            channel.state != RTCDataChannelState.RTCDataChannelOpen) {
          return;
        }
        // 3,200 bytes is 100 ms of 16 kHz mono PCM.
        if ((channel.bufferedAmount ?? 0) + data.length > 3200) return;
        sending = true;
        try {
          await channel.send(RTCDataChannelMessage.fromBinary(data));
          packetCount++;
          if (packetCount == 1 || packetCount % 100 == 0) {
            _log('Sent audio packet #$packetCount (${data.length} bytes)');
          }
        } catch (e) {
          _log('Error sending audio data: $e');
        } finally {
          sending = false;
        }
      },
      onError: (e) => _log('Audio data stream error: $e'),
      onDone: () => _log('Audio data stream ended (sent $packetCount packets)'),
    );
  }

  Future<void> _captureLocalMedia() async {
    _log('Capturing local media: $mediaType');

    if (Platform.isAndroid && mediaType != 'audio') {
      try {
        _pair =
            await const MethodChannel(
              'cribcall/device_info',
            ).invokeListMethod<String>('concurrentCameraPair') ??
            [];
      } catch (e) {
        _log('Concurrent cameras unavailable: $e');
      }
    }
    if (dual && !canWatchBoth)
      throw StateError('Concurrent capture unavailable');
    final constraints = <String, dynamic>{
      'audio': !usesDataChannelAudio
          ? {
              'echoCancellation': true,
              'noiseSuppression': true,
              'autoGainControl': true,
            }
          : false,
      'video': dual
          ? _cameraConstraints(_pair.first, 'environment')
          : mediaType == 'audio_video'
          ? _videoConstraints
          : false,
    };

    try {
      final stream = await navigator.mediaDevices.getUserMedia(constraints);
      if (_disposed) {
        await _releaseMedia(stream);
        return;
      }
      _localStream = stream;
      if (mediaType != 'audio' && stream.getVideoTracks().isEmpty) {
        throw StateError('No camera video track is available');
      }

      // Add tracks to peer connection
      for (final track in stream.getTracks()) {
        if (_disposed) return;
        _log('Adding track: ${track.kind}');
        final sender = await _peerConnection!.addTrack(track, stream);
        if (track.kind == 'video') {
          _videoSender = sender;
          try {
            _cameras = await Helper.cameras;
          } catch (e) {
            _log('Camera enumeration unavailable: $e');
          }
        }
      }
      if (dual && !_disposed) {
        final front = await navigator.mediaDevices.getUserMedia({
          'audio': false,
          'video': _cameraConstraints(_pair.last, 'user'),
        });
        if (_disposed) {
          await _releaseMedia(front);
          return;
        }
        _frontStream = front;
        await _peerConnection!.addTrack(front.getVideoTracks().single, front);
      }
    } catch (e) {
      _log('Error capturing local media: $e');
      rethrow;
    }
  }

  Map<String, dynamic> _cameraConstraints(String id, String facing) => {
    ..._videoConstraints,
    'facingMode': facing,
    'optional': [
      {'sourceId': id},
    ],
  };

  static const _videoConstraints = {
    'facingMode': 'environment',
    'width': 640,
    'height': 480,
    'frameRate': 15,
  };

  Future<bool> switchCamera() async {
    final sender = _videoSender;
    final track = (_switchedVideo ?? _localStream)
        ?.getVideoTracks()
        .firstOrNull;
    if (_disposed ||
        _switching ||
        !canSwitchCamera ||
        sender == null ||
        track == null) {
      return false;
    }
    _switching = true;
    MediaStream? candidate;
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        await Helper.switchCamera(track);
        return !_disposed;
      }
      final current = _cameras.indexWhere(
        (camera) => camera.deviceId == track.getSettings()['deviceId'],
      );
      final next = _cameras[(current + 1) % _cameras.length].deviceId;
      candidate = await navigator.mediaDevices.getUserMedia({
        'audio': false,
        'video': {
          ..._videoConstraints,
          'optional': [
            {'sourceId': next},
          ],
        },
      });
      final replacement = candidate.getVideoTracks().firstOrNull;
      if (_disposed ||
          replacement == null ||
          replacement.getSettings()['deviceId'] != next) {
        return false;
      }
      await sender.replaceTrack(replacement);
      if (_disposed) return false;
      final previous = _switchedVideo;
      _switchedVideo = candidate;
      candidate = null;
      if (previous != null) {
        await _releaseMedia(previous);
      } else {
        await _localStream?.removeTrack(track);
        await track.stop();
      }
      return true;
    } catch (e) {
      _log('Camera switch failed: $e');
      return false;
    } finally {
      _switching = false;
      if (candidate != null) await _releaseMedia(candidate);
    }
  }

  /// Create and return an SDP offer to send to the listener.
  Future<String> createOffer() async {
    if (_disposed || _peerConnection == null) {
      throw StateError('Session not initialized or disposed');
    }

    _log('Creating offer');
    final offer = await _peerConnection!.createOffer();

    _log('Setting local description (offer)');
    await _peerConnection!.setLocalDescription(offer);

    return offer.sdp!;
  }

  /// Handle incoming SDP answer from listener.
  Future<void> handleAnswer(String sdp) async {
    if (_disposed || _peerConnection == null) {
      throw StateError('Session not initialized or disposed');
    }

    _log('Setting remote description (answer)');
    final answer = RTCSessionDescription(sdp, 'answer');
    await _peerConnection!.setRemoteDescription(answer);
    _answerApplied = true;
    for (final candidate in _pendingIce) {
      await addIceCandidate(candidate);
    }
    _pendingIce.clear();
    if (_disposed || _videoSender == null) return;
    try {
      final senders = (await _peerConnection!.getSenders()).where(
        (s) => s.track?.kind == 'video',
      );
      for (final sender in senders) {
        if (_disposed || sender.parameters.encodings?.isNotEmpty != true) {
          return;
        }
        final params = sender.parameters;
        for (final encoding in params.encodings ?? <RTCRtpEncoding>[]) {
          encoding.maxBitrate = _config.maxBitrateBps ~/ (dual ? 2 : 1);
          encoding.maxFramerate = 15;
        }
        params.degradationPreference = RTCDegradationPreference.BALANCED;
        final applied = await sender.setParameters(params);
        _log('Video bitrate cap applied: $applied');
      }
    } catch (e) {
      _log('Using default video congestion control: $e');
    }
  }

  /// Add ICE candidate from remote peer.
  Future<void> addIceCandidate(Map<String, dynamic> candidateMap) async {
    if (_disposed || _peerConnection == null) return;

    if (!_answerApplied) {
      _pendingIce.add(candidateMap);
      return;
    }
    final candidate = RTCIceCandidate(
      candidateMap['candidate'] as String?,
      candidateMap['sdpMid'] as String?,
      candidateMap['sdpMLineIndex'] as int?,
    );

    _log('Adding ICE candidate');
    await _peerConnection!.addCandidate(candidate);
  }

  /// Dispose of this session and clean up resources.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;

    _log('Disposing monitor WebRTC session');

    // Stop audio data subscription
    final cancelAudio = _audioSubscription?.cancel();
    _audioSubscription = null;

    // Close audio data channel
    try {
      await _audioDataChannel?.close();
    } catch (e) {
      _log('Error closing audio data channel: $e');
    }
    _audioDataChannel = null;

    try {
      final front = _frontStream;
      if (front != null) await _releaseMedia(front);
      final stream = _localStream;
      if (stream != null) await _releaseMedia(stream);
      final switched = _switchedVideo;
      if (switched != null) await _releaseMedia(switched);
    } catch (e) {
      _log('Error disposing local stream: $e');
    }
    _localStream = null;

    try {
      await _peerConnection?.close();
    } catch (e) {
      _log('Error closing peer connection: $e');
    }
    _peerConnection = null;
    await cancelAudio;

    _log('Monitor WebRTC session disposed');
  }

  Future<void> _releaseMedia(MediaStream stream) async {
    try {
      for (final track in stream.getTracks()) {
        await track.stop();
      }
    } finally {
      await stream.dispose();
    }
  }

  void _log(String message) {
    developer.log('[$sessionId] $message', name: 'monitor_webrtc');
    debugPrint('[monitor_webrtc] [$sessionId] $message');
  }
}
