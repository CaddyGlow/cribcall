import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'people_repository.dart';

class RecognitionSnapshot {
  RecognitionSnapshot._(this.records, this.keys, this.digest);
  final Map<String, Map<String, dynamic>> records;
  final List<String> keys;
  final String digest;
  static Future<RecognitionSnapshot> read(PeopleRepository repo) async {
    final rows = await repo.recognitionRecords();
    final keys = rows.keys.toList()..sort();
    // Vector keys already hash their contents.
    final digest = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              for (final k in keys) k.endsWith('/0') ? [k, rows[k]] : k,
            ]),
          ),
        )
        .toString();
    return RecognitionSnapshot._(rows, keys, digest);
  }

  List<Map<String, dynamic>> page(String? after) => [
    for (final k
        in keys.where((k) => after == null || k.compareTo(after) > 0).take(8))
      {'key': k, 'record': records[k]},
  ];
}
