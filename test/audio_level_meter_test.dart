import 'dart:async';
import 'package:cribcall/src/domain/sound_trigger.dart';
import 'dart:typed_data';

import 'package:cribcall/src/features/listener/widgets/audio_level_meter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('quiet-capable monitor accepts a limit below its own default', (
    tester,
  ) async {
    final packets = StreamController<Uint8List>.broadcast();
    var value = const SoundTrigger(manualDb: -54);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, update) => AudioLevelMeter(
              packets: packets.stream,
              detectionLimit: 10,
              monitorThreshold: 20,
              supportsQuietThresholds: true,
              soundTrigger: value,
              onSetTrigger: (v) async => update(() => value = v),
              onSetLimit: (_) async {},
            ),
          ),
        ),
      ),
    );
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.min, -96);
    expect(slider.value, -54);
    slider.onChangeEnd!(-70);
    await tester.pump();
    await tester.tap(find.text('-70 dBFS'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '-103.4567');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(value.manualDb, -103.4567);
    expect(tester.widget<Slider>(find.byType(Slider)).value, -96);
    await tester.tap(find.text('Auto'));
    await tester.pumpAndSettle();
    expect(value.automatic, isTrue);
    await tester.tap(find.text('6 dB'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '3.275');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(value.marginDb, 3.275);
    await tester.tap(find.text('Manual'));
    await tester.pumpAndSettle();
    expect(find.text('-103.4567 dBFS'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await packets.close();
  });

  testWidgets(
    'live detection meter marks the trigger and saves a released slider',
    (tester) async {
      final packets = StreamController<Uint8List>.broadcast(sync: true);
      final saves = <int>[];
      var threshold = 65;
      Widget meter({bool swapped = false}) => MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, update) => AudioLevelMeter(
              packets: packets.stream,
              detectionLimit: threshold,
              monitorThreshold: 50,
              channelsSwapped: swapped,
              onSetLimit: (value) async {
                saves.add(value);
                update(() => threshold = value);
              },
            ),
          ),
        ),
      );
      await tester.pumpWidget(meter());
      final stereo = Uint8List(1281)..[0] = 2;
      final pcm = ByteData.sublistView(stereo, 1);
      for (var i = 0; i < 320; i++) {
        pcm.setInt16(i * 4, 32767, Endian.little);
        pcm.setInt16(i * 4 + 2, 328, Endian.little);
      }
      packets.add(stereo);
      await tester.pump(const Duration(milliseconds: 150));
      LinearProgressIndicator bar() => tester
          .widgetList<LinearProgressIndicator>(
            find.byType(LinearProgressIndicator),
          )
          .singleWhere((bar) => bar.semanticsLabel == 'Room sound level');
      expect(bar().value, closeTo(56 / 96, .001));
      expect(
        bar().semanticsValue,
        '-40.0 dBFS, detection limit 65% (-21 dBFS)',
      );
      final slider = tester.widget<Slider>(find.byType(Slider));
      slider.onChanged!(35);
      await tester.pump();
      expect(saves, isEmpty);
      expect(
        find.text('This monitor starts detecting at 50%.'),
        findsOneWidget,
      );
      expect(
        bar().semanticsValue,
        '-40.0 dBFS, detection limit 50% (-30 dBFS)',
      );
      slider.onChangeEnd!(35);
      await tester.pump();
      expect(saves, [35]);
      await tester.pumpWidget(meter(swapped: true));
      packets.add(stereo);
      await tester.pump(const Duration(milliseconds: 150));
      expect(bar().value, closeTo(1, .001));
      // Quiet PCM below the detector's −60 dBFS floor still moves the live bar.
      for (final (sample, db) in [(2, -84.3), (4, -78.3)]) {
        packets.add(Uint8List.fromList([sample, 0, sample, 0]));
        await tester.pump(const Duration(milliseconds: 150));
        expect(find.text('$db dBFS'), findsOneWidget);
        expect(bar().value, closeTo((db + 96) / 96, .001));
        expect(saves, [35]);
      }
      await tester.pump(const Duration(milliseconds: 150));
      expect(bar().value, 0);
      await tester.pumpWidget(const SizedBox());
      await packets.close();
    },
  );

  testWidgets('meters signed PCM and clears after packet loss', (tester) async {
    final packets = StreamController<Uint8List>.broadcast(sync: true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AudioLevelMeter(packets: packets.stream)),
      ),
    );
    packets.add(Uint8List.fromList([0, 64, 0, 192]));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('-6 dBFS'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('≤−96 dBFS'), findsOneWidget);
    String? history() => tester
        .widgetList<Semantics>(find.byType(Semantics))
        .firstWhere(
          (w) => w.properties.label == 'Sound history, last 30 seconds',
        )
        .properties
        .value;
    expect(history(), 'Sound present');
    await tester.pump(const Duration(seconds: 30));
    expect(history(), 'Quiet');
    packets.add(Uint8List.fromList([2, 0, 254, 255]));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('-84 dBFS'), findsOneWidget);
    expect(history(), 'Sound present');
    await tester.pumpWidget(const SizedBox());
    expect(packets.hasListener, isFalse);
    await packets.close();
  });

  testWidgets('full-width stereo waveforms leave headroom above dryer noise', (
    tester,
  ) async {
    final packets = StreamController<Uint8List>.broadcast(sync: true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AudioLevelMeter(packets: packets.stream)),
      ),
    );
    final frame = Uint8List(1281)..[0] = 2;
    final pcm = ByteData.sublistView(frame, 1);
    Finder history(String channel) => find.byWidgetPredicate(
      (w) =>
          w is Semantics &&
          w.properties.label == '$channel channel sound history',
    );
    String? level(String channel) =>
        tester.widget<Semantics>(history(channel)).properties.value;
    double newestHeight(String channel) {
      final wave = tester.widget<CustomPaint>(
        find.descendant(
          of: history(channel),
          matching: find.byType(CustomPaint),
        ),
      );
      final canvas = TestRecordingCanvas();
      wave.painter!.paint(canvas, const Size(200, 100));
      for (final call in canvas.invocations.reversed) {
        if (call.invocation.memberName != #drawLine) continue;
        final args = call.invocation.positionalArguments;
        final start = args[0] as Offset, end = args[1] as Offset;
        if (start.dx == 199.5) return (end.dy - start.dy) / 100;
      }
      return 0;
    }

    for (var i = 0; i < 320; i++) {
      pcm.setInt16(i * 4, 82, Endian.little);
      pcm.setInt16(i * 4 + 2, 104, Endian.little);
    }
    for (var tick = 0; tick < 60; tick++) {
      for (var packet = 0; packet < 7; packet++) {
        packets.add(frame);
      }
      await tester.pump(const Duration(milliseconds: 150));
    }
    for (final channel in ['L', 'R']) {
      final wave = find.descendant(
        of: history(channel),
        matching: find.byType(CustomPaint),
      );
      expect(
        tester.getSize(wave).width,
        greaterThan(tester.getSize(find.byType(AudioLevelMeter)).width * .9),
      );
    }
    expect(level('L'), '-52.0 dBFS');
    expect(level('R'), '-50.0 dBFS');
    expect(newestHeight('L'), lessThan(.08));
    expect(newestHeight('R'), lessThan(.08));
    // One 20 ms sound, 14 dB above the dryer, in an otherwise steady bin.
    for (var i = 0; i < 6; i++) {
      packets.add(frame);
    }
    for (var i = 0; i < 320; i++) {
      pcm.setInt16(i * 4, 411, Endian.little);
    }
    packets.add(frame);
    await tester.pump(const Duration(milliseconds: 150));
    expect(newestHeight('L'), greaterThan(.4));
    expect(newestHeight('R'), lessThan(.08));
    for (var i = 0; i < 320; i++) {
      pcm.setInt16(i * 4, 16422, Endian.little);
    }
    packets.add(frame);
    await tester.pump(const Duration(milliseconds: 150));
    expect(level('L'), '-6.0 dBFS');
    expect(level('R'), '-50.0 dBFS');
    await tester.pump(const Duration(milliseconds: 150));
    expect(level('L'), 'Quiet');
    expect(level('R'), 'Quiet');
    expect(newestHeight('L'), 0);
    expect(newestHeight('R'), 0);
    await tester.pumpWidget(const SizedBox());
    await packets.close();
  });

  testWidgets('quiet stereo input moves only the active channel', (
    tester,
  ) async {
    final packets = StreamController<Uint8List>.broadcast(sync: true);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AudioLevelMeter(packets: packets.stream)),
      ),
    );
    final frame = Uint8List(1281)..[0] = 2;
    for (var i = 3; i < frame.length; i += 4) {
      frame[i] = 2;
    }
    packets.add(frame);
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('-87 dBFS'), findsOneWidget);
    final channels = {
      for (final widget in tester.widgetList<Semantics>(find.byType(Semantics)))
        widget.properties.label: widget.properties.value,
    };
    expect(channels['L channel sound history'], 'Quiet');
    expect(channels['R channel sound history'], '-84.3 dBFS');
    await tester.pumpWidget(const SizedBox());
    await packets.close();
  });
}
