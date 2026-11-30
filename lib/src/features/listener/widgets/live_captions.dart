import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../../sound/stereo_pcm.dart';

class LiveCaptions extends StatefulWidget {
  const LiveCaptions({super.key, required this.packets});

  final Stream<Uint8List> packets;

  @override
  State<LiveCaptions> createState() => _LiveCaptionsState();
}

class _LiveCaptionsState extends State<LiveCaptions>
    with WidgetsBindingObserver {
  static const _channel = MethodChannel('cribcall/live_captions');
  // At 16 kHz S16LE, one batch is 200 ms. Bound latency if decoding falls behind.
  static const _batchBytes = 6400;
  final _pending = BytesBuilder(copy: false);
  StreamSubscription<Uint8List>? _input;
  Timer? _expiry;
  String? _session;
  bool _decoding = false;
  bool _received = false;
  bool _failed = false;
  String _words = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_session != null &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached)) {
      setState(_stop);
    }
  }

  Future<void> _start() async {
    final session = const Uuid().v4();
    setState(() {
      _failed = false;
      _session = session;
    });
    try {
      await _channel.invokeMethod<void>('start', {'session': session});
      if (_session != session) return;
      setState(() {
        _input = widget.packets.listen((packet) {
          final mono = StereoPcm.toMono(packet);
          if (mono == null) return;
          if (!_received) setState(() => _received = true);
          if (_pending.length + mono.length > 5 * _batchBytes) _pending.clear();
          _pending.add(mono);
          if (!_decoding && _pending.length >= _batchBytes) {
            unawaited(_decode(session));
          }
        }, onError: (Object _) => _fail(session));
      });
    } on Exception {
      _fail(session);
    }
  }

  Future<void> _decode(String session) async {
    _decoding = true;
    try {
      while (_session == session && _pending.length >= _batchBytes) {
        final result = await _channel.invokeMapMethod<String, dynamic>(
          'audio',
          {'session': session, 'pcm': _pending.takeBytes()},
        );
        if (_session != session) return;
        final words = (result?['text'] as String?)?.trim() ?? '';
        if (words.isEmpty) continue;
        final parts = words.split(' ');
        final visible = parts
            .skip(parts.length > 18 ? parts.length - 18 : 0)
            .join(' ');
        if (visible != _words) setState(() => _words = visible);
        _expiry?.cancel();
        _expiry = Timer(
          const Duration(seconds: 6),
          () => setState(() => _words = ''),
        );
      }
    } on Exception {
      _fail(session);
    } finally {
      if (_session == session) _decoding = false;
    }
  }

  void _fail(String session) {
    if (_session != session) return;
    setState(() {
      _stop();
      _failed = true;
    });
  }

  void _stop() {
    final session = _session;
    _session = null;
    _input?.cancel();
    _input = null;
    _expiry?.cancel();
    _pending.clear();
    _words = '';
    _received = false;
    _decoding = false;
    if (session != null) unawaited(_release(session));
  }

  Future<void> _release(String session) async {
    try {
      await _channel.invokeMethod<void>('stop', {'session': session});
    } on Exception {
      // The native worker also releases the model when the activity closes.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _session != null;
    final status = _failed
        ? 'French captions unavailable. Tap to retry.'
        : _input == null
        ? 'Loading French captions…'
        : _received
        ? 'Listening for French speech…'
        : 'Waiting for monitor audio…';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: FilterChip(
            avatar: const Icon(Icons.closed_caption_outlined, size: 18),
            label: const Text('French captions'),
            selected: enabled,
            onSelected: (on) => on ? unawaited(_start()) : setState(_stop),
          ),
        ),
        if (enabled || _failed)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(
              _words.isEmpty ? status : _words,
              style: _words.isEmpty
                  ? Theme.of(context).textTheme.bodySmall
                  : Theme.of(context).textTheme.titleMedium,
            ),
          ),
      ],
    );
  }
}
