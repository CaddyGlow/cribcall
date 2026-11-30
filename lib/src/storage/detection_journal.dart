import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'package:path_provider/path_provider.dart';

typedef JournalFrame = ({int timestamp, Uint8List jpeg});

class DetectionJournal {
  DetectionJournal({
    this.directory,
    this.capacity = 1000,
    this.maxMediaBytes = 256 * 1024 * 1024,
  });

  final Directory? directory;
  final int capacity;
  final int maxMediaBytes;
  bool _recovered = false;
  Future<void> _writes = Future.value();

  Future<File> _file() async {
    final dir = directory ?? await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    return File('${dir.path}/detection-journal.json');
  }

  Future<List<Map<String, dynamic>>> _read(File file) async {
    if (!await file.exists()) return [];
    return (jsonDecode(await file.readAsString()) as List)
        .cast<Map<String, dynamic>>();
  }

  Future<List<Map<String, dynamic>>> recent() async {
    await _writes;
    return _read(await _file());
  }

  Future<void> correct(
    String eventId,
    String kind,
    String personId,
    String name, {
    double? x,
    double? y,
  }) {
    final job = _writes.then((_) async {
      final file = await _file();
      final entries = await _read(file);
      final entry = entries.firstWhere((e) => e['id'] == eventId);
      if (kind == 'voice') {
        entry['speakerId'] = personId;
        entry['speakerName'] = name;
        if (entry['kind'] != 'face') {
          entry['personId'] = personId;
          entry['name'] = name;
          entry['label'] = 'Speech';
        }
      } else {
        final faces = (entry['faces'] as List? ?? []).cast<Map>().toList();
        if (x == null || y == null) throw ArgumentError('Select a face');
        double distance(Map f) {
          final dx = (f['x'] as num) - x;
          final dy = (f['y'] as num) - y;
          return dx * dx + dy * dy;
        }

        faces.sort((a, b) => distance(a).compareTo(distance(b)));
        final face = faces.isNotEmpty && distance(faces.first) < .025
            ? faces.first
            : <String, dynamic>{'x': x, 'y': y};
        if (!faces.contains(face)) faces.add(face);
        face['personId'] = personId;
        face['name'] = name;
        entry['faces'] = faces;
        if (entry['kind'] == 'face')
          entry['name'] = faces.map((f) => f['name']).join(', ');
      }
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(jsonEncode(entries), flush: true);
      await tmp.rename(file.path);
    });
    _writes = job.catchError((Object _) {});
    return job;
  }

  Future<Uint8List> audio(String id) async {
    final entries = await recent();
    if (!entries.any((e) => e['audioId'] == id))
      throw StateError('Excerpt unavailable');
    final file = await _file();
    return File('${file.parent.path}/excerpt-$id.pcm').readAsBytes();
  }

  Future<Uint8List> frame(String id, int index) async {
    final entries = await recent();
    final e = entries.firstWhere((e) => e['clipId'] == id);
    if (index < 0 || index >= (e['frames'] as List).length)
      throw RangeError.index(index, e['frames']);
    return File(
      '${(await _file()).parent.path}/clip-$id/$index.jpg',
    ).readAsBytes();
  }

  Future<void> recordNoise(
    int timestamp,
    int peak, {
    Uint8List? audio,
    Future<Map<String, dynamic>> Function()? classify,
    String kind = 'noise',
    String? camera,
    List<JournalFrame> frames = const [],
  }) {
    final write = _writes.then((_) async {
      final file = await _file();
      final entries = await _read(file);
      if (!_recovered) {
        final live = {
          for (final e in entries) ...[
            if (e['clipId'] != null) 'clip-${e['clipId']}',
            if (e['audioId'] != null) 'excerpt-${e['audioId']}.pcm',
          ],
        };
        final generated = RegExp(
          r'^(clip-[0-9a-f-]{36}|excerpt-[0-9a-f-]{36}\.pcm)$',
        );
        await for (final item in file.parent.list(followLinks: false)) {
          final name = item.uri.pathSegments.where((s) => s.isNotEmpty).last;
          if (generated.hasMatch(name) && !live.contains(name))
            await item.delete(recursive: item is Directory);
        }
        _recovered = true;
      }
      String? id;
      if (audio != null && audio.isNotEmpty) {
        id = const Uuid().v4();
        await File(
          '${file.parent.path}/excerpt-$id.pcm',
        ).writeAsBytes(audio, flush: true);
      }
      String? clip;
      if (frames.isNotEmpty) {
        clip = const Uuid().v4();
        final dir = await Directory('${file.parent.path}/clip-$clip').create();
        for (var i = 0; i < frames.length; i++) {
          await File('${dir.path}/$i.jpg').writeAsBytes(frames[i].jpeg);
        }
      }
      entries.insert(0, {
        'id': const Uuid().v4(),
        'mediaBytes':
            (audio?.length ?? 0) +
            frames.fold<int>(0, (sum, frame) => sum + frame.jpeg.length),
        if (clip != null) 'clipId': clip,
        if (clip != null) 'frames': frames.map((f) => f.timestamp).toList(),
        if (camera != null) 'camera': camera,
        'timestamp': timestamp,
        'kind': kind,
        if (classify != null) ...await classify(),
        'peak': peak,
        if (id != null) 'audioId': id,
      });
      int kept = 0, bytes = 0;
      for (final entry in entries.take(capacity)) {
        bytes += (entry['mediaBytes'] as int?) ?? 0;
        if (bytes > maxMediaBytes) break;
        kept++;
      }
      final pending = File('${file.path}.tmp');
      await pending.writeAsString(
        jsonEncode(entries.take(kept).toList()),
        flush: true,
      );
      await pending.rename(file.path);
      for (final entry in entries.skip(kept)) {
        final expiredClip = entry['clipId'];
        if (expiredClip != null) {
          final dir = Directory('${file.parent.path}/clip-$expiredClip');
          if (await dir.exists()) await dir.delete(recursive: true);
        }
        final expired = entry['audioId'];
        if (expired != null) {
          final excerpt = File('${file.parent.path}/excerpt-$expired.pcm');
          if (await excerpt.exists()) await excerpt.delete();
        }
      }
    });
    _writes = write.catchError((Object _) {});
    return write;
  }
}
