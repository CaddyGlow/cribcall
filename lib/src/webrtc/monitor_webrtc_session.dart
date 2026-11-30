import '../config/build_flags.dart';
import '../sound/stereo_pcm.dart';
import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'package:flutter/services.dart';

import 'webrtc_config.dart';
import 'live_audio_sender.dart';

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
  bool _frontFacing = false;
  MediaStreamTrack? trackForFacing(String camera) {
    if (dual && camera == 'front')
      return _frontStream?.getVideoTracks().firstOrNull;
    if ((camera == 'front') != _frontFacing) return null;
    return (_switchedVideo ?? _localStream)?.getVideoTracks().firstOrNull;
  }

  static const _resolution = MethodChannel('cribcall/camera_resolution');
  final _resolutionModes = <String, String>{};
  final _resolutionCameras = <String, String>{};

  Future<void> _configureVideo(RTCRtpSender sender, String mode) async {
    final params = sender.parameters;
    final encodings = params.encodings;
    if (encodings == null || encodings.isEmpty)
      throw StateError('Video encoder is starting');
    final fixed = mode != 'auto';
    var bitrate = _config.maxBitrateBps ~/ (dual ? 2 : 1);
    if (fixed) {
      final dimensions = mode.split('x').map(int.parse).toList();
      // Allow about 0.2 bits per pixel per frame at 15 fps for a fixed size.
      bitrate = (dimensions[0] * dimensions[1] * 3).clamp(bitrate, 100000000);
    }
    for (final encoding in encodings) {
      encoding.maxBitrate = bitrate;
      encoding.maxFramerate = 15;
      encoding.scaleResolutionDownBy = 1;
    }
    params.degradationPreference = fixed
        ? RTCDegradationPreference.MAINTAIN_RESOLUTION
        : RTCDegradationPreference.BALANCED;
    if (!await sender.setParameters(params))
      throw StateError('Encoder rejected this resolution policy');
  }

  Future<Map<String, dynamic>> cameraResolution(
    String trackId,
    String? cameraId,
    String? mode,
  ) async {
    if (!Platform.isAndroid || _disposed || !_answerApplied)
      throw StateError('Video is not connected');
    final senders = await _peerConnection!.getSenders();
    final sender = senders
        .where((s) => s.track?.id == trackId && s.track?.kind == 'video')
        .firstOrNull;
    if (sender == null) throw StateError('Camera feed has changed');
    final other = senders
        .where((s) => s.track?.kind == 'video' && s.track?.id != trackId)
        .firstOrNull;
    final stats = await sender.getStats();
    final outbound = stats
        .where(
          (s) =>
              s.type == 'outbound-rtp' &&
              s.values['kind'] != 'audio' &&
              s.values['codecId'] != null,
        )
        .firstOrNull;
    final codec =
        stats
            .where((s) => s.id == outbound?.values['codecId'])
            .firstOrNull
            ?.values['mimeType'] ??
        'video/${sender.parameters.codecs?.firstOrNull?.name}';
    final args = {
      'track': trackId,
      'otherTrack': other?.track?.id,
      'codec': codec,
    };
    final formats = await _resolution.invokeMapMethod<String, dynamic>(
      'formats',
      args,
    );
    if (formats == null || _disposed) throw StateError('Camera feed has ended');
    final previous = _resolutionModes[trackId] ?? 'auto';
    if (mode == null) return {...formats, 'selected': previous};
    if (cameraId != formats['cameraId'])
      throw StateError('Camera lens has changed');
    if (mode != 'auto' && !(formats['sizes'] as List).contains(mode))
      throw StateError('Size unavailable on this camera');
    if (mode != previous) {
      final restoreSize = formats['capture'];
      final autoSize = dual ? '640x480' : '1280x720';
      // Auto returns to the actual startup size if the camera chose a nearby format.
      final target = mode == 'auto' ? _autoSizes[trackId] ?? autoSize : mode;
      if (previous == 'auto') _autoSizes[trackId] = restoreSize as String;
      try {
        await _configureVideo(sender, mode);
        await _resolution.invokeMethod('resize', {
          ...args,
          'cameraId': cameraId,
          'size': target,
          'auto': mode == 'auto',
        });
      } catch (_) {
        if (!_disposed) await _configureVideo(sender, previous);
        rethrow;
      }
      _resolutionModes[trackId] = mode;
      _resolutionCameras[trackId] = cameraId!;
    }
    return {...formats, 'selected': mode};
  }

  final _autoSizes = <String, String>{};

  static const _light = MethodChannel('cribcall/camera_light');
  int _rearLevel = 0;
  bool _screenUsed = false;
  Future<Map<String,dynamic>> cameraLight(String trackId,int? level) async {
    if ((!Platform.isAndroid && !Platform.isIOS) || _disposed || _switching) throw StateError('Camera lighting requires an active mobile camera.');
    final front = trackForFacing('front')?.id == trackId;
    if (!front && trackForFacing('rear')?.id != trackId) throw StateError('Camera is no longer streaming.');
    if (front && level != null && level > 0) _screenUsed = true;
    final result = await _light.invokeMapMethod<String,dynamic>(front ? 'screen' : 'torch',
        {'session':sessionId,'track':trackId,'level':level});
    if (!front && level != null) _rearLevel = level;
    return {...?result,'front':front,'level':result?['level'] ?? _rearLevel};
  }
  Future<void> _clearScreen() async {
    if (!_screenUsed) return;
    _screenUsed = false;
    await _light.invokeMethod<void>('clear',{'session':sessionId});
  }

  static const _iosCamera = MethodChannel('cribcall/ios_camera');
  static const _iosMonitorVideo = MethodChannel('cribcall/monitor_video');
  final _recordings = <String, ({MediaRecorder? recorder, String path, String track})>{};
  Future<void> _recordingWork = Future.value();

  Future<String> recordCamera(String trackId, bool start) {
    final work = _recordingWork.then((_) async {
      if (_disposed || (!Platform.isAndroid && !Platform.isIOS)) throw StateError('Recording requires a live mobile camera.');
      final current = _recordings[trackId];
      if (start && current != null) return current.path;
      if (!start) {
        if (current == null) throw StateError('This camera is not recording.');
        _recordings.remove(trackId);
        await _finishRecording(current);
        return current.path;
      }
      final track = [trackForFacing('rear'), trackForFacing('front')]
          .whereType<MediaStreamTrack>().where((t) => t.id == trackId).firstOrNull;
      if (track == null) throw StateError('Camera feed changed. Reopen the wall.');
      final movies = await const MethodChannel('cribcall/device_info').invokeMethod<String>('moviesDirectory');
      if (movies == null) throw StateError('Movies folder unavailable.');
      final directory = await Directory('$movies/CribCall').create(recursive:true);
      final path = '${directory.path}/camera-${DateTime.now().microsecondsSinceEpoch}.mp4';
      final recorder = Platform.isAndroid ? MediaRecorder() : null;
      if (recorder != null) {
        await recorder.start(path, videoTrack: track);
      } else {
        await _iosCamera.invokeMethod<void>('startRecording', {'track': trackId, 'path': path});
      }
      _recordings[trackId] = (recorder: recorder, path: path, track: trackId);
      return path;
    });
    _recordingWork = work.then<void>((_) {},onError:(Object _) {});
    return work;
  }

  Future<void> _finishRecording(({MediaRecorder? recorder, String path, String track}) recording) async {
    if (Platform.isIOS) {
      await _iosCamera.invokeMethod<void>('stopRecording', {'track': recording.track});
      return;
    }
    try {
      await recording.recorder!.stop();
    } on PlatformException catch (error) {
      // flutter_webrtc also tries to insert the deprecated MediaStore DATA
      // column after stopping the encoder. Scoped storage rejects this step.
      if (!(error.message ?? '').contains('Mutation of _data is not allowed')) rethrow;
    }
    await const MethodChannel('cribcall/device_info').invokeMethod<void>(
      'indexRecording', {'path':recording.path});
  }

  MediaStream? _frontStream;
  bool _viewerAcceptsStereo = false;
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
      !kIsWeb && (Platform.isAndroid || Platform.isIOS) && audioDataProvider != null;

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
    channel.onMessage = (message) {
      if (!message.isBinary && message.text == StereoPcm.request) _viewerAcceptsStereo = true;
    };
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
    final channel = _audioDataChannel!;
    final sender = LiveAudioSender(channel);
    bool readingDirection = false;
    _audioSubscription?.cancel();
    _audioSubscription = audioDataProvider!().listen(
      (data) async {
        if (_disposed) return;
        try {
          final stereo = StereoPcm.matches(data);
          final outgoing = stereo && !_viewerAcceptsStereo ? StereoPcm.channel(StereoPcm.payload(data), 1) : data;
          if (!await sender.send(outgoing) || _disposed) return;
          packetCount++;
          if (packetCount == 1 || packetCount % 100 == 0) {
            _log('Sent audio packet #$packetCount (${outgoing.length} bytes, dropped=${sender.droppedPackets})');
          }
          if (kSoundDirectionEnabled && Platform.isAndroid && !(stereo && _viewerAcceptsStereo) &&
              packetCount % 15 == 0 && !readingDirection) {
            readingDirection = true;
            try {
              final direction = await const MethodChannel('cribcall/device_info')
                  .invokeMethod<String>('getSoundDirection');
              if (direction != null && !_disposed) {
                await channel.send(RTCDataChannelMessage('direction/$direction'));
              }
            } finally {
              readingDirection = false;
            }
          }
        } catch (e) {
          _log('Error sending audio data: $e');
        }
      },
      onError: (e) => _log('Audio data stream error: $e'),
      onDone: () => _log('Audio data stream ended (sent $packetCount packets)'),
    );
  }

  Future<void> _captureLocalMedia() async {
    _log('Capturing local media: $mediaType');

    if (Platform.isIOS && mediaType != 'audio') {
      await _iosMonitorVideo.invokeMethod<void>('start', sessionId);
      if (_disposed) return;
    }
    if ((Platform.isAndroid || Platform.isIOS) && mediaType != 'audio') {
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
          ? _dualCameraConstraints(_pair.first, 'environment')
          : mediaType == 'audio_video'
          ? _videoConstraints
          : false,
    };

    try {
      if (dual && Platform.isIOS) {
        await _captureIOSPair();
        return;
      }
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
          'video': _dualCameraConstraints(_pair.last, 'user'),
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

  Future<void> _captureIOSPair() async {
    final rear = await createLocalMediaStream('rear');
    MediaStream? front;
    var transferred = false;
    try {
      front = await createLocalMediaStream('front');
      await _iosCamera.invokeMethod<void>('startPair', {
        'devices': _pair,
        'streams': [rear.id, front.id],
      });
      await rear.getMediaTracks();
      await front.getMediaTracks();
      if (_disposed) return;
      transferred = true;
      _localStream = rear;
      _frontStream = front;
      _videoSender = await _peerConnection!.addTrack(rear.getVideoTracks().single, rear);
      if (!_disposed) {
        await _peerConnection!.addTrack(front.getVideoTracks().single, front);
      }
    } finally {
      if (!transferred) {
        await _releaseMedia(rear);
        if (front != null) await _releaseMedia(front);
      }
    }
  }

  Map<String, dynamic> _dualCameraConstraints(String id, String facing) => {
    ..._videoConstraints,
    'width': 640,
    'height': 480,
    'facingMode': facing,
    'optional': [
      {'sourceId': id},
    ],
  };

  static const _videoConstraints = {
    'facingMode': 'environment',
    'width': 1280,
    'height': 720,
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
        await _clearScreen();
        if (Platform.isAndroid && (_resolutionModes[track.id] ?? 'auto') != 'auto') {
          await cameraResolution(track.id!, _resolutionCameras[track.id], 'auto');
        }
        await Helper.switchCamera(track);
        _rearLevel = 0;
        _frontFacing = !_frontFacing;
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
        if (_disposed) return;
        await _configureVideo(sender, 'auto');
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
    if (Platform.isIOS && mediaType != 'audio') {
      try {
        await _iosMonitorVideo.invokeMethod<void>('stop', sessionId);
      } catch (error) {
        _log('Could not restore Auto-Lock: $error');
      }
    }
    try { await _clearScreen(); } catch (error) { _log("Screen light cleanup: $error"); }

    _log('Disposing monitor WebRTC session');

    await _recordingWork;
    for (final recording in _recordings.values) {
      try { await _finishRecording(recording); } catch (e) { _log('Could not finalize recording: $e'); }
    }
    _recordings.clear();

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
