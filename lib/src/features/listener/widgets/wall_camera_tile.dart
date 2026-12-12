import 'package:flutter/material.dart';
import 'camera_zoom.dart';
import 'live_video.dart';

String wallEventLabel(Map<String, dynamic> event) {
  final label =
      event['label'] ??
      (event['kind'] == 'face' ? 'Face detected' : 'Sound detected');
  final camera = event['camera'];
  return [
    label,
    event['name'],
    camera is String ? cameraName(camera) ?? camera : null,
  ].whereType<String>().where((s) => s.isNotEmpty).join(' · ');
}

String wallEventTime(Map<String, dynamic> event) {
  final timestamp = event['timestamp'];
  if (timestamp is! int) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(timestamp);
  return [
    time.hour,
    time.minute,
    time.second,
  ].map((n) => n.toString().padLeft(2, '0')).join(':');
}

class WallCameraTile extends StatelessWidget {
  const WallCameraTile({
    super.key,
    this.cameraKey = '',
    required this.cameraName,
    required this.recording,
    required this.busy,
    required this.onHide,
    required this.onRecord,
    required this.video,
  });
  final String cameraKey;
  final String cameraName;
  final bool recording, busy;
  final VoidCallback onHide, onRecord;
  final Widget video;
  @override
  Widget build(BuildContext context) => CameraZoom(
    key: ValueKey(cameraKey),
    cameraKey: cameraKey,
    child: video,
    controls: (toggleZoom) => Material(
      color: Colors.black54,
      borderRadius: BorderRadius.circular(5),
      child: PopupMenuButton<String>(
        tooltip: '$cameraName controls',
        iconSize: 19,
        color: Theme.of(context).colorScheme.surface,
        icon: Icon(
          recording ? Icons.fiber_manual_record : Icons.more_vert,
          color: recording ? Colors.red : Colors.white,
        ),
        onSelected: (value) {
          switch (value) {
            case 'hide':
              onHide();
            case 'record':
              onRecord();
            case 'zoom':
              toggleZoom();
          }
        },
        itemBuilder: (_) => [
          const PopupMenuItem(value: 'zoom', child: Text('Toggle 2× zoom')),
          PopupMenuItem(
            value: 'record',
            enabled: !busy,
            child: Text(
              recording ? 'Stop recording' : 'Record video on monitor',
            ),
          ),
          PopupMenuItem(
            value: 'hide',
            enabled: !recording && !busy,
            child: const Text('Hide camera'),
          ),
        ],
      ),
    ),
  );
}
