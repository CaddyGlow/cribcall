import Flutter
import UIKit
import UserNotifications
import os.log

@main
@objc class AppDelegate: FlutterAppDelegate {
  // MARK: - mDNS
  private let serviceType = "_baby-monitor._tcp."
  private var advertiser: NetService?
  private let log = OSLog(subsystem: "com.cribcall.cribcall", category: "app_delegate")

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let controller: FlutterViewController = window?.rootViewController as! FlutterViewController
    let messenger = controller.binaryMessenger

    // Setup all platform channels
    setupMdnsChannels(messenger: messenger)
    setupAudioChannels(messenger: messenger)
    AudioPlaybackService.shared.register(with: messenger)
    MonitorHardware.shared.register(with: messenger)
    JournalRecognition.register(with: messenger)
    CameraBridge.register(with: messenger)
    UNUserNotificationCenter.current().delegate = self

    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // MARK: - mDNS Channels

  private func setupMdnsChannels(messenger: FlutterBinaryMessenger) {
    let mdnsChannel = FlutterMethodChannel(name: "cribcall/mdns", binaryMessenger: messenger)
    let mdnsEvents = FlutterEventChannel(name: "cribcall/mdns_events", binaryMessenger: messenger)

    mdnsChannel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "startAdvertise":
        if let args = call.arguments as? [String: Any] {
          self?.startAdvertise(args: args)
        }
        result(nil)
      case "stop":
        self?.stopAdvertising()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    mdnsEvents.setStreamHandler(BonjourBrowser())
  }

  // MARK: - Audio Channels

  private func setupAudioChannels(messenger: FlutterBinaryMessenger) {
    let audioChannel = FlutterMethodChannel(name: "cribcall/audio", binaryMessenger: messenger)
    let audioEvents = FlutterEventChannel(name: "cribcall/audio_events", binaryMessenger: messenger)

    audioChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "hasPermission":
        result(AudioCaptureService.shared.hasPermission())

      case "requestPermission":
        AudioCaptureService.shared.requestPermission { granted in
          result(granted)
        }

      case "start":
        do {
          try AudioCaptureService.shared.start()
          result(nil)
        } catch {
          result(FlutterError(code: "audio_capture", message: error.localizedDescription, details: nil))
        }

      case "stop":
        AudioCaptureService.shared.stop()
        result(nil)

      default:
        result(FlutterMethodNotImplemented)
      }
    }

    audioEvents.setStreamHandler(AudioCaptureStreamHandler())
  }

  // MARK: - mDNS Implementation

  private func startAdvertise(args: [String: Any]) {
    stopAdvertising()
    let controlPort = args["controlPort"] as? Int ?? 48080
    let pairingPort = args["pairingPort"] as? Int ?? 48081
    let remoteDeviceId = args["remoteDeviceId"] as? String ?? ""
    let monitorName = args["monitorName"] as? String ?? "monitor"
    // DNS-SD instance names occupy one label (63 UTF-8 bytes).
    var name = ""
    for character in "\(monitorName)-\(remoteDeviceId)" {
      if name.utf8.count + String(character).utf8.count > 63 { break }
      name.append(character)
    }
    os_log(
      "Starting mDNS advertise name=%{public}@ controlPort=%{public}d remoteDeviceId=%{public}@",
      log: log,
      type: .info,
      name,
      controlPort,
      remoteDeviceId
    )
    advertiser = NetService(domain: "local.", type: serviceType, name: name, port: Int32(controlPort))
    // TXT record keys aligned with Android: remoteDeviceId, monitorName, monitorCertFingerprint,
    // controlPort, pairingPort, version, transport
    let txt: [String: Data] = [
      "remoteDeviceId": remoteDeviceId.data(using: .utf8) ?? Data(),
      "monitorName": monitorName.data(using: .utf8) ?? Data(),
      "monitorCertFingerprint": (args["certFingerprint"] as? String ?? "").data(using: .utf8) ?? Data(),
      "controlPort": "\(controlPort)".data(using: .utf8) ?? Data(),
      "pairingPort": "\(pairingPort)".data(using: .utf8) ?? Data(),
      "version": "\(args["version"] ?? 1)".data(using: .utf8) ?? Data(),
      "transport": "http-ws".data(using: .utf8) ?? Data(),
    ]
    advertiser?.setTXTRecord(NetService.data(fromTXTRecord: txt))
    advertiser?.publish()
  }

  private func stopAdvertising() {
    advertiser?.stop()
    advertiser = nil
  }

}
