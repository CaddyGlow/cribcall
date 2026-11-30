import 'package:cribcall/src/control/control_service.dart';
import 'package:cribcall/src/control/control_messages.dart';
import 'package:cribcall/src/domain/models.dart';
import 'package:cribcall/src/features/listener/listener_dashboard.dart';
import 'package:cribcall/src/identity/device_identity.dart';
import 'package:cribcall/src/state/app_state.dart';
import 'package:cribcall/src/webrtc/webrtc_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const monitor = TrustedMonitor(
  remoteDeviceId: 'room',
  monitorName: 'Nursery',
  certFingerprint: 'saved-pin',
  lastKnownIp: '192.0.2.1',
  addedAtEpochSec: 0,
);
const ad = MdnsAdvertisement(
  remoteDeviceId: 'room',
  monitorName: 'Nursery',
  certFingerprint: 'advertised-pin',
  ip: '192.0.2.2',
  controlPort: 48080,
  pairingPort: 48081,
  version: 1,
);

class _Control extends ControlClientController {
  String? connectedIp;
  String? pinnedFingerprint;
  bool reject = false;
  int connections = 0;

  @override
  ControlClientState build() => const ControlClientState.idle();

  @override
  Future<String?> connectToMonitor({
    required MdnsAdvertisement advertisement,
    required TrustedMonitor monitor,
    required DeviceIdentity identity,
  }) async {
    connections++;
    connectedIp = advertisement.ip;
    pinnedFingerprint = monitor.certFingerprint;
    if (reject) {
      state = ControlClientState.error(
        remoteDeviceId: monitor.remoteDeviceId,
        monitorName: monitor.monitorName,
        error: 'closed',
      );
      return 'closed';
    }
    state = ControlClientState.connected(
      remoteDeviceId: monitor.remoteDeviceId,
      monitorName: monitor.monitorName,
      connectionId: 'socket',
      peerFingerprint: monitor.certFingerprint,
    );
    return null;
  }
}

class _Stream extends StreamingController {
  int starts = 0;
  int stops = 0;
  int switches = 0;
  bool cameraSwitchSupported = true;
  bool dualSupported = false;
  String? requested;
  @override
  StreamingState build() => const StreamingState();
  @override
  Future<void> requestStream({String mediaType = 'audio'}) async {
    starts++;
    requested = mediaType;
    state = StreamingState(
      mediaType: mediaType,
      canWatchBoth: dualSupported,
      canSwitchCamera: mediaType == 'audio_video' && cameraSwitchSupported,
      status: StreamingStatus.connected,
      sessionId: 'session',
    );
  }

  @override
  Future<bool> switchCamera() async {
    switches++;
    return true;
  }

  @override
  Future<void> endStream() async {
    stops++;
    state = const StreamingState();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DeviceIdentity identity;
  setUpAll(() async {
    identity = await DeviceIdentity.generate();
  });
  late _Control control;
  late _Stream stream;

  Future<void> open(
    WidgetTester tester, {
    List<TrustedMonitor> paired = const [monitor],
    List<MdnsAdvertisement> nearby = const [ad],
    String? restore,
  }) async {
    control = _Control();
    stream = _Stream();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          identityProvider.overrideWithBuild((ref, _) async => identity),
          appSessionProvider.overrideWithBuild(
            (ref, _) async => AppSessionState(lastConnectedMonitorId: restore),
          ),
          listenerSettingsProvider.overrideWithBuild(
            (ref, _) async => ListenerSettings.defaults,
          ),
          trustedMonitorsProvider.overrideWithBuild((ref, _) async => paired),
          discoveredMonitorsProvider.overrideWithValue(nearby),
          controlClientProvider.overrideWith(() => control),
          streamingProvider.overrideWith(() => stream),
        ],
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: ListenerDashboard()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('first-time viewer shows nearby devices and pairing', (
    tester,
  ) async {
    await open(tester, paired: []);
    expect(find.text('Nursery'), findsOneWidget);
    expect(find.text('Pair'), findsOneWidget);
    expect(find.text('Listen'), findsNothing);
  });

  testWidgets(
    'Listen to all keeps both rooms visible and mutes each independently',
    (tester) async {
      const rooms = [
        TrustedMonitor(
          remoteDeviceId: 'one',
          monitorName: 'Upstairs',
          certFingerprint: 'one',
          addedAtEpochSec: 0,
        ),
        TrustedMonitor(
          remoteDeviceId: 'two',
          monitorName: 'Downstairs',
          certFingerprint: 'two',
          addedAtEpochSec: 0,
        ),
      ];
      await open(tester, paired: rooms, nearby: []);
      await tester.tap(find.text('Listen to all'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Mute Upstairs'), findsOneWidget);
      expect(find.byTooltip('Mute Downstairs'), findsOneWidget);
      await tester.tap(find.byTooltip('Mute Upstairs'));
      await tester.pump();
      expect(find.byTooltip('Unmute Upstairs'), findsOneWidget);
      expect(find.byTooltip('Mute Downstairs'), findsOneWidget);
      await tester.tap(find.byTooltip('Unmute Upstairs'));
      await tester.pump();
      expect(find.byTooltip('Mute Upstairs'), findsOneWidget);
    },
  );

  testWidgets(
    'Listen connects with the saved pin then starts audio, Stop keeps control connected',
    (tester) async {
      await open(tester);
      expect(find.text('Pair a monitor'), findsNothing);
      await tester.tap(find.text('Listen'));
      await tester.pumpAndSettle();
      expect(control.connectedIp, ad.ip);
      expect(control.pinnedFingerprint, monitor.certFingerprint);
      expect(stream.starts, 1);
      expect(find.text('Listening live'), findsOneWidget);
      await tester.tap(find.text('Stop listening'));
      await tester.pumpAndSettle();
      expect(find.text('Connected'), findsOneWidget);
      await tester.tap(find.text('Listen'));
      await tester.pumpAndSettle();
      expect(control.connections, 1);
      expect(stream.starts, 2);
    },
  );

  testWidgets('restore uses saved address and waits for Listen', (
    tester,
  ) async {
    await open(tester, nearby: [], restore: monitor.remoteDeviceId);
    expect(control.connectedIp, monitor.lastKnownIp);
    expect(stream.starts, 0);
    expect(find.text('Connected'), findsOneWidget);
  });

  testWidgets(
    'Watch video starts audio and video and stops on the same pairing',
    (tester) async {
      await open(tester);
      await tester.tap(find.text('Watch video'));
      await tester.pumpAndSettle();
      expect(control.pinnedFingerprint, monitor.certFingerprint);
      expect(find.text('Watching live'), findsOneWidget);
      await tester.tap(find.text('Stop video'));
      await tester.pumpAndSettle();
      expect(find.text('Connected'), findsOneWidget);
      await tester.tap(find.text('Listen'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Watch video'));
      await tester.pumpAndSettle();
      expect(stream.stops, 2);
      expect(control.connections, 1);
      expect(find.text('Stop video'), findsOneWidget);
    },
  );

  testWidgets('failed connection can be retried without re-pairing', (
    tester,
  ) async {
    await open(tester);
    control.reject = true;
    await tester.tap(find.text('Listen'));
    await tester.pumpAndSettle();
    expect(stream.starts, 0);
    expect(find.textContaining('Check the monitor'), findsOneWidget);
    control.reject = false;
    await tester.tap(find.text('Listen'));
    await tester.pumpAndSettle();
    expect(find.text('Stop listening'), findsOneWidget);
  });

  testWidgets(
    'switches within the live session when the monitor offers another camera',
    (tester) async {
      await open(tester);
      expect(find.text('Switch camera'), findsNothing);
      await tester.tap(find.text('Watch video'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Switch camera'));
      await tester.pumpAndSettle();
      expect(stream.switches, 1);
      expect(stream.starts, 1);
      expect(stream.stops, 0);
      await tester.tap(find.text('Stop video'));
      await tester.pumpAndSettle();
      stream.cameraSwitchSupported = false;
      await tester.tap(find.text('Watch video'));
      await tester.pumpAndSettle();
      expect(find.text('Stop video'), findsOneWidget);
      expect(find.text('Switch camera'), findsNothing);
    },
  );

  testWidgets(
    'both cameras requires monitor support and starts a dual video stream',
    (tester) async {
      await open(tester);
      await tester.tap(find.text('Watch video'));
      await tester.pumpAndSettle();
      expect(find.text('Both cameras'), findsNothing);
      await tester.tap(find.text('Stop video'));
      await tester.pumpAndSettle();
      stream.dualSupported = true;
      await tester.tap(find.text('Watch video'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Both cameras'));
      await tester.pumpAndSettle();
      expect(stream.requested, 'audio_dual_video');
      expect(find.text('Stop video'), findsOneWidget);
    },
  );

  test(
    'camera control messages preserve the session, request and capability',
    () {
      final oldResponse = StartStreamResponseMessage.fromJson({
        'sessionId': 's',
        'accepted': true,
      });
      expect(oldResponse.canSwitchCamera, isFalse);
      for (final message in [
        StartStreamResponseMessage(
          sessionId: 's',
          accepted: true,
          canSwitchCamera: true,
        ),
        SwitchCameraMessage('s', 'r'),
        CameraSwitchedMessage('s', 'r', false),
      ]) {
        expect(
          ControlMessageFactory.fromWireJson(message.toWireJson()).toWireJson(),
          message.toWireJson(),
        );
      }
    },
  );
}
