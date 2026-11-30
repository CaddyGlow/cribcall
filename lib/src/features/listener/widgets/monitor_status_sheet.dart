import 'package:flutter/material.dart';

class MonitorStatusSheet extends StatefulWidget {
  const MonitorStatusSheet({super.key, required this.read});
  final Future<Map<String, dynamic>> Function({bool? motion, String? room})
  read;
  @override
  State<MonitorStatusSheet> createState() => _MonitorStatusSheetState();
}

class _MonitorStatusSheetState extends State<MonitorStatusSheet> {
  Map<String, dynamic> info = {};
  bool busy = true;
  String? error;
  final room = TextEditingController();
  @override
  void initState() {
    super.initState();
    refresh();
  }

  @override
  void dispose() {
    room.dispose();
    super.dispose();
  }

  Future<void> refresh({bool? motion, bool saveRoom = false}) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final next = await widget.read(
        motion: motion,
        room: saveRoom ? room.text : null,
      );
      if (!mounted) return;
      if (info.isEmpty || saveRoom) room.text = next['room'] as String;
      info = next;
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final axes = (info['gyro'] as List?)?.cast<num>();
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          16,
          12,
          16,
          16 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Monitor status',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: 'Refresh status',
                  onPressed: busy ? null : () => refresh(),
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ),
            if (busy) const LinearProgressIndicator(),
            if (error != null) Text(error!),
            if (info.isNotEmpty) ...[
              ListTile(
                title: const Text('Battery'),
                subtitle: Text(
                  info['battery'] == null
                      ? 'Unavailable'
                      : "${info['battery']}% · ${info['plugged'] == true ? 'Plugged in' : 'On battery'}",
                ),
              ),
              ListTile(
                title: const Text('Connection'),
                subtitle: Text(
                  [
                    info['network'],
                    if (info['wifiDbm'] != null) "${info['wifiDbm']} dBm",
                    info['carrier'],
                    if (info['cellLevel'] != null)
                      "Cell signal ${info['cellLevel']}/4",
                  ].whereType<String>().join(' · '),
                ),
              ),
              if (info['network'] == 'Wi-Fi') ...[
                ListTile(
                  leading: const Icon(Icons.wifi),
                  title: const Text('Network name (SSID)'),
                  subtitle: SelectableText(
                    info['ssid'] as String? ?? 'Unavailable',
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.router_outlined),
                  title: const Text('Access point (BSSID)'),
                  subtitle: SelectableText(
                    info['bssid'] as String? ?? 'Unavailable',
                  ),
                ),
                if (info['ssid'] == null || info['bssid'] == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      info['platform'] == 'ios'
                          ? 'On the monitor iPhone, allow Precise Location for CribCall in Settings → Privacy & Security → Location Services, then refresh here.'
                          : 'On the monitor phone, turn on Location and allow precise location in Android Settings → Apps → CribCall → Permissions. Open CribCall there, then refresh here.',
                    ),
                  ),
              ],
              ListTile(
                title: const Text('Gyroscope · X / Y / Z'),
                subtitle: Text(
                  axes == null
                      ? 'Unavailable'
                      : '${axes.map((v) => v.toStringAsFixed(2)).join(' / ')} rad/s',
                ),
              ),
              TextField(
                controller: room,
                maxLength: 80,
                enabled: !busy,
                decoration: InputDecoration(
                  labelText: 'Room (assigned manually)',
                  suffixIcon: IconButton(
                    tooltip: 'Save room',
                    onPressed: busy ? null : () => refresh(saveRoom: true),
                    icon: const Icon(Icons.check),
                  ),
                ),
              ),
              SwitchListTile(
                title: const Text('Battery-saving motion detection'),
                subtitle: const Text(
                  'Enable a camera zone in Detection. Check for scene changes about once a second and check faces when the scene changes.',
                ),
                value: info['motion'] == true,
                onChanged: busy ? null : (v) => refresh(motion: v),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
