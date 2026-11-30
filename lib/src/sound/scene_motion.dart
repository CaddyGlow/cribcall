import 'dart:typed_data';
import 'dart:ui' as ui;

class SceneMotion {
  Uint8List? _previous;
  static const width = 64, height = 48;

  Future<bool> sample(Uint8List jpeg, ui.Rect? zone) async {
    final codec = await ui.instantiateImageCodec(
      jpeg,
      targetWidth: width,
      targetHeight: height,
    );
    try {
      final image = (await codec.getNextFrame()).image;
      try {
        final bytes = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        if (bytes == null) return false;
        final gray = Uint8List(width * height);
        for (var i = 0; i < gray.length; i++) {
          final j = i * 4;
          gray[i] =
              (77 * bytes.getUint8(j) +
                  150 * bytes.getUint8(j + 1) +
                  29 * bytes.getUint8(j + 2)) >>
              8;
        }
        return compare(gray, zone);
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  bool compare(Uint8List pixels, ui.Rect? zone) {
    final old = _previous;
    _previous = pixels;
    if (old == null) return false;
    int count = 0, changed = 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        if (zone != null &&
            !zone.contains(ui.Offset((x + .5) / width, (y + .5) / height)))
          continue;
        count++;
        final i = y * width + x;
        if ((old[i] - pixels[i]).abs() >= 18) changed++;
      }
    }
    return count > 0 && changed >= count * .05;
  }
}
