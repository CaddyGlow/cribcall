import 'dart:math' as math;
import 'dart:typed_data';

/// Negotiated 20 ms, 16 kHz stereo S16LE packet. The odd-length envelope
/// distinguishes it from every legacy mono PCM packet (whole 16-bit samples).
class StereoPcm {
  static const request = 'audio/stereo-s16le-16000-v1';
  static bool matches(Uint8List frame) => frame.length == 1281 && frame[0] == 2;
  static Uint8List payload(Uint8List frame) => Uint8List.sublistView(frame, 1);

  /// Mixes both microphones for a mono consumer. Legacy mono packets pass through.
  static Uint8List? toMono(Uint8List frame) {
    if (!matches(frame)) {
      return frame.isNotEmpty && frame.length.isEven ? frame : null;
    }
    final stereo = ByteData.sublistView(payload(frame));
    final mono = ByteData(stereo.lengthInBytes ~/ 2);
    for (var i = 0; i < mono.lengthInBytes; i += 2) {
      final left = stereo.getInt16(2 * i, Endian.little);
      final right = stereo.getInt16(2 * i + 2, Endian.little);
      mono.setInt16(i, (left + right) ~/ 2, Endian.little);
    }
    return mono.buffer.asUint8List();
  }

  static Uint8List wrap(Uint8List pcm) => Uint8List(1 + pcm.length)
    ..[0] = 2
    ..setRange(1, pcm.length + 1, pcm);

  static Uint8List channel(Uint8List pcm, int channel) {
    final out = Uint8List(pcm.length ~/ 2);
    for (int i = 0; i < out.length; i += 2) {
      final offset = i * 2 + channel * 2;
      out[i] = pcm[offset];
      out[i + 1] = pcm[offset + 1];
    }
    return out;
  }

  static Uint8List dualMono(Uint8List pcm) {
    final out = Uint8List((pcm.length ~/ 2) * 4);
    for (int i = 0; i < out.length; i += 4) {
      out[i] = out[i + 2] = pcm[i ~/ 2];
      out[i + 1] = out[i + 3] = pcm[i ~/ 2 + 1];
    }
    return out;
  }

  static Uint8List swapped(Uint8List frame) {
    final out = Uint8List.fromList(frame);
    for (int i = 1; i < out.length; i += 4) {
      out.setRange(i, i + 2, frame, i + 2);
      out.setRange(i + 2, i + 4, frame, i);
    }
    return out;
  }
}

/// Positive lag indicates the left channel led the right. At 16 kHz the
/// reported Pixel microphone separation limits the search to about 7 samples.
class StereoArrival {
  final _votes = <int>[];
  String estimate(Uint8List pcm) {
    final data = ByteData.sublistView(pcm);
    final frames = pcm.length ~/ 4;
    double best = 0;
    int winner = 0;
    for (int lag = -7; lag <= 7; lag++) {
      double xx = 0, yy = 0, xy = 0;
      for (int i = 7; i < frames - 7; i++) {
        final x = data.getInt16(4 * i, Endian.little);
        final y = data.getInt16(4 * (i + lag) + 2, Endian.little);
        xx += x * x;
        yy += y * y;
        xy += x * y;
      }
      if (xx < frames * 64 || yy < frames * 64) continue;
      final score = xy / math.sqrt(xx * yy);
      if (score > best) {
        best = score;
        winner = lag;
      }
    }
    _votes.add(best >= .55 ? winner.sign : 0);
    if (_votes.length > 5) _votes.removeAt(0);
    if (_votes.where((v) => v > 0).length >= 3) return 'left';
    if (_votes.where((v) => v < 0).length >= 3) return 'right';
    return 'uncertain';
  }
}
