import 'dart:typed_data';
import 'dart:ui';
import 'package:cribcall/src/sound/scene_motion.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('motion ignores baseline, minor noise and changes outside the zone', () {
    final detector = SceneMotion();
    const zone = Rect.fromLTWH(0, 0, .5, 1);
    final bytes = Uint8List(SceneMotion.width * SceneMotion.height);
    expect(detector.compare(bytes, zone), false);
    final next = Uint8List.fromList(bytes);
    for (var i = 0; i < next.length; i++) {
      next[i] = i % 64 >= 32 ? 120 : 4;
    }
    expect(detector.compare(next, zone), false);
    final moved = Uint8List.fromList(next)..fillRange(0, 512, 100);
    expect(detector.compare(moved, zone), true);
    expect(detector.compare(moved, zone), false);
  });
}
