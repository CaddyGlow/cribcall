import 'dart:convert';
import 'dart:io';

import 'package:cribcall/src/control/control_client.dart';
import 'package:cribcall/src/control/control_server.dart' as server;
import 'package:cribcall/src/domain/models.dart';
import 'package:cribcall/src/identity/device_identity.dart';
import 'package:cribcall/src/identity/pem.dart';
import 'package:cribcall/src/identity/pkcs8.dart';
import 'package:cribcall/src/state/app_state.dart';
import 'package:cribcall/src/storage/trusted_monitors_repository.dart';
import 'package:cribcall/src/utils/network_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'pairing QR prefers the LAN interface and keeps distinct alternatives',
    () {
      expect(
        pairingIpAddresses(
          {
            'vpn': ['100.64.0.2'],
            'wifi': ['10.0.0.5', '169.254.0.2'],
            'cellular': ['172.20.1.2', '10.0.0.5'],
            'loopback': ['127.0.0.1'],
          },
          ['wifi'],
        ),
        ['10.0.0.5', '100.64.0.2', '172.20.1.2'],
      );
    },
  );

  test(
    'control uses the hostname first and falls back with the same pin',
    () async {
      final monitor = await DeviceIdentity.generate();
      final viewer = await DeviceIdentity.generate();
      final service = server.ControlServer(bindAddress: '127.0.0.1');
      await service.start(
        port: 0,
        identity: monitor,
        trustedPeers: [
          TrustedPeer(
            remoteDeviceId: viewer.deviceId,
            name: 'Viewer',
            certFingerprint: viewer.certFingerprint,
            certificateDer: viewer.certificateDer,
            addedAtEpochSec: 0,
          ),
        ],
      );
      addTearDown(service.stop);
      final client = ControlClient(identity: viewer);
      addTearDown(client.close);
      const missing = 'no-such-cribcall-test-monitor.local';

      for (final host in ['localhost', missing]) {
        final connection = await client.connect(
          host: host,
          alternateHosts: const ['127.0.0.1'],
          port: service.boundPort!,
          expectedFingerprint: monitor.certFingerprint,
        );
        expect(connection.remoteHost, host == missing ? '127.0.0.1' : host);
        await connection.close();
      }
      await expectLater(
        client.connect(
          host: missing,
          alternateHosts: const ['127.0.0.1'],
          port: service.boundPort!,
          expectedFingerprint: viewer.certFingerprint,
        ),
        throwsA(isA<CertificateMismatchException>()),
      );
    },
  );

  for (final accepted in [true, false]) {
    test(
      'token pairing reaches the second address and sends once (accepted=$accepted)',
      () async {
        final monitor = await DeviceIdentity.generate();
        final viewer = await DeviceIdentity.generate();
        final key = await monitor.keyPair.extract() as SimpleKeyPairData;
        final ctx = SecurityContext(withTrustedRoots: false)
          ..useCertificateChainBytes(
            utf8.encode(encodePem('CERTIFICATE', monitor.certificateDer)),
          )
          ..usePrivateKeyBytes(
            utf8.encode(
              encodePem(
                'PRIVATE KEY',
                p256PrivateKeyPkcs8(
                  privateKeyBytes: key.bytes,
                  publicKeyBytes: monitor.publicKeyUncompressed,
                ),
              ),
            ),
          );
        final server = await HttpServer.bindSecure('127.0.0.1', 0, ctx);
        addTearDown(() => server.close(force: true));
        final requests = <String>[];
        server.listen((request) async {
          final body = jsonDecode(await utf8.decodeStream(request));
          requests.add('${request.uri.path} ${body['pairingToken']}');
          request.response.write(jsonEncode({'accepted': accepted}));
          await request.response.close();
        });
        final directory = await Directory.systemTemp.createTemp('qr-pairing');
        addTearDown(() => directory.delete(recursive: true));
        final repository = TrustedMonitorsRepository(
          overrideDirectoryPath: directory.path,
        );
        final container = ProviderContainer(
          overrides: [
            trustedMonitorsRepoProvider.overrideWithValue(repository),
          ],
        );
        addTearDown(container.dispose);
        final error = await container
            .read(pairingSessionProvider.notifier)
            .pairWithToken(
              payload: MonitorQrPayload(
                mdnsHostname: 'no-such-cribcall-test-monitor.local',
                ips: const ['127.0.0.2', '127.0.0.2', '127.0.0.1', '127.0.0.3'],
                remoteDeviceId: monitor.deviceId,
                monitorName: 'Room',
                certFingerprint: monitor.certFingerprint,
                pairingToken: 'test-token',
                service: QrServiceInfo(
                  protocol: 'baby-monitor',
                  version: 1,
                  controlPort: 48080,
                  pairingPort: server.port,
                ),
              ),
              listenerIdentity: viewer,
              listenerName: 'viewer',
            );
        expect(error, accepted ? isNull : 'Pairing rejected');
        final saved = await repository.load();
        if (accepted) {
          expect(saved.single.lastKnownIp, '127.0.0.1');
          expect(
            saved.single.mdnsHostname,
            'no-such-cribcall-test-monitor.local',
          );
          expect(saved.single.connectionHosts(null).take(2), [
            'no-such-cribcall-test-monitor.local',
            '127.0.0.1',
          ]);
        } else {
          expect(saved, isEmpty);
        }
        expect(requests, ['/pair/token test-token']);
      },
    );
  }
}
