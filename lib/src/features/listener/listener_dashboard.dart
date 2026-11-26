import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../control/control_client.dart' as client;
import '../../control/control_service.dart';
import '../../domain/models.dart';
import '../../sound/audio_playback.dart';
import '../../state/app_state.dart';
import '../../state/connected_monitor_settings.dart';
import '../../webrtc/webrtc_controller.dart';
import 'listener_pin_page.dart';
import 'listener_scan_qr_page.dart';
import 'widgets/monitor_settings_sheet.dart';
import 'widgets/live_video.dart';

class ListenerDashboard extends ConsumerStatefulWidget {
  const ListenerDashboard({super.key});

  @override
  ConsumerState<ListenerDashboard> createState() => _ListenerDashboardState();
}

class _ListenerDashboardState extends ConsumerState<ListenerDashboard> {
  String? _pendingMonitor;
  bool _addingMonitor = false;
  bool _switchingCamera = false;
  StreamSubscription<Uint8List>? _audioDataSubscription;
  AudioPlaybackService? _audioPlayback;
  Future<bool>? _startingPlayback;
  Timer? _pinTimer;

  @override
  void initState() {
    super.initState();
    _initAudioPlayback();
    ref.listenManual(listenerSettingsProvider, (_, next) {
      final volume = next.asData?.value.playbackVolume;
      if (volume != null) _applyPlaybackVolume(volume);
    });
    _restoreConnection();
  }

  Future<void> _restoreConnection() async {
    final session = await ref.read(appSessionProvider.future);
    if (!mounted || session.lastConnectedMonitorId == null) return;
    final monitors = await ref.read(trustedMonitorsProvider.future);
    if (!mounted ||
        _pendingMonitor != null ||
        ref.read(controlClientProvider).status != ControlClientStatus.idle) {
      return;
    }
    final monitor = monitors
        .where((m) => m.remoteDeviceId == session.lastConnectedMonitorId)
        .firstOrNull;
    if (monitor == null) return;
    final target = _targetFor(monitor, ref.read(discoveredMonitorsProvider));
    if (target != null) await _connect(monitor, target, mediaType: null);
  }

  void _initAudioPlayback() {
    _audioDataSubscription = ref
        .read(streamingProvider.notifier)
        .audioDataStream
        .listen(_onAudioData);
  }

  Future<void> _onAudioData(Uint8List data) async {
    final player = _audioPlayback ??= AudioPlaybackService();
    if (!player.isRunning) {
      if (_startingPlayback != null) return;
      _startingPlayback = player.start();
      final ready = await _startingPlayback!;
      _startingPlayback = null;
      if (!mounted || player != _audioPlayback) {
        await player.stop();
        return;
      }
      if (!ready) {
        await ref.read(streamingProvider.notifier).endStream();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not open the audio output.')),
          );
        }
        return;
      }
      _applyPlaybackVolume(
        ref.read(listenerSettingsProvider).asData?.value.playbackVolume ?? 100,
      );
    }
    await player.write(data);
  }

  void _stopPlayback() {
    _pinTimer?.cancel();
    _pinTimer = null;
    _audioPlayback?.stop();
    _audioPlayback = null;
  }

  void _applyPlaybackVolume(int volumePercent) {
    final factor = (volumePercent.clamp(0, 200)) / 100.0;
    _audioPlayback?.setVolume(factor);
  }

  @override
  void dispose() {
    _audioDataSubscription?.cancel();
    _stopPlayback();
    super.dispose();
  }

  MdnsAdvertisement? _targetFor(
    TrustedMonitor monitor,
    List<MdnsAdvertisement> nearby,
  ) {
    return nearby
            .where(
              (ad) =>
                  ad.remoteDeviceId == monitor.remoteDeviceId && ad.ip != null,
            )
            .firstOrNull ??
        _fallbackAdvertisement(monitor);
  }

  MdnsAdvertisement? _fallbackAdvertisement(TrustedMonitor monitor) {
    // Try lastKnownIp first, then fall back to first known IP from QR pairing
    final ip = monitor.lastKnownIp ?? monitor.knownIps?.firstOrNull;
    if (ip == null) return null;
    return MdnsAdvertisement(
      remoteDeviceId: monitor.remoteDeviceId,
      monitorName: monitor.monitorName,
      certFingerprint: monitor.certFingerprint,
      controlPort: monitor.controlPort,
      pairingPort: monitor.pairingPort,
      version: monitor.serviceVersion,
      transport: monitor.transport,
      ip: ip,
    );
  }

  Future<void> _forgetMonitor(
    TrustedMonitor monitor, {
    MdnsAdvertisement? advertisement,
  }) async {
    final confirmed =
        await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Forget monitor?'),
            content: Text(
              'Remove ${monitor.monitorName} from trusted list? You will need to re-pair.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Forget'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return;
    if (ref.read(controlClientProvider).remoteDeviceId ==
        monitor.remoteDeviceId) {
      await _disconnect();
      if (!mounted) return;
    }

    final identity = ref.read(identityProvider).asData?.value;
    final target = advertisement ?? _fallbackAdvertisement(monitor);
    bool unpaired = false;

    if (identity != null && target?.ip != null) {
      final unpairClient = client.ControlClient(identity: identity);
      unpaired = await unpairClient.requestUnpair(
        host: target!.ip!,
        port: target.controlPort,
        expectedFingerprint: monitor.certFingerprint,
        deviceId: identity.deviceId,
      );
    }

    await ref
        .read(trustedMonitorsProvider.notifier)
        .removeMonitor(monitor.remoteDeviceId);
    await ref
        .read(connectedMonitorSettingsProvider.notifier)
        .removeSettings(monitor.remoteDeviceId);

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          unpaired
              ? 'Unpaired and forgot ${monitor.monitorName}'
              : 'Forgot ${monitor.monitorName}',
        ),
      ),
    );
  }

  Future<void> _connect(
    TrustedMonitor monitor,
    MdnsAdvertisement? target, {
    String? mediaType = 'audio',
  }) async {
    if (_pendingMonitor != null) return;
    setState(() => _pendingMonitor = monitor.remoteDeviceId);
    try {
      final control = ref.read(controlClientProvider);
      if (control.remoteDeviceId != monitor.remoteDeviceId ||
          control.status != ControlClientStatus.connected) {
        if (target == null) return;
        final identity = await ref.read(identityProvider.future);
        if (!mounted) return;
        final failure = await ref
            .read(controlClientProvider.notifier)
            .connectToMonitor(
              advertisement: target,
              monitor: monitor,
              identity: identity,
            );
        if (!mounted || failure != null) return;
      }
      final current = ref.read(controlClientProvider);
      if (mediaType != null &&
          current.remoteDeviceId == monitor.remoteDeviceId &&
          current.status == ControlClientStatus.connected) {
        final streams = ref.read(streamingProvider.notifier);
        final active = ref.read(streamingProvider);
        ref.read(autoPlaySessionProvider.notifier).endSession();
        if (active.status == StreamingStatus.connected &&
            active.mediaType != mediaType) {
          await streams.endStream();
          if (!mounted ||
              ref.read(controlClientProvider).connectionId !=
                  current.connectionId) {
            return;
          }
        }
        await streams.requestStream(mediaType: mediaType);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not connect to ${monitor.monitorName}. $e'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _pendingMonitor = null);
    }
  }

  Future<void> _disconnect() async {
    await ref.read(streamingProvider.notifier).endStream();
    if (!mounted) return;
    await ref.read(controlClientProvider.notifier).disconnectAndClearSession();
  }

  Future<void> _switchCamera(String sessionId) async {
    setState(() => _switchingCamera = true);
    final switched = await ref.read(streamingProvider.notifier).switchCamera();
    if (!mounted) return;
    setState(() => _switchingCamera = false);
    if (!switched && ref.read(streamingProvider).sessionId == sessionId) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not switch cameras. Try again.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final nearby = ref.watch(discoveredMonitorsProvider);
    final control = ref.watch(controlClientProvider);
    final stream = ref.watch(streamingProvider);
    ref.listen(streamingProvider, (_, next) {
      if (next.status == StreamingStatus.connected) {
        _pinTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
          ref.read(streamingProvider.notifier).pinStream();
        });
      } else if (next.status != StreamingStatus.connecting) {
        _stopPlayback();
      }
    });

    return ref
        .watch(trustedMonitorsProvider)
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => TextButton(
            onPressed: () => ref.invalidate(trustedMonitorsProvider),
            child: const Text('Could not load monitors. Try again'),
          ),
          data: (monitors) {
            final pairedIds = monitors.map((m) => m.remoteDeviceId).toSet();
            final available = nearby.where(
              (ad) => !pairedIds.contains(ad.remoteDeviceId),
            );
            final showPairing = monitors.isEmpty || _addingMonitor;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final monitor in monitors)
                      _monitorCard(monitor, nearby, control, stream),
                    if (monitors.isNotEmpty)
                      TextButton.icon(
                        onPressed: () =>
                            setState(() => _addingMonitor = !_addingMonitor),
                        icon: Icon(_addingMonitor ? Icons.close : Icons.add),
                        label: Text(
                          _addingMonitor ? 'Close pairing' : 'Add monitor',
                        ),
                      ),
                    if (showPairing) ...[
                      Text(
                        'Pair a monitor',
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'Open Monitor on the device in the room and connect both devices to the same Wi-Fi.',
                      ),
                      const SizedBox(height: 16),
                      if (available.isEmpty)
                        const ListTile(
                          leading: Icon(Icons.wifi_find),
                          title: Text('Looking for nearby monitors…'),
                        ),
                      for (final ad in available)
                        Card(
                          child: ListTile(
                            title: Text(ad.monitorName),
                            trailing: TextButton(
                              onPressed: ad.ip == null
                                  ? null
                                  : () async {
                                      final paired =
                                          await showModalBottomSheet<bool>(
                                            context: context,
                                            showDragHandle: true,
                                            isScrollControlled: true,
                                            builder: (_) =>
                                                SingleChildScrollView(
                                                  child: ListenerPinPage(
                                                    advertisement: ad,
                                                  ),
                                                ),
                                          );
                                      if (mounted && paired == true) {
                                        setState(() => _addingMonitor = false);
                                      }
                                    },
                              child: const Text('Pair'),
                            ),
                          ),
                        ),
                      TextButton.icon(
                        icon: const Icon(Icons.qr_code),
                        label: Text(
                          defaultTargetPlatform == TargetPlatform.linux
                              ? 'Paste pairing details'
                              : 'Scan QR code',
                        ),
                        onPressed: () async {
                          final result = await Navigator.of(context)
                              .push<MonitorQrPayload>(
                                MaterialPageRoute(
                                  builder: (_) => const ListenerScanQrPage(),
                                ),
                              );
                          if (mounted && result != null) {
                            setState(() => _addingMonitor = false);
                          }
                        },
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
  }

  Widget _monitorCard(
    TrustedMonitor monitor,
    List<MdnsAdvertisement> nearby,
    ControlClientState control,
    StreamingState stream,
  ) {
    final id = monitor.remoteDeviceId;
    final target = _targetFor(monitor, nearby);
    final selected = control.remoteDeviceId == id;
    final connected =
        selected && control.status == ControlClientStatus.connected;
    final playing = connected && stream.status == StreamingStatus.connected;
    final starting = connected && stream.status == StreamingStatus.connecting;
    final video = stream.mediaType != 'audio';
    final active = playing || starting;
    final connecting =
        _pendingMonitor == id ||
        (selected && control.status == ControlClientStatus.connecting);
    final busy =
        _pendingMonitor != null ||
        control.status == ControlClientStatus.connecting;
    final otherStream =
        !selected &&
        (stream.status == StreamingStatus.connected ||
            stream.status == StreamingStatus.connecting);
    final status = switch ((control.status, stream.status)) {
      _ when playing => video ? 'Watching live' : 'Listening live',
      _ when starting => video ? 'Starting video…' : 'Starting audio…',
      _ when connecting => 'Connecting…',
      (ControlClientStatus.error, _) when selected =>
        'Connection lost. Check the monitor and Wi-Fi.',
      (_, StreamingStatus.error || StreamingStatus.disconnected)
          when connected =>
        video
            ? (stream.error ?? 'Video interrupted. Tap Watch video to retry.')
            : 'Audio interrupted. Tap Listen to retry.',
      _ when connected => 'Connected',
      _ when nearby.any((ad) => ad.remoteDeviceId == id) => 'Available',
      _ => 'Offline',
    };

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    monitor.monitorName,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                PopupMenuButton<String>(
                  tooltip: 'Monitor options',
                  enabled: !busy,
                  onSelected: (action) {
                    switch (action) {
                      case 'settings':
                        showMonitorSettingsSheet(
                          context,
                          remoteDeviceId: id,
                          monitorName: monitor.monitorName,
                        );
                      case 'connect':
                        _connect(monitor, target, mediaType: null);
                      case 'disconnect':
                        _disconnect();
                      case 'forget':
                        _forgetMonitor(monitor, advertisement: target);
                    }
                  },
                  itemBuilder: (_) => [
                    if (connected)
                      const PopupMenuItem(
                        value: 'disconnect',
                        child: Text('Disconnect'),
                      )
                    else if (target != null && !otherStream)
                      const PopupMenuItem(
                        value: 'connect',
                        child: Text('Connect for alerts'),
                      ),
                    const PopupMenuItem(
                      value: 'settings',
                      child: Text('Alert settings'),
                    ),
                    const PopupMenuItem(
                      value: 'forget',
                      child: Text('Forget monitor'),
                    ),
                  ],
                ),
              ],
            ),
            Semantics(liveRegion: true, child: Text(status)),
            if (active &&
                video &&
                stream.remoteStream != null &&
                stream.remoteStream!.getVideoTracks().isNotEmpty) ...[
              const SizedBox(height: 12),
              LiveVideo(
                key: ValueKey((stream.sessionId, stream.remoteStream!.id)),
                stream: stream.remoteStream!,
              ),
              if (stream.otherStream != null)
                LiveVideo(
                  key: ValueKey((stream.sessionId, stream.otherStream!.id)),
                  stream: stream.otherStream!,
                ),
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (active)
                  FilledButton.icon(
                    onPressed: () =>
                        ref.read(streamingProvider.notifier).endStream(),
                    icon: const Icon(Icons.stop),
                    label: Text(video ? 'Stop video' : 'Stop listening'),
                  )
                else
                  FilledButton.icon(
                    onPressed:
                        busy || otherStream || (!connected && target == null)
                        ? null
                        : () => _connect(monitor, target),
                    icon: const Icon(Icons.volume_up_outlined),
                    label: const Text('Listen'),
                  ),
                if (!active || !video)
                  OutlinedButton.icon(
                    onPressed:
                        starting ||
                            busy ||
                            otherStream ||
                            (!connected && target == null)
                        ? null
                        : () => _connect(
                            monitor,
                            target,
                            mediaType: 'audio_video',
                          ),
                    icon: const Icon(Icons.videocam_outlined),
                    label: const Text('Watch video'),
                  ),
                if (playing &&
                    stream.mediaType == 'audio_video' &&
                    stream.canWatchBoth)
                  OutlinedButton(
                    onPressed: () => _connect(
                      monitor,
                      target,
                      mediaType: 'audio_dual_video',
                    ),
                    child: const Text('Both cameras'),
                  ),
                if (playing &&
                    video &&
                    stream.canSwitchCamera &&
                    stream.sessionId != null)
                  OutlinedButton.icon(
                    onPressed: _switchingCamera
                        ? null
                        : () => _switchCamera(stream.sessionId!),
                    icon: const Icon(Icons.cameraswitch_outlined),
                    label: const Text('Switch camera'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
