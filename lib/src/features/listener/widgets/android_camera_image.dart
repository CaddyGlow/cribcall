import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'camera_zoom.dart';

class AndroidCameraImage extends StatelessWidget {
  const AndroidCameraImage({super.key, required this.renderer});
  final RTCVideoRenderer renderer;

  @override
  Widget build(BuildContext context) {
    final zoomed = CameraZoom.isMagnified(context);
    final texture = RTCVideoView(
      renderer,
      filterQuality: zoomed ? ui.FilterQuality.high : ui.FilterQuality.low,
    );
    return zoomed && ui.ImageFilter.isShaderFilterSupported
        ? _SharpenedVideo(child: texture)
        : texture;
  }
}

class _SharpenedVideo extends StatefulWidget {
  const _SharpenedVideo({required this.child});
  final Widget child;

  @override
  State<_SharpenedVideo> createState() => _SharpenedVideoState();
}

class _SharpenedVideoState extends State<_SharpenedVideo> {
  static final _program = ui.FragmentProgram.fromAsset(
    'shaders/camera_sharpen.frag',
  );
  ui.FragmentShader? _shader;
  ui.ImageFilter? _filter;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final program = await _program;
      if (!mounted) return;
      final shader = _shader = program.fragmentShader();
      setState(() => _filter = ui.ImageFilter.shader(shader));
      debugPrint('[viewer] Zoom sharpening active');
    } catch (error) {
      debugPrint('[viewer] Zoom sharpening unavailable: $error');
    }
  }

  @override
  void dispose() {
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final filter = _filter;
    return filter == null
        ? widget.child
        : ImageFiltered(imageFilter: filter, child: widget.child);
  }
}
