import Foundation
import os.log
#if os(macOS)
import FlutterMacOS
#else
import Flutter
#endif

final class BonjourBrowser: NSObject, FlutterStreamHandler {
  private var mdnsEventSink: FlutterEventSink?
  private let serviceType = "_baby-monitor._tcp."
  private var browser: NetServiceBrowser?
  private var discovered: [NetService] = []
  private let log = OSLog(subsystem: "com.cribcall.cribcall", category: "bonjour")

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    startBrowse(eventSink: events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stopBrowsing()
    return nil
  }

  func startBrowse(eventSink: @escaping FlutterEventSink) {
    stopBrowsing()
    browser = NetServiceBrowser()
    browser?.delegate = self
    mdnsEventSink = eventSink
    os_log("Starting mDNS browse", log: log, type: .info)
    browser?.searchForServices(ofType: serviceType, inDomain: "local.")
  }

  func stopBrowsing() {
    mdnsEventSink = nil
    for service in discovered {
      service.delegate = nil
      service.stop()
    }
    browser?.stop()
    browser = nil
    discovered.removeAll()
  }
}

extension BonjourBrowser: NetServiceBrowserDelegate, NetServiceDelegate {
  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    guard browser === self.browser else { return }
    discovered.append(service)
    service.delegate = self
    os_log(
      "Found service %{public}@ host=%{public}@",
      log: log,
      type: .info,
      service.name,
      service.hostName ?? "unknown"
    )
    service.resolve(withTimeout: 5.0)
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
    guard browser === self.browser,
          let index = discovered.firstIndex(where: { $0 == service }) else { return }
    let removed = discovered.remove(at: index)
    removed.delegate = nil
    defer { removed.stop() }
    guard let txt = removed.txtRecordData(),
          let bytes = NetService.dictionary(fromTXTRecord: txt)["remoteDeviceId"],
          let id = String(data: bytes, encoding: .utf8) else { return }
    mdnsEventSink?(["remoteDeviceId": id, "monitorName": removed.name, "version": 1, "controlPort": removed.port, "isOnline": false])
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    guard discovered.contains(sender), let txtData = sender.txtRecordData() else { return }
    let txtDict = NetService.dictionary(fromTXTRecord: txtData)
    func decode(_ key: String) -> String {
      if let data = txtDict[key], let str = String(data: data, encoding: .utf8) {
        return str
      }
      return ""
    }
    var ipString: String?
    for addrData in sender.addresses ?? [] {
      addrData.withUnsafeBytes { (pointer: UnsafeRawBufferPointer) in
        let address = pointer.bindMemory(to: sockaddr.self)
        if !address.isEmpty {
          if address[0].sa_family == sa_family_t(AF_INET) {
            let data = pointer.bindMemory(to: sockaddr_in.self)
            var addr = data[0].sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN))
            ipString = String(cString: buffer)
          }
        }
      }
      if ipString != nil { break }
    }
    // Read TXT keys aligned with Android: remoteDeviceId, monitorName, monitorCertFingerprint,
    // controlPort, pairingPort, version, transport
    let remoteDeviceId = decode("remoteDeviceId")
    let monitorName = decode("monitorName").isEmpty ? sender.name : decode("monitorName")
    let controlPort = Int(decode("controlPort")) ?? sender.port
    let pairingPort = Int(decode("pairingPort")) ?? 48081
    let version = Int(decode("version")) ?? 1
    let transport = decode("transport").isEmpty ? "http-ws" : decode("transport")
    let certFingerprint = decode("monitorCertFingerprint")

    let payload: [String: Any?] = [
      "remoteDeviceId": remoteDeviceId,
      "monitorName": monitorName,
      "certFingerprint": certFingerprint,
      "controlPort": controlPort,
      "pairingPort": pairingPort,
      "version": version,
      "transport": transport,
      "ip": ipString ?? sender.hostName,
      "mdnsHostname": sender.hostName,
    ]
    mdnsEventSink?(payload)
    os_log(
      "Resolved service remoteDeviceId=%{public}@ ip=%{public}@ controlPort=%{public}d pairingPort=%{public}d transport=%{public}@",
      log: log,
      type: .info,
      remoteDeviceId,
      ipString ?? "unknown",
      controlPort,
      pairingPort,
      transport
    )
  }
}
