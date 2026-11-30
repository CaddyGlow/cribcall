import 'dart:convert';

/// WebSocket control message types (post-pairing).
/// These are exchanged over the mTLS WebSocket connection.
enum ControlMessageType {
  cameraZone('CAMERA_ZONE'),
  detectionCommand('DETECTION_COMMAND'),
  journalAudio('JOURNAL_AUDIO'),
  journalRequest('JOURNAL_REQUEST'),
  journalResult('JOURNAL_RESULT'),
  noiseEvent('NOISE_EVENT'),
  startStreamRequest('START_STREAM_REQUEST'),
  startStreamResponse('START_STREAM_RESPONSE'),
  switchCamera('SWITCH_CAMERA'),
  cameraSwitched('CAMERA_SWITCHED'),
  endStream('END_STREAM'),
  pinStream('PIN_STREAM'),
  webrtcOffer('WEBRTC_OFFER'),
  webrtcAnswer('WEBRTC_ANSWER'),
  webrtcIce('WEBRTC_ICE'),
  ping('PING'),
  pong('PONG'),
  fcmTokenUpdate('FCM_TOKEN_UPDATE'),
  monitorSettings('MONITOR_SETTINGS'),
  setMicrophoneGain('SET_MICROPHONE_GAIN'),
  microphoneGainResult('MICROPHONE_GAIN_RESULT'),
  getMonitorSettings('GET_MONITOR_SETTINGS'),
  updateListenerSettings('UPDATE_LISTENER_SETTINGS');

  const ControlMessageType(this.wireValue);

  final String wireValue;

  static ControlMessageType fromWire(String raw) {
    return ControlMessageType.values.firstWhere(
      (t) => t.wireValue == raw,
      orElse: () => throw FormatException('Unsupported message type: $raw'),
    );
  }
}

/// Base class for all WebSocket control messages
abstract class ControlMessage {
  ControlMessageType get type;

  Map<String, dynamic> toJson();

  Map<String, dynamic> toWireJson() => {'type': type.wireValue, ...toJson()};

  String toJsonString() => jsonEncode(toWireJson());
}

class CameraZoneMessage extends ControlMessage {
  CameraZoneMessage(
    this.requestId,
    this.camera,
    this.operation,
    this.edges, {
    this.personId,
    this.enabled,
  });
  final String? personId;
  final bool? enabled;
  final String requestId;
  final String camera;
  final String operation;
  final List<dynamic>? edges;
  @override
  ControlMessageType get type => ControlMessageType.cameraZone;
  @override
  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    'camera': camera,
    'operation': operation,
    'edges': edges,
    'personId': personId,
    'enabled': enabled,
  };
}

class DetectionCommand extends ControlMessage {
  DetectionCommand(this.requestId, this.operation, this.fields);
  final String requestId;
  final String operation;
  final Map<String, dynamic> fields;
  @override
  ControlMessageType get type => ControlMessageType.detectionCommand;
  @override
  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    'operation': operation,
    'fields': fields,
  };
}

class JournalAudio extends ControlMessage {
  JournalAudio(this.requestId, this.audioId, {this.reply = false, this.pcm});
  final String requestId;
  final String audioId;
  final bool reply;
  final String? pcm;
  @override
  ControlMessageType get type => ControlMessageType.journalAudio;
  @override
  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    'audioId': audioId,
    'reply': reply,
    if (pcm != null) 'pcm': pcm,
  };
}

class JournalRequest extends ControlMessage {
  JournalRequest(this.requestId, [this.after]);
  final String? after;
  final String requestId;
  @override
  ControlMessageType get type => ControlMessageType.journalRequest;
  @override
  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    if (after != null) 'after': after,
  };
}

class JournalResult extends ControlMessage {
  JournalResult(this.requestId, this.entries);
  final String requestId;
  final List<Map<String, dynamic>>? entries;
  @override
  ControlMessageType get type => ControlMessageType.journalResult;
  @override
  Map<String, dynamic> toJson() => {'requestId': requestId, 'entries': entries};
}

class NoiseEventMessage extends ControlMessage {
  NoiseEventMessage({
    required this.deviceId,
    required this.timestamp,
    required this.peakLevel,
    this.label,
  });

  final String deviceId;
  final int timestamp;
  final int peakLevel;
  final String? label;

  @override
  ControlMessageType get type => ControlMessageType.noiseEvent;

  factory NoiseEventMessage.fromJson(Map<String, dynamic> json) {
    return NoiseEventMessage(
      deviceId: json['deviceId'] as String,
      timestamp: json['timestamp'] as int,
      peakLevel: json['peakLevel'] as int,
      label: json['label'] as String?,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'timestamp': timestamp,
    'peakLevel': peakLevel,
    if (label != null) 'label': label,
  };
}

class StartStreamRequestMessage extends ControlMessage {
  StartStreamRequestMessage({required this.sessionId, required this.mediaType});

  final String sessionId;
  final String mediaType; // "audio" | "audio_video"

  @override
  ControlMessageType get type => ControlMessageType.startStreamRequest;

  factory StartStreamRequestMessage.fromJson(Map<String, dynamic> json) {
    return StartStreamRequestMessage(
      sessionId: json['sessionId'] as String,
      mediaType: json['mediaType'] as String,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        'sessionId': sessionId,
        'mediaType': mediaType,
      };
}

class StartStreamResponseMessage extends ControlMessage {
  StartStreamResponseMessage({
    required this.sessionId,
    required this.accepted,
    this.reason,
    this.canSwitchCamera = false,
    this.canWatchBoth = false,
  });

  final String sessionId;
  final bool accepted;
  final String? reason;
  final bool canSwitchCamera;
  final bool canWatchBoth;

  @override
  ControlMessageType get type => ControlMessageType.startStreamResponse;

  factory StartStreamResponseMessage.fromJson(Map<String, dynamic> json) {
    return StartStreamResponseMessage(
      sessionId: json['sessionId'] as String,
      accepted: json['accepted'] as bool,
      reason: json['reason'] as String?,
      canSwitchCamera: json['canSwitchCamera'] == true,
      canWatchBoth: json['canWatchBoth'] == true,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        'sessionId': sessionId,
        'accepted': accepted,
        if (reason != null) 'reason': reason,
        if (canSwitchCamera) 'canSwitchCamera': true,
        if (canWatchBoth) 'canWatchBoth': true,
      };
}

class SwitchCameraMessage extends ControlMessage {
  SwitchCameraMessage(this.sessionId, this.requestId);
  final String sessionId;
  final String requestId;
  @override
  ControlMessageType get type => ControlMessageType.switchCamera;
  @override
  Map<String, dynamic> toJson() => {'sessionId': sessionId, 'requestId': requestId};
}

class CameraSwitchedMessage extends ControlMessage {
  CameraSwitchedMessage(this.sessionId, this.requestId, this.success);
  final String sessionId;
  final String requestId;
  final bool success;
  @override
  ControlMessageType get type => ControlMessageType.cameraSwitched;
  @override
  Map<String, dynamic> toJson() => {'sessionId': sessionId, 'requestId': requestId, 'success': success};
}

class EndStreamMessage extends ControlMessage {
  EndStreamMessage({required this.sessionId});

  final String sessionId;

  @override
  ControlMessageType get type => ControlMessageType.endStream;

  factory EndStreamMessage.fromJson(Map<String, dynamic> json) {
    return EndStreamMessage(sessionId: json['sessionId'] as String);
  }

  @override
  Map<String, dynamic> toJson() => {'sessionId': sessionId};
}

class PinStreamMessage extends ControlMessage {
  PinStreamMessage({required this.sessionId});

  final String sessionId;

  @override
  ControlMessageType get type => ControlMessageType.pinStream;

  factory PinStreamMessage.fromJson(Map<String, dynamic> json) {
    return PinStreamMessage(sessionId: json['sessionId'] as String);
  }

  @override
  Map<String, dynamic> toJson() => {'sessionId': sessionId};
}

class WebRtcOfferMessage extends ControlMessage {
  WebRtcOfferMessage({required this.sessionId, required this.sdp});

  final String sessionId;
  final String sdp;

  @override
  ControlMessageType get type => ControlMessageType.webrtcOffer;

  factory WebRtcOfferMessage.fromJson(Map<String, dynamic> json) {
    return WebRtcOfferMessage(
      sessionId: json['sessionId'] as String,
      sdp: json['sdp'] as String,
    );
  }

  @override
  Map<String, dynamic> toJson() => {'sessionId': sessionId, 'sdp': sdp};
}

class WebRtcAnswerMessage extends ControlMessage {
  WebRtcAnswerMessage({required this.sessionId, required this.sdp});

  final String sessionId;
  final String sdp;

  @override
  ControlMessageType get type => ControlMessageType.webrtcAnswer;

  factory WebRtcAnswerMessage.fromJson(Map<String, dynamic> json) {
    return WebRtcAnswerMessage(
      sessionId: json['sessionId'] as String,
      sdp: json['sdp'] as String,
    );
  }

  @override
  Map<String, dynamic> toJson() => {'sessionId': sessionId, 'sdp': sdp};
}

class WebRtcIceMessage extends ControlMessage {
  WebRtcIceMessage({required this.sessionId, required this.candidate});

  final String sessionId;
  final Map<String, dynamic> candidate;

  @override
  ControlMessageType get type => ControlMessageType.webrtcIce;

  factory WebRtcIceMessage.fromJson(Map<String, dynamic> json) {
    return WebRtcIceMessage(
      sessionId: json['sessionId'] as String,
      candidate: (json['candidate'] as Map).cast<String, dynamic>(),
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        'sessionId': sessionId,
        'candidate': candidate,
      };
}

class PingMessage extends ControlMessage {
  PingMessage({required this.timestamp});

  final int timestamp;

  @override
  ControlMessageType get type => ControlMessageType.ping;

  factory PingMessage.fromJson(Map<String, dynamic> json) {
    return PingMessage(timestamp: json['timestamp'] as int);
  }

  @override
  Map<String, dynamic> toJson() => {'timestamp': timestamp};
}

class PongMessage extends ControlMessage {
  PongMessage({required this.timestamp});

  final int timestamp;

  @override
  ControlMessageType get type => ControlMessageType.pong;

  factory PongMessage.fromJson(Map<String, dynamic> json) {
    return PongMessage(timestamp: json['timestamp'] as int);
  }

  @override
  Map<String, dynamic> toJson() => {'timestamp': timestamp};
}

/// Message sent by Listener to Monitor to share/update FCM token.
/// This enables Monitor to send push notifications via FCM.
class FcmTokenUpdateMessage extends ControlMessage {
  FcmTokenUpdateMessage({
    required this.fcmToken,
    required this.deviceId,
  });

  final String fcmToken;
  final String deviceId;

  @override
  ControlMessageType get type => ControlMessageType.fcmTokenUpdate;

  factory FcmTokenUpdateMessage.fromJson(Map<String, dynamic> json) {
    return FcmTokenUpdateMessage(
      fcmToken: json['fcmToken'] as String,
      deviceId: json['deviceId'] as String,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        'fcmToken': fcmToken,
        'deviceId': deviceId,
      };
}

/// Message sent by Monitor to Listener containing current audio settings.
/// Sent on connection and in response to GetMonitorSettingsMessage.
class MonitorSettingsMessage extends ControlMessage {
  MonitorSettingsMessage({
    this.canSetMicrophoneGain = false,
    this.supportsQuietThresholds = false,
    this.canSetVideoResolution = false,
    required this.threshold,
    required this.minDurationMs,
    required this.cooldownSeconds,
    required this.audioInputGain,
    required this.autoStreamType,
    required this.autoStreamDurationSec,
  });

  final int threshold;
  final int minDurationMs;
  final int cooldownSeconds;
  final int audioInputGain;
  final bool canSetMicrophoneGain;
  final bool supportsQuietThresholds;
  final bool canSetVideoResolution;
  final String autoStreamType; // "none" | "audio" | "audioVideo"
  final int autoStreamDurationSec;

  @override
  ControlMessageType get type => ControlMessageType.monitorSettings;

  factory MonitorSettingsMessage.fromJson(Map<String, dynamic> json) {
    return MonitorSettingsMessage(
      canSetMicrophoneGain: json['canSetMicrophoneGain'] == true,
      supportsQuietThresholds: json['supportsQuietThresholds'] == true,
      canSetVideoResolution: json['canSetVideoResolution'] == true,
      threshold: json['threshold'] as int,
      minDurationMs: json['minDurationMs'] as int,
      cooldownSeconds: json['cooldownSeconds'] as int,
      audioInputGain: json['audioInputGain'] as int,
      autoStreamType: json['autoStreamType'] as String,
      autoStreamDurationSec: json['autoStreamDurationSec'] as int,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        'threshold': threshold,
        'minDurationMs': minDurationMs,
        'cooldownSeconds': cooldownSeconds,
        'audioInputGain': audioInputGain,
        if (canSetMicrophoneGain) 'canSetMicrophoneGain': true,
        if (supportsQuietThresholds) 'supportsQuietThresholds': true,
        if (canSetVideoResolution) 'canSetVideoResolution': true,
        'autoStreamType': autoStreamType,
        'autoStreamDurationSec': autoStreamDurationSec,
      };
}

class SetMicrophoneGain extends ControlMessage {
  SetMicrophoneGain(this.requestId, this.percent);

  final String requestId;
  final int percent;

  @override
  ControlMessageType get type => ControlMessageType.setMicrophoneGain;

  @override
  Map<String, dynamic> toJson() => {'requestId': requestId, 'percent': percent};
}

class MicrophoneGainResult extends ControlMessage {
  MicrophoneGainResult(this.requestId, {this.error});

  final String requestId;
  final String? error;

  @override
  ControlMessageType get type => ControlMessageType.microphoneGainResult;

  @override
  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    if (error != null) 'error': error,
  };
}

/// Message sent by Listener to Monitor to request current settings.
class GetMonitorSettingsMessage extends ControlMessage {
  GetMonitorSettingsMessage();

  @override
  ControlMessageType get type => ControlMessageType.getMonitorSettings;

  factory GetMonitorSettingsMessage.fromJson(Map<String, dynamic> json) {
    return GetMonitorSettingsMessage();
  }

  @override
  Map<String, dynamic> toJson() => {};
}

/// Message sent by Listener to Monitor to update per-listener settings.
/// These settings override the monitor's defaults for this specific listener.
class UpdateListenerSettingsMessage extends ControlMessage {
  UpdateListenerSettingsMessage({
    this.threshold,
    this.cooldownSeconds,
    this.autoStreamType,
    this.autoStreamDurationSec,
  });

  final int? threshold;
  final int? cooldownSeconds;
  final String? autoStreamType; // "none" | "audio" | "audioVideo"
  final int? autoStreamDurationSec;

  @override
  ControlMessageType get type => ControlMessageType.updateListenerSettings;

  factory UpdateListenerSettingsMessage.fromJson(Map<String, dynamic> json) {
    return UpdateListenerSettingsMessage(
      threshold: json['threshold'] as int?,
      cooldownSeconds: json['cooldownSeconds'] as int?,
      autoStreamType: json['autoStreamType'] as String?,
      autoStreamDurationSec: json['autoStreamDurationSec'] as int?,
    );
  }

  @override
  Map<String, dynamic> toJson() => {
        if (threshold != null) 'threshold': threshold,
        if (cooldownSeconds != null) 'cooldownSeconds': cooldownSeconds,
        if (autoStreamType != null) 'autoStreamType': autoStreamType,
        if (autoStreamDurationSec != null)
          'autoStreamDurationSec': autoStreamDurationSec,
      };
}

/// Factory to deserialize control messages from wire format
class ControlMessageFactory {
  static ControlMessage fromWireJson(Map<String, dynamic> json) {
    final typeValue = json['type'];
    if (typeValue is! String) {
      throw const FormatException('Control message missing type');
    }
    final type = ControlMessageType.fromWire(typeValue);
    final body = Map<String, dynamic>.of(json)..remove('type');

    switch (type) {
      case ControlMessageType.cameraZone:
        return CameraZoneMessage(
          body['requestId'] as String,
          body['camera'] as String,
          body['operation'] as String,
          body['edges'] as List?,
          personId: body['personId'] as String?,
          enabled: body['enabled'] as bool?,
        );
      case ControlMessageType.detectionCommand:
        return DetectionCommand(
          body['requestId'] as String,
          body['operation'] as String,
          body['fields'] as Map<String, dynamic>,
        );
      case ControlMessageType.journalAudio:
        return JournalAudio(
          body['requestId'] as String,
          body['audioId'] as String,
          reply: body['reply'] as bool,
          pcm: body['pcm'] as String?,
        );
      case ControlMessageType.journalRequest:
        return JournalRequest(
          body['requestId'] as String,
          body['after'] as String?,
        );
      case ControlMessageType.journalResult:
        return JournalResult(
          body['requestId'] as String,
          (body['entries'] as List?)?.cast<Map<String, dynamic>>(),
        );
      case ControlMessageType.noiseEvent:
        return NoiseEventMessage.fromJson(body);
      case ControlMessageType.startStreamRequest:
        return StartStreamRequestMessage.fromJson(body);
      case ControlMessageType.startStreamResponse:
        return StartStreamResponseMessage.fromJson(body);
      case ControlMessageType.switchCamera:
        return SwitchCameraMessage(body['sessionId'] as String, body['requestId'] as String);
      case ControlMessageType.cameraSwitched:
        return CameraSwitchedMessage(body['sessionId'] as String, body['requestId'] as String, body['success'] as bool);
      case ControlMessageType.endStream:
        return EndStreamMessage.fromJson(body);
      case ControlMessageType.pinStream:
        return PinStreamMessage.fromJson(body);
      case ControlMessageType.webrtcOffer:
        return WebRtcOfferMessage.fromJson(body);
      case ControlMessageType.webrtcAnswer:
        return WebRtcAnswerMessage.fromJson(body);
      case ControlMessageType.webrtcIce:
        return WebRtcIceMessage.fromJson(body);
      case ControlMessageType.ping:
        return PingMessage.fromJson(body);
      case ControlMessageType.pong:
        return PongMessage.fromJson(body);
      case ControlMessageType.fcmTokenUpdate:
        return FcmTokenUpdateMessage.fromJson(body);
      case ControlMessageType.monitorSettings:
        return MonitorSettingsMessage.fromJson(body);
      case ControlMessageType.setMicrophoneGain:
        return SetMicrophoneGain(body['requestId'] as String, body['percent'] as int);
      case ControlMessageType.microphoneGainResult:
        return MicrophoneGainResult(body['requestId'] as String, error: body['error'] as String?);
      case ControlMessageType.getMonitorSettings:
        return GetMonitorSettingsMessage.fromJson(body);
      case ControlMessageType.updateListenerSettings:
        return UpdateListenerSettingsMessage.fromJson(body);
    }
  }

  static ControlMessage? tryFromWireJson(Map<String, dynamic> json) {
    try {
      return fromWireJson(json);
    } catch (_) {
      return null;
    }
  }
}
