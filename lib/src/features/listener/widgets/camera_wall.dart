import 'dart:async';
import 'dart:typed_data';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:cribcall/src/storage/viewer_preferences.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../control/control_client_controller.dart';
import '../../../domain/models.dart';
import '../../../state/app_state.dart';
import '../../../sound/room_audio_output.dart';
import '../../../webrtc/webrtc_controller.dart';
import 'live_video.dart';
import 'audio_level_meter.dart';
import 'device_indicators.dart';
import 'wall_camera_tile.dart';

class CameraWall extends ConsumerStatefulWidget {
  const CameraWall({super.key, this.audioOnly = false});
  final bool audioOnly;

  @override
  ConsumerState<CameraWall> createState() => _CameraWallState();
}

class _CameraWallState extends ConsumerState<CameraWall> {
  final hidden = ViewerPreferences.hidden('monitors');
  final keys = <String, GlobalKey>{};
  @override
  Widget build(BuildContext context) {
    final paired = ref.watch(trustedMonitorsProvider).asData?.value ?? [];
    final monitors = paired
        .where((m) => !hidden.contains(m.remoteDeviceId))
        .toList();
    final nearby = ref.watch(discoveredMonitorsProvider);
    Widget tile(TrustedMonitor monitor) => _MonitorWallView(
      key: keys.putIfAbsent(monitor.remoteDeviceId, () => GlobalKey()),
      monitor: monitor,
      audioOnly: widget.audioOnly,
      ad: nearby
          .where(
            (ad) =>
                ad.remoteDeviceId == monitor.remoteDeviceId &&
                (ad.ip != null || ad.mdnsHostname != null),
          )
          .firstOrNull,
    );
    return Scaffold(
      backgroundColor: const Color(0xff101417),
      appBar: AppBar(
        backgroundColor: const Color(0xff171e22),
        foregroundColor: Colors.white,
        title: Text(widget.audioOnly ? 'Listen to all' : 'All cameras'),
        actions: [
          PopupMenuButton<String>(
            tooltip: 'Visible monitors',
            icon: const Icon(Icons.filter_list),
            onSelected: (id) => setState(() {
              if (!hidden.remove(id)) hidden.add(id);
              ViewerPreferences.saveHidden('monitors', hidden);
            }),
            itemBuilder: (_) => [
              for (final m in paired)
                CheckedPopupMenuItem(
                  value: m.remoteDeviceId,
                  checked: !hidden.contains(m.remoteDeviceId),
                  child: Text(m.monitorName),
                ),
            ],
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, box) {
          if (monitors.isEmpty)
            return Center(
              child: Text(
                paired.isEmpty
                    ? 'Pair a monitor to get started.'
                    : 'Choose a room under Visible monitors.',
                style: TextStyle(color: Colors.white70),
              ),
            );
          if (widget.audioOnly) {
            // Keep every room connected, including those scrolled off screen.
            return SingleChildScrollView(
              child: Column(
                children: [for (final monitor in monitors) tile(monitor)],
              ),
            );
          }
          final size = Size(box.maxWidth, box.maxHeight);
          final columns = wallColumns(monitors.length, size);
          final rows = (monitors.length / columns).ceil();
          return Padding(
            padding: const EdgeInsets.all(4),
            child: Column(
              children: [
                for (int r = 0; r < rows; r++)
                  Expanded(
                    child: Row(
                      children: [
                        for (int c = 0; c < columns; c++)
                          Expanded(
                            child: Builder(
                              builder: (_) {
                                final index = r * columns + c;
                                if (index >= monitors.length)
                                  return const SizedBox();
                                final monitor = monitors[index];
                                return Padding(
                                  padding: const EdgeInsets.all(3),
                                  child: tile(monitor),
                                );
                              },
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Choose the grid with the largest usable camera picture per monitor.
int wallColumns(int count, Size viewport) {
  var columns = 1;
  double best = -1;
  for (var c = 1; c <= count; c++) {
    final rows = (count / c).ceil();
    final area = math.min(viewport.width / c, viewport.height / rows * 4 / 3);
    if (area > best) {
      best = area;
      columns = c;
    }
  }
  return columns;
}

class _MonitorWallView extends StatefulWidget {
  const _MonitorWallView({
    super.key,
    required this.monitor,
    required this.ad,
    required this.audioOnly,
  });
  final bool audioOnly;
  final TrustedMonitor monitor;
  final MdnsAdvertisement? ad;
  @override
  State<_MonitorWallView> createState() => _MonitorWallViewState();
}

class _MonitorWallViewState extends State<_MonitorWallView> {
  int attempt = 0;
  final recovery = WallReconnect();
  void retry() {
    recovery.cancel();
    setState(() => attempt++);
  }

  @override
  void dispose() {
    recovery.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hosts = widget.monitor.connectionHosts(widget.ad);
    return ProviderScope(
      key: ValueKey((hosts.join(','), attempt)),
      overrides: [
        controlClientProvider.overrideWith(WallControlClient.new),
        streamingProvider.overrideWith(StreamingController.new),
      ],
      child: _MonitorFeeds(
        monitor: widget.monitor,
        audioOnly: widget.audioOnly,
        hosts: hosts,
        port: widget.ad?.controlPort ?? widget.monitor.controlPort,
        retry: retry,
        recovery: recovery,
      ),
    );
  }
}

class WallReconnect {
  Timer? _timer;
  int _seconds = 2;

  void schedule(VoidCallback reconnect) {
    if (_timer?.isActive == true) return;
    _timer = Timer(Duration(seconds: _seconds), () {
      _seconds = math.min(30, _seconds * 2);
      reconnect();
    });
  }

  void cancel() => _timer?.cancel();
  void connected() {
    cancel();
    _seconds = 2;
  }
}

class _MonitorFeeds extends ConsumerStatefulWidget {
  final bool audioOnly;
  const _MonitorFeeds({
    required this.audioOnly,
    required this.monitor,
    required this.hosts,
    required this.port,
    required this.retry,
    required this.recovery,
  });
  final TrustedMonitor monitor;
  final List<String> hosts;
  final int port;
  final VoidCallback retry;
  final WallReconnect recovery;
  @override
  ConsumerState<_MonitorFeeds> createState() => _MonitorFeedsState();
}

class _MonitorFeedsState extends ConsumerState<_MonitorFeeds> {
  late bool muted =
      ViewerPreferences.getString(
        '${widget.monitor.remoteDeviceId}.wallAudio',
        'on',
      ) ==
      'off';
  late StreamSubscription<Uint8List> audioSubscription;
  RoomAudioOutput? output;
  bool outputFailed = false;
  double gain = 1;

  void receiveAudio(Uint8List packet) {
    if (muted || outputFailed) return;
    final player = output ??= (RoomAudioOutput(
      onFailure: () {
        if (mounted) setState(() => outputFailed = true);
      },
    )..setVolume(gain));
    player.add(packet);
  }

  void releaseOutput() {
    output?.close();
    output = null;
  }

  void applyTrackMute(StreamingState stream) {
    for (final media in [stream.remoteStream, stream.otherStream]) {
      if (media == null) continue;
      for (final track in media.getAudioTracks()) {
        if (track.enabled == muted) track.enabled = !muted;
      }
    }
  }

  void toggleAudio() {
    releaseOutput();
    setState(() {
      if (!outputFailed) muted = !muted;
      outputFailed = false;
    });
    ViewerPreferences.put(
      '${widget.monitor.remoteDeviceId}.wallAudio',
      muted ? 'off' : 'on',
    );
    applyTrackMute(ref.read(streamingProvider));
  }

  Widget roomSpeaker() => IconButton(
    tooltip: outputFailed
        ? 'Retry audio for ${widget.monitor.monitorName}'
        : '${muted ? "Unmute" : "Mute"} ${widget.monitor.monitorName}',
    icon: Icon(
      outputFailed
          ? Icons.volume_off_outlined
          : (muted ? Icons.volume_off : Icons.volume_up),
    ),
    color: outputFailed ? Colors.amber : Colors.white,
    onPressed: toggleAudio,
  );

  Timer? pin;
  late final hiddenFeeds = ViewerPreferences.hidden(
    widget.monitor.remoteDeviceId,
  );
  void updateHidden(void Function() change) {
    setState(change);
    ViewerPreferences.saveHidden(widget.monitor.remoteDeviceId, hiddenFeeds);
  }

  final recording = <String>{};
  final pending = <String>{};
  final events = ValueNotifier<List<Map<String, dynamic>>>([]);
  Timer? eventPoll;
  bool readingEvents = false;
  bool eventError = false;
  bool triedSingle = false;

  Future<void> refreshEvents() async {
    if (!mounted || readingEvents) return;
    readingEvents = true;
    try {
      final recent = await ref
          .read(controlClientProvider.notifier)
          .recentWallEvents();
      if (mounted) {
        events.value = recent;
        setState(() => eventError = false);
      }
    } catch (_) {
      if (mounted) setState(() => eventError = true);
    } finally {
      readingEvents = false;
    }
  }

  Future<void> toggleRecording(String session, String track) async {
    if (!pending.add(track)) return;
    setState(() {});
    final start = !recording.contains(track);
    try {
      final path = await ref
          .read(controlClientProvider.notifier)
          .recordCamera(session, track, start);
      if (!mounted) return;
      setState(() {
        if (start) {
          recording.add(track);
        } else {
          recording.remove(track);
        }
      });
      if (!start)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Saved on ${widget.monitor.monitorName}: $path'),
          ),
        );
    } catch (e) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Recording: $e')));
    } finally {
      if (mounted) setState(() => pending.remove(track));
    }
  }

  void showEvents() {
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => SafeArea(
        child: ValueListenableBuilder(
          valueListenable: events,
          builder: (context, list, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(title: Text('${widget.monitor.monitorName} · Events')),
              if (list.isEmpty) const ListTile(title: Text('No recent events')),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final e in list)
                      ListTile(
                        title: Text(wallEventLabel(e)),
                        trailing: Text(wallEventTime(e)),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void scheduleRecovery() {
    widget.recovery.schedule(() {
      if (mounted) widget.retry();
    });
  }

  String? error;
  @override
  void initState() {
    super.initState();
    audioSubscription = ref
        .read(streamingProvider.notifier)
        .audioDataStream
        .listen(receiveAudio);
    ref.listenManual(listenerSettingsProvider, (_, next) {
      gain = (next.asData?.value.playbackVolume ?? 100) / 100.0;
      output?.setVolume(gain);
    }, fireImmediately: true);
    WidgetsBinding.instance.addPostFrameCallback((_) => open());
  }

  Future<void> open() async {
    if (!mounted || widget.hosts.isEmpty) return;
    try {
      final identity = await ref.read(identityProvider.future);
      if (!mounted) return;
      final client =
          ref.read(controlClientProvider.notifier) as WallControlClient;
      if (!await client.open(
            widget.monitor,
            widget.hosts,
            widget.port,
            identity,
          ) ||
          !mounted)
        return;
      if (!widget.audioOnly) {
        unawaited(refreshEvents());
        eventPoll = Timer.periodic(
          const Duration(seconds: 4),
          (_) => refreshEvents(),
        );
      }
      await ref
          .read(streamingProvider.notifier)
          .requestStream(
            mediaType: widget.audioOnly ? 'audio' : 'audio_dual_video',
          );
      if (mounted)
        pin = Timer.periodic(
          const Duration(seconds: 30),
          (_) => ref.read(streamingProvider.notifier).pinStream(),
        );
    } catch (_) {
      if (mounted) {
        setState(() => error = 'Could not connect to monitor');
        scheduleRecovery();
      }
    }
  }

  @override
  void dispose() {
    audioSubscription.cancel();
    releaseOutput();
    widget.recovery.cancel();
    eventPoll?.cancel();
    events.dispose();
    pin?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final control = ref.watch(controlClientProvider);
    final stream = ref.watch(streamingProvider);
    ref.listen(controlClientProvider, (_, next) {
      if (next.status == ControlClientStatus.error) scheduleRecovery();
    });
    ref.listen(streamingProvider, (previous, next) {
      if (previous?.sessionId != next.sessionId ||
          next.status == StreamingStatus.disconnected ||
          next.status == StreamingStatus.error ||
          next.status == StreamingStatus.idle) {
        releaseOutput();
        outputFailed = false;
      }
      applyTrackMute(next);
      if (next.status == StreamingStatus.connected &&
          ref.read(controlClientProvider).status ==
              ControlClientStatus.connected) {
        widget.recovery.connected();
      }
      if (!triedSingle &&
          next.status == StreamingStatus.error &&
          next.mediaType == 'audio_dual_video') {
        triedSingle = true;
        Future.microtask(() {
          if (mounted)
            ref
                .read(streamingProvider.notifier)
                .requestStream(mediaType: 'audio_video');
        });
      } else if (next.status == StreamingStatus.disconnected ||
          next.status == StreamingStatus.error) {
        scheduleRecovery();
      }
    });
    final feeds = [
      if (stream.remoteStream != null) stream.remoteStream!,
      if (stream.otherStream != null) stream.otherStream!,
    ];
    String lens(int index) => index == 0 ? 'rear' : 'front';
    String lensKey(int index) =>
        '${widget.monitor.remoteDeviceId}.${lens(index)}';
    // A monitor with a single camera (such as a desktop webcam) has no lens
    // worth naming; phones report a switchable or concurrent pair.
    final namedLenses =
        stream.mediaType == 'audio_dual_video' ||
        stream.canSwitchCamera ||
        feeds.length > 1;
    String? lensLabel(int index) =>
        namedLenses ? cameraName(lens(index)) : null;
    final visible = feeds
        .where((feed) => !hiddenFeeds.contains(lensKey(feeds.indexOf(feed))))
        .toList();
    final problem =
        error ??
        control.error ??
        (widget.hosts.isEmpty ? 'Offline' : stream.error);
    if (widget.audioOnly) {
      final connected = stream.status == StreamingStatus.connected;
      final label = outputFailed
          ? 'Audio output unavailable'
          : problem ??
                (connected
                    ? (muted ? 'Muted' : 'Listening live')
                    : 'Connecting…');
      return ListTile(
        textColor: Colors.white,
        leading: roomSpeaker(),
        title: Text(widget.monitor.monitorName),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label),
            if (connected)
              AudioLevelMeter(
                key: ValueKey(stream.sessionId),
                compact: true,
                packets: ref.read(streamingProvider.notifier).audioDataStream,
              ),
          ],
        ),
        trailing: problem == null
            ? null
            : IconButton(
                tooltip: 'Reconnect',
                icon: const Icon(Icons.refresh, color: Colors.white),
                onPressed: widget.retry,
              ),
      );
    }
    return ColoredBox(
      color: Colors.black,
      child: LayoutBuilder(
        builder: (_, cell) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: math.min(34, cell.maxHeight * .24),
                child: ColoredBox(
                  color: const Color(0xff202a2e),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      children: [
                        Icon(
                          Icons.circle,
                          size: 7,
                          color: feeds.isEmpty
                              ? Colors.blueGrey
                              : const Color(0xff77dfb0),
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            widget.monitor.monitorName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: DeviceIndicators(
                              deviceId: widget.monitor.remoteDeviceId,
                              onDark: true,
                            ),
                          ),
                        ),
                        roomSpeaker(),
                        if (hiddenFeeds.isNotEmpty)
                          IconButton(
                            tooltip: 'Show hidden cameras',
                            padding: EdgeInsets.zero,
                            iconSize: 18,
                            color: Colors.white,
                            icon: const Icon(Icons.visibility),
                            onPressed: () => updateHidden(hiddenFeeds.clear),
                          ),
                        IconButton(
                          tooltip: 'Live events',
                          padding: EdgeInsets.zero,
                          iconSize: 18,
                          color: Colors.white,
                          icon: const Icon(Icons.history),
                          onPressed: showEvents,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: feeds.isEmpty
                    ? Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                problem ??
                                    (stream.status ==
                                            StreamingStatus.disconnected
                                        ? 'Disconnected'
                                        : 'Opening cameras…'),
                                style: const TextStyle(color: Colors.white70),
                              ),
                              if (problem != null ||
                                  stream.status == StreamingStatus.disconnected)
                                TextButton(
                                  onPressed: widget.retry,
                                  child: const Text('Retry'),
                                ),
                            ],
                          ),
                        ),
                      )
                    : LayoutBuilder(
                        builder: (_, bounds) {
                          if (visible.isEmpty)
                            return Center(
                              child: TextButton(
                                onPressed: () =>
                                    updateHidden(hiddenFeeds.clear),
                                child: const Text('Show hidden cameras'),
                              ),
                            );
                          return Flex(
                            direction: bounds.maxWidth >= bounds.maxHeight
                                ? Axis.horizontal
                                : Axis.vertical,
                            children: [
                              for (final feed in visible)
                                Expanded(
                                  child: Padding(
                                    padding: const EdgeInsets.all(1),
                                    child: WallCameraTile(
                                      key: ValueKey(feed.id),
                                      cameraName:
                                          lensLabel(feeds.indexOf(feed)) ??
                                          'Camera',
                                      cameraKey: lensKey(feeds.indexOf(feed)),
                                      recording: recording.contains(
                                        feed.getVideoTracks().firstOrNull?.id,
                                      ),
                                      busy: pending.contains(
                                        feed.getVideoTracks().firstOrNull?.id,
                                      ),
                                      onHide: () => updateHidden(
                                        () => hiddenFeeds.add(
                                          lensKey(feeds.indexOf(feed)),
                                        ),
                                      ),
                                      onRecord: () {
                                        final track = feed
                                            .getVideoTracks()
                                            .firstOrNull
                                            ?.id;
                                        if (track != null &&
                                            stream.sessionId != null)
                                          toggleRecording(
                                            stream.sessionId!,
                                            track,
                                          );
                                      },
                                      video: LiveVideo(
                                        zoomEnabled: false,
                                        cameraKey: lensKey(feeds.indexOf(feed)),
                                        label: lensLabel(feeds.indexOf(feed)),
                                        stream: feed,
                                        resolution:
                                            control
                                                    .monitorSettings
                                                    ?.canSetVideoResolution ==
                                                true
                                            ? (track, camera, mode) => ref
                                                  .read(
                                                    controlClientProvider
                                                        .notifier,
                                                  )
                                                  .cameraResolution(
                                                    stream.sessionId!,
                                                    track,
                                                    camera,
                                                    mode,
                                                  )
                                            : null,
                                        light: (id, level) => ref
                                            .read(
                                              controlClientProvider.notifier,
                                            )
                                            .cameraLight(
                                              stream.sessionId!,
                                              id,
                                              level,
                                            ),
                                        overlay: (id) => ref
                                            .read(
                                              controlClientProvider.notifier,
                                            )
                                            .faceOverlay(stream.sessionId!, id),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          );
                        },
                      ),
              ),
              if (stream.status == StreamingStatus.connected)
                SizedBox(
                  height: math.min(20, cell.maxHeight * .1),
                  child: AudioLevelMeter(
                    onSwap: () {
                      final controller = ref.read(streamingProvider.notifier);
                      controller.swapAudioChannels =
                          !controller.swapAudioChannels;
                    },
                    directions: ref.read(streamingProvider.notifier).directions,
                    key: ValueKey(stream.sessionId),
                    compact: true,
                    packets: ref
                        .read(streamingProvider.notifier)
                        .audioDataStream,
                  ),
                ),
              if (cell.maxHeight > 100 &&
                  (events.value.isNotEmpty || eventError))
                InkWell(
                  onTap: showEvents,
                  child: Container(
                    alignment: Alignment.centerLeft,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    child: Text(
                      eventError
                          ? 'Live events unavailable'
                          : '${wallEventTime(events.value.first)}  ${wallEventLabel(events.value.first)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
