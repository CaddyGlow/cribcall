import 'dart:async';
import 'package:cribcall/src/features/listener/widgets/video_resolution_control.dart';
import 'package:cribcall/src/features/listener/widgets/android_camera_image.dart';
import 'package:cribcall/src/features/listener/widgets/camera_zoom.dart';
import 'package:cribcall/src/features/listener/widgets/live_video.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:cribcall/src/features/listener/widgets/linux_camera_image.dart';
import 'package:cribcall/src/fcm/fcm_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

class _CameraTrack extends Fake implements MediaStreamTrack {
  _CameraTrack(this.id);
  @override
  final String id;
}

class _CameraStream extends Fake implements MediaStream {
  _CameraStream(this.id);
  @override
  final String id;
  @override
  String get ownerTag => 'peer';
  @override
  List<MediaStreamTrack> getVideoTracks() => [_CameraTrack('track-$id')];
}

void main() {
  testWidgets(
    'resolution lists monitor formats and confirms fixed and Auto choices',
    (tester) async {
      final changes = <String>[];
      var selected = 'auto';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VideoResolutionControl(
              request: (camera, mode) async {
                if (mode != null) {
                  expect(camera, 'rear-id');
                  changes.add(mode);
                  selected = mode;
                }
                return {
                  'cameraId': 'rear-id',
                  'selected': selected,
                  'sizes': ['1920x1080', '640x480'],
                };
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      expect(find.text('1280 × 720'), findsNothing);
      await tester.tap(find.text('1920 × 1080').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Auto').last);
      await tester.pumpAndSettle();
      expect(changes, ['1920x1080', 'auto']);
    },
  );
  testWidgets(
    'resolution follows the received frames as the stream changes size',
    (tester) async {
      final renderer = ValueNotifier(RTCVideoValue.empty);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: StreamResolution(renderer: renderer)),
        ),
      );
      expect(find.byType(Text), findsNothing);
      renderer.value = const RTCVideoValue(width: 640, height: 480);
      await tester.pump();
      expect(find.text('640 × 480'), findsOneWidget);
      renderer.value = const RTCVideoValue(
        width: 320,
        height: 240,
        rotation: 90,
      );
      await tester.pump();
      expect(find.text('320 × 240'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      renderer.dispose();
    },
  );

  testWidgets('Android preview changes sampling only while magnified', (
    tester,
  ) async {
    final renderer = RTCVideoRenderer();
    await tester.pumpWidget(
      MaterialApp(
        home: CameraZoom(
          cameraKey: 'quality-test',
          child: AndroidCameraImage(renderer: renderer),
        ),
      ),
    );
    FilterQuality quality() =>
        tester.widget<RTCVideoView>(find.byType(RTCVideoView)).filterQuality;
    expect(quality(), FilterQuality.low);
    await tester.tap(find.byTooltip('Toggle 2× zoom'));
    await tester.pump();
    expect(quality(), FilterQuality.high);
    await tester.tap(find.byTooltip('Toggle 2× zoom'));
    await tester.pump();
    expect(quality(), FilterQuality.low);
  });
  test('only visual notifications bypass sound auto-play', () {
    NoiseEventData event(int peak, String? label) => NoiseEventData(
      remoteDeviceId: 'device',
      monitorName: 'monitor',
      timestamp: 1,
      peakLevel: peak,
      label: label,
    );
    expect(event(0, 'Face detected · Hugo').isFaceSighting, isTrue);
    expect(event(0, 'Door').isFaceSighting, isFalse);
    expect(event(0, null).isFaceSighting, isFalse);
  });
  testWidgets(
    'face box follows the contained portrait image in a landscape tile',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Center(
            child: SizedBox(
              width: 400,
              height: 200,
              child: FaceBoxes(
                aspect: 0.5,
                boxes: [
                  {
                    'name': 'Alex',
                    'aspect': 0.5,
                    'bounds': [0.1, 0.2, 0.7, 0.8],
                  },
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Alex'), findsOneWidget);
      final bounds = tester.getRect(find.byType(FaceBoxes));
      final box = tester.getRect(
        find
            .descendant(
              of: find.byType(FaceBoxes),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      expect(box.topLeft, bounds.topLeft + const Offset(160, 40));
      expect(box.size, const Size(60, 120));
      final original = tester.widget<FaceBoxes>(find.byType(FaceBoxes));
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 400,
              height: 200,
              child: FaceBoxes(
                aspect: original.aspect,
                boxes: original.boxes,
                turns: 1,
              ),
            ),
          ),
        ),
      );
      final rotated = tester.getRect(
        find
            .descendant(
              of: find.byType(FaceBoxes),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      expect(rotated.left - bounds.left, closeTo(80, .001));
      expect(rotated.top - bounds.top, closeTo(20, .001));
      expect(
        find.ancestor(of: find.text('Alex'), matching: find.byType(RotatedBox)),
        findsNothing,
      );
    },
  );

  testWidgets('each camera texture binds its negotiated track ID', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('cribcall/video_pixels'),
      (_) async => <String, dynamic>{},
    );
    const channel = MethodChannel('FlutterWebRTC.Method');
    var texture = 0;
    final firstLight = Completer<void>();
    final lightRequests = <(String, int?)>[];
    final bindings = <String, String>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'createVideoRenderer') {
        final id = ++texture;
        messenger.setMockMethodCallHandler(
          MethodChannel('FlutterWebRTC/Texture$id'),
          (_) async => null,
        );
        return {'textureId': id};
      }
      if (call.method == 'videoRendererSetSrcObject') {
        bindings[call.arguments['streamId']] = call.arguments['trackId'];
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Row(
          children: [
            for (final camera in ['front', 'rear'])
              Expanded(
                child: LiveVideo(
                  stream: _CameraStream(camera),
                  label: cameraName(camera),
                  light: (track, level) async {
                    lightRequests.add((track, level));
                    if (level == 3) await firstLight.future;
                    return {
                      'front': camera == 'front',
                      'max': camera == 'front' ? 100 : 5,
                      'level': 0,
                    };
                  },
                ),
              ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Front camera'), findsOneWidget);
    expect(find.text('Rear camera'), findsOneWidget);
    final viewers = find.byType(InteractiveViewer);
    expect(viewers, findsNWidgets(2));
    double scale(Finder view) => tester
        .widget<InteractiveViewer>(view)
        .transformationController!
        .value
        .getMaxScaleOnAxis();
    final lightButton = find.byTooltip('Camera light').first;
    final originalLightPosition = tester.getCenter(lightButton);
    final center = tester.getCenter(viewers.first);
    final left = await tester.startGesture(center - const Offset(25, 0));
    final right = await tester.startGesture(center + const Offset(25, 0));
    await left.moveTo(center - const Offset(60, 0));
    await right.moveTo(center + const Offset(60, 0));
    await tester.pump();
    await left.moveTo(center - const Offset(95, 0));
    await right.moveTo(center + const Offset(95, 0));
    await tester.pump();
    expect(scale(viewers.first), greaterThan(1));
    expect(scale(viewers.last), 1);
    expect(tester.getCenter(lightButton), originalLightPosition);
    await left.up();
    await right.up();
    await tester.tap(find.byTooltip('Toggle 2× zoom').last);
    await tester.pump();
    expect(scale(viewers.last), 2);
    await tester.tap(find.byTooltip('Camera light').last);
    await tester.pumpAndSettle();
    expect(find.text('Rear flashlight'), findsOneWidget);
    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.max, 5);
    slider.onChanged!(3);
    await tester.pump();
    slider.onChanged!(4);
    slider.onChanged!(0);
    expect(lightRequests, [('track-rear', null), ('track-rear', 3)]);
    firstLight.complete();
    await tester.pump();
    expect(lightRequests.last, ('track-rear', 0));
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(lightRequests, [
      ('track-rear', null),
      ('track-rear', 3),
      ('track-rear', 0),
    ]);
    await tester.tap(find.byTooltip('Rotate camera clockwise').first);
    await tester.pump();
    expect(
      tester
          .widget<RotatedBox>(
            find
                .ancestor(
                  of: find.byType(LinuxCameraImage).first,
                  matching: find.byType(RotatedBox),
                )
                .first,
          )
          .quarterTurns,
      1,
    );
    expect(
      tester
          .widget<RotatedBox>(
            find
                .ancestor(
                  of: find.byType(LinuxCameraImage).last,
                  matching: find.byType(RotatedBox),
                )
                .first,
          )
          .quarterTurns,
      0,
    );
    expect(find.byType(LinuxCameraImage), findsNWidgets(2));
    expect(find.byType(Texture), findsNothing);
    expect(bindings, {'front': 'track-front', 'rear': 'track-rear'});
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    debugDefaultTargetPlatformOverride = null;
  });
}
