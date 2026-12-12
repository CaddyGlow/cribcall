import 'package:shared_preferences/shared_preferences.dart';
import 'package:cribcall/src/storage/viewer_preferences.dart';
import 'package:cribcall/src/features/listener/widgets/camera_wall.dart';
import 'package:flutter/material.dart';
import 'package:cribcall/src/features/listener/widgets/wall_camera_tile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'wall retries a dropped feed once, backs off, and cancels on recovery',
    (tester) async {
      final recovery = WallReconnect();
      var attempts = 0;
      void lost() => recovery.schedule(() => attempts++);
      lost();
      lost();
      await tester.pump(const Duration(seconds: 2));
      expect(attempts, 1);
      lost();
      await tester.pump(const Duration(seconds: 3));
      expect(attempts, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(attempts, 2);
      lost();
      recovery.connected();
      await tester.pump(const Duration(seconds: 30));
      expect(attempts, 2);
      lost();
      await tester.pump(const Duration(seconds: 2));
      expect(attempts, 3);
    },
  );
  testWidgets('restores zoom when a monitor camera is reopened', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await ViewerPreferences.initialize();
    Widget tile(String lens) => MaterialApp(
      home: WallCameraTile(
        key: ValueKey(lens),
        cameraKey: lens,
        cameraName: 'Rear camera',
        recording: false,
        busy: false,
        onHide: () {},
        onRecord: () {},
        video: const SizedBox.expand(),
      ),
    );
    double scale() => tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!
        .value
        .getMaxScaleOnAxis();
    await tester.pumpWidget(tile('phone.rear'));
    await tester.tap(find.byTooltip('Rear camera controls'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Toggle 2× zoom'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(tile('phone.front'));
    expect(scale(), 1);
    await tester.pumpWidget(tile('phone.rear'));
    expect(scale(), 2);
  });
  test('a camera wall fits four monitors in landscape and two in portrait', () {
    expect(wallColumns(4, const Size(1280, 720)), 2);
    expect(wallColumns(2, const Size(360, 720)), 1);
    expect(wallColumns(2, const Size(1280, 600)), 2);
    expect(wallColumns(1, const Size(360, 720)), 1);
  });
  testWidgets('feed menu zooms, records and hides the chosen camera', (
    tester,
  ) async {
    var recording = false;
    var hidden = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, update) => WallCameraTile(
              cameraName: 'Front camera',
              recording: recording,
              busy: false,
              video: const ColoredBox(color: Colors.black),
              onRecord: () => update(() => recording = !recording),
              onHide: () => hidden = true,
            ),
          ),
        ),
      ),
    );
    Future<void> choose(String label) async {
      await tester.tap(find.byTooltip('Front camera controls'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await choose('Toggle 2× zoom');
    expect(
      tester
          .widget<InteractiveViewer>(find.byType(InteractiveViewer))
          .transformationController!
          .value
          .getMaxScaleOnAxis(),
      2,
    );
    await choose('Record video on monitor');
    expect(recording, true);
    await choose('Stop recording');
    expect(recording, false);
    await choose('Hide camera');
    expect(hidden, true);
  });
  test('event strip identifies the detection and the source lens', () {
    expect(
      wallEventLabel({
        'label': 'Face detected',
        'name': 'Person',
        'camera': 'rear',
      }),
      'Face detected · Person · Rear camera',
    );
    expect(
      wallEventLabel({'label': 'Motion detected', 'camera': 'front'}),
      'Motion detected · Front camera',
    );
    expect(
      wallEventLabel({'label': 'Motion detected', 'camera': 'usb'}),
      'Motion detected · usb',
    );
    expect(wallEventLabel({'peak': 80}), 'Sound detected');
    expect(
      wallEventTime({
        'timestamp': DateTime(2026, 11, 26, 9, 8, 7).millisecondsSinceEpoch,
      }),
      '09:08:07',
    );
  });
}
