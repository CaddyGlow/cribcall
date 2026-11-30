import 'package:flutter_riverpod/legacy.dart' show StateProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final deviceVitalsProvider =
    StateProvider.family<Map<String, dynamic>?, String>((ref, id) => null);

class DeviceIndicators extends ConsumerWidget {
  const DeviceIndicators({
    super.key,
    required this.deviceId,
    this.onDark = false,
  });
  final String deviceId;
  final bool onDark;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final data = ref.watch(deviceVitalsProvider(deviceId));
    final battery = data?['battery'] as int?;
    final plugged = data?['plugged'] == true;
    final network = data?['network'] as String?;
    final wifi = data?['wifiDbm'];
    final cell = data?['cellLevel'];
    final strength = switch (network) {
      'Wi-Fi' when wifi is num => '$wifi dBm',
      'Cellular' when cell is num => '$cell/4',
      _ => network ?? '—',
    };
    final batteryIcon = plugged
        ? Icons.battery_charging_full
        : battery == null
        ? Icons.battery_unknown
        : battery < 15
        ? Icons.battery_alert
        : battery < 50
        ? Icons.battery_3_bar
        : battery < 90
        ? Icons.battery_5_bar
        : Icons.battery_full;
    final networkIcon = switch (network) {
      'Wi-Fi' => Icons.wifi,
      'Cellular' => Icons.signal_cellular_alt,
      'Ethernet' => Icons.settings_ethernet,
      'VPN' => Icons.vpn_lock,
      _ => Icons.signal_wifi_off,
    };
    final color = onDark
        ? Colors.white70
        : Theme.of(context).colorScheme.onSurfaceVariant;
    return Tooltip(
      message:
          'Battery: ${battery == null ? "unavailable" : "$battery%"}${plugged ? " (plugged in)" : ""}\nNetwork: ${network ?? "unavailable"}',
      child: DefaultTextStyle(
        style: TextStyle(fontSize: 12, color: color),
        child: IconTheme(
          data: IconThemeData(size: 16, color: color),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(batteryIcon),
              Text(battery == null ? '—' : '$battery%'),
              const SizedBox(width: 7),
              Icon(networkIcon),
              Text(strength),
            ],
          ),
        ),
      ),
    );
  }
}
