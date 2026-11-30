import 'package:cribcall/src/features/listener/widgets/device_indicators.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'device header shows battery and network readings and clears missing values',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: DeviceIndicators(deviceId: 'a')),
          ),
        ),
      );
      expect(find.text('—'), findsNWidgets(2));
      container.read(deviceVitalsProvider('a').notifier).state = {
        'battery': 37,
        'plugged': true,
        'network': 'Wi-Fi',
        'wifiDbm': -64,
      };
      await tester.pump();
      expect(find.text('37%'), findsOneWidget);
      expect(find.text('-64 dBm'), findsOneWidget);
      expect(find.byIcon(Icons.battery_charging_full), findsOneWidget);
      container.read(deviceVitalsProvider('a').notifier).state = null;
      await tester.pump();
      expect(find.text('—'), findsNWidgets(2));
    },
  );
}
