import 'dart:async';

import 'package:cribcall/src/sound/audio_playback.dart';
import 'package:cribcall/src/sound/room_audio_output.dart';
import 'package:cribcall/src/sound/stereo_pcm.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cribcall/audio_playback');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late List<String> failures;
  setUp(() {
    calls = [];
    failures = [];
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  RoomAudioOutput room(String id) => RoomAudioOutput(
    player: MethodChannelAudioPlaybackService(
      outputId: id,
      methodChannel: channel,
    ),
    onFailure: () => failures.add(id),
  );
  List<MethodCall> forRoom(String id) =>
      calls.where((c) => c.arguments['outputId'] == id).toList();

  testWidgets(
    'two rooms play concurrently and muting one preserves the other',
    (tester) async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start' ? true : null;
      });
      final first = room('first')..setVolume(0.75);
      final second = room('second')..setVolume(1.25);
      final stereo = Uint8List(1280)..[2] = 85;
      final mono = Uint8List.fromList([16, 0, 128, 255]);
      first.add(StereoPcm.wrap(stereo));
      second.add(mono);
      await tester.pump();
      expect(forRoom('first').last.arguments['data'], stereo);
      expect(forRoom('second').last.arguments['data'], [
        16,
        0,
        16,
        0,
        128,
        255,
        128,
        255,
      ]);
      expect(forRoom('first')[1].arguments['volume'], 0.75);
      expect(forRoom('second')[1].arguments['volume'], 1.25);
      first.close();
      first.add(mono);
      second.add(mono);
      await tester.pump();
      expect(forRoom('first').last.method, 'stop');
      expect(forRoom('second').map((c) => c.method), [
        'start',
        'setVolume',
        'write',
        'write',
      ]);
      second.close();
      await tester.pump();
      expect(failures, isEmpty);
    },
  );

  testWidgets(
    'closing during startup discards queued samples and releases only that output',
    (tester) async {
      final slow = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start' ? await slow.future : null;
      });
      final old = room('old');
      old.add(Uint8List(640));
      old.close();
      final next = room('new')..add(Uint8List(640));
      slow.complete(true);
      await tester.pump();
      expect(forRoom('old').map((c) => c.method), [
        'start',
        'setVolume',
        'stop',
      ]);
      expect(forRoom('new').last.method, 'write');
      next.close();
      await tester.pump();
    },
  );

  testWidgets(
    'a room that fails to open does not repeatedly reopen or block another',
    (tester) async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'start'
            ? call.arguments['outputId'] == 'good'
            : null;
      });
      final bad = room('bad')..add(Uint8List(640));
      final good = room('good')..add(Uint8List(640));
      await tester.pump();
      bad.add(Uint8List(640));
      expect(forRoom('bad'), hasLength(1));
      expect(failures, ['bad']);
      expect(forRoom('good').last.method, 'write');
      good.close();
      await tester.pump();
    },
  );
}
