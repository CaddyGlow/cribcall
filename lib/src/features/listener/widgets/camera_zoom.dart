import 'package:flutter/material.dart';

import '../../../storage/viewer_preferences.dart';

class CameraZoom extends StatefulWidget {
  const CameraZoom({
    super.key,
    required this.cameraKey,
    required this.child,
    this.controls,
  });

  final String cameraKey;
  final Widget child;
  final Widget Function(VoidCallback toggleZoom)? controls;

  static bool isMagnified(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ZoomState>()?.magnified ??
      false;

  @override
  State<CameraZoom> createState() => _CameraZoomState();
}

class _CameraZoomState extends State<CameraZoom> {
  final transform = TransformationController();
  Size viewport = Size.zero;
  String get zoomKey => '${widget.cameraKey}.zoom';
  void saveZoom() {
    if (viewport.isEmpty) return;
    final matrix = transform.value;
    ViewerPreferences.put(
      zoomKey,
      [
        matrix.getMaxScaleOnAxis(),
        matrix.storage[12] / viewport.width,
        matrix.storage[13] / viewport.height,
      ].join(','),
    );
  }

  void restoreZoom(Size size) {
    if (size == viewport || size.isEmpty) return;
    viewport = size;
    final values = ViewerPreferences.getString(
      zoomKey,
      '1,0,0',
    ).split(',').map(double.tryParse).toList();
    if (values.length != 3 || values.any((v) => v == null || !v.isFinite)) {
      return;
    }
    final scale = values[0]!.clamp(1.0, 6.0);
    transform.value = Matrix4.identity()
      ..translateByDouble(
        values[1]!.clamp(1 - scale, 0) * size.width,
        values[2]!.clamp(1 - scale, 0) * size.height,
        0,
        1,
      )
      ..scaleByDouble(scale, scale, scale, 1);
  }

  @override
  void dispose() {
    transform.dispose();
    super.dispose();
  }

  void zoom(Size size) {
    final scale = transform.value.getMaxScaleOnAxis() < 1.9 ? 2.0 : 1.0;
    transform.value = Matrix4.identity()
      ..translateByDouble(
        size.width * (1 - scale) / 2,
        size.height * (1 - scale) / 2,
        0,
        1,
      )
      ..scaleByDouble(scale, scale, scale, 1);
    saveZoom();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      restoreZoom(bounds.biggest);
      return Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            onDoubleTap: () => zoom(bounds.biggest),
            child: InteractiveViewer(
              transformationController: transform,
              onInteractionEnd: (_) => saveZoom(),
              minScale: 1,
              maxScale: 6,
              child: ValueListenableBuilder<Matrix4>(
                valueListenable: transform,
                child: widget.child,
                builder: (_, matrix, child) => _ZoomState(
                  magnified: matrix.getMaxScaleOnAxis() > 1.01,
                  child: child!,
                ),
              ),
            ),
          ),
          Positioned(
            top: 2,
            right: 2,
            child:
                widget.controls?.call(() => zoom(bounds.biggest)) ??
                IconButton.filled(
                  tooltip: 'Toggle 2× zoom',
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black54,
                    foregroundColor: Colors.white,
                  ),
                  icon: const Icon(Icons.zoom_in),
                  onPressed: () => zoom(bounds.biggest),
                ),
          ),
        ],
      );
    },
  );
}

class _ZoomState extends InheritedWidget {
  const _ZoomState({required this.magnified, required super.child});
  final bool magnified;

  @override
  bool updateShouldNotify(_ZoomState oldWidget) =>
      oldWidget.magnified != magnified;
}
