import 'dart:async';
import 'dart:typed_data';

import 'package:cribcall/src/features/listener/widgets/live_captions.dart';
import 'package:cribcall/src/sound/stereo_pcm.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cribcall/live_captions');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late StreamController<Uint8List> packets;
  late List<MethodCall> calls;

  setUp(() {
    packets = StreamController<Uint8List>.broadcast(sync: true);
    calls = [];
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await packets.close();
  });
  Future<void> show(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: LiveCaptions(packets: packets.stream)),
    ),
  );
  Future<void> toggle(WidgetTester tester) async {
    await tester.tap(find.text('French captions'));
    await tester.pump();
  }

  test('mono passes through and signed stereo mixes both microphones', () {
    final mono = Uint8List.fromList([255, 127]);
    expect(StereoPcm.toMono(mono), same(mono));
    expect(StereoPcm.toMono(Uint8List(0)), isNull);
    expect(StereoPcm.toMono(Uint8List(3)), isNull);
    final stereo = ByteData(1280)
      ..setInt16(0, -30000, Endian.little)
      ..setInt16(2, 10000, Endian.little)
      ..setInt16(4, 32767, Endian.little)
      ..setInt16(6, 32767, Endian.little);
    final mixed = StereoPcm.toMono(
      StereoPcm.wrap(stereo.buffer.asUint8List()),
    )!;
    expect(mixed.length, 640);
    expect(ByteData.sublistView(mixed).getInt16(0, Endian.little), -10000);
    expect(ByteData.sublistView(mixed).getInt16(2, Endian.little), 32767);
  });

  testWidgets(
    'captions opt in, revise words, expire and stop consuming audio',
    (tester) async {
      var batches = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method != 'audio') return null;
        expect((call.arguments['pcm'] as Uint8List).length, 6400);
        batches++;
        return batches == 1
            ? {'text': 'bonjour', 'final': false}
            : {'text': 'bonjour tout le monde', 'final': true};
      });
      await show(tester);
      expect(packets.hasListener, isFalse);
      expect(calls, isEmpty);
      await toggle(tester);
      expect(find.text('Waiting for monitor audio…'), findsOneWidget);
      final stereo = StereoPcm.wrap(Uint8List(1280));
      for (var i = 0; i < 10; i++) {
        packets.add(stereo);
      }
      await tester.pump();
      expect(find.text('bonjour'), findsOneWidget);
      for (var i = 0; i < 10; i++) {
        packets.add(Uint8List(640));
      }
      await tester.pump();
      expect(find.text('bonjour tout le monde'), findsOneWidget);
      expect(find.text('bonjour'), findsNothing);
      await tester.pump(const Duration(seconds: 7));
      expect(find.text('Listening for French speech…'), findsOneWidget);
      await toggle(tester);
      expect(packets.hasListener, isFalse);
      expect(calls.map((call) => call.method), [
        'start',
        'audio',
        'audio',
        'stop',
      ]);
      expect(
        calls.map((call) => call.arguments['session']).toSet(),
        hasLength(1),
      );
    },
  );

  testWidgets(
    'late words cannot enter another session and backgrounding releases it',
    (tester) async {
      final oldWords = Completer<Map<String, dynamic>>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'audio' ? await oldWords.future : null;
      });
      await show(tester);
      await toggle(tester);
      packets.add(Uint8List(6400));
      await tester.pump();
      await toggle(tester);
      await toggle(tester);
      oldWords.complete({'text': 'ancienne phrase', 'final': true});
      await tester.pump();
      expect(find.text('ancienne phrase'), findsNothing);
      expect(
        calls.first.arguments['session'],
        isNot(calls.last.arguments['session']),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(packets.hasListener, isFalse);
      expect(calls.last.method, 'stop');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    },
  );

  testWidgets(
    'failed model load permits a retry and disposal stops recognition',
    (tester) async {
      var fail = true;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (fail && call.method == 'start') {
          throw PlatformException(code: 'captions');
        }
        return null;
      });
      await show(tester);
      await toggle(tester);
      expect(find.textContaining('unavailable'), findsOneWidget);
      expect(packets.hasListener, isFalse);
      fail = false;
      await toggle(tester);
      expect(packets.hasListener, isTrue);
      await tester.pumpWidget(const SizedBox());
      expect(calls.last.method, 'stop');
      expect(packets.hasListener, isFalse);
    },
  );
}
