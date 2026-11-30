/// Service registration for the ServiceCoordinator.
///
/// Registers all managed services with the coordinator and sets up
/// the reactive lifecycle provider that orchestrates service startup/shutdown.
library;

import 'dart:developer' as developer;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/build_flags.dart';
import '../domain/models.dart';
import '../notifications/notification_service.dart';
import '../state/app_state.dart';
import 'riverpod_integration.dart';
import 'service_coordinator.dart';
import 'service_lifecycle.dart';

void _log(String message) {
  developer.log(message, name: 'lifecycle');
}

/// Registers all managed services with the coordinator.
///
/// Call this once during app initialization after the coordinator is created.
void registerAllServices(ServiceCoordinator coordinator, Ref ref) {
  _log('Registering services...');

  // Core infrastructure services (singletons, no dependencies)
  coordinator.registerService(NotificationService.instance);

  // Monitor stack services
  coordinator.registerService(
    RiverpodManagedService(
      serviceId: 'pairing_server',
      serviceName: 'Pairing Server',
      ref: ref,
      dependencies: ['notifications'],
      onStartAction: () async {
        final identity = await ref.read(identityProvider.future);
        final session = await ref.read(appSessionProvider.future);
        await ref
            .read(pairingServerProvider.notifier)
            .start(
              identity: identity,
              port: kPairingDefaultPort,
              monitorName: session.deviceName,
            );
      },
      onStopAction: () async {
        await ref.read(pairingServerProvider.notifier).stop();
      },
    ),
  );

  coordinator.registerService(
    RiverpodManagedService(
      serviceId: 'control_server',
      serviceName: 'Control Server',
      ref: ref,
      dependencies: [],
      onStartAction: () async {
        final identity = await ref.read(identityProvider.future);
        final listeners = await ref.read(trustedListenersProvider.future);
        await ref
            .read(controlServerProvider.notifier)
            .start(
              identity: identity,
              port: kControlDefaultPort,
              trustedPeers: listeners,
            );
      },
      onStopAction: () async {
        await ref.read(controlServerProvider.notifier).stop();
      },
    ),
  );

  coordinator.registerService(
    RiverpodManagedService(
      serviceId: 'audio_capture',
      serviceName: 'Audio Capture',
      ref: ref,
      dependencies: ['control_server'],
      onStartAction: () async {
        final identity = await ref.read(identityProvider.future);
        final session = await ref.read(appSessionProvider.future);
        final settings = await ref.read(monitorSettingsProvider.future);
        final controlState = ref.read(controlServerProvider);
        final pairingState = ref.read(pairingServerProvider);
        final builder = ref.read(serviceIdentityProvider);

        final mdnsAd = builder.buildMdnsAdvertisement(
          identity: identity,
          monitorName: session.deviceName,
          controlPort: controlState.port ?? kControlDefaultPort,
          pairingPort: pairingState.port ?? kPairingDefaultPort,
        );

        await ref
            .read(audioCaptureProvider.notifier)
            .start(
              settings: settings.noise,
              mdnsAdvertisement: mdnsAd,
              inputDeviceId: settings.audioInputDeviceId,
              inputGainPercent: settings.audioInputGain,
              onNoise: (event) {
                ref
                    .read(controlServerProvider.notifier)
                    .broadcastNoiseEvent(
                      timestampMs: event.timestampMs,
                      peakLevel: event.peakLevel,
                      matchesThreshold: event.matchesThreshold,
                    );
              },
            );
      },
      onStopAction: () async {
        await ref.read(audioCaptureProvider.notifier).stop();
      },
    ),
  );

  // Listener stack services
  coordinator.registerService(
    RiverpodManagedService(
      serviceId: 'control_client',
      serviceName: 'Control Client',
      ref: ref,
      onStartAction: () async {
        // Control client is user-initiated, not auto-started
      },
      onStopAction: () async {
        await ref.read(controlClientProvider.notifier).disconnect();
      },
    ),
  );

  // Meta-services for logical groupings
  coordinator.registerService(
    MetaService(
      serviceId: 'monitor_stack',
      serviceName: 'Monitor Stack',
      dependencies: [
        'notifications',
        'pairing_server',
        'control_server',
        'audio_capture',
      ],
    ),
  );

  coordinator.registerService(
    MetaService(
      serviceId: 'listener_stack',
      serviceName: 'Listener Stack',
      dependencies: ['notifications', 'control_client'],
    ),
  );

  _log(
    'Services registered: ${coordinator.services.map((s) => s.serviceId).join(", ")}',
  );
}

/// Reconcile the selected role in order, including changes made during startup.
final serviceLifecycleProvider = Provider<void>((ref) {
  final coordinator = ref.watch(serviceCoordinatorProvider);
  registerAllServices(coordinator, ref);
  var pending = Future<void>.value();

  Future<void> reconcile() async {
    if (!ref.mounted) return;
    final role = ref.read(roleProvider);
    if (role == DeviceRole.listener) {
      for (final id in ['audio_capture', 'control_server', 'pairing_server']) {
        await coordinator.stopService(id);
      }
      await coordinator.startService('listener_stack');
      return;
    }
    if (role != DeviceRole.monitor || !ref.read(monitoringStatusProvider)) {
      await coordinator.stopAll();
      return;
    }

    await coordinator.stopService('control_client');
    await coordinator.startService('pairing_server');
    await coordinator.startService('monitor_stack');

    // Pairing and revocation must also reach the running TLS server.
    final peers = await ref.read(trustedListenersProvider.future);
    final server = ref.read(controlServerProvider.notifier);
    final running = ref.read(controlServerProvider);
    if (!running.isRunning) return;
    final fingerprints = peers.map((p) => p.certFingerprint).toSet();
    for (final fp in running.trustedFingerprints.where(
      (fp) => !fingerprints.contains(fp),
    )) {
      await server.removeTrustedPeer(fp);
    }
    for (final peer in peers.where(
      (p) => !running.trustedFingerprints.contains(p.certFingerprint),
    )) {
      await server.addTrustedPeer(peer);
    }
  }

  void schedule() {
    pending = pending.then((_) => reconcile()).catchError((
      Object error,
      StackTrace stack,
    ) {
      _log('Service lifecycle error: $error\n$stack');
    });
  }

  ref.listen(roleProvider, (_, _) => schedule());
  ref.listen(monitoringStatusProvider, (_, _) => schedule());
  ref.listen(trustedListenersProvider, (_, _) => schedule());
  schedule();
});
