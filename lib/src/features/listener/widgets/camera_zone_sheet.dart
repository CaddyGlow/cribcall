import 'dart:typed_data';
import '../../../storage/detection_zones.dart';
import 'package:flutter/material.dart';

typedef ReadZone =
    Future<({Rect? rect, String? personId, bool enabled})> Function(
      String camera,
    );
typedef SaveZone =
    Future<void> Function(String camera, Rect? zone, String? personId);

class CameraZoneSheet extends StatefulWidget {
  const CameraZoneSheet({
    super.key,
    required this.read,
    required this.save,
    required this.preview,
    required this.people,
    required this.soundRules,
    required this.disable,
  });
  final Future<List<Map<String, dynamic>>> Function() people;
  final Future<Set<String>> Function([Set<String>? selected]) soundRules;
  final ReadZone read;
  final SaveZone save;
  final Future<Uint8List> Function(String) preview;
  final Future<void> Function(String) disable;

  @override
  State<CameraZoneSheet> createState() => _CameraZoneSheetState();
}

class _CameraZoneSheetState extends State<CameraZoneSheet> {
  String camera = 'rear';
  Rect? zone;
  Offset? start;
  Uint8List? image;
  bool busy = true;
  bool loaded = false;
  String? error;
  bool enabled = false;
  List<Map<String, dynamic>> profiles = [];
  String? personId;
  Set<String> sounds = {};

  @override
  void initState() {
    super.initState();
    load(camera);
  }

  Future<void> load(String selected) async {
    setState(() {
      busy = true;
      loaded = false;
      camera = selected;
      zone = null;
      image = null;
      error = null;
    });
    try {
      final result = await widget.read(selected);
      profiles = await widget.people();
      sounds = await widget.soundRules();
      try {
        image = await widget.preview(selected);
      } catch (_) {
        image = null;
      }
      if (mounted)
        setState(() {
          zone = result.rect;
          enabled = result.enabled;
          personId = profiles.any((p) => p['id'] == result.personId)
              ? result.personId
              : null;
          loaded = true;
        });
    } catch (_) {
      if (mounted) setState(() => error = 'Could not load the camera zone.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> save({bool disable = false}) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (disable) {
        await widget.disable(camera);
      } else {
        await widget.save(camera, zone, personId);
      }
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted)
        setState(() {
          busy = false;
          error = 'Could not save the camera zone.';
        });
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'rear', label: Text('Rear camera')),
              ButtonSegment(value: 'front', label: Text('Front camera')),
            ],
            selected: {camera},
            onSelectionChanged: busy ? null : (values) => load(values.single),
          ),
          if (busy) const LinearProgressIndicator(),
          if (loaded) ...[
            Text(enabled ? 'Detection enabled' : 'Detection disabled'),
            DropdownButton<String>(
              isExpanded: true,
              value: personId ?? '',
              items: [
                const DropdownMenuItem(value: '', child: Text('Any face')),
                for (final p in profiles.where((p) => (p['face'] as int) > 0))
                  DropdownMenuItem(
                    value: p['id'] as String,
                    child: Text(p['name'] as String),
                  ),
              ],
              onChanged: busy
                  ? null
                  : (v) => setState(() => personId = v == '' ? null : v),
            ),
            const Text('Drag across the frame to set the detection area.'),
            AspectRatio(
              aspectRatio: 4 / 3,
              child: LayoutBuilder(
                builder: (_, limits) {
                  final size = limits.biggest;
                  Offset normalize(Offset p) => Offset(
                    (p.dx / size.width).clamp(0, 1),
                    (p.dy / size.height).clamp(0, 1),
                  );
                  final bounds = zone ?? const Rect.fromLTWH(0, 0, 1, 1);
                  return GestureDetector(
                    onPanDown: busy
                        ? null
                        : (event) => start = normalize(event.localPosition),
                    onPanUpdate: busy
                        ? null
                        : (event) {
                            if (start == null) return;
                            final next = Rect.fromPoints(
                              start!,
                              normalize(event.localPosition),
                            );
                            if (!next.isEmpty) setState(() => zone = next);
                          },
                    child: ColoredBox(
                      color: Colors.black87,
                      child: Stack(
                        children: [
                          if (image != null)
                            Positioned.fill(
                              child: Image.memory(image!, fit: BoxFit.fill),
                            ),
                          Positioned.fromRect(
                            rect: Rect.fromLTRB(
                              bounds.left * size.width,
                              bounds.top * size.height,
                              bounds.right * size.width,
                              bounds.bottom * size.height,
                            ),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color: Colors.lightBlueAccent,
                                  width: 2,
                                ),
                                color: Colors.white12,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            Wrap(
              children: [
                TextButton(
                  onPressed: busy ? null : () => setState(() => zone = null),
                  child: const Text('Whole frame'),
                ),
                TextButton(
                  onPressed: busy ? null : () => save(disable: true),
                  child: const Text('Disable camera detection'),
                ),
                FilledButton(
                  onPressed: busy ? null : () => save(),
                  child: const Text('Monitor this zone'),
                ),
              ],
            ),
          ],
          if (loaded)
            ExpansionTile(
              title: const Text('Sound alerts'),
              children: [
                for (final label in DetectionZones.sounds)
                  CheckboxListTile(
                    title: Text(label),
                    value: sounds.contains(label),
                    onChanged: busy
                        ? null
                        : (on) async {
                            final next = {...sounds};
                            if (on == true) {
                              next.add(label);
                            } else {
                              next.remove(label);
                            }
                            setState(() => busy = true);
                            try {
                              final saved = await widget.soundRules(next);
                              if (mounted) setState(() => sounds = saved);
                            } catch (_) {
                              if (mounted)
                                setState(
                                  () => error = 'Could not save sound alerts.',
                                );
                            } finally {
                              if (mounted) setState(() => busy = false);
                            }
                          },
                  ),
              ],
            ),
          if (error != null) Text(error!),
          if (!loaded && !busy)
            TextButton(
              onPressed: () => load(camera),
              child: const Text('Retry'),
            ),
        ],
      ),
    ),
  );
}
