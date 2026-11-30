import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';

class JournalClip extends StatefulWidget {
  const JournalClip({
    super.key,
    required this.times,
    required this.frame,
    required this.audio,
    required this.enroll,
  });
  final List<int> times;
  final Future<Uint8List> Function(int index) frame;
  final Future<void> Function() audio;
  final void Function(int index, Offset point) enroll;

  @override
  State<JournalClip> createState() => _JournalClipState();
}

class _JournalClipState extends State<JournalClip> {
  final frames = <Uint8List>[];
  int index = 0;
  bool playing = false;
  String? error;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      for (var i = 0; i < widget.times.length; i++) {
        final frame = await widget.frame(i);
        if (!mounted) return;
        setState(() {
          frames.add(frame);
          index = i;
        });
      }
    } catch (_) {
      if (mounted) setState(() => error = 'Could not load all clip frames.');
    }
  }

  Future<void> play() async {
    setState(() {
      playing = true;
      index = 0;
    });
    final sound = widget.audio();
    final clock = Stopwatch()..start();
    for (var i = 1; i < frames.length; i++) {
      final delay =
          widget.times[i] - widget.times.first - clock.elapsedMilliseconds;
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      if (!mounted) return;
      setState(() => index = i);
    }
    await sound;
    if (mounted) setState(() => playing = false);
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (frames.isNotEmpty)
          Flexible(
            child: LayoutBuilder(
              builder: (context, limits) {
                return GestureDetector(
                  onTapDown: playing
                      ? null
                      : (e) {
                          final size = context.size!;
                          widget.enroll(
                            index,
                            Offset(
                              e.localPosition.dx / size.width,
                              e.localPosition.dy / size.height,
                            ),
                          );
                        },
                  child: Image.memory(
                    frames[index],
                    gaplessPlayback: true,
                    fit: BoxFit.fill,
                    width: limits.maxWidth,
                    height: limits.maxHeight.clamp(1, limits.maxWidth * .75),
                  ),
                );
              },
            ),
          ),
        if (frames.length != widget.times.length && error == null)
          const LinearProgressIndicator(),
        if (error != null) Text(error!),
        if (frames.length > 1)
          Slider(
            value: index.toDouble(),
            min: 0,
            max: (frames.length - 1).toDouble(),
            divisions: frames.length - 1,
            onChanged: playing
                ? null
                : (v) => setState(() => index = v.round()),
          ),
        const Text('Tap a face to enroll it.'),
        FilledButton.icon(
          onPressed: playing || frames.length != widget.times.length
              ? null
              : play,
          icon: const Icon(Icons.play_arrow),
          label: const Text('Play clip'),
        ),
      ],
    ),
  );
}
