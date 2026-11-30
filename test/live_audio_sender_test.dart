import 'dart:async';
import 'dart:typed_data';

import 'package:cribcall/src/webrtc/live_audio_sender.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

class _SlowChannel extends Fake implements RTCDataChannel {
  @override
  RTCDataChannelState state = RTCDataChannelState.RTCDataChannelOpen;
  @override
  int bufferedAmount = 0;
  final received = <int>[];
  final replies = <Completer<void>>[];

  @override
  Future<void> send(RTCDataChannelMessage message) {
    received.add(message.binary.last);
    final reply = Completer<void>();
    replies.add(reply);
    return reply.future;
  }
}

void main() {
  for (final bytes in [640, 1281]) {
    test(
      'preserves capture order across late platform replies for $bytes-byte PCM',
      () async {
        final channel = _SlowChannel();
        final sender = LiveAudioSender(channel);
        Uint8List packet(int i) => Uint8List(bytes)..last = i;
        // A stalled platform thread can deliver several microphone callbacks at once.
        final pending = [for (var i = 0; i < 10; i++) sender.send(packet(i))];
        expect(channel.received, List.generate(10, (i) => i));
        expect(await sender.send(packet(10)), isFalse);
        for (final reply in channel.replies.reversed) {
          reply.complete();
        }
        expect(await Future.wait(pending), everyElement(isTrue));
        channel.bufferedAmount = 10 * bytes;
        expect(await sender.send(packet(11)), isFalse);
        channel.bufferedAmount = 0;
        final resumed = sender.send(packet(12));
        channel.replies.last.complete();
        expect(await resumed, isTrue);
        expect(channel.received.last, 12);
        expect(sender.droppedPackets, 2);
      },
    );
  }
}
