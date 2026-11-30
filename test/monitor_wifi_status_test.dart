import 'package:cribcall/src/features/listener/widgets/monitor_status_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('an iPhone reports its own Wi-Fi permission instructions', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: MonitorStatusSheet(read: ({bool? motion, String? room}) async => {
        'platform': 'ios', 'network': 'Wi-Fi', 'room': '', 'motion': false,
      }),
    )));
    await tester.pumpAndSettle();
    expect(find.textContaining('Android Settings'), findsNothing);
    expect(find.textContaining('Location Services'), findsOneWidget);
  });

  testWidgets('refresh replaces Wi-Fi identifiers when the transport changes', (
    tester,
  ) async {
    var wifi = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MonitorStatusSheet(
            read: ({bool? motion, String? room}) async => {
              'network': wifi ? 'Wi-Fi' : 'Cellular',
              'room': '',
              'motion': false,
              if (wifi) 'ssid': 'Home',
              if (wifi) 'bssid': '12:34:56:78:9a:bc',
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('12:34:56:78:9a:bc'), findsOneWidget);
    wifi = false;
    await tester.tap(find.byTooltip('Refresh status'));
    await tester.pumpAndSettle();
    expect(find.text('Access point (BSSID)'), findsNothing);
  });
}
