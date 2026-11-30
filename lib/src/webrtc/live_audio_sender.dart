import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Keeps at most 200 ms of 20 ms PCM packets in the platform channel and SCTP.
class LiveAudioSender {
  LiveAudioSender(this.channel);

  final RTCDataChannel channel;
  int _pendingBytes = 0;
  int droppedPackets = 0;

  Future<bool> send(Uint8List packet) async {
    final size = packet.length;
    if (channel.state != RTCDataChannelState.RTCDataChannelOpen ||
        _pendingBytes + (channel.bufferedAmount ?? 0) + size > 10 * size) {
      droppedPackets++;
      return false;
    }

    _pendingBytes += size;
    try {
      // Submit immediately in capture order. A method-channel reply for the
      // preceding packet can arrive after the next microphone callback.
      await channel.send(RTCDataChannelMessage.fromBinary(packet));
      return true;
    } finally {
      _pendingBytes -= size;
    }
  }
}
