import 'package:cribcall/src/features/listener/widgets/camera_zone_sheet.dart';
import 'package:cribcall/src/features/listener/widgets/people_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('viewer enrolls the selected captured face without recapturing', (tester) async {
    const image = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aAv8AAAAASUVORK5CYII=';
    String? saved;
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:PeopleSheet(
      cameraOpen:true,
      command:({kind,name='',personId,audioId,eventId,clipId,index=0,point,operation,target,start=0,end=1}) async {
        if (operation == 'captureFaces') return [for(final id in ['a','b']) {'token':id,'image':image}];
        if(kind=='face') {saved=target;return [{'id':'p','name':name,'face':1,'voice':0}];}
        return [];
      },
    ))));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField),'Person');
    await tester.tap(find.text('Capture faces'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNWidgets(2));
    await tester.tap(find.byType(Image).last);
    await tester.pumpAndSettle();
    expect(saved,'b');
    expect(find.text('Sample saved.'),findsOneWidget);
  });
  testWidgets('face capture reports the monitor reason and allows a retry', (tester) async {
    var captures = 0;
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:PeopleSheet(
      cameraOpen:true,
      command:({kind,name='',personId,audioId,eventId,clipId,index=0,point,operation,target,start=0,end=1}) async {
        if(operation=='captureFaces') {
          captures++;
          throw StateError('No face detected. Move closer.');
        }
        return [];
      },
    ))));
    await tester.pumpAndSettle();
    for (var i=0;i<2;i++) {
      await tester.tap(find.text('Capture faces'));
      await tester.pumpAndSettle();
      expect(find.text('No face detected. Move closer.'), findsOneWidget);
    }
    expect(captures,2);
  });
  testWidgets('viewer saves the front camera zone and its selected identity', (
    tester,
  ) async {
    String? savedCamera, savedPerson;
    Rect? savedRect;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CameraZoneSheet(
            read: (camera) async => (
              rect: const Rect.fromLTWH(.1, .2, .4, .5),
              personId: 'p',
              enabled: true,
            ),
            people: () async => [
              {'id': 'p', 'face': 1, 'voice': 0, 'name': 'Person'},
            ],
            preview: (camera) async => throw StateError('No camera'),
            soundRules: ([selected]) async => selected ?? {'Speech'},
            disable: (_) async {},
            save: (camera, zone, person) async {
              savedCamera = camera;
              savedPerson = person;
              savedRect = zone;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Front camera'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Monitor this zone'));
    await tester.tap(find.text('Monitor this zone'));
    expect(savedCamera, 'front');
    expect(savedPerson, 'p');
    expect(savedRect, const Rect.fromLTWH(.1, .2, .4, .5));
  });
  testWidgets('viewer enrolls a journal voice into an existing profile', (
    tester,
  ) async {
    Map? command;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PeopleSheet(
            cameraOpen: false,
            audioId: 'excerpt',
            eventId: 'event',
            command:
                ({
                  kind,
                  name = '',
                  personId,
                  audioId,
                  eventId,
                  clipId,
                  index = 0,
                  point,
                  operation,
                  target,
                  start = 0,
                  end = 1,
                }) async {
                  if (kind != null)
                    command = {
                      'kind': kind,
                      'person': personId,
                      'audio': audioId,
                      'event': eventId,
                    };
                  return [
                    {'id': 'p', 'name': 'Person', 'face': 1, 'voice': 0},
                  ];
                },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create person'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Person ·').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save voice sample'));
    await tester.pumpAndSettle();
    expect(command, {
      'kind': 'voice',
      'person': 'p',
      'audio': 'excerpt',
      'event': 'event',
    });
  });
}
