import 'dart:async';
import 'dart:io';

import 'package:cribcall/src/config/build_flags.dart';
import 'package:cribcall/src/domain/models.dart';
import 'package:cribcall/src/discovery/mdns_service.dart';
import 'package:cribcall/src/identity/device_identity.dart';
import 'package:cribcall/src/state/app_state.dart';
import 'package:cribcall/src/storage/app_session_repository.dart';
import 'package:cribcall/src/storage/trusted_monitors_repository.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('role controller switches roles and resets', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(roleProvider), isNull);
    container.read(roleProvider.notifier).select(DeviceRole.monitor);
    expect(container.read(roleProvider), DeviceRole.monitor);
    container.read(roleProvider.notifier).reset();
    expect(container.read(roleProvider), isNull);
  });

  test('monitor settings defaults align with spec baseline', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(monitorSettingsProvider.future);
    expect(settings.noise.threshold, 50);
    expect(settings.autoStreamType, AutoStreamType.audio);
    expect(settings.autoStreamDurationSec, 15);
  });

  test('app session controller updates and persists device name', () async {
    final tempDir = await Directory.systemTemp.createTemp('app_session');
    final container = ProviderContainer(
      overrides: [
        appSessionRepoProvider.overrideWithValue(
          AppSessionRepository(overrideDirectoryPath: tempDir.path),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await tempDir.delete(recursive: true);
    });

    await container.read(appSessionProvider.future);
    await container.read(appSessionProvider.notifier).setDeviceName('Crib Cam');
    final updated = container.read(appSessionProvider).value!;
    expect(updated.deviceName, 'Crib Cam');

    final repo = AppSessionRepository(overrideDirectoryPath: tempDir.path);
    final reloaded = await repo.load();
    expect(reloaded.deviceName, 'Crib Cam');
  });

  test('monitoring status toggles', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(monitoringStatusProvider), isTrue);
    container.read(monitoringStatusProvider.notifier).toggle(false);
    expect(container.read(monitoringStatusProvider), isFalse);
  });

  test('mdns browse provider deduplicates', () async {
    final controller = StreamController<MdnsEvent>();
    final container = ProviderContainer(
      overrides: [
        mdnsServiceProvider.overrideWithValue(
          _FakeMdnsService(controller.stream),
        ),
      ],
    );
    addTearDown(() => container.dispose());

    final completer = Completer<List<MdnsAdvertisement>>();
    container.listen(mdnsBrowseProvider, (prev, next) {
      if (next.hasValue && next.value!.isNotEmpty && !completer.isCompleted) {
        completer.complete(next.value!);
      }
    });

    controller.add(
      const MdnsEvent.online(MdnsAdvertisement(
        remoteDeviceId: 'm1',
        monitorName: 'Nursery',
        certFingerprint: 'fp1',
        controlPort: kControlDefaultPort,
        pairingPort: kPairingDefaultPort,
        version: 1,
      )),
    );
    controller.add(
      const MdnsEvent.online(MdnsAdvertisement(
        remoteDeviceId: 'm1',
        monitorName: 'Nursery',
        certFingerprint: 'fp1',
        controlPort: kControlDefaultPort,
        pairingPort: kPairingDefaultPort,
        version: 1,
      )),
    );
    await controller.close();

    final list = await completer.future.timeout(const Duration(seconds: 2));
    expect(list.length, 1);
  });

  test(
    'trusted monitors controller persists last known IP and removals',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('trusted_monitors');
      final container = ProviderContainer(
        overrides: [
          trustedMonitorsRepoProvider.overrideWithValue(
            TrustedMonitorsRepository(overrideDirectoryPath: tempDir.path),
          ),
        ],
      );
      addTearDown(() async {
        container.dispose();
        await tempDir.delete(recursive: true);
      });

      await container.read(trustedMonitorsProvider.future);
      const payload = MonitorQrPayload(
        remoteDeviceId: 'm1',
        monitorName: 'Nursery',
        certFingerprint: 'fp1',
        service: QrServiceInfo(
          protocol: 'baby-monitor',
          version: 1,
          controlPort: kControlDefaultPort,
          pairingPort: kPairingDefaultPort,
        ),
      );
      await container
          .read(trustedMonitorsProvider.notifier)
          .addMonitor(payload);

      await container
          .read(trustedMonitorsProvider.notifier)
          .updateLastKnownIp(
            const MdnsAdvertisement(
              remoteDeviceId: 'm1',
              monitorName: 'Nursery',
              certFingerprint: 'fp1',
              controlPort: kControlDefaultPort,
              pairingPort: kPairingDefaultPort,
              version: 1,
              ip: '192.168.1.10',
            ),
          );

      final afterUpdate = container.read(trustedMonitorsProvider).value!;
      expect(afterUpdate.single.lastKnownIp, '192.168.1.10');

      await container
          .read(trustedMonitorsProvider.notifier)
          .removeMonitor('m1');
      final cleared = container.read(trustedMonitorsProvider).value!;
      expect(cleared, isEmpty);
    },
  );

  testWidgets(
    'a native monitor stays visible until discovery reports it lost',
    (tester) async {
      final events = StreamController<MdnsEvent>.broadcast(sync: true);
      final container = ProviderContainer(
        overrides: [
          mdnsServiceProvider.overrideWithValue(_FakeMdnsService(events.stream)),
        ],
      );
      container.listen(mdnsBrowseProvider, (_, _) {});
      const ad = MdnsAdvertisement(
        remoteDeviceId: 'room',
        monitorName: 'Room',
        certFingerprint: 'fp',
        controlPort: 48080,
        pairingPort: 48081,
        version: 1,
      );
      events.add(const MdnsEvent.online(ad));
      await tester.pump();
      await tester.pump(const Duration(minutes: 2));
      expect(container.read(mdnsBrowseProvider).requireValue, [ad]);
      events.add(const MdnsEvent.offline(ad));
      await tester.pump();
      expect(container.read(mdnsBrowseProvider).requireValue, isEmpty);
      unawaited(events.close());
      container.dispose();
      await tester.pump();
    },
  );

  test('monitor reports only the hostname resolved for its own identity', () async {
    final identity = await DeviceIdentity.generate();
    final events = StreamController<MdnsEvent>.broadcast(sync: true);
    final container = ProviderContainer(overrides: [
      identityProvider.overrideWithBuild((ref, _) async => identity),
      mdnsServiceProvider.overrideWithValue(_FakeMdnsService(events.stream)),
    ]);
    addTearDown(events.close);
    addTearDown(container.dispose);
    await container.read(identityProvider.future);
    container.listen(localMdnsHostnameProvider, (_, _) {});
    await container.read(mdnsBrowseProvider.future);
    MdnsAdvertisement service(String id, String pin) => MdnsAdvertisement.fromJson({
      'remoteDeviceId': id, 'certFingerprint': pin, 'monitorName': 'Nursery',
      'controlPort': kControlDefaultPort, 'version': 1, 'mdnsHostname': 'phone-2.local.',
    });
    events.add(MdnsEvent.online(service('other', identity.certFingerprint)));
    events.add(MdnsEvent.online(service(identity.deviceId, 'other-pin')));
    await pumpEventQueue();
    expect(container.read(localMdnsHostnameProvider), isNull);
    final own = service(identity.deviceId, identity.certFingerprint);
    events.add(MdnsEvent.online(own));
    await pumpEventQueue();
    expect(container.read(localMdnsHostnameProvider), 'phone-2.local');
    events.add(MdnsEvent.offline(own));
    await pumpEventQueue();
    expect(container.read(localMdnsHostnameProvider), isNull);
  });

  // Note: The pairing session tests require integration testing with
  // both PairingServer and PairingClient running together since the
  // numeric comparison protocol derives shared secrets via P-256 ECDH.
  // These tests are covered in cli_harness_test.dart which tests the
  // full end-to-end pairing flow.
}

class _FakeMdnsService implements MdnsService {
  _FakeMdnsService(this.stream);
  final Stream<MdnsEvent> stream;

  @override
  Stream<MdnsEvent> browse() => stream;

  @override
  Future<void> startAdvertise(MdnsAdvertisement advertisement) async {}

  @override
  Future<void> stop() async {}
}
