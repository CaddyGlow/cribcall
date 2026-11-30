import 'dart:math';

import '../domain/models.dart';
import '../domain/sound_trigger.dart';

class DetectedNoise {
  DetectedNoise(this.timestampMs, this.basePeak, this.subscriptionPeaks);
  final int timestampMs;
  final int? basePeak;
  final Map<SoundGate, int> subscriptionPeaks;
  int get peakLevel => subscriptionPeaks.values.fold(basePeak ?? 0, max);

  bool matchesThreshold(int? threshold, SoundTrigger? trigger) =>
      trigger != null
      ? subscriptionPeaks.containsKey(trigger.gate)
      : basePeak != null && basePeak! >= (threshold ?? 0);
}

/// Lower quartile of eight seconds of short RMS windows. Brief peaks leave the
/// estimate stable, while a sustained change in the room eventually replaces it.
class BackgroundSoundLevel {
  final List<double> _windows = [];
  int _elapsedMs = 0;
  double _weightedPower = 0;
  double? db;

  void add(double power, int durationMs) {
    _elapsedMs += durationMs;
    _weightedPower += power * durationMs;
    if (_elapsedMs < 250) return;
    final value = SoundDetector.dbFromMeanSquare(_weightedPower / _elapsedMs);
    _windows.add(max(-96.0, value));
    if (_windows.length > 32) _windows.removeAt(0);
    final sorted = _windows.toList()..sort();
    db = sorted[(sorted.length - 1) ~/ 4];
    _elapsedMs = 0;
    _weightedPower = 0;
  }
}

typedef NoiseCallback = void Function(DetectedNoise event);
typedef LevelCallback = void Function(int level);

class _ThresholdState {
  int loudDurationMs = 0;
  int? lastEventMs;
  int peak = 0;
  int? expiresAtMs;

  int? add(
    int level,
    bool above,
    int timestampMs,
    int frameMs,
    NoiseSettings settings,
  ) {
    if (!above) {
      loudDurationMs = 0;
      peak = 0;
      return null;
    }
    loudDurationMs += frameMs;
    peak = max(peak, max(1, level));
    final last = lastEventMs;
    if (loudDurationMs < settings.minDurationMs ||
        (last != null &&
            timestampMs - last < settings.cooldownSeconds * 1000)) {
      return null;
    }
    final result = peak;
    lastEventMs = timestampMs;
    loudDurationMs = 0;
    peak = 0;
    return result;
  }
}

class SoundDetector {
  SoundDetector({
    required this.settings,
    required this.onNoise,
    this.onLevel,
    this.sampleRate = 16000,
    this.frameSize = 320,
  }) : _frameDurationMs = max(1, (frameSize / sampleRate * 1000).round());

  final NoiseSettings settings;
  final NoiseCallback onNoise;
  final LevelCallback? onLevel;
  final int sampleRate, frameSize, _frameDurationMs;
  final _base = _ThresholdState();
  final _subscriptions = <SoundGate, _ThresholdState>{};
  final background = BackgroundSoundLevel();

  void setSubscriptionThresholds(Map<SoundGate, int> expiryMsByThreshold) {
    _subscriptions.removeWhere(
      (key, _) => !expiryMsByThreshold.containsKey(key),
    );
    for (final entry in expiryMsByThreshold.entries) {
      _subscriptions.putIfAbsent(entry.key, _ThresholdState.new).expiresAtMs =
          entry.value;
    }
  }

  void addFrame(List<double> samples, {required int timestampMs}) {
    if (samples.isEmpty) return;
    final power =
        samples.fold<double>(0, (sum, s) => sum + s * s) / samples.length;
    final db = dbFromMeanSquare(power);
    final level = levelFromDb(db);
    onLevel?.call(level);
    background.add(power, _frameDurationMs);
    final basePeak = _base.add(
      level,
      level > 0 && level >= settings.threshold,
      timestampMs,
      _frameDurationMs,
      settings,
    );
    Map<SoundGate, int>? peaks;
    for (final entry in _subscriptions.entries) {
      final key = entry.key;
      final baseline = background.db;
      final limit = key.automatic
          ? (baseline == null ? null : baseline + key.db)
          : key.db;
      final above =
          timestampMs < entry.value.expiresAtMs! &&
          power > 0 &&
          limit != null &&
          db >= limit;
      final peak = entry.value.add(
        level,
        above,
        timestampMs,
        _frameDurationMs,
        settings,
      );
      if (peak != null) (peaks ??= {})[key] = peak;
    }
    if (basePeak != null || peaks != null) {
      onNoise(DetectedNoise(timestampMs, basePeak, peaks ?? const {}));
    }
  }

  static double dbFromMeanSquare(double power) =>
      power <= 0 ? double.negativeInfinity : 10 * log(power) / ln10;

  static double dbForThreshold(int threshold) => -60 + 0.6 * threshold;

  static int levelFromMeanSquare(double power) =>
      levelFromDb(dbFromMeanSquare(power));
  static int levelFromDb(double db) =>
      db <= -60 ? 0 : ((db + 60) / 0.6).round().clamp(0, 100);
}
