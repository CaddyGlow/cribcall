import 'dart:math';
import 'dart:typed_data';
import 'dart:async';

import 'package:cribcall/src/config/build_flags.dart';
import 'package:cribcall/src/features/listener/widgets/audio_level_meter.dart';
import 'package:cribcall/src/sound/stereo_pcm.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final random = Random(42);
  final signal = List.generate(325, (_) => random.nextInt(2001) - 1000);
  final samples = ByteData(1280);
  for (var i = 0; i < 320; i++) {
    samples.setInt16(4 * i, signal[i + 3], Endian.little);
    samples.setInt16(4 * i + 2, signal[i], Endian.little);
  }
  final frame = StereoPcm.wrap(samples.buffer.asUint8List());

  test('stereo mapping, mono compatibility and arrival sign', () {
    expect(StereoPcm.matches(frame), isTrue);
    expect(StereoPcm.matches(samples.buffer.asUint8List()), isFalse);
    expect(StereoPcm.swapped(StereoPcm.swapped(frame)), frame);
    final mono = StereoPcm.channel(StereoPcm.payload(frame), 1);
    final duplicated = StereoPcm.dualMono(mono);
    expect(StereoPcm.channel(duplicated, 0), mono);
    expect(StereoPcm.channel(duplicated, 1), mono);
    for (final reversed in [false, true]) {
      final estimator = StereoArrival();
      final pcm = StereoPcm.payload(reversed ? StereoPcm.swapped(frame) : frame);
      expect(estimator.estimate(pcm), 'uncertain');
      estimator.estimate(pcm);
      expect(estimator.estimate(pcm), reversed ? 'right' : 'left');
      for (var i = 0; i < 5; i++) { estimator.estimate(Uint8List(1280)); }
      expect(estimator.estimate(Uint8List(1280)), 'uncertain');
    }
  });

  testWidgets('direction labels and estimates follow the experimental flag', (tester) async {
    final packets = StreamController<Uint8List>.broadcast(sync: true);
    final directions = StreamController<String>.broadcast(sync: true);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: AudioLevelMeter(
      packets: packets.stream, directions: directions.stream,
    ))));

    expect(directions.hasListener, kSoundDirectionEnabled);
    directions.add('top');
    await tester.pump();
    final expectedLabel = kSoundDirectionEnabled ? findsOneWidget : findsNothing;
    expect(find.text('Sound: top end'), expectedLabel);

    for (var i = 0; i < 7; i++) {
      packets.add(frame);
    }
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('L'), findsOneWidget);
    expect(find.text('R'), findsOneWidget);
    expect(find.text('Sound: left'), expectedLabel);
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('Direction uncertain'), expectedLabel);
    await tester.tap(find.byTooltip('Swap left and right channels'));
    await tester.pump();
    expect(find.text('Direction uncertain'), expectedLabel);

    await tester.pumpWidget(const SizedBox());
    await directions.close();
    await packets.close();
  });

  testWidgets('stereo waveforms offer channel swap and revert for mono', (tester) async {
    final stream = StreamController<Uint8List>.broadcast(sync: true);
    var swapped = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: AudioLevelMeter(
      packets: stream.stream, onSwap: () => swapped = true,
    ))));
    stream.add(frame);
    await tester.pump();
    expect(find.text('L'), findsOneWidget);
    expect(find.text('R'), findsOneWidget);
    await tester.tap(find.byTooltip('Swap left and right channels'));
    expect(swapped, isTrue);
    stream.add(Uint8List(640));
    await tester.pump();
    expect(find.text('L'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await stream.close();
  });
}
