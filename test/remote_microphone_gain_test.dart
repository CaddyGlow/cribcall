import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cribcall/src/config/build_flags.dart';
import 'package:cribcall/src/control/control_client.dart';
import 'package:cribcall/src/control/control_messages.dart';
import 'package:cribcall/src/domain/models.dart';
import 'package:cribcall/src/identity/device_identity.dart';
import 'package:cribcall/src/sound/audio_capture.dart';
import 'package:cribcall/src/sound/stereo_pcm.dart';
import 'package:cribcall/src/state/app_state.dart';
import 'package:cribcall/src/storage/settings_repository.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('older monitors advertise read-only gain', () {
    final settings = MonitorSettingsMessage.fromJson({
      'threshold': 20,
      'minDurationMs': 300,
      'cooldownSeconds': 8,
      'audioInputGain': 100,
      'autoStreamType': 'audio',
      'autoStreamDurationSec': 15,
    });
    expect(settings.canSetMicrophoneGain, isFalse);
    expect(settings.audioInputGain, 100);
  });

  test(
    'paired viewer can change persisted gain over the control connection',
    () async {
      final dir = await Directory.systemTemp.createTemp('cribcall-gain');
      addTearDown(() => dir.delete(recursive: true));
      final repo = MonitorSettingsRepository(overrideDirectoryPath: dir.path);
      final container = ProviderContainer(
        overrides: [monitorSettingsRepoProvider.overrideWithValue(repo)],
      );
      addTearDown(container.dispose);
      final monitor = await DeviceIdentity.generate();
      final viewer = await DeviceIdentity.generate();
      final trusted = TrustedPeer(
        remoteDeviceId: viewer.deviceId,
        name: 'Viewer',
        certFingerprint: viewer.certFingerprint,
        certificateDer: viewer.certificateDer,
        addedAtEpochSec: 0,
      );
      final controller = container.read(controlServerProvider.notifier);
      await controller.start(
        identity: monitor,
        port: 0,
        trustedPeers: [trusted],
      );
      addTearDown(controller.stop);
      final port = container.read(controlServerProvider).port!;
      final outsider = ControlClient(identity: await DeviceIdentity.generate());
      addTearDown(outsider.close);
      await expectLater(
        outsider.connect(
          host: '127.0.0.1',
          port: port,
          expectedFingerprint: monitor.certFingerprint,
        ),
        throwsA(anything),
      );
      final client = ControlClient(identity: viewer);
      addTearDown(client.close);
      final socket = await client.connect(
        host: '127.0.0.1',
        port: port,
        expectedFingerprint: monitor.certFingerprint,
      );
      addTearDown(socket.close);
      final observer = await client.connect(
        host: '127.0.0.1',
        port: port,
        expectedFingerprint: monitor.certFingerprint,
      );
      addTearDown(observer.close);

      Future<MicrophoneGainResult> change(int percent) async {
        final id = 'set-$percent';
        final reply = socket.messages.firstWhere(
          (m) => m is MicrophoneGainResult && m.requestId == id,
        );
        await socket.send(SetMicrophoneGain(id, percent));
        return (await reply) as MicrophoneGainResult;
      }

      final updated = observer.messages.firstWhere(
        (m) =>
            m is MonitorSettingsMessage &&
            m.canSetMicrophoneGain &&
            m.audioInputGain == 200,
      );
      expect((await change(200)).error, isNull);
      await updated;
      expect((await repo.load()).audioInputGain, 200);
      expect((await change(201)).error, 'invalid_gain');
      expect((await change(-1)).error, 'invalid_gain');
      expect((await repo.load()).audioInputGain, 200);
      expect((await change(0)).error, isNull);
      expect((await repo.load()).audioInputGain, 0);
    },
  );

  test(
    'changing gain scales both channels of an active Android capture',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const audio = MethodChannel('cribcall/audio');
      const events = EventChannel('cribcall/audio_events');
      final listening = Completer<MockStreamHandlerEventSink>();
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(audio, (call) async {
        calls.add(call);
        return call.method == 'hasPermission' ? true : null;
      });
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(
          onListen: (_, sink) => listening.complete(sink),
        ),
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(audio, null);
        messenger.setMockStreamHandler(events, null);
      });
      final service = AndroidAudioCaptureService(
        settings: NoiseSettings.defaults,
        onNoise: (_) {},
      );
      await service.start();
      addTearDown(service.stop);
      final sink = await listening.future;
      final samples = ByteData(1280)
        ..setInt16(0, -1000, Endian.little)
        ..setInt16(2, 1500, Endian.little);
      final packet = StereoPcm.wrap(samples.buffer.asUint8List());
      for (final gain in [1.0, 2.0, 0.0, 1.0]) {
        service.setInputGain(gain);
        final received = service.rawAudioStream.first;
        sink.success(packet);
        final frame = ByteData.sublistView(StereoPcm.payload(await received));
        expect(frame.getInt16(0, Endian.little), -1000 * gain);
        expect(frame.getInt16(2, Endian.little), 1500 * gain);
      }
      final start = calls.singleWhere((call) => call.method == 'start');
      expect(
        start.arguments,
        kSoundDirectionEnabled ? {'soundDirectionEnabled': true} : null,
      );
    },
  );
}
