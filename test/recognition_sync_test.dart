import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:cribcall/src/storage/people_repository.dart';
import 'package:cribcall/src/storage/recognition_snapshot.dart';

void main() {
  test('journal sightings follow renamed and merged people and preserve unidentified faces', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final repo = PeopleRepository(directory: dir);
    Future<String> person(String name) => repo.enroll(name:name,kind:'face',data:Uint8List(1));
    final named = await person('Pat');
    final target = await person('Face 3');
    await repo.merge(named,target);
    expect((await repo.profiles()).single['name'],'Pat');
    await repo.rename(target,'Alex');
    final rows = <Map<String,dynamic>>[
      {'kind':'face','faces':[{'personId':named,'name':'Pat'},{'personId':null,'name':'Unidentified face'}]},
      {'kind':'noise','personId':named,'name':'Pat','speakerId':target,'speakerName':'Face 3'},
      {'kind':'face','name':'Original','personId':'missing'},
    ];
    await repo.resolveJournalPeople(rows);
    expect(rows[0]['name'],'Alex, Unidentified face');
    expect(rows[0]['faces'][0]['personId'],target);
    expect(rows[1]['name'],'Alex');
    expect(rows[1]['speakerName'],'Alex');
    expect(rows[2]['name'],'Original');
  });
  test('a saved zone follows chained person merges after restart', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final repo = PeopleRepository(directory: dir);
    Future<String> enroll(String name) => repo.enroll(
      name: name, kind: 'face', data: Uint8List(1), vector: [1, 0]);
    final first = await enroll('A');
    final second = await enroll('B');
    final last = await enroll('C');
    await repo.merge(first, second);
    await repo.merge(second, last);
    final reopened = PeopleRepository(directory: dir);
    expect(await reopened.resolvePersonId(first), last);
    expect(await reopened.resolvePersonId(last), last);
    expect(await reopened.resolvePersonId('missing'), 'missing');
  });
  test(
    'two monitors converge without copying clips or duplicating enrollment',
    () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      final a = PeopleRepository(directory: Directory('${dir.path}/a'));
      final b = PeopleRepository(directory: Directory('${dir.path}/b'));
      final id = await a.enroll(
        name: 'Person',
        kind: 'face',
        data: Uint8List.fromList([1]),
        vector: [1, 0],
      );
      Future<void> copy(PeopleRepository src, PeopleRepository dst) async {
        final rows = await RecognitionSnapshot.read(src);
        await dst.importRecognition([
          for (final k in rows.keys) rows.records[k]!,
        ]);
      }

      await copy(a, b);
      await copy(a, b);
      expect((await b.profiles()).single['face'], 1);
      expect((await b.identify('face', [1, 0], Uint8List(1)))['personId'], id);
      await b.enroll(
        personId: id,
        name: 'Person',
        kind: 'voice',
        data: Uint8List(1),
        vector: [0, 1],
      );
      await a.rename(id, 'Updated name');
      await copy(b, a);
      await copy(a, b);
      expect(
        (await a.identify('voice', [0, 1], Uint8List(1)))['name'],
        'Updated name',
      );
      expect(
        (await RecognitionSnapshot.read(a)).digest,
        (await RecognitionSnapshot.read(b)).digest,
      );
      expect(
        Directory(
          '${dir.path}/b',
        ).listSync(recursive: true).where((f) => f.path.endsWith('.jpg')),
        isEmpty,
      );
    },
  );
}
