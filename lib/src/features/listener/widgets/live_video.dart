import 'dart:async';

import 'package:flutter/material.dart';
import 'package:cribcall/src/storage/viewer_preferences.dart';
import 'package:flutter/foundation.dart';
import 'linux_camera_image.dart';
import 'camera_color.dart';
import 'camera_zoom.dart';
import 'video_resolution_control.dart';
import 'android_camera_image.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Viewer-facing name of a monitor lens (`rear` or `front`).
String? cameraName(String? lens) => switch (lens) {
  'rear' => 'Rear camera',
  'front' => 'Front camera',
  _ => null,
};

class LiveVideo extends StatefulWidget {
  const LiveVideo({
    super.key,
    required this.stream,
    this.overlay,
    this.light,
    this.resolution,
    this.cameraKey = '',
    this.zoomEnabled = true,
    this.label,
  });
  final String cameraKey;

  /// Camera name shown in the top-left corner, such as `Rear camera`.
  final String? label;
  final VideoResolutionRequest? resolution;
  final bool zoomEnabled;

  final Future<Map<String, dynamic>> Function(String track, int? level)? light;
  final MediaStream stream;
  final Future<List<Map<String, dynamic>>> Function(String trackId)? overlay;

  @override
  State<LiveVideo> createState() => _LiveVideoState();
}

class _LiveVideoState extends State<LiveVideo> {
  final _renderer = RTCVideoRenderer();
  late final Future<void> _setup;
  Timer? _poll, _expiry;
  List<Map<String, dynamic>> _boxes = [];
  Future<void> _refreshBoxes(String trackId) async {
    final read = widget.overlay;
    if (read == null || !mounted) return;
    final elapsed = Stopwatch()..start();
    try {
      final boxes = await read(trackId);
      if (!mounted) return;
      _expiry?.cancel();
      setState(() => _boxes = elapsed.elapsedMilliseconds > 2000 ? [] : boxes);
      if (_boxes.isNotEmpty) {
        _expiry = Timer(const Duration(milliseconds: 1500), () {
          if (mounted) setState(() => _boxes = []);
        });
      }
    } catch (_) {
      if (mounted && _boxes.isNotEmpty) setState(() => _boxes = []);
    } finally {
      if (mounted)
        _poll = Timer(
          const Duration(milliseconds: 500),
          () => _refreshBoxes(trackId),
        );
    }
  }

  late int _turns =
      int.tryParse(
        ViewerPreferences.getString('${widget.cameraKey}.rotation', '0'),
      ) ??
      0;
  late CameraColor _color = CameraColor.load(widget.cameraKey);
  String get _resolutionKey => '${widget.cameraKey}.resolution';
  Future<void>? _restoring;

  Future<void> _restoreResolution(String track) async {
    final saved = ViewerPreferences.getString(_resolutionKey, 'auto');
    final request = widget.resolution;
    if (saved == 'auto' || request == null) return;
    try {
      final info = await request(track, null, null);
      if (!mounted ||
          !(info['sizes'] as List).contains(saved) ||
          info['selected'] == saved)
        return;
      await request(track, info['cameraId'] as String, saved);
    } catch (error) {
      debugPrint('[viewer] Could not restore resolution: $error');
    }
  }

  @override
  void didUpdateWidget(LiveVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    final track = widget.stream.getVideoTracks().firstOrNull?.id;
    if (_ready &&
        oldWidget.resolution == null &&
        widget.resolution != null &&
        track != null) {
      _restoring = _restoreResolution(track);
    }
  }

  Future<Map<String, dynamic>> _resolutionRequest(
    String? camera,
    String? mode,
  ) async {
    await _restoring;
    if (!mounted) throw StateError('Camera feed has closed');
    final track = widget.stream.getVideoTracks().first.id!;
    final key = _resolutionKey;
    final result = await widget.resolution!(track, camera, mode);
    if (mode != null && result['selected'] == mode)
      ViewerPreferences.put(key, mode);
    return result;
  }

  Future<void> _adjustColor() => showModalBottomSheet<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, refresh) {
        void change(CameraColor value) {
          if (!mounted) return;
          setState(() => _color = value);
          refresh(() {});
          value.save(widget.cameraKey);
        }

        Widget slider(
          String name,
          double value,
          double max,
          ValueChanged<double> update,
        ) => Row(
          children: [
            SizedBox(width: 82, child: Text(name)),
            Expanded(
              child: Slider(
                semanticFormatterCallback: (v) => '${(v * 100).round()}%',
                value: value,
                max: max,
                onChanged: update,
              ),
            ),
            SizedBox(width: 48, child: Text('${(value * 100).round()}%')),
          ],
        );
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.resolution == null
                            ? 'Image color'
                            : 'Video settings',
                      ),
                    ),
                    TextButton(
                      onPressed: () => change(const CameraColor()),
                      child: const Text('Reset color'),
                    ),
                    IconButton(
                      tooltip: 'Close',
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                if (widget.resolution != null)
                  VideoResolutionControl(request: _resolutionRequest),
                slider(
                  'Brightness',
                  _color.gain,
                  4,
                  (v) => change(
                    CameraColor(gain: v, saturation: _color.saturation),
                  ),
                ),
                slider(
                  'Saturation',
                  _color.saturation,
                  2,
                  (v) => change(CameraColor(gain: _color.gain, saturation: v)),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
  bool _lighting = false;
  Future<void> _adjustLight() async {
    final track = widget.stream.getVideoTracks().firstOrNull?.id;
    if (track == null || _lighting) return;
    setState(() => _lighting = true);
    try {
      final light = widget.light!;
      final info = await light(track, null);
      if (!mounted) return;
      final max = info['max'] as int;
      var level = info['level'] as int;
      var confirmed = level;
      String? errorText;
      Future<void>? sending;
      Future<void> sendChanges(BuildContext dialog, StateSetter update) async {
        try {
          while (mounted && level != confirmed) {
            final requested = level;
            try {
              await light(track, requested);
              confirmed = requested;
            } catch (error) {
              if (level != requested) continue;
              level = confirmed;
              errorText = 'Could not change brightness: $error';
              if (dialog.mounted) update(() {});
              break;
            }
          }
        } finally {
          sending = null;
        }
      }

      await showDialog<void>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
            title: Text(
              info['front'] == true ? 'White screen light' : 'Rear flashlight',
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(level == 0 ? 'Off' : 'Brightness $level / $max'),
                Slider(
                  min: 0,
                  max: max.toDouble(),
                  divisions: max,
                  value: level.toDouble(),
                  onChanged: (v) {
                    final next = v.round();
                    if (next == level || !mounted) return;
                    update(() {
                      level = next;
                      errorText = null;
                    });
                    sending ??= sendChanges(context, update);
                  },
                ),
                if (errorText != null) Text(errorText!),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          ),
        ),
      );
      await sending;
    } catch (error) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Camera light unavailable: $error')),
        );
    } finally {
      if (mounted) setState(() => _lighting = false);
    }
  }

  bool _ready = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _setup = _attach();
  }

  Future<void> _attach() async {
    try {
      await _renderer.initialize();
      if (!mounted) return;
      _renderer.onFirstFrameRendered = () {
        debugPrint('[viewer] First camera frame rendered');
      };
      final trackId = widget.stream.getVideoTracks().first.id;
      if (trackId == null || trackId.isEmpty) {
        throw StateError('Missing remote camera track ID');
      }
      await _renderer.setSrcObject(stream: widget.stream, trackId: trackId);
      if (mounted) {
        setState(() => _ready = true);
        _restoring = _restoreResolution(trackId);
        unawaited(_refreshBoxes(trackId));
      }
    } catch (error) {
      debugPrint('[viewer] Could not display video: $error');
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _expiry?.cancel();
    unawaited(_setup.then((_) => _renderer.dispose()));
    super.dispose();
  }

  Widget _picture() => Stack(
    fit: StackFit.expand,
    children: [
      RotatedBox(
        quarterTurns: _turns,
        child: Semantics(
          label: 'Live camera view',
          image: true,
          child: RepaintBoundary(
            child: _color.apply(
              defaultTargetPlatform == TargetPlatform.linux
                  ? LinuxCameraImage(renderer: _renderer)
                  : defaultTargetPlatform == TargetPlatform.android
                  ? AndroidCameraImage(renderer: _renderer)
                  : RTCVideoView(_renderer),
            ),
          ),
        ),
      ),
      if (_boxes.isNotEmpty)
        IgnorePointer(
          child: ValueListenableBuilder(
            valueListenable: _renderer,
            builder: (_, value, __) => FaceBoxes(
              boxes: _boxes,
              aspect: value.aspectRatio,
              turns: _turns,
            ),
          ),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 4 / 3,
      child: ColoredBox(
        color: Colors.black,
        child: _ready
            ? Stack(
                fit: StackFit.expand,
                children: [
                  if (widget.zoomEnabled)
                    CameraZoom(
                      key: ValueKey(widget.cameraKey),
                      cameraKey: widget.cameraKey,
                      child: _picture(),
                    )
                  else
                    _picture(),
                  Positioned(
                    top: 6,
                    left: 6,
                    right: 48,
                    child: IgnorePointer(
                      child: Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        children: [
                          if (widget.label != null)
                            VideoBadge(text: widget.label!, emphasized: true),
                          StreamResolution(renderer: _renderer),
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    right: 4,
                    bottom: 4,
                    child: IconButton.filled(
                      tooltip: widget.resolution == null
                          ? 'Image color'
                          : 'Video settings',
                      icon: const Icon(Icons.tune),
                      onPressed: _adjustColor,
                    ),
                  ),
                  if (widget.light != null)
                    Positioned(
                      left: 52,
                      bottom: 4,
                      child: IconButton.filled(
                        tooltip: 'Camera light',
                        icon: const Icon(Icons.flashlight_on_outlined),
                        onPressed: _lighting ? null : _adjustLight,
                      ),
                    ),
                  Positioned(
                    left: 4,
                    bottom: 4,
                    child: IconButton.filled(
                      tooltip: 'Rotate camera clockwise',
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black54,
                        foregroundColor: Colors.white,
                      ),
                      icon: const Icon(Icons.rotate_right),
                      onPressed: () {
                        setState(() => _turns = (_turns + 1) % 4);
                        ViewerPreferences.put(
                          '${widget.cameraKey}.rotation',
                          '$_turns',
                        );
                      },
                    ),
                  ),
                ],
              )
            : Center(
                child: Text(
                  _failed ? 'Could not display video.' : 'Opening video…',
                  style: const TextStyle(color: Colors.white),
                ),
              ),
      ),
    );
  }
}

class StreamResolution extends StatelessWidget {
  const StreamResolution({super.key, required this.renderer});
  final ValueListenable<RTCVideoValue> renderer;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<RTCVideoValue>(
    valueListenable: renderer,
    builder: (_, frame, _) {
      if (frame.width <= 0 || frame.height <= 0) return const SizedBox.shrink();
      final width = frame.width.toInt(), height = frame.height.toInt();
      return VideoBadge(
        text: '$width × $height',
        semanticsLabel: 'Stream resolution $width by $height pixels',
      );
    },
  );
}

/// Small caption drawn over a live camera picture.
class VideoBadge extends StatelessWidget {
  const VideoBadge({
    super.key,
    required this.text,
    this.semanticsLabel,
    this.emphasized = false,
  });
  final String text;
  final String? semanticsLabel;
  final bool emphasized;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Colors.black87,
      borderRadius: BorderRadius.circular(4),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Text(
        text,
        semanticsLabel: semanticsLabel,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: Colors.white,
          fontSize: 12,
          fontWeight: emphasized ? FontWeight.w600 : null,
        ),
      ),
    ),
  );
}

class FaceBoxes extends StatelessWidget {
  const FaceBoxes({
    super.key,
    required this.boxes,
    required this.aspect,
    this.turns = 0,
  });
  final int turns;
  final List<Map<String, dynamic>> boxes;
  final double aspect;

  @override
  Widget build(BuildContext context) {
    if (!aspect.isFinite || aspect <= 0) return const SizedBox.shrink();
    return Center(
      child: AspectRatio(
        aspectRatio: turns.isOdd ? 1 / aspect : aspect,
        child: LayoutBuilder(
          builder: (_, constraints) {
            final size = constraints.biggest;
            final items = <Widget>[];
            for (final box in boxes) {
              final edges = box['bounds'];
              final sourceAspect = box['aspect'];
              if (sourceAspect is! num ||
                  (sourceAspect / aspect - 1).abs() > .1 ||
                  edges is! List ||
                  edges.length != 4 ||
                  !edges.every((n) => n is num && n.isFinite))
                continue;
              double edge(int i) => (edges[i] as num).clamp(0, 1).toDouble();
              var bounds = Rect.fromLTRB(edge(0), edge(1), edge(2), edge(3));
              for (int i = 0; i < turns % 4; i++) {
                bounds = Rect.fromLTRB(
                  1 - bounds.bottom,
                  bounds.left,
                  1 - bounds.top,
                  bounds.right,
                );
              }
              final rect = Rect.fromLTRB(
                bounds.left * size.width,
                bounds.top * size.height,
                bounds.right * size.width,
                bounds.bottom * size.height,
              );
              if (rect.isEmpty) continue;
              items.add(
                Positioned.fromRect(
                  rect: rect,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: const Color(0xff77dfb0),
                        width: 2,
                      ),
                    ),
                  ),
                ),
              );
              items.add(
                Positioned(
                  left: rect.left,
                  top: rect.top >= 21 ? rect.top - 21 : rect.top,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: size.width - rect.left,
                    ),
                    child: ColoredBox(
                      color: Colors.black87,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 1,
                        ),
                        child: Text(
                          box['name'] as String? ?? 'Unidentified face',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }
            return Stack(fit: StackFit.expand, children: items);
          },
        ),
      ),
    );
  }
}
