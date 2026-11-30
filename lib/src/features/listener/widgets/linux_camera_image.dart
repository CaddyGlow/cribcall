import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

class LinuxCameraImage extends StatefulWidget {
  const LinuxCameraImage({super.key, required this.renderer});
  final RTCVideoRenderer renderer;
  @override
  State<LinuxCameraImage> createState() => _LinuxCameraImageState();
}

class _LinuxCameraImageState extends State<LinuxCameraImage> {
  static const _pixels = MethodChannel('cribcall/video_pixels');
  Timer? timer;
  ui.Image? image;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(readFrame());
  }

  Future<void> readFrame() async {
    try {
      final frame = await _pixels.invokeMapMethod<String, dynamic>(
        'read',
        widget.renderer.textureId,
      );
      if (!mounted || frame == null || frame['pixels'] == null) return;
      final decoded = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        frame['pixels'] as Uint8List,
        frame['width'] as int,
        frame['height'] as int,
        ui.PixelFormat.rgba8888,
        decoded.complete,
      );
      final next = await decoded.future;
      if (!mounted) {
        next.dispose();
        return;
      }
      final previous = image;
      if (previous == null)
        debugPrint(
          '[viewer] Linux camera image decoded: ${next.width}x${next.height}',
        );
      setState(() => image = next);
      WidgetsBinding.instance.addPostFrameCallback((_) => previous?.dispose());
    } catch (e) {
      if (mounted) setState(() => failed = true);
      debugPrint('[viewer] Could not read Linux camera pixels: $e');
    } finally {
      if (mounted && !failed)
        timer = Timer(const Duration(milliseconds: 60), readFrame);
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (failed)
      return const Center(
        child: Text(
          'Could not display video.',
          style: TextStyle(color: Colors.white),
        ),
      );
    final frame = image;
    if (frame == null) return const SizedBox.expand();
    // libwebrtc converts the oriented picture into its fixed-size RGBA buffer.
    // Restore its display aspect just as RTCVideoView does for this texture.
    return ValueListenableBuilder(
      valueListenable: widget.renderer,
      builder: (_, value, __) => Center(
        child: AspectRatio(
          aspectRatio: value.aspectRatio,
          child: RawImage(
            image: frame,
            fit: BoxFit.fill,
            filterQuality: FilterQuality.low,
          ),
        ),
      ),
    );
  }
}
