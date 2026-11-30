import 'package:cribcall/src/features/listener/widgets/camera_color.dart';
import 'package:cribcall/src/storage/viewer_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'image adjustments restore separately per camera and reset to neutral',
    () async {
      SharedPreferences.setMockInitialValues({});
      await ViewerPreferences.initialize();
      const CameraColor(gain: 3, saturation: 0).save('phone.rear');
      final saved = CameraColor.load('phone.rear');
      expect(saved.gain, 3);
      expect(saved.saturation, 0);
      const image = SizedBox();
      expect(saved.apply(image), isA<ColorFiltered>());
      expect(CameraColor.load('phone.front').apply(image), same(image));
      const CameraColor().save('phone.rear');
      expect(CameraColor.load('phone.rear').apply(image), same(image));
    },
  );
}
