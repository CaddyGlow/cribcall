import 'package:flutter/material.dart';

typedef VideoResolutionRequest =
    Future<Map<String, dynamic>> Function(
      String track,
      String? camera,
      String? mode,
    );

class VideoResolutionControl extends StatefulWidget {
  const VideoResolutionControl({super.key, required this.request});
  final Future<Map<String, dynamic>> Function(String? camera, String? mode)
  request;

  @override
  State<VideoResolutionControl> createState() => _VideoResolutionControlState();
}

class _VideoResolutionControlState extends State<VideoResolutionControl> {
  List<String> _sizes = [];
  String? _camera;
  String _selected = 'auto';
  String? _error;
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    _load(null);
  }

  Future<void> _load(String? mode) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final info = await widget.request(_camera, mode);
      final sizes = List<String>.from(info['sizes'] as List);
      final selected = info['selected'] as String;
      if (!mounted) return;
      setState(() {
        _camera = info['cameraId'] as String;
        _sizes = sizes;
        _selected = selected;
      });
    } catch (error) {
      if (mounted)
        setState(
          () => _error =
              'Could not ${mode == null ? 'load' : 'apply'} the resolution. ${error.toString().replaceFirst("Bad state: ", "")}',
        );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Row(
        children: [
          const Expanded(child: Text('Stream resolution')),
          if (_busy)
            const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          if (_camera != null)
            DropdownButton<String>(
              value: _selected,
              menuMaxHeight: 360,
              items: [
                const DropdownMenuItem(value: 'auto', child: Text('Auto')),
                for (final size in _sizes)
                  DropdownMenuItem(
                    value: size,
                    child: Text(size.replaceAll('x', ' × ')),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) _load(value);
                    },
            ),
        ],
      ),
      if (_error != null)
        Row(
          children: [
            Expanded(
              child: Text(
                _error!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            TextButton(
              onPressed: _busy ? null : () => _load(null),
              child: const Text('Retry'),
            ),
          ],
        ),
      if (_camera != null)
        Text(
          _selected == 'auto'
              ? 'Adjusts to the connection.'
              : 'Keeps this size. Frame rate can drop on a slow connection.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
    ],
  );
}
