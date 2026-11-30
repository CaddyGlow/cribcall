import 'dart:io';
import 'dart:ui';
import 'dart:typed_data';

import 'package:cribcall/src/storage/detection_zones.dart';
import 'package:cribcall/src/storage/people_repository.dart';

import 'package:cribcall/src/control/control_messages.dart';
import 'package:cribcall/src/storage/detection_journal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ambiguous faces stay reviewable without creating more IDs', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final db = PeopleRepository(directory:dir);
    final bytes = Uint8List(1);
    for(final angle in [-0.1,0.1]){
      await db.enroll(name:'Sample $angle',kind:'face',data:bytes,vector:[1,angle]);
    }
    for(var i=0;i<4;i++){
      final result=await db.identify('face',[1,0],bytes);
      expect(result['personId'],isNull);
      expect(result['name'],'Unidentified face');
    }
    expect(await db.profiles(),hasLength(2));
  });
  test(
    'recurring unknowns group separately and merge only on request',
    () async {
      final dir = await Directory.systemTemp.createTemp('cribcall-clusters');
      addTearDown(() => dir.delete(recursive: true));
      final db = PeopleRepository(directory: dir);
      final bytes = Uint8List.fromList([42]);
      expect((await db.identify('face', [1, 0], bytes, frameTime: 1))['personId'], isNull);
      final face = await db.identify('face', [1, 0], bytes, frameTime: 501);
      final voice = await db.identify('voice', [1, 0], bytes);
      await db.identify('face', [0, 1], bytes, frameTime: 600);
      final second = await db.identify('face', [0, 1], bytes, frameTime: 1600);
      expect(
        (await db.identify('face', [1, .01], bytes))['personId'],
        face['personId'],
      );
      expect(second['personId'], isNot(face['personId']));
      expect(voice['personId'], isNot(face['personId']));
      await db.rename(face['personId'], 'Enrolled person');
      await db.merge(voice['personId'], face['personId']);
      expect(
        (await db.identify('voice', [1, 0], bytes))['name'],
        'Enrolled person',
      );
      expect((await db.profiles()).length, 2);
    },
  );

  test('journal frames and a reviewed face survive reopening', () async {
    final dir = await Directory.systemTemp.createTemp('cribcall-clip');
    addTearDown(() => dir.delete(recursive: true));
    final journal = DetectionJournal(directory: dir, capacity: 1);
    final frame = Uint8List.fromList([42]);
    await journal.recordNoise(
      10,
      0,
      kind: 'face',
      camera: 'front',
      frames: [(timestamp: 7, jpeg: frame)],
      classify: () async => {
        'faces': [
          {'x': .4, 'y': .3, 'personId': 'a', 'name': 'Face 1'},
        ],
      },
    );
    final row = (await journal.recent()).single;
    expect(await journal.frame(row['clipId'], 0), frame);
    await journal.correct(row['id'], 'face', 'b', 'Corrected', x: .4, y: .3);
    expect(
      (await DetectionJournal(directory: dir).recent()).single['name'],
      'Corrected',
    );
    await journal.recordNoise(12, 5);
    await expectLater(journal.frame(row['clipId'], 0), throwsStateError);
  });
  test(
    'only explicit enrollment joins face and voice samples under one ID',
    () async {
      final dir = await Directory.systemTemp.createTemp('cribcall-people');
      addTearDown(() => dir.delete(recursive: true));
      final people = PeopleRepository(directory: dir);
      final bytes = Uint8List.fromList([1, 2]);
      await people.enroll(name: 'Alex', kind: 'voice', data: bytes);
      final id = (await people.profiles()).single['id'] as String;
      await people.enroll(personId: id, name: '', kind: 'face', data: bytes);
      await people.enroll(name: 'Alex', kind: 'face', data: bytes);
      final profiles = await PeopleRepository(directory: dir).profiles();
      expect(profiles.length, 2);
      expect(profiles.first, {'id': id, 'name': 'Alex', 'voice': 1, 'face': 1});
      expect(profiles.last['voice'], 0);
    },
  );

  test(
    'zones are persisted separately and invalid edits preserve the saved zone',
    () async {
      final dir = await Directory.systemTemp.createTemp('cribcall-zones');
      addTearDown(() => dir.delete(recursive: true));
      final zones = DetectionZones(directory: dir);
      const rear = Rect.fromLTRB(.2, .1, .8, .9);
      await zones.set('rear', rear);
      await expectLater(
        zones.set('rear', const Rect.fromLTRB(1, 1, 0, 0)),
        throwsFormatException,
      );
      expect(await DetectionZones(directory: dir).get('rear'), rear);
      expect(await zones.get('front'), isNull);
      await zones.set('rear', null);
      expect(await zones.get('rear'), isNull);
    },
  );
  test(
    'event audio can be retrieved after restart and expires with the event',
    () async {
      final dir = await Directory.systemTemp.createTemp('cribcall-excerpts');
      addTearDown(() => dir.delete(recursive: true));
      final journal = DetectionJournal(directory: dir, capacity: 1);
      await journal.recordNoise(123, 40, audio: Uint8List.fromList([1, 2]));
      final id = (await journal.recent()).single['audioId'] as String;
      expect(await DetectionJournal(directory: dir).audio(id), [1, 2]);
      await journal.recordNoise(456, 50);
      await expectLater(journal.audio(id), throwsStateError);
      expect(dir.listSync().whereType<File>().length, 1);
    },
  );
  test('offline detections survive restart, overlap, and retention', () async {
    final dir = await Directory.systemTemp.createTemp('cribcall-journal');
    addTearDown(() => dir.delete(recursive: true));
    final journal = DetectionJournal(directory: dir, capacity: 2);
    await Future.wait([
      for (var i = 1; i <= 3; i++) journal.recordNoise(i, 75),
    ]);
    final entries = await DetectionJournal(directory: dir).recent();
    expect(entries.map((e) => e['timestamp']), [3, 2]);
    final reply = JournalResult('request', entries);
    final decoded =
        ControlMessageFactory.fromWireJson(reply.toWireJson()) as JournalResult;
    expect(decoded.requestId, 'request');
    expect(decoded.entries, entries);
  });
}
