import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

class PeopleRepository {
  PeopleRepository({this.directory});
  static final shared = PeopleRepository();
  final Directory? directory;
  Future<void> _writes = Future.value();

  Future<Directory> _root() async {
    final base = directory ?? await getApplicationSupportDirectory();
    return Directory('${base.path}/people').create(recursive: true);
  }

  Future<List<Map<String, dynamic>>> _load(Directory root) async {
    final file = File('${root.path}/profiles.json');
    return await file.exists()
        ? (jsonDecode(await file.readAsString()) as List)
              .cast<Map<String, dynamic>>()
        : [];
  }

  Future<List<Map<String, dynamic>>> profiles() async {
    await _writes;
    return (await _load(await _root()))
        .where((p) => p['mergedInto'] == null)
        .map((p) => Map<String, dynamic>.of(p)..remove('vectors'))
        .toList();
  }

  /// Resolve a saved person filter even when its profile was merged on another monitor.
  Future<String> resolvePersonId(String id) async {
    await _writes;
    final profiles = await _load(await _root());
    return _resolveId(id, {for (final p in profiles) p['id'] as String: p});
  }

  static String _resolveId(
    String id,
    Map<String, Map<String, dynamic>> profiles,
  ) {
    var current = id;
    final seen = <String>{};
    while (seen.add(current)) {
      final next = profiles[current]?['mergedInto'];
      if (next is! String) return current;
      current = next;
    }
    return id;
  }

  /// Join recorded sightings to current identities when serving the journal.
  /// Stored snapshots remain available for unknown or unavailable profiles.
  Future<void> resolveJournalPeople(List<Map<String, dynamic>> entries) async {
    if (entries.isEmpty) return;
    await _writes;
    final profiles = {
      for (final p in await _load(await _root())) p['id'] as String: p,
    };
    void resolve(Map row, String idKey, String nameKey) {
      final id = row[idKey];
      if (id is! String) return;
      final canonical = _resolveId(id, profiles);
      final profile = profiles[canonical];
      if (profile == null || profile['mergedInto'] != null) return;
      row[idKey] = canonical;
      row[nameKey] = profile['name'];
    }

    for (final entry in entries) {
      resolve(entry, 'personId', 'name');
      resolve(entry, 'speakerId', 'speakerName');
      final faces = (entry['faces'] as List? ?? []).whereType<Map>();
      for (final face in faces) {
        resolve(face, 'personId', 'name');
      }
      if (faces.isNotEmpty && entry['kind'] == 'face') {
        entry['name'] = faces
            .map((face) => face['name'])
            .whereType<String>()
            .join(', ');
      }
    }
  }

  static final _autoName = RegExp(r'^(Face|Voice) [0-9]+$');

  Future<T> _edit<T>(
    Future<T> Function(Directory, List<Map<String, dynamic>>) edit,
  ) {
    final result = _writes.then((_) async {
      final root = await _root();
      final list = await _load(root);
      final result = await edit(root, list);
      final pending = File('${root.path}/profiles.tmp');
      await pending.writeAsString(jsonEncode(list), flush: true);
      await pending.rename('${root.path}/profiles.json');
      return result;
    });
    _writes = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> rename(String id, String name) => _edit((root, list) async {
    if (name.trim().isEmpty || name.length > 80)
      throw ArgumentError('Invalid name');
    final profile = list.firstWhere(
      (p) => p['id'] == id && p['mergedInto'] == null,
    );
    profile['name'] = name.trim();
    profile['version'] = (profile['version'] as int? ?? 0) + 1;
  });

  Future<void> merge(String source, String target) => _edit((root, list) async {
    if (source == target) throw ArgumentError('Select different profiles');
    final from = list.firstWhere(
      (p) => p['id'] == source && p['mergedInto'] == null,
    );
    final to = list.firstWhere(
      (p) => p['id'] == target && p['mergedInto'] == null,
    );
    if (_autoName.hasMatch(to['name'] as String) &&
        !_autoName.hasMatch(from['name'] as String)) {
      to['name'] = from['name'];
      to['version'] = (to['version'] as int? ?? 0) + 1;
    }
    for (final kind in ['face', 'voice']) {
      to[kind] = (to[kind] as int) + (from[kind] as int);
    }
    final vectors = (to['vectors'] as List? ?? []).toList();
    vectors.addAll(from['vectors'] as List? ?? []);
    to['vectors'] = vectors;
    from['mergedInto'] = target;
    from['version'] = (from['version'] as int? ?? 0) + 1;
    from.remove('vectors');
  });

  Future<String> enroll({
    String? personId,
    required String name,
    required String kind,
    required Uint8List data,
    List<double>? vector,
  }) => _edit((root, list) async {
    if (!['voice', 'face'].contains(kind) || data.isEmpty)
      throw ArgumentError('Missing sample');
    if (personId == null && (name.trim().isEmpty || name.length > 80))
      throw ArgumentError('Invalid name');
    final profile = personId == null
        ? _create(list, name.trim())
        : list.firstWhere(
            (p) => p['id'] == personId && p['mergedInto'] == null,
          );
    await _saveSample(root, profile, kind, data, vector);
    return profile['id'] as String;
  });

  static Map<String, dynamic> _create(
    List<Map<String, dynamic>> list,
    String name,
  ) {
    final profile = <String, dynamic>{
      'id': const Uuid().v4(),
      'name': name,
      'face': 0,
      'voice': 0,
    };
    list.add(profile);
    return profile;
  }

  static Future<void> _saveSample(
    Directory root,
    Map<String, dynamic> profile,
    String kind,
    Uint8List data,
    List<double>? vector,
  ) async {
    final dir = await Directory(
      '${root.path}/${profile['id']}',
    ).create(recursive: true);
    await File(
      '${dir.path}/$kind-${const Uuid().v4()}.${kind == 'face' ? 'jpg' : 'pcm'}',
    ).writeAsBytes(data, flush: true);
    profile[kind] = (profile[kind] as int) + 1;
    if (vector != null)
      (profile.putIfAbsent('vectors', () => []) as List).add({
        'kind': kind,
        'values': vector,
      });
  }

  /// Only recognition templates and profile metadata cross the paired channel.
  /// Keys stay stable when the same data returns by a different viewer.
  Future<Map<String, Map<String, dynamic>>> recognitionRecords() async {
    await _writes;
    final records = <String, Map<String, dynamic>>{};
    for (final p in await _load(await _root())) {
      final id = p['id'] as String;
      records['$id/0'] = {
        'id': id,
        'name': p['name'],
        'version': p['version'] ?? 0,
        if (p['mergedInto'] != null) 'mergedInto': p['mergedInto'],
      };
      for (final v in p['vectors'] as List? ?? []) {
        final key = _vectorKey(v['kind'] as String, v['values'] as List);
        records['$id/1/$key'] = {
          'id': id,
          'kind': v['kind'],
          'values': v['values'],
        };
      }
    }
    return records;
  }

  static String _vectorKey(String kind, List values) =>
      sha256.convert(utf8.encode(jsonEncode([kind, values]))).toString();

  Future<void> importRecognition(List<Map<String, dynamic>> records) => _edit((
    _,
    list,
  ) async {
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    );
    for (final incoming in records) {
      final id = incoming['id'] as String;
      if (!uuid.hasMatch(id)) throw const FormatException('Invalid profile ID');
      var profile = list.where((p) => p['id'] == id).firstOrNull;
      if (incoming.containsKey('name')) {
        final name = incoming['name'] as String;
        final version = incoming['version'] as int;
        final target = incoming['mergedInto'] as String?;
        if (name.trim().isEmpty ||
            name.length > 80 ||
            version < 0 ||
            (target != null && (!uuid.hasMatch(target) || id == target))) {
          throw const FormatException('Invalid profile metadata');
        }
        if (profile == null) {
          profile = {'id': id, 'face': 0, 'voice': 0};
          list.add(profile);
        } else {
          final localVersion = profile['version'] as int? ?? 0;
          final localTarget = profile['mergedInto'] as String?;
          // A merge survives a concurrent rename. Ties converge independent of arrival order.
          if (localTarget != null && target == null) continue;
          if ((localTarget == null) == (target == null) &&
              (localVersion > version ||
                  (localVersion == version &&
                      '${localTarget ?? ''}/${profile['name']}'.compareTo(
                            '${target ?? ''}/$name',
                          ) >=
                          0)))
            continue;
        }
        profile['name'] = name;
        profile['version'] = version;
        if (target != null) profile['mergedInto'] = target;
      } else {
        final kind = incoming['kind'];
        final values = (incoming['values'] as List).cast<num>();
        if (profile == null ||
            (kind != 'face' && kind != 'voice') ||
            values.isEmpty ||
            values.length > 2048 ||
            values.any((n) => !n.isFinite)) {
          throw const FormatException('Invalid recognition template');
        }
        final vectors = profile.putIfAbsent('vectors', () => []) as List;
        final key = _vectorKey(kind, values);
        if (vectors.any(
          (v) =>
              v['kind'] == kind && _vectorKey(kind, v['values'] as List) == key,
        ))
          continue;
        vectors.add({'kind': kind, 'values': values});
        profile[kind] = (profile[kind] as int) + 1;
      }
    }
    // Fold late samples into their surviving profile. Resolve simultaneous opposing merges by ID.
    for (final p in list.where((p) => p['mergedInto'] != null).toList()) {
      var dest = p;
      final path = <String>[];
      while (dest['mergedInto'] != null) {
        final id = dest['id'] as String;
        if (path.contains(id)) {
          final cycle = path.sublist(path.indexOf(id))..sort();
          dest = list.firstWhere((row) => row['id'] == cycle.first);
          dest.remove('mergedInto');
          break;
        }
        path.add(id);
        final next = list
            .where((row) => row['id'] == dest['mergedInto'])
            .firstOrNull;
        if (next == null) break;
        dest = next;
      }
      if (identical(dest, p) || dest['mergedInto'] != null) continue;
      p['mergedInto'] = dest['id'];
      final dst = dest.putIfAbsent('vectors', () => []) as List;
      final keys = {for (final v in dst) _vectorKey(v['kind'], v['values'])};
      for (final v in p['vectors'] as List? ?? []) {
        if (keys.add(_vectorKey(v['kind'], v['values']))) {
          dst.add(v);
          dest[v['kind']] = (dest[v['kind']] as int) + 1;
        }
      }
      p.remove('vectors');
    }
  });

  // Hold novel face candidates only in memory until a later frame confirms them.
  final _pendingFaces = <({String camera, int time, List<double> vector})>[];

  static double _cosine(List<double> vector, double norm, List<num> other) {
    if (other.length != vector.length) return -1;
    double dot = 0, sum = 0;
    for (int i = 0; i < vector.length; i++) {
      dot += vector[i] * other[i];
      sum += other[i] * other[i];
    }
    return sum > 0 ? dot / (math.sqrt(sum) * norm) : -1;
  }

  static ({Map<String, dynamic>? profile, double best, double norm}) _match(
    List<Map<String, dynamic>> list,
    String kind,
    List<double> vector,
  ) {
    final scores = <(double, Map<String, dynamic>)>[];
    final norm = math.sqrt(vector.fold<double>(0, (a, b) => a + b * b));
    if (!norm.isFinite || norm == 0) throw ArgumentError('Invalid embedding');
    for (final profile in list.where((p) => p['mergedInto'] == null)) {
      double best = -1;
      for (final item in profile['vectors'] as List? ?? []) {
        if (item['kind'] != kind) continue;
        final other = (item['values'] as List).cast<num>();
        best = math.max(best, _cosine(vector, norm, other));
      }
      if (best > -1) scores.add((best, profile));
    }
    scores.sort((a, b) => b.$1.compareTo(a.$1));
    final confident =
        scores.isNotEmpty &&
        scores.first.$1 >= (kind == 'face' ? 0.50 : 0.85) &&
        (scores.length == 1 || scores.first.$1 - scores[1].$1 >= 0.04);
    return (
      profile: confident ? scores.first.$2 : null,
      best: scores.firstOrNull?.$1 ?? -1.0,
      norm: norm,
    );
  }

  Future<List<String>> faceLabels(List<List<double>> vectors) async {
    if (vectors.isEmpty) return [];
    await _writes;
    final profiles = await _load(await _root());
    return [
      for (final vector in vectors)
        _match(profiles, 'face', vector).profile?['name'] as String? ??
            'Unidentified face',
    ];
  }

  Future<Map<String, dynamic>> identify(
    String kind,
    List<double> vector,
    Uint8List sample, {
    String camera = '',
    int? frameTime,
  }) => _edit((root, list) async {
    final match = _match(list, kind, vector);
    final confident = match.profile != null;
    if (kind == 'face' && !confident) {
      const unidentified = {'personId': null, 'name': 'Unidentified face'};
      // A close or ambiguous match is insufficient evidence for a new person.
      if (match.best >= 0.35) return unidentified;
      final now = frameTime ?? DateTime.now().millisecondsSinceEpoch;
      _pendingFaces.removeWhere((p) => now - p.time > 30000 || now < p.time);
      final index = _pendingFaces.indexWhere(
        (p) =>
            p.camera == camera && _cosine(vector, match.norm, p.vector) >= 0.50,
      );
      if (index < 0) {
        if (_pendingFaces.length >= 32) _pendingFaces.removeAt(0);
        _pendingFaces.add((camera: camera, time: now, vector: List.of(vector)));
        return unidentified;
      }
      if (now - _pendingFaces[index].time < 500) return unidentified;
      _pendingFaces.removeAt(index);
    }
    final profile = confident
        ? match.profile!
        : _create(
            list,
            '${kind == 'face' ? 'Face' : 'Voice'} ${list.where((p) => (p[kind] as int) > 0).length + 1}',
          );
    if (!confident) await _saveSample(root, profile, kind, sample, vector);
    return {'personId': profile['id'], 'name': profile['name']};
  });
}
