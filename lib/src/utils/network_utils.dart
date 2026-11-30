import 'dart:io';

import 'package:flutter/services.dart';

/// Returns a list of local IPv4 addresses for the device.
Future<List<String>> getLocalIpAddresses() async {
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    var preferred = const <String>[];
    if (Platform.isIOS) {
      try {
        preferred =
            await const MethodChannel(
              'cribcall/device_info',
            ).invokeListMethod<String>('pairingLanInterfaces') ??
            const [];
      } on PlatformException {
        // Interface enumeration still supplies candidates if the path is unavailable.
      } on MissingPluginException {
        // Older platform builds do not provide interface preferences.
      }
    }
    return pairingIpAddresses({
      for (final interface in interfaces)
        interface.name: interface.addresses.map((address) => address.address),
    }, preferred);
  } on SocketException {
    return [];
  }
}

List<String> pairingIpAddresses(
  Map<String, Iterable<String>> interfaces,
  List<String> preferredInterfaces,
) {
  return {
    for (final name in {...preferredInterfaces, ...interfaces.keys})
      for (final ip in interfaces[name] ?? const <String>[])
        if (!ip.startsWith('127.') &&
            !ip.startsWith('169.254.') &&
            ip != '0.0.0.0')
          ip,
  }.toList();
}
