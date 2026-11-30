import 'dart:async';

import 'package:uuid/uuid.dart';
import '../domain/models.dart';
import '../identity/device_identity.dart';
import '../storage/people_repository.dart';
import '../storage/recognition_snapshot.dart';
import 'control_client.dart';
import 'control_connection.dart';
import 'control_messages.dart';

/// Reconciles one trusted monitor at a time without interrupting live media.
Future<void> syncRecognition(
  TrustedMonitor monitor,
  String host,
  int port,
  DeviceIdentity identity,
  bool Function() stillPaired, {
  void Function(Map<String, dynamic>?)? onStatus,
}) async {
  final client = ControlClient(identity: identity);
  ControlConnection? connection;
  try {
    if (!stillPaired()) return;
    final socket = connection = await client.connect(
      host: host,
      port: port,
      expectedFingerprint: monitor.certFingerprint,
    );
    Future<Map<String, dynamic>> exchange(
      String op,
      Map<String, dynamic> fields,
    ) async {
      if (!stillPaired()) throw StateError('Pairing changed');
      final id = const Uuid().v4();
      final result = Completer<DetectionCommand>();
      final sub = socket.messages.listen(
        (message) {
          if (message is DetectionCommand &&
              message.requestId == id &&
              !result.isCompleted)
            result.complete(message);
        },
        onError: (Object error) {
          if (!result.isCompleted) result.completeError(error);
        },
        onDone: () {
          if (!result.isCompleted)
            result.completeError(StateError('Monitor disconnected'));
        },
      );
      try {
        final results = await Future.wait([
          result.future.timeout(const Duration(seconds: 8)),
          socket
              .send(DetectionCommand(id, op, {'format': 1, ...fields}))
              .then((_) => null),
        ], eagerError: true);
        final response = results.first!;
        if (response.operation != 'result')
          throw StateError('Recognition sync unavailable');
        return response.fields;
      } finally {
        await sub.cancel();
      }
    }

    if (onStatus != null) {
      try {
        final info = await exchange('monitorStatus', {'summary': true});
        if (stillPaired()) onStatus(info);
      } catch (_) {
        if (stillPaired()) onStatus(null);
      }
    }
    final repo = PeopleRepository.shared;
    final before = await RecognitionSnapshot.read(repo);
    String? cursor;
    String? peerDigest;
    do {
      final result = await exchange('profilePage', {
        'after': cursor,
        'digest': before.digest,
      });
      peerDigest = result['digest'] as String;
      final page = (result['page'] as List).cast<Map>();
      if (page.isEmpty) break;
      if (!stillPaired()) return;
      await repo.importRecognition([
        for (final item in page) item['record'] as Map<String, dynamic>,
      ]);
      final next = page.last['key'] as String;
      if (cursor != null && next.compareTo(cursor) <= 0)
        throw const FormatException('Invalid cursor');
      cursor = next;
      if (page.length < 8) break;
    } while (true);
    final merged = await RecognitionSnapshot.read(repo);
    if (merged.digest == peerDigest) return;
    cursor = null;
    while (true) {
      final page = merged.page(cursor);
      if (page.isEmpty) break;
      await exchange('profileImport', {
        'rows': [for (final item in page) item['record']],
      });
      cursor = page.last['key'] as String;
    }
  } finally {
    await connection?.close();
    client.close();
  }
}
