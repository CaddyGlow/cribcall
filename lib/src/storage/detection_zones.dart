import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:path_provider/path_provider.dart';

Rect? decodeZone(Object? value) {
  if (value == null) return null;
  if (value is! List ||
      value.length != 4 ||
      !value.every((v) => v is num && v.isFinite && v >= 0 && v <= 1)) {
    throw const FormatException('Invalid camera zone coordinates');
  }
  final edges = value.cast<num>().map((v) => v.toDouble()).toList();
  final rect = Rect.fromLTRB(edges[0], edges[1], edges[2], edges[3]);
  if (rect.isEmpty) throw const FormatException('Empty camera zone');
  return rect;
}

List<double>? encodeZone(Rect? rect) =>
    rect == null ? null : [rect.left, rect.top, rect.right, rect.bottom];

class DetectionZones {
  DetectionZones({this.directory});
  final Directory? directory;
  Future<void> _writes = Future.value();

  static const sounds = {
    'Baby crying',
    'Doorbell',
    'Door sound',
    'Knocking',
    'Speech',
    'Other sounds',
  };

  Future<File> _soundsFile() async {
    final dir = directory ?? await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    return File('${dir.path}/sound-detections.json');
  }

  Future<Set<String>> enabledSounds() async {
    await _writes;
    final file = await _soundsFile();
    if (!await file.exists()) return {...sounds};
    return (jsonDecode(await file.readAsString()) as List)
        .cast<String>()
        .toSet();
  }

  Future<void> setSounds(Set<String> selected) {
    final update = _writes.then((_) async {
      if (!sounds.containsAll(selected))
        throw ArgumentError('Unknown sound rule');
      final file = await _soundsFile();
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(jsonEncode(selected.toList()), flush: true);
      await tmp.rename(file.path);
    });
    _writes = update.catchError((Object _) {});
    return update;
  }

  Future<File> _file(String camera) async {
    if (camera != 'front' && camera != 'rear')
      throw ArgumentError('Unknown camera');
    final dir = directory ?? await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    return File('${dir.path}/zone-$camera.json');
  }

  Future<bool> enabled(String camera) async {
    await _writes;
    return (await _file(camera)).exists();
  }

  Future<void> disable(String camera) {
    final update = _writes.then((_) async {
      final file = await _file(camera);
      if (await file.exists()) await file.delete();
    });
    _writes = update.catchError((Object _) {});
    return update;
  }

  Future<({Rect? rect, String? personId, bool enabled})> rule(
    String camera,
  ) async {
    await _writes;
    final file = await _file(camera);
    if (!await file.exists())
      return (rect: null, personId: null, enabled: false);
    final json = jsonDecode(await file.readAsString());
    if (json is Map)
      return (
        rect: decodeZone(json['edges']),
        personId: json['personId'] as String?,
        enabled: true,
      );
    return (rect: decodeZone(json), personId: null, enabled: true);
  }

  Future<Rect?> get(String camera) async => (await rule(camera)).rect;

  Future<void> set(String camera, Rect? zone, {String? personId}) {
    final write = _writes.then((_) async {
      final edges = encodeZone(zone);
      decodeZone(edges);
      final file = await _file(camera);
      final pending = File('${file.path}.tmp');
      await pending.writeAsString(
        jsonEncode({'edges': edges, 'personId': personId}),
        flush: true,
      );
      await pending.rename(file.path);
    });
    _writes = write.catchError((Object _) {});
    return write;
  }
}
