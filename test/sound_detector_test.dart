import 'dart:math';
import 'package:cribcall/src/domain/sound_trigger.dart';
import 'package:cribcall/src/state/connected_monitor_settings.dart';

import 'package:cribcall/src/domain/models.dart';
import 'package:cribcall/src/sound/sound_detector.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const manual = SoundTrigger(manualDb: -72.351);
  final auto = manual.copyWith(automatic: true);
  test('persist both modes and keep the manual limit when switching', () {
    final saved = ConnectedMonitorSettings.withDefaults(
      'room',
    ).copyWith(soundTrigger: auto);
    final restored = ConnectedMonitorSettings.fromJson(
      saved.toJson(),
    ).soundTrigger!;
    expect(restored.automatic, isTrue);
    expect(restored.manualDb, manual.manualDb);
    expect(restored.marginDb, 6);
    expect(saved.copyWith(clearCustomThreshold: true).soundTrigger, isNull);
    expect(
      SoundTrigger.tryParse({...auto.toJson(), 'marginDb': 'Infinity'}),
      isNull,
    );
  });
  test(
    'manual threshold keeps decimal precision across lease renewal and expiry',
    () {
      final events = <DetectedNoise>[];
      final detector = SoundDetector(
        settings: const NoiseSettings(
          threshold: 20,
          minDurationMs: 60,
          cooldownSeconds: 8,
        ),
        onNoise: events.add,
      );
      void frame(double db, int t) => detector.addFrame(
        List.filled(320, pow(10, db / 20).toDouble()),
        timestampMs: t,
      );
      detector.setSubscriptionThresholds({manual.gate: 20000});
      for (final t in [0, 20, 40]) {
        frame(-72.352, t);
      }
      frame(-72.350, 60);
      frame(-72.350, 80);
      detector.setSubscriptionThresholds({manual.gate: 30000});
      frame(-72.350, 100);
      expect(events.single.matchesThreshold(20, manual), isTrue);
      expect(events.single.matchesThreshold(20, null), isFalse);
      expect(events.single.peakLevel, greaterThan(0));
      for (final t in [120, 140, 160]) {
        frame(-40, t);
      }
      expect(events.length, 2);
      expect(events.last.matchesThreshold(20, null), isTrue);
      expect(events.last.matchesThreshold(20, manual), isFalse);
      for (final t in [30020, 30040, 30060]) {
        frame(-72.350, t);
      }
      expect(events.length, 2);
      final extreme = SoundTrigger(manualDb: -1e300);
      detector.setSubscriptionThresholds({extreme.gate: 50000});
      for (final t in [31000, 31020, 31040]) {
        detector.addFrame(List.filled(320, 0), timestampMs: t);
      }
      expect(events.length, 2);
    },
  );
  test(
    'auto adapts to a dryer starting and stopping while manual remains independent',
    () {
      final events = <DetectedNoise>[];
      final detector = SoundDetector(
        settings: const NoiseSettings(
          threshold: 80,
          minDurationMs: 200,
          cooldownSeconds: 1,
        ),
        onNoise: events.add,
      );
      detector.setSubscriptionThresholds({
        auto.gate: 120000,
        manual.gate: 120000,
      });
      var t = 0;
      void sound(double db, int ms) {
        for (var i = 0; i < ms; i += 20) {
          detector.addFrame(
            List.filled(320, pow(10, db / 20).toDouble()),
            timestampMs: t,
          );
          t += 20;
        }
      }

      bool autoAlert() => events.any((e) => e.matchesThreshold(10, auto));
      sound(-76, 9000);
      expect(autoAlert(), isFalse);
      sound(-52, 10000);
      expect(detector.background.db, closeTo(-52, .01));
      events.clear();
      sound(-51, 3000);
      expect(autoAlert(), isFalse);
      expect(events.any((e) => e.matchesThreshold(10, manual)), isTrue);
      sound(-43, 300);
      expect(autoAlert(), isTrue);
      expect(detector.background.db, closeTo(-52, 1.01));
      events.clear();
      sound(-76, 9000);
      sound(-67, 300);
      expect(autoAlert(), isTrue);
    },
  );
  test('emits noise event after exceeding threshold for min duration', () {
    final events = <DetectedNoise>[];
    final detector = SoundDetector(
      settings: const NoiseSettings(
        threshold: 60,
        minDurationMs: 60,
        cooldownSeconds: 2,
      ),
      onNoise: events.add,
      sampleRate: 16000,
      frameSize: 320, // 20 ms
    );

    final loudFrame = List<double>.filled(320, 0.8); // level ~80

    detector.addFrame(loudFrame, timestampMs: 0); // 20ms
    detector.addFrame(loudFrame, timestampMs: 20); // 40ms
    detector.addFrame(loudFrame, timestampMs: 40); // 60ms -> should trigger

    expect(events.length, 1);
    expect(events.first.peakLevel, greaterThanOrEqualTo(80));
  });

  test('resets loud duration when falling below threshold', () {
    final events = <DetectedNoise>[];
    final detector = SoundDetector(
      settings: const NoiseSettings(
        threshold: 60,
        minDurationMs: 60,
        cooldownSeconds: 2,
      ),
      onNoise: events.add,
      sampleRate: 16000,
      frameSize: 320,
    );

    final loudFrame = List<double>.filled(320, 0.8);
    final quietFrame = List<double>.filled(320, 0.1);

    detector.addFrame(loudFrame, timestampMs: 0); // 20ms
    detector.addFrame(quietFrame, timestampMs: 20); // reset
    detector.addFrame(loudFrame, timestampMs: 40);
    detector.addFrame(loudFrame, timestampMs: 60);
    detector.addFrame(
      loudFrame,
      timestampMs: 80,
    ); // should trigger after new accumulation

    expect(events.length, 1);
  });

  test('honors cooldown between events', () {
    final events = <DetectedNoise>[];
    final detector = SoundDetector(
      settings: const NoiseSettings(
        threshold: 50,
        minDurationMs: 40,
        cooldownSeconds: 3,
      ),
      onNoise: events.add,
      sampleRate: 16000,
      frameSize: 320,
    );

    final loudFrame = List<double>.filled(320, 0.9);

    detector.addFrame(loudFrame, timestampMs: 0);
    detector.addFrame(loudFrame, timestampMs: 20);
    detector.addFrame(loudFrame, timestampMs: 40); // event 1
    detector.addFrame(loudFrame, timestampMs: 60);
    detector.addFrame(loudFrame, timestampMs: 80); // still in cooldown
    detector.addFrame(loudFrame, timestampMs: 3100); // after cooldown
    detector.addFrame(loudFrame, timestampMs: 3120); // event 2

    expect(events.length, 2);
  });
}
