import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../domain/models.dart';
import '../../pairing/qr_payload_parser.dart';
import '../../state/app_state.dart';
import 'listener_pin_page.dart';

class ListenerScanQrPage extends ConsumerStatefulWidget {
  const ListenerScanQrPage({super.key});

  @override
  ConsumerState<ListenerScanQrPage> createState() => _ListenerScanQrPageState();
}

class _ListenerScanQrPageState extends ConsumerState<ListenerScanQrPage> {
  final _input = TextEditingController();
  bool _manual = defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.macOS;
  bool _pairing = false;
  String? _error;

  Future<void> _pair(String raw) async {
    if (_pairing) return;
    setState(() {
      _pairing = true;
      _error = null;
    });
    try {
      final payload = parseMonitorQrPayload(raw);
      if (payload.hasToken) {
        final identity = await ref.read(identityProvider.future);
        if (!mounted) return;
        final session = await ref.read(appSessionProvider.future);
        if (!mounted) return;
        final error = await ref
            .read(pairingSessionProvider.notifier)
            .pairWithToken(
              payload: payload,
              listenerIdentity: identity,
              listenerName: session.deviceName,
            );
        if (error != null) throw StateError(error);
      } else {
        final ad = ref
            .read(discoveredMonitorsProvider)
            .where(
              (ad) =>
                  ad.remoteDeviceId == payload.remoteDeviceId &&
                  ad.certFingerprint == payload.certFingerprint,
            )
            .firstOrNull;
        final ip = ad?.ip ?? payload.ips?.firstOrNull ?? payload.mdnsHostname;
        if (ip == null) {
          throw StateError('Open Monitor on the other device and try again.');
        }
        final paired = await showModalBottomSheet<bool>(
          context: context,
          showDragHandle: true,
          isScrollControlled: true,
          builder: (_) => SingleChildScrollView(
            child: ListenerPinPage(
              alternateHosts: payload.ips ?? const [],
              advertisement: MdnsAdvertisement(
                remoteDeviceId: payload.remoteDeviceId,
                monitorName: payload.monitorName,
                certFingerprint: payload.certFingerprint,
                ip: ip,
                mdnsHostname: payload.mdnsHostname ?? ad?.mdnsHostname,
                controlPort: payload.service.controlPort,
                pairingPort: payload.service.pairingPort,
                version: payload.service.version,
                transport: payload.service.transport,
              ),
            ),
          ),
        );
        if (paired != true) return;
      }
      if (mounted) Navigator.of(context).pop(payload);
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not pair. $e');
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_manual ? 'Pair a monitor' : 'Scan monitor QR code'),
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (!_manual && !_pairing && _error == null)
              Expanded(
                child: MobileScanner(
                  errorBuilder: (_, _) => const Center(
                    child: Text(
                      'Camera unavailable. Paste the pairing details below.',
                    ),
                  ),
                  onDetect: (capture) {
                    final raw = capture.barcodes.firstOrNull?.rawValue;
                    if (raw != null) _pair(raw);
                  },
                ),
              ),
            Flexible(
              flex: _manual ? 1 : 0,
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_pairing)
                      const Center(child: CircularProgressIndicator())
                    else ...[
                      if (_error != null)
                        Text(
                          _error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      if (_manual) ...[
                        TextField(
                          controller: _input,
                          minLines: 2,
                          maxLines: 4,
                          decoration: const InputDecoration(
                            labelText: 'Pairing details from the monitor',
                            border: OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 12),
                        FilledButton(
                          onPressed: () => _pair(_input.text.trim()),
                          child: const Text('Pair'),
                        ),
                      ] else ...[
                        if (_error != null)
                          TextButton(
                            onPressed: () => setState(() => _error = null),
                            child: const Text('Scan again'),
                          ),
                        TextButton(
                          onPressed: () => setState(() {
                            _manual = true;
                            _error = null;
                          }),
                          child: const Text('Paste pairing details'),
                        ),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
