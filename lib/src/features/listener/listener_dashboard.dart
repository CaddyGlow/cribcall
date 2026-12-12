import '../../sound/stereo_pcm.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:cribcall/src/storage/viewer_preferences.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../control/control_client.dart' as client;
import '../../control/control_service.dart';
import '../../control/recognition_sync.dart';
import '../../domain/models.dart';
import '../../sound/audio_playback.dart';
import '../../state/app_state.dart';
import '../../state/connected_monitor_settings.dart';
import '../../webrtc/webrtc_controller.dart';
import 'listener_pin_page.dart';
import 'listener_scan_qr_page.dart';
import 'widgets/monitor_settings_sheet.dart';
import 'widgets/microphone_gain_sheet.dart';
import 'widgets/monitor_status_sheet.dart';
import 'widgets/device_indicators.dart';
import 'widgets/live_video.dart';
import 'widgets/audio_level_meter.dart';
import 'widgets/live_captions.dart';
import 'widgets/camera_wall.dart';
import 'widgets/camera_zone_sheet.dart';
import 'widgets/people_sheet.dart';
import 'widgets/journal_clip.dart';

class ListenerDashboard extends ConsumerStatefulWidget {
  const ListenerDashboard({super.key});

  @override
  ConsumerState<ListenerDashboard> createState() => _ListenerDashboardState();
}

class _ListenerDashboardState extends ConsumerState<ListenerDashboard> {
  final _retry = WallReconnect();
  TrustedMonitor? _watching;
  String? _requestedMedia;
  bool _wasLive = false;
  int _selection = 0;

  void _clearWatch() {
    _selection++;
    _retry.connected();
    _watching = null;
    _requestedMedia = null;
    _wasLive = false;
  }

  void _retryWatch() {
    final monitor = _watching;
    if (!_wasLive || monitor == null) return;
    _retry.schedule(() async {
      if (!mounted || _watching != monitor) return;
      final target = _targetFor(monitor, ref.read(discoveredMonitorsProvider));
      await _connect(
        monitor,
        target,
        mediaType: _requestedMedia,
        retrying: true,
      );
      if (mounted && _watching == monitor) {
        final status = ref.read(streamingProvider).status;
        if (status != StreamingStatus.connected &&
            status != StreamingStatus.connecting)
          _retryWatch();
      }
    });
  }

  Future<void> _stopWatching() {
    _clearWatch();
    return ref.read(streamingProvider.notifier).endStream();
  }

  String? _pendingMonitor;
  bool _addingMonitor = false;
  bool _switchingCamera = false;
  String? _videoSession;
  bool _front = false;
  StreamSubscription<Uint8List>? _audioDataSubscription;
  AudioPlaybackService? _audioPlayback;
  Future<bool>? _startingPlayback;
  Timer? _pinTimer;
  Timer? _syncTimer;
  Timer? _initialSync;
  bool _syncing = false;

  Future<void> _syncPeople() async {
    if (!mounted || _syncing) return;
    _syncing = true;
    try {
      final monitors = await ref.read(trustedMonitorsProvider.future);
      if (!mounted || monitors.isEmpty) return;
      final identity = await ref.read(identityProvider.future);
      for (final monitor in monitors) {
        if (!mounted) return;
        final target = _targetFor(
          monitor,
          ref.read(discoveredMonitorsProvider),
        );
        final ip = target?.ip;
        if (ip == null) continue;
        try {
          await syncRecognition(
            monitor,
            ip,
            target!.controlPort,
            identity,
            () =>
                mounted &&
                (ref
                        .read(trustedMonitorsProvider)
                        .asData
                        ?.value
                        .any(
                          (m) =>
                              m.remoteDeviceId == monitor.remoteDeviceId &&
                              m.certFingerprint == monitor.certFingerprint,
                        ) ??
                    false),
            onStatus: (values) {
              if (mounted)
                ref
                        .read(
                          deviceVitalsProvider(monitor.remoteDeviceId).notifier,
                        )
                        .state =
                    values;
            },
          );
        } catch (error) {
          if (mounted)
            ref
                    .read(deviceVitalsProvider(monitor.remoteDeviceId).notifier)
                    .state =
                null;
          debugPrint(
            '[viewer] Recognition sync deferred for ${monitor.monitorName}: $error',
          );
        }
      }
    } catch (error) {
      debugPrint('[viewer] Recognition sync deferred: $error');
    } finally {
      _syncing = false;
    }
  }

  @override
  void initState() {
    super.initState();
    _initialSync = Timer(const Duration(seconds: 3), _syncPeople);
    _syncTimer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _syncPeople(),
    );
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

  void _showPeople({
    String? audioId,
    String? eventId,
    String? clipId,
    int index = 0,
    Offset? point,
    bool cameraOpen = false,
  }) {
    final controller = ref.read(controlClientProvider.notifier);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => PeopleSheet(
        command: controller.people,
        audioId: audioId,
        eventId: eventId,
        clipId: clipId,
        index: index,
        point: point,
        cameraOpen: cameraOpen,
      ),
    );
  }

  bool _playingExcerpt = false;

  Future<void> _playExcerpt(String audioId) async {
    if (_playingExcerpt) return;
    _playingExcerpt = true;
    try {
      final bytes = await ref
          .read(controlClientProvider.notifier)
          .loadExcerpt(audioId);
      if (!mounted) return;
      final player = _audioPlayback ??= AudioPlaybackService();
      if (!await player.start()) throw StateError('Audio output unavailable');
      _applyPlaybackVolume(
        ref.read(listenerSettingsProvider).asData?.value.playbackVolume ?? 100,
      );
      for (var start = 0; start < bytes.length; start += 640) {
        if (!mounted || _audioPlayback != player) break;
        await player.write(
          StereoPcm.dualMono(Uint8List.sublistView(
            bytes,
            start,
            (start + 640).clamp(0, bytes.length),
          )),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (mounted &&
          _audioPlayback == player &&
          ref.read(streamingProvider).status != StreamingStatus.connected) {
        _stopPlayback();
      }
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not play the journal excerpt.')),
        );
    } finally {
      _playingExcerpt = false;
    }
  }

  Future<void> _onAudioData(Uint8List data) async {
    if (_playingExcerpt) return;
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
        await _stopWatching();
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
    await player.write(StereoPcm.matches(data) ? StereoPcm.payload(data) : StereoPcm.dualMono(data));
  }

  Future<void> _openWall({required bool audioOnly}) async {
    await _stopWatching();
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => CameraWall(audioOnly: audioOnly),
    ));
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
    _initialSync?.cancel();
    _syncTimer?.cancel();
    _audioDataSubscription?.cancel();
    _stopPlayback();
    _clearWatch();
    super.dispose();
  }

  MdnsAdvertisement? _targetFor(
    TrustedMonitor monitor,
    List<MdnsAdvertisement> nearby,
  ) {
    return nearby
            .where(
              (ad) =>
                  ad.remoteDeviceId == monitor.remoteDeviceId &&
                  (ad.ip != null || ad.mdnsHostname != null),
            )
            .firstOrNull ??
        _fallbackAdvertisement(monitor);
  }

  MdnsAdvertisement? _fallbackAdvertisement(TrustedMonitor monitor) {
    // Try lastKnownIp first, then fall back to first known IP from QR pairing
    final ip = monitor.lastKnownIp ?? monitor.knownIps?.firstOrNull;
    if (ip == null && monitor.mdnsHostname == null) return null;
    return MdnsAdvertisement(
      remoteDeviceId: monitor.remoteDeviceId,
      monitorName: monitor.monitorName,
      certFingerprint: monitor.certFingerprint,
      controlPort: monitor.controlPort,
      pairingPort: monitor.pairingPort,
      version: monitor.serviceVersion,
      transport: monitor.transport,
      ip: ip,
      mdnsHostname: monitor.mdnsHostname,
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
    bool retrying = false,
  }) async {
    if (_pendingMonitor != null) return;
    if (!retrying) {
      _clearWatch();
      if (mediaType != null) {
        _watching = monitor;
        _requestedMedia = mediaType;
      }
    }
    final selection = _selection;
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
        if (!mounted || selection != _selection || failure != null) return;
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
        if (selection == _selection)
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
    await _stopWatching();
    if (!mounted) return;
    await ref.read(controlClientProvider.notifier).disconnectAndClearSession();
  }

  Future<void> _switchCamera(String sessionId) async {
    setState(() => _switchingCamera = true);
    final switched = await ref.read(streamingProvider.notifier).switchCamera();
    if (!mounted) return;
    final id = ref.read(controlClientProvider).remoteDeviceId;
    if (switched &&
        ref.read(streamingProvider).sessionId == sessionId &&
        id != null) {
      _front = !_front;
      ViewerPreferences.put('$id.lens', _front ? 'front' : 'rear');
    }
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
    ref.listen(controlClientProvider, (_, next) {
      if (next.status == ControlClientStatus.error) _retryWatch();
    });
    ref.listen(streamingProvider, (_, next) {
      if (next.status == StreamingStatus.connected) {
        final id = ref.read(controlClientProvider).remoteDeviceId;
        if (_watching != null &&
            _watching!.remoteDeviceId == id &&
            next.mediaType == _requestedMedia) {
          _wasLive = true;
          _retry.connected();
        }
        if (id != null &&
            next.sessionId != _videoSession &&
            next.mediaType != 'audio') {
          _videoSession = next.sessionId;
          _front = false;
          ViewerPreferences.put('$id.mode', next.mediaType);
          if (next.canSwitchCamera &&
              next.mediaType == 'audio_video' &&
              ViewerPreferences.getString('$id.lens', 'rear') == 'front') {
            unawaited(_switchCamera(next.sessionId!));
          }
        }
        _pinTimer ??= Timer.periodic(const Duration(seconds: 30), (_) {
          ref.read(streamingProvider.notifier).pinStream();
        });
      } else if (next.status != StreamingStatus.connecting) {
        _stopPlayback();
        _retryWatch();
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
                constraints: BoxConstraints(
                  maxWidth: monitors.isEmpty ? 560 : 1280,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (monitors.isNotEmpty)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Wrap(
                            spacing: 8,
                            children: [
                              FilledButton.icon(
                                icon: const Icon(Icons.grid_view),
                                label: const Text('All cameras'),
                                onPressed: () => _openWall(audioOnly: false),
                              ),
                              if (monitors.length > 1)
                                OutlinedButton.icon(
                                  icon: const Icon(Icons.headphones),
                                  label: const Text('Listen to all'),
                                  onPressed: () => _openWall(audioOnly: true),
                                ),
                            ],
                          ),
                        ),
                      ),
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
                            subtitle: ad.mdnsHostname == null ? null : Text(ad.mdnsHostname!),
                            trailing: TextButton(
                              onPressed: ad.ip == null && ad.mdnsHostname == null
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
                          (defaultTargetPlatform == TargetPlatform.linux ||
                              defaultTargetPlatform == TargetPlatform.macOS)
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
    final alertSettings = playing
        ? ref.watch(connectedMonitorSettingsProvider).asData?.value
              .getSettings(id)
        : null;
    final monitorThreshold =
        control.monitorSettings?.threshold ?? alertSettings?.baseThreshold;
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
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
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
                Flexible(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: DeviceIndicators(deviceId: id),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Device settings',
                  icon: const Icon(Icons.settings_outlined),
                  onPressed: busy
                      ? null
                      : () async {
                          final action = await showModalBottomSheet<String>(
                            context: context,
                            showDragHandle: true,
                            builder: (sheet) => SafeArea(
                              child: ListView(
                                shrinkWrap: true,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                    ),
                                    child: Text(
                                      monitor.monitorName,
                                      style: Theme.of(
                                        sheet,
                                      ).textTheme.titleLarge,
                                    ),
                                  ),
                                  for (final item in [
                                    (
                                      'settings',
                                      Icons.notifications_outlined,
                                      'Alerts and playback',
                                    ),
                                    if (connected) ...[
                                      ('gain', Icons.mic_outlined, 'Microphone gain'),
                                      (
                                        'zones',
                                        Icons.crop_free,
                                        'Detection zones and sounds',
                                      ),
                                      (
                                        'people',
                                        Icons.people_outline,
                                        'Faces and voices',
                                      ),
                                      (
                                        'status',
                                        Icons.battery_saver_outlined,
                                        'Device status, room and power',
                                      ),
                                      (
                                        'journal',
                                        Icons.history,
                                        'Event journal',
                                      ),
                                      (
                                        'disconnect',
                                        Icons.link_off,
                                        'Disconnect',
                                      ),
                                    ] else if (target != null && !otherStream)
                                      (
                                        'connect',
                                        Icons.link,
                                        'Connect for alerts',
                                      ),
                                    (
                                      'forget',
                                      Icons.delete_outline,
                                      'Forget monitor',
                                    ),
                                  ])
                                    ListTile(
                                      leading: Icon(item.$2),
                                      title: Text(item.$3),
                                      onTap: () =>
                                          Navigator.pop(sheet, item.$1),
                                    ),
                                ],
                              ),
                            ),
                          );
                          if (!context.mounted || action == null) return;
                          if ([
                                'gain',
                                'zones',
                                'people',
                                'status',
                                'journal',
                              ].contains(action) &&
                              ref.read(controlClientProvider).remoteDeviceId !=
                                  id)
                            return;
                          switch (action) {
                            case 'gain':
                              showModalBottomSheet<void>(
                                context: context,
                                showDragHandle: true,
                                builder: (_) => MicrophoneGainSheet(monitorId: id, name: monitor.monitorName),
                              );
                            case 'people':
                              _showPeople(
                                cameraOpen:
                                    active &&
                                    video &&
                                    stream.otherStream == null,
                              );
                            case 'zones':
                              final controller = ref.read(
                                controlClientProvider.notifier,
                              );
                              showModalBottomSheet<void>(
                                context: context,
                                isScrollControlled: true,
                                builder: (_) => CameraZoneSheet(
                                  read: (camera) =>
                                      controller.cameraZone(camera),
                                  people: () => controller.people(),
                                  soundRules: controller.soundRules,
                                  preview: (camera) =>
                                      controller.journalImage(camera: camera),
                                  disable: (camera) async {
                                    await controller.cameraZone(
                                      camera,
                                      disable: true,
                                    );
                                  },
                                  save: (camera, zone, personId) async {
                                    await controller.cameraZone(
                                      camera,
                                      save: true,
                                      zone: zone,
                                      personId: personId,
                                    );
                                  },
                                ),
                              );
                            case 'journal':
                              final journal = ref
                                  .read(controlClientProvider.notifier)
                                  .loadJournal();
                              showModalBottomSheet<void>(
                                context: context,
                                builder: (_) => SafeArea(
                                  child: Column(
                                    children: [
                                      Text(
                                        'Journal · ${monitor.monitorName}',
                                        style: Theme.of(
                                          context,
                                        ).textTheme.titleLarge,
                                      ),
                                      Expanded(
                                        child: FutureBuilder<List<Map<String, dynamic>>>(
                                          future: journal,
                                          builder: (context, snapshot) {
                                            if (snapshot.hasError)
                                              return const Center(
                                                child: Text(
                                                  'Could not load journal. Check the monitor connection and version.',
                                                ),
                                              );
                                            if (!snapshot.hasData)
                                              return const Center(
                                                child:
                                                    CircularProgressIndicator(),
                                              );
                                            final entries =
                                                snapshot.requireData;
                                            if (entries.isEmpty)
                                              return const Center(
                                                child: Text(
                                                  'No detections yet.',
                                                ),
                                              );
                                            return ListView.builder(
                                              itemCount: entries.length,
                                              itemBuilder: (_, index) {
                                                final entry = entries[index];
                                                final time =
                                                    DateTime.fromMillisecondsSinceEpoch(
                                                      entry['timestamp'] as int,
                                                    );
                                                return ListTile(
                                                  onTap: entry['clipId'] == null
                                                      ? null
                                                      : () {
                                                          final clip =
                                                              entry['clipId']
                                                                  as String;
                                                          final controller = ref
                                                              .read(
                                                                controlClientProvider
                                                                    .notifier,
                                                              );
                                                          showModalBottomSheet<
                                                            void
                                                          >(
                                                            context: context,
                                                            builder: (_) => JournalClip(
                                                              times:
                                                                  (entry['frames']
                                                                          as List)
                                                                      .cast<
                                                                        int
                                                                      >(),
                                                              frame: (i) =>
                                                                  controller
                                                                      .journalImage(
                                                                        clipId:
                                                                            clip,
                                                                        index:
                                                                            i,
                                                                      ),
                                                              audio: () async {
                                                                if (entry['audioId'] !=
                                                                    null)
                                                                  await _playExcerpt(
                                                                    entry['audioId']
                                                                        as String,
                                                                  );
                                                              },
                                                              enroll: (i, point) =>
                                                                  _showPeople(
                                                                    eventId:
                                                                        entry['id']
                                                                            as String,
                                                                    clipId:
                                                                        clip,
                                                                    index: i,
                                                                    point:
                                                                        point,
                                                                  ),
                                                            ),
                                                          );
                                                        },
                                                  leading:
                                                      entry['audioId'] == null
                                                      ? null
                                                      : IconButton(
                                                          tooltip:
                                                              'Play excerpt',
                                                          icon: const Icon(
                                                            Icons.play_arrow,
                                                          ),
                                                          onPressed: () =>
                                                              _playExcerpt(
                                                                entry['audioId']
                                                                    as String,
                                                              ),
                                                        ),
                                                  title: Text(
                                                    [
                                                      entry['label'] ??
                                                          'Sound detected',
                                                      if (entry['name'] != null)
                                                        entry['name'],
                                                    ].join(' · '),
                                                  ),
                                                  subtitle: Text(
                                                    time
                                                        .toLocal()
                                                        .toString()
                                                        .split('.')
                                                        .first,
                                                  ),
                                                  trailing:
                                                      entry['audioId'] == null
                                                      ? null
                                                      : IconButton(
                                                          tooltip:
                                                              'Enroll voice from excerpt',
                                                          icon: const Icon(
                                                            Icons
                                                                .person_add_alt,
                                                          ),
                                                          onPressed: () => _showPeople(
                                                            eventId:
                                                                entry['id']
                                                                    as String,
                                                            audioId:
                                                                entry['audioId']
                                                                    as String,
                                                          ),
                                                        ),
                                                );
                                              },
                                            );
                                          },
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            case 'status':
                              final controller = ref.read(
                                controlClientProvider.notifier,
                              );
                              showModalBottomSheet<void>(
                                context: context,
                                isScrollControlled: true,
                                builder: (_) => MonitorStatusSheet(
                                  read: controller.monitorStatus,
                                ),
                              );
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
                ),
              ],
            ),
            Semantics(
              liveRegion: true,
              child: Row(
                children: [
                  Icon(
                    Icons.circle,
                    size: 8,
                    color: playing
                        ? const Color(0xff63d9a3)
                        : Theme.of(context).colorScheme.outline,
                  ),
                  const SizedBox(width: 7),
                  Expanded(child: Text(status)),
                ],
              ),
            ),
            if (playing)
              AudioLevelMeter(
                detectionLimit: alertSettings?.customThreshold ?? monitorThreshold,
                monitorThreshold: monitorThreshold,
                supportsQuietThresholds: control.monitorSettings?.supportsQuietThresholds == true,
                soundTrigger: alertSettings?.soundTrigger,
                onSetTrigger: (trigger) async {
                  await ref.read(connectedMonitorSettingsProvider.notifier).setSoundTrigger(id, trigger);
                  if (mounted && ref.read(controlClientProvider).remoteDeviceId == id) {
                    await ref.read(controlClientProvider.notifier).refreshNoiseSubscription();
                  }
                },
                onSetLimit: (percent) async {
                  await ref
                      .read(connectedMonitorSettingsProvider.notifier)
                      .setCustomThreshold(id, percent);
                  if (mounted &&
                      ref.read(controlClientProvider).remoteDeviceId == id) {
                    await ref
                        .read(controlClientProvider.notifier)
                        .refreshNoiseSubscription();
                  }
                },
                channelsSwapped:
                    ref.read(streamingProvider.notifier).swapAudioChannels,
                onSwap: () {
                  final controller = ref.read(streamingProvider.notifier);
                  setState(() {
                    controller.swapAudioChannels = !controller.swapAudioChannels;
                  });
                },
                directions: ref.read(streamingProvider.notifier).directions,
                key: ValueKey(stream.sessionId),
                packets: ref.read(streamingProvider.notifier).audioDataStream,
              ),
            if (playing && !kIsWeb && defaultTargetPlatform == TargetPlatform.android)
              LiveCaptions(
                key: ValueKey(('captions', id, stream.sessionId)),
                packets: ref.read(streamingProvider.notifier).audioDataStream,
              ),
            if (active &&
                video &&
                stream.remoteStream != null &&
                stream.remoteStream!.getVideoTracks().isNotEmpty) ...[
              const SizedBox(height: 12),
              LayoutBuilder(
                builder: (_, bounds) {
                  final lens = _front ? 'front' : 'rear';
                  final namedLenses =
                      stream.mediaType == 'audio_dual_video' ||
                      stream.canSwitchCamera ||
                      stream.otherStream != null;
                  final feeds = [
                    LiveVideo(
                      cameraKey: '${monitor.remoteDeviceId}.$lens',
                      label: namedLenses ? cameraName(lens) : null,
                      key: ValueKey((
                        stream.sessionId,
                        stream.remoteStream!.id,
                        _front,
                      )),
                      stream: stream.remoteStream!,
                      resolution: control.monitorSettings?.canSetVideoResolution == true
                          ? (track, camera, mode) => ref
                              .read(controlClientProvider.notifier)
                              .cameraResolution(stream.sessionId!, track, camera, mode)
                          : null,
                      light: (id, level) => ref
                          .read(controlClientProvider.notifier)
                          .cameraLight(stream.sessionId!, id, level),
                      overlay: (id) => ref
                          .read(controlClientProvider.notifier)
                          .faceOverlay(stream.sessionId!, id),
                    ),
                    if (stream.otherStream != null)
                      LiveVideo(
                        cameraKey: '${monitor.remoteDeviceId}.front',
                        label: cameraName('front'),
                        key: ValueKey((
                          stream.sessionId,
                          stream.otherStream!.id,
                        )),
                        stream: stream.otherStream!,
                        resolution: control.monitorSettings?.canSetVideoResolution == true
                            ? (track, camera, mode) => ref
                                .read(controlClientProvider.notifier)
                                .cameraResolution(stream.sessionId!, track, camera, mode)
                            : null,
                        light: (id, level) => ref
                            .read(controlClientProvider.notifier)
                            .cameraLight(stream.sessionId!, id, level),
                        overlay: (id) => ref
                            .read(controlClientProvider.notifier)
                            .faceOverlay(stream.sessionId!, id),
                      ),
                  ];
                  final sideBySide = bounds.maxWidth >= 580 && feeds.length > 1;
                  final limit = MediaQuery.sizeOf(context).height * .55;
                  Widget preview(Widget feed) => ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: sideBySide ? limit : limit / feeds.length,
                    ),
                    child: feed,
                  );
                  return sideBySide
                      ? Row(
                          children: [
                            for (final feed in feeds)
                              Expanded(child: preview(feed)),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: feeds.map(preview).toList(),
                        );
                },
              ),
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (active || (_wasLive && _watching?.remoteDeviceId == id))
                  FilledButton.icon(
                    onPressed: () => setState(() {
                      _stopWatching();
                    }),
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
                            mediaType: ViewerPreferences.getString(
                              '${monitor.remoteDeviceId}.mode',
                              'audio_video',
                            ),
                          ),
                    icon: const Icon(Icons.videocam_outlined),
                    label: const Text('Watch video'),
                  ),
                if (playing && stream.mediaType == 'audio_dual_video')
                  OutlinedButton(
                    onPressed: () =>
                        _connect(monitor, target, mediaType: 'audio_video'),
                    child: const Text('Single camera'),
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
