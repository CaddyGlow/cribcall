import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'audio_playback.dart';
import 'stereo_pcm.dart';

/// One independently stoppable output in the platform audio mixer.
class RoomAudioOutput {
  RoomAudioOutput({required this.onFailure, AudioPlaybackService? player})
    : _player = player ?? AudioPlaybackService(outputId: const Uuid().v4());

  final AudioPlaybackService _player;
  final void Function() onFailure;
  final _packets = Queue<Uint8List>();
  bool _writing = false;
  bool _closed = false;

  void setVolume(double gain) => unawaited(_player.setVolume(gain));

  void add(Uint8List packet) {
    if (_closed || packet.isEmpty) return;
    final stereo = StereoPcm.matches(packet);
    if (!stereo && packet.length.isOdd) return;
    if (_packets.length >= 12) _packets.removeFirst();
    _packets.add(
      stereo ? StereoPcm.payload(packet) : StereoPcm.dualMono(packet),
    );
    if (!_writing) unawaited(_write());
  }

  Future<void> _write() async {
    _writing = true;
    try {
      if (!_player.isRunning && !await _player.start()) {
        if (!_closed) onFailure();
        close();
        return;
      }
      while (!_closed && _packets.isNotEmpty) {
        await _player.write(_packets.removeFirst());
      }
    } on Exception {
      if (!_closed) onFailure();
      close();
    } finally {
      _writing = false;
      if (_closed) await _player.stop();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _packets.clear();
    if (!_writing) unawaited(_player.stop());
  }
}
