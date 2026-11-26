import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

class LiveVideo extends StatefulWidget {
  const LiveVideo({super.key, required this.stream});

  final MediaStream stream;

  @override
  State<LiveVideo> createState() => _LiveVideoState();
}

class _LiveVideoState extends State<LiveVideo> {
  final _renderer = RTCVideoRenderer();
  late final Future<void> _setup;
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
      await _renderer.setSrcObject(stream: widget.stream);
      if (mounted) setState(() => _ready = true);
    } catch (error) {
      debugPrint('[viewer] Could not display video: $error');
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    unawaited(_setup.then((_) => _renderer.dispose()));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 4 / 3,
      child: ColoredBox(
        color: Colors.black,
        child: _ready
            ? Semantics(
                label: 'Live camera view',
                image: true,
                child: RTCVideoView(_renderer),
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
