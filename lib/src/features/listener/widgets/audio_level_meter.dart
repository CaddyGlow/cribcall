import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../config/build_flags.dart';
import '../../../domain/sound_trigger.dart';
import '../../../sound/sound_detector.dart';
import '../../../sound/stereo_pcm.dart';
import 'detection_limit_control.dart';

const _bins = 200; // Thirty seconds at one point every 150 ms.

class _WaveformChannel {
  final _background = BackgroundSoundLevel();
  List<double> history = List.filled(_bins, 0);
  static const _floor = DetectionLimitControl.floorDb;
  double db = _floor.toDouble();
  double _sumSquares = 0, _peakFramePower = 0;
  int _samples = 0;

  void addPacket(double sumSquares, int samples) {
    final power = sumSquares / samples;
    _background.add(power, (samples / 16).round()); // 16 kHz stereo transport.
    _sumSquares += sumSquares;
    _samples += samples;
    _peakFramePower = math.max(_peakFramePower, power);
  }

  void advance(int elapsed) {
    final meanPower = _samples == 0 ? 0.0 : _sumSquares / _samples;
    db = SoundDetector.dbFromMeanSquare(
      meanPower,
    ).clamp(_floor.toDouble(), 0.0);
    final peakDb = SoundDetector.dbFromMeanSquare(_peakFramePower);
    double height = 0;
    if (peakDb > _floor) {
      // Give steady room noise a fine trace. Use the loudest 20 ms frame in
      // this column so a brief sound above the background remains visible.
      final riseDb = math.max(0.0, peakDb - (_background.db ?? db) + 0.5);
      final relativeHeight = riseDb / (16 + riseDb);
      // Preserve an absolute indication of very loud input, even if sustained.
      height = math.max(relativeHeight, (peakDb + 18) / 18).clamp(0.0, 1.0);
    }
    history = [
      ...history.skip(elapsed),
      ...List.filled(elapsed - 1, 0.0),
      height,
    ];
    _samples = 0;
    _sumSquares = _peakFramePower = 0;
  }
}

class AudioLevelMeter extends StatefulWidget {
  const AudioLevelMeter({
    super.key,
    required this.packets,
    this.directions,
    this.onSwap,
    this.compact = false,
    this.detectionLimit,
    this.monitorThreshold,
    this.supportsQuietThresholds = false,
    this.onSetLimit,
    this.soundTrigger,
    this.onSetTrigger,
    this.channelsSwapped = false,
  });
  final Stream<String>? directions;
  final VoidCallback? onSwap;
  final bool compact;
  final int? detectionLimit;
  final int? monitorThreshold;
  final bool supportsQuietThresholds;
  final SoundTrigger? soundTrigger;
  final Future<void> Function(SoundTrigger)? onSetTrigger;
  final Future<void> Function(int)? onSetLimit;
  final bool channelsSwapped;

  final Stream<Uint8List> packets;

  @override
  State<AudioLevelMeter> createState() => _AudioLevelMeterState();
}

class _AudioLevelMeterState extends State<AudioLevelMeter> {
  late final StreamSubscription<Uint8List> _subscription;
  StreamSubscription<String>? _directionSubscription;
  Timer? _expiry;
  String? _direction;
  late final Timer _timer;
  final _background = BackgroundSoundLevel();
  double _sumSquares = 0;
  double _maxDetectorPower = 0;
  double _detectorDb = _floorDb.toDouble();
  int _samples = 0;
  static const _floorDb = DetectionLimitControl.floorDb;
  int _db = _floorDb;
  double _peak = 0;
  var _left = _WaveformChannel(), _right = _WaveformChannel();
  bool _stereo = false;
  int _packetCount = 0;
  StereoArrival? _arrival;
  double _height(double peak) {
    if (peak == 0) return 0;
    final db = 20 * math.log(peak) / math.ln10;
    return ((db - _floorDb) / -_floorDb).clamp(0.0, 1.0);
  }

  static const _interval = Duration(milliseconds: 150);
  List<double> _history = List.filled(_bins, 0);
  int _lastTick = 0;

  @override
  void initState() {
    super.initState();
    if (kSoundDirectionEnabled) {
      _directionSubscription = widget.directions?.listen((value) {
        if (_direction != value) setState(() => _direction = value);
        _expiry?.cancel();
        _expiry = Timer(
          const Duration(seconds: 2),
          () => setState(() => _direction = null),
        );
      });
    }
    _subscription = widget.packets.listen((packet) {
      final stereo = StereoPcm.matches(packet);
      if (_stereo != stereo) {
        _arrival = kSoundDirectionEnabled && stereo ? StereoArrival() : null;
        _direction = null;
        _left = _WaveformChannel();
        _right = _WaveformChannel();
        setState(() => _stereo = stereo);
      }
      final pcm = stereo ? StereoPcm.payload(packet) : packet;
      final arrival = _arrival;
      if (arrival != null && _packetCount++ % 3 == 0) {
        final side = arrival.estimate(pcm);
        if (_direction != side) setState(() => _direction = side);
      }
      final bytes = ByteData.sublistView(pcm);
      double detectorSquares = 0;
      double leftSquares = 0, rightSquares = 0;
      int detectorSamples = 0;
      for (var offset = 0; offset + 1 < bytes.lengthInBytes; offset += 2) {
        final sample = bytes.getInt16(offset, Endian.little) / 32768;
        final squared = sample * sample;
        // The monitor runs detection on its original second stereo channel.
        if (widget.detectionLimit != null &&
            (!stereo || offset % 4 == (widget.channelsSwapped ? 0 : 2))) {
          detectorSquares += squared;
          detectorSamples++;
        }
        if (stereo) {
          if (offset % 4 == 0) {
            leftSquares += squared;
          } else {
            rightSquares += squared;
          }
        }
        _peak = math.max(_peak, sample.abs());
        _sumSquares += squared;
        _samples++;
      }
      if (stereo) {
        final channelSamples = pcm.lengthInBytes ~/ 4;
        _left.addPacket(leftSquares, channelSamples);
        _right.addPacket(rightSquares, channelSamples);
      }
      if (detectorSamples > 0) {
        if (widget.supportsQuietThresholds) {
          _background.add(
            detectorSquares / detectorSamples,
            math.max(1, (detectorSamples / 16).round()),
          );
        }
        _maxDetectorPower = math.max(
          _maxDetectorPower,
          detectorSquares / detectorSamples,
        );
      }
    });
    _timer = Timer.periodic(_interval, (timer) {
      final level = _sumSquares == 0
          ? _floorDb
          : (10 * math.log(_sumSquares / _samples) / math.ln10)
                .clamp(_floorDb, 0)
                .round();
      if (_arrival != null && _samples == 0 && _direction != 'uncertain') {
        _arrival = StereoArrival();
        setState(() => _direction = 'uncertain');
      }
      final receivedStereo = _stereo && _samples > 0;
      _samples = 0;
      _sumSquares = 0;
      final height = _height(_peak);
      final detectorDb = SoundDetector.dbFromMeanSquare(
        _maxDetectorPower,
      ).clamp(_floorDb.toDouble(), 0.0);
      _maxDetectorPower = 0;
      _peak = 0;
      final elapsed = (timer.tick - _lastTick).clamp(1, _bins);
      _lastTick = timer.tick;
      if (height == 0 &&
          !receivedStereo &&
          level == _db &&
          detectorDb == _detectorDb &&
          !_history.any((v) => v > 0))
        return;
      setState(() {
        if (_stereo) {
          _left.advance(elapsed);
          _right.advance(elapsed);
        }
        _db = level;
        _detectorDb = detectorDb;
        _history = [
          ..._history.skip(elapsed),
          ...List.filled(elapsed - 1, 0.0),
          height,
        ];
      });
    });
  }

  @override
  void dispose() {
    _expiry?.cancel();
    _directionSubscription?.cancel();
    _timer.cancel();
    _subscription.cancel();
    super.dispose();
  }

  Widget _channelWave(String label, _WaveformChannel channel, Color color) {
    final height = widget.compact ? 10.0 : 20.0;
    return SizedBox(
      height: height,
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(fontSize: height * .8, height: 1, color: color),
          ),
          const SizedBox(width: 3),
          Expanded(
            child: Semantics(
              label: '$label channel sound history',
              value: channel.db <= _floorDb
                  ? 'Quiet'
                  : '${channel.db.toStringAsFixed(1)} dBFS',
              child: CustomPaint(
                size: Size.fromHeight(height),
                painter: _WaveformPainter(channel.history, color),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      Stack(
        fit: StackFit.passthrough,
        children: [
          if (_stereo)
            Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _channelWave('L', _left, Colors.teal),
                      _channelWave('R', _right, Colors.orange),
                    ],
                  ),
                ),
                Tooltip(
                  message: 'Swap left and right channels',
                  child: InkWell(
                    onTap: () {
                      widget.onSwap?.call();
                      setState(() {
                        final previous = _left;
                        _left = _right;
                        _right = previous;
                        if (_arrival != null) {
                          _arrival = StereoArrival();
                          _direction = 'uncertain';
                        }
                      });
                    },
                    child: Icon(
                      Icons.swap_horiz,
                      size: widget.compact ? 18 : 28,
                    ),
                  ),
                ),
              ],
            )
          else
            Semantics(
              label: 'Sound history, last 30 seconds',
              value: _history.any((v) => v > 0) ? 'Sound present' : 'Quiet',
              child: RepaintBoundary(
                child: CustomPaint(
                  size: Size.fromHeight(widget.compact ? 20 : 36),
                  painter: _WaveformPainter(
                    _history,
                    widget.compact
                        ? const Color(0xff77dfb0)
                        : Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            ),
          if (_direction != null)
            Positioned.fill(
              child: Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: EdgeInsets.only(
                    right: _stereo ? (widget.compact ? 21 : 32) : 0,
                  ),
                  child: IgnorePointer(
                    child: ColoredBox(
                      color: Colors.black87,
                      child: Text(
                        switch (_direction) {
                          'left' => 'Sound: left',
                          'right' => 'Sound: right',
                          'top' => 'Sound: top end',
                          'bottom' => 'Sound: bottom end',
                          _ => 'Direction uncertain',
                        },
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      if (widget.detectionLimit != null && widget.onSetLimit != null)
        DetectionLimitControl(
          levelDb: _detectorDb,
          backgroundDb: _background.db,
          soundTrigger: widget.soundTrigger,
          onSetTrigger: widget.onSetTrigger,
          threshold: widget.detectionLimit!,
          monitorThreshold: widget.monitorThreshold,
          supportsQuietThresholds: widget.supportsQuietThresholds,
          onSave: widget.onSetLimit!,
        )
      else if (!widget.compact)
        Row(
          children: [
            const Icon(Icons.graphic_eq, size: 17),
            const SizedBox(width: 8),
            Expanded(
              child: LinearProgressIndicator(
                value: (_db - _floorDb) / -_floorDb,
                semanticsLabel: 'Incoming audio level',
                semanticsValue: '$_db decibels relative to full scale',
                color: _db >= -3
                    ? Colors.red
                    : _db >= -12
                    ? Colors.amber
                    : Colors.teal,
              ),
            ),
            SizedBox(
              width: 78,
              child: Text(
                _db == _floorDb ? '≤−96 dBFS' : '$_db dBFS',
                textAlign: TextAlign.end,
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
          ],
        ),
    ],
  );
}

class _WaveformPainter extends CustomPainter {
  const _WaveformPainter(this.peaks, this.color);
  final List<double> peaks;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.height / 2;
    final paint = Paint()..color = color.withAlpha(80);
    canvas.drawLine(Offset(0, center), Offset(size.width, center), paint);
    final step = size.width / peaks.length;
    paint.color = color;
    paint.strokeWidth = math.max(1.0, step * .8);
    for (var i = 0; i < peaks.length; i++) {
      if (peaks[i] == 0) continue;
      final x = (i + .5) * step;
      final extent = center * peaks[i];
      canvas.drawLine(
        Offset(x, center - extent),
        Offset(x, center + extent),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_WaveformPainter old) =>
      peaks != old.peaks || color != old.color;
}
