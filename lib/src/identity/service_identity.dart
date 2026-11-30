import 'dart:convert';

import '../config/build_flags.dart';
import '../domain/models.dart';
import '../utils/canonical_json.dart';
import 'device_identity.dart';

class ServiceIdentityBuilder {
  const ServiceIdentityBuilder({
    required this.serviceProtocol,
    required this.serviceVersion,
    required this.defaultPort,
    required this.transport,
    this.defaultPairingPort = kPairingDefaultPort,
  });

  final String serviceProtocol;
  final int serviceVersion;
  final int defaultPort;
  final int defaultPairingPort;
  final String transport;

  MonitorQrPayload buildQrPayload({
    required DeviceIdentity identity,
    required String monitorName,
    List<String>? ips,
    String? mdnsHostname,
    String? pairingToken,
  }) {
    return MonitorQrPayload(
      remoteDeviceId: identity.deviceId,
      monitorName: monitorName,
      certFingerprint: identity.certFingerprint,
      ips: ips,
      mdnsHostname: mdnsHostname,
      pairingToken: pairingToken,
      service: QrServiceInfo(
        protocol: serviceProtocol,
        version: serviceVersion,
        controlPort: defaultPort,
        pairingPort: defaultPairingPort,
        transport: transport,
      ),
    );
  }

  String qrPayloadString({
    required DeviceIdentity identity,
    required String monitorName,
    List<String>? ips,
    String? mdnsHostname,
    String? pairingToken,
  }) {
    final payload = buildQrPayload(
      identity: identity,
      monitorName: monitorName,
      ips: ips,
      mdnsHostname: mdnsHostname,
      pairingToken: pairingToken,
    );
    return canonicalizeJson(payload.toJson());
  }

  MdnsAdvertisement buildMdnsAdvertisement({
    required DeviceIdentity identity,
    required String monitorName,
    required int controlPort,
    required int pairingPort,
  }) {
    return MdnsAdvertisement(
      remoteDeviceId: identity.deviceId,
      monitorName: monitorName,
      certFingerprint: identity.certFingerprint,
      controlPort: controlPort,
      pairingPort: pairingPort,
      version: serviceVersion,
      transport: transport,
    );
  }
}
