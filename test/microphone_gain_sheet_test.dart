import 'dart:async';
import 'package:cribcall/src/control/control_client_controller.dart';
import 'package:cribcall/src/control/control_messages.dart';
import 'package:cribcall/src/features/listener/widgets/microphone_gain_sheet.dart';
import 'package:cribcall/src/state/app_state.dart';
import 'package:cribcall/src/state/connected_monitor_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'viewer sends on release and disables gain for older or disconnected monitors',
    (tester) async {
      final client = _Viewer();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            controlClientProvider.overrideWith(() => client),
            connectedMonitorSettingsProvider.overrideWith(_CachedSettings.new),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: MicrophoneGainSheet(monitorId: '9a', name: 'Pixel 9a'),
            ),
          ),
        ),
      );
      Slider slider() => tester.widget<Slider>(find.byType(Slider));
      expect(find.text('100% · Normal'), findsOneWidget);
      slider().onChanged!(200);
      await tester.pump();
      expect(client.requests, isEmpty);
      slider().onChangeEnd!(200);
      await tester.pump();
      expect(client.requests, [200]);
      expect(find.text('Saving…'), findsOneWidget);
      expect(slider().onChanged, isNull);
      client.result.complete();
      await tester.pump();
      expect(find.text('200%'), findsOneWidget);
      client.report(100, writable: false);
      await tester.pump();
      expect(slider().onChanged, isNull);
      client.offline();
      await tester.pump();
      expect(find.text('Monitor disconnected'), findsOneWidget);
      expect(slider().onChanged, isNull);
    },
  );
}

class _CachedSettings extends ConnectedMonitorSettingsController {
  @override
  Future<ConnectedMonitorSettingsState> build() async =>
      const ConnectedMonitorSettingsState(settings: {});
}

class _Viewer extends ControlClientController {
  final requests = <int>[];
  final result = Completer<void>();

  ControlClientState _connected(int percent, bool writable) =>
      ControlClientState.connected(
        connectionId: 'ws',
        peerFingerprint: 'monitor',
        remoteDeviceId: '9a',
        monitorName: 'Pixel 9a',
        monitorSettings: MonitorSettingsMessage(
          canSetMicrophoneGain: writable,
          audioInputGain: percent,
          threshold: 20,
          minDurationMs: 300,
          cooldownSeconds: 8,
          autoStreamType: 'audio',
          autoStreamDurationSec: 15,
        ),
      );

  @override
  ControlClientState build() => _connected(100, true);

  void report(int percent, {bool writable = true}) =>
      state = _connected(percent, writable);
  void offline() => state = const ControlClientState.idle();

  @override
  Future<void> setMicrophoneGain(String monitorId, int percent) async {
    expect(monitorId, '9a');
    requests.add(percent);
    await result.future;
    report(percent);
  }
}
