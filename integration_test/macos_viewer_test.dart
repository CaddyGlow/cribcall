import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cribcall/src/control/control_client.dart';
import 'package:cribcall/src/control/control_messages.dart';
import 'package:cribcall/src/control/control_server.dart' as server;
import 'package:cribcall/src/control/pairing_server.dart';
import 'package:cribcall/src/domain/models.dart';
import 'package:cribcall/src/identity/device_identity.dart';
import 'package:cribcall/src/identity/identity_repository.dart';
import 'package:cribcall/src/identity/identity_store.dart';
import 'package:cribcall/src/identity/service_identity.dart';
import 'package:cribcall/src/pairing/qr_payload_parser.dart';
import 'package:cribcall/src/sound/audio_playback.dart';
import 'package:cribcall/src/sound/stereo_pcm.dart';
import 'package:cribcall/src/state/app_state.dart';
import 'package:cribcall/src/storage/trusted_monitors_repository.dart';
import 'package:cribcall/src/webrtc/webrtc_session.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Mac viewer pairs, reconnects with its Keychain identity, and receives noise',
    (tester) async {
      final temp = await Directory.systemTemp.createTemp(
        'cribcall-mac-viewer-',
      );
      addTearDown(() => temp.delete(recursive: true));
      final keychain = FlutterSecureStorage(
        mOptions: MacOsOptions(
          accountName: temp.uri.pathSegments.where((s) => s.isNotEmpty).last,
          useDataProtectionKeyChain: false,
        ),
      );
      final store = SecureIdentityStore(storage: keychain);
      final identities = IdentityRepository(store: store);
      addTearDown(() => keychain.delete(key: 'cribcall_device_identity'));
      final viewer = await identities.loadOrCreate();
      final monitor = await DeviceIdentity.generate();
      final control = server.ControlServer(bindAddress: '127.0.0.1');
      await control.start(port: 0, identity: monitor, trustedPeers: []);
      addTearDown(control.stop);
      final registered = Completer<TrustedPeer>();
      final pairing = PairingServer(onPairingComplete: registered.complete);
      await pairing.start(port: 0, identity: monitor, monitorName: 'Test room');
      addTearDown(pairing.stop);
      final qr =
          ServiceIdentityBuilder(
            serviceProtocol: 'baby-monitor',
            serviceVersion: 1,
            defaultPort: control.boundPort!,
            defaultPairingPort: pairing.boundPort!,
            transport: 'http-ws',
          ).qrPayloadString(
            identity: monitor,
            monitorName: 'Test room',
            ips: ['127.0.0.1'],
            pairingToken: pairing.generatePairingToken(),
          );
      final trusted = TrustedMonitorsRepository(
        overrideDirectoryPath: temp.path,
      );
      final container = ProviderContainer(
        overrides: [trustedMonitorsRepoProvider.overrideWithValue(trusted)],
      );
      addTearDown(container.dispose);
      expect(
        await container
            .read(pairingSessionProvider.notifier)
            .pairWithToken(
              payload: parseMonitorQrPayload(qr),
              listenerIdentity: viewer,
              listenerName: 'Mac viewer',
            ),
        isNull,
      );
      await control.addTrustedPeer(await registered.future);
      for (var attempt = 0; attempt < 2; attempt++) {
        final identity = await IdentityRepository(store: store).loadOrCreate();
        expect(identity.certFingerprint, viewer.certFingerprint);
        final saved = (await trusted.load()).single;
        final client = ControlClient(identity: identity);
        addTearDown(client.close);
        final connected = control.events
            .where((e) => e is server.ClientConnected)
            .cast<server.ClientConnected>()
            .first;
        final hosts = saved.connectionHosts(null);
        final connection = await client.connect(
          host: hosts.first,
          alternateHosts: hosts.skip(1),
          port: saved.controlPort,
          expectedFingerprint: saved.certFingerprint,
        );
        final notification = connection.messages
            .where((m) => m is NoiseEventMessage)
            .cast<NoiseEventMessage>()
            .first;
        await (await connected).connection.send(
          NoiseEventMessage(
            deviceId: monitor.deviceId,
            timestamp: 1,
            peakLevel: 47,
          ),
        );
        expect(
          (await notification.timeout(const Duration(seconds: 5))).peakLevel,
          47,
        );
        await connection.close();
      }
    },
    skip: !Platform.isMacOS,
  );

  testWidgets(
    'Mac WebRTC viewer receives stereo samples and plays them through AVAudioEngine',
    (tester) async {
      final monitor = await createPeerConnection({
        'iceServers': [],
        'sdpSemantics': 'unified-plan',
      });
      addTearDown(monitor.close);
      final monitorCandidates = <Map<String, dynamic>>[];
      final viewerCandidates = <RTCIceCandidate>[];
      final received = Completer<Uint8List>();
      final viewer = WebRtcSession(
        sessionId: 'mac-loopback',
        onIceCandidate: (c) => viewerCandidates.add(
          RTCIceCandidate(c['candidate'], c['sdpMid'], c['sdpMLineIndex']),
        ),
        onRemoteStream: (_) {},
        onAudioData: (packet) {
          if (!received.isCompleted) received.complete(packet);
        },
      );
      addTearDown(viewer.dispose);
      await viewer.initialize();
      monitor.onIceCandidate = (c) {
        if (c.candidate != null) monitorCandidates.add(c.toMap());
      };
      final channel = await monitor.createDataChannel(
        'audio',
        RTCDataChannelInit(),
      );
      final open = Completer<void>();
      channel.onDataChannelState = (state) {
        if (state == RTCDataChannelState.RTCDataChannelOpen &&
            !open.isCompleted) {
          open.complete();
        }
      };
      final offer = await monitor.createOffer();
      await monitor.setLocalDescription(offer);
      final answer = await viewer.handleOffer(offer.sdp!);
      await monitor.setRemoteDescription(
        RTCSessionDescription(answer, 'answer'),
      );
      // Both descriptions must be installed before adding trickled ICE candidates.
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (!open.isCompleted && DateTime.now().isBefore(deadline)) {
        while (monitorCandidates.isNotEmpty) {
          await viewer.addIceCandidate(monitorCandidates.removeAt(0));
        }
        while (viewerCandidates.isNotEmpty) {
          await monitor.addCandidate(viewerCandidates.removeAt(0));
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(open.isCompleted, isTrue);
      final frame = StereoPcm.wrap(Uint8List(1280)..[0] = 1);
      await channel.send(RTCDataChannelMessage.fromBinary(frame));
      final packet = await received.future.timeout(const Duration(seconds: 5));
      expect(packet, frame);
      final playback = AudioPlaybackService();
      expect(await playback.start(), isTrue);
      addTearDown(playback.stop);
      await playback.write(StereoPcm.payload(packet));
    },
    skip: !Platform.isMacOS,
  );
}
