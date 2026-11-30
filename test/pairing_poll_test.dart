import 'dart:async';

import 'package:cribcall/src/control/pairing_client.dart';
import 'package:cribcall/src/control/pairing_messages.dart';
import 'package:cribcall/src/identity/device_identity.dart';
import 'package:flutter_test/flutter_test.dart';

class _PendingClient extends PairingClient {
  final firstRequest = Completer<void>();
  int requests = 0;

  @override
  Future<PairConfirmResponse> confirmPairing({
    required String host,
    required int port,
    required String expectedFingerprint,
    required DeviceIdentity listenerIdentity,
    required String sessionId,
    required List<int> pairingKey,
    bool allowUnpinned = false,
  }) async {
    if (++requests == 1) firstRequest.complete();
    return PairConfirmResponse.pending();
  }
}

void main() {
  test('closing a pending pairing stops requests for that session', () async {
    final client = _PendingClient();
    final pending = client.confirmPairingWithPolling(
      host: 'localhost',
      port: 48081,
      expectedFingerprint: 'pin',
      listenerIdentity: await DeviceIdentity.generate(),
      sessionId: 'old-session',
      pairingKey: [],
      pollIntervalMs: 1,
      timeoutMs: 200,
    );
    await client.firstRequest.future;
    client.close();
    expect((await pending).reason, 'Pairing cancelled');
    expect(client.requests, 1);
  });
}
