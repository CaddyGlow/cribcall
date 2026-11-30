import 'package:flutter/material.dart';
import '../../../storage/viewer_preferences.dart';

class CameraColor {
  const CameraColor({this.gain = 1, this.saturation = 1});
  final double gain, saturation;

  factory CameraColor.load(String camera) {
    final parts = ViewerPreferences.getString('$camera.color', '').split(',');
    if (parts.length != 2) return const CameraColor();
    final gain = double.tryParse(parts.first);
    final saturation = double.tryParse(parts.last);
    if (gain == null ||
        !gain.isFinite ||
        saturation == null ||
        !saturation.isFinite) {
      return const CameraColor();
    }
    return CameraColor(
      gain: gain.clamp(0, 4),
      saturation: saturation.clamp(0, 2),
    );
  }

  void save(String camera) =>
      ViewerPreferences.put('$camera.color', '$gain,$saturation');

  Widget apply(Widget image) {
    if (gain == 1 && saturation == 1) return image;
    final gray = gain * (1 - saturation);
    final r = .2126 * gray, g = .7152 * gray, b = .0722 * gray;
    final color = gain * saturation;
    return ColorFiltered(
      colorFilter: ColorFilter.matrix([
        r + color,
        g,
        b,
        0,
        0,
        r,
        g + color,
        b,
        0,
        0,
        r,
        g,
        b + color,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
      ]),
      child: image,
    );
  }
}
