import 'dart:async';
import 'dart:typed_data';

import 'package:cribcall/src/domain/models.dart';
import 'package:cribcall/src/sound/audio_capture.dart';
import 'package:cribcall/src/sound/audio_playback.dart';
import 'package:cribcall/src/sound/stereo_pcm.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const audio = MethodChannel('cribcall/audio');
  const events = EventChannel('cribcall/audio_events');

  IOSAudioCaptureService capture() =>
      IOSAudioCaptureService(settings: NoiseSettings.defaults, onNoise: (_) {});

  tearDown(() {
    messenger.setMockMethodCallHandler(audio, null);
    messenger.setMockStreamHandler(events, null);
  });

  test(
    'iPhone capture stops before opening the microphone if permission is denied',
    () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(audio, (call) async {
        calls.add(call.method);
        return false;
      });
      await expectLater(capture().start(), throwsStateError);
      expect(calls, ['hasPermission', 'requestPermission']);
    },
  );

  test(
    'iPhone stereo packets keep both live channels and a mono journal excerpt',
    () async {
      final listening = Completer<MockStreamHandlerEventSink>();
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(
          onListen: (_, sink) => listening.complete(sink),
        ),
      );
      messenger.setMockMethodCallHandler(
        audio,
        (call) async => call.method == 'hasPermission' ? true : null,
      );
      final service = capture();
      await service.start();
      final samples = Uint8List(1280);
      samples[0] = 17;
      samples[2] = 42;
      final packet = StereoPcm.wrap(samples);
      final received = service.rawAudioStream.first;
      (await listening.future).success(packet);
      expect(await received, packet);
      expect(service.recentAudio, StereoPcm.channel(samples, 1));
      await service.stop();
    },
  );

  test(
    'native viewer starts playback with saved volume and passes interleaved samples',
    () async {
      const channel = MethodChannel('cribcall/audio_playback');
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start' ? true : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final player = MethodChannelAudioPlaybackService(methodChannel: channel);
      await player.setVolume(1.5);
      expect(await player.start(), isTrue);
      final pcm = Uint8List.fromList([0, 128, 255, 127]);
      await player.write(pcm);
      await player.stop();
      expect(calls.map((call) => call.method), [
        'start',
        'setVolume',
        'write',
        'stop',
      ]);
      expect(calls[1].arguments['volume'], 1.5);
      expect(calls[2].arguments['data'], pcm);
    },
  );
}
