import AVFoundation
import CoreMotion
import CoreLocation
import SystemConfiguration.CaptiveNetwork
import Flutter
import Network
import UIKit

/// Each viewer holds its own claim while streaming video from the room phone.
final class MonitorVideoDisplay {
  private var sessions = Set<String>()
  private var previousIdleTimerDisabled = false

  func start(_ session: String, foreground: Bool) -> Bool {
    guard foreground else { return false }
    if sessions.isEmpty {
      previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
      UIApplication.shared.isIdleTimerDisabled = true
    }
    sessions.insert(session)
    return true
  }

  func stop(_ session: String) {
    guard sessions.remove(session) != nil, sessions.isEmpty else { return }
    UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled
  }
}

final class MonitorHardware {
  static let shared = MonitorHardware()
  private let network = NWPathMonitor()
  private lazy var location = CLLocationManager()
  private let motion = CMMotionManager()
  private var gyroRequests = [([Double]?) -> Void]()
  private var sampleID = 0
  private var overlay: UIView?
  private var screenSession: String?
  private var brightness: CGFloat = 0
  private let videoDisplay = MonitorVideoDisplay()

  func register(with messenger: FlutterBinaryMessenger) {
    network.start(queue: DispatchQueue(label: "cribcall.network"))
    NotificationCenter.default.addObserver(self, selector: #selector(clearScreen),
      name: UIApplication.willResignActiveNotification, object: nil)
    FlutterMethodChannel(name: "cribcall/monitor_video", binaryMessenger: messenger)
      .setMethodCallHandler { [self] call, result in
        guard let session = call.arguments as? String else {
          result(FlutterError(code: "session", message: "Camera session missing.", details: nil))
          return
        }
        switch call.method {
        case "start":
          if videoDisplay.start(session, foreground: UIApplication.shared.applicationState == .active) {
            result(nil)
          } else {
            result(FlutterError(code: "camera_background",
              message: "Unlock the room iPhone and open CribCall to watch video. You can still listen while it is locked.",
              details: nil))
          }
        case "stop":
          videoDisplay.stop(session)
          result(nil)
        default: result(FlutterMethodNotImplemented)
        }
      }
    FlutterMethodChannel(name: "cribcall/monitor_status", binaryMessenger: messenger)
      .setMethodCallHandler { [self] call, result in
        guard ["summary", "snapshot"].contains(call.method) else { result(FlutterMethodNotImplemented); return }
        let device = UIDevice.current
        let wasMonitoring = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        var info: [String: Any] = ["platform": "ios"]
        if device.batteryLevel >= 0 { info["battery"] = Int((device.batteryLevel * 100).rounded()) }
        if device.batteryState != .unknown {
          info["plugged"] = [.charging, .full].contains(device.batteryState)
        }
        device.isBatteryMonitoringEnabled = wasMonitoring
        let path = network.currentPath
        if path.status != .satisfied { info["network"] = "Offline" }
        else if path.usesInterfaceType(.wifi) { info["network"] = "Wi-Fi" }
        else if path.usesInterfaceType(.cellular) { info["network"] = "Cellular" }
        else if path.usesInterfaceType(.wiredEthernet) { info["network"] = "Ethernet" }
        else { info["network"] = "Other" }
        if call.method == "snapshot", path.usesInterfaceType(.wifi) {
          // Fetch identifiers only for an explicitly opened, paired monitor status panel.
          if CLLocationManager.authorizationStatus() == .notDetermined,
             UIApplication.shared.applicationState == .active {
            location.requestWhenInUseAuthorization()
          }
          if let interfaces = CNCopySupportedInterfaces() as? [String] {
            for interface in interfaces {
              guard let networkInfo = CNCopyCurrentNetworkInfo(interface as CFString) as? [String: Any],
                    let ssid = networkInfo[kCNNetworkInfoKeySSID as String] as? String,
                    let bssid = networkInfo[kCNNetworkInfoKeyBSSID as String] as? String,
                    !ssid.isEmpty, bssid != "00:00:00:00:00:00" else { continue }
              info["ssid"] = ssid
              info["bssid"] = bssid
              break
            }
          }
        }
        guard call.method == "snapshot", motion.isGyroAvailable else { result(info); return }
        readGyro { rates in
          if let rates = rates { info["gyro"] = rates }
          result(info)
        }
      }
    FlutterMethodChannel(name: "cribcall/device_info", binaryMessenger: messenger)
      .setMethodCallHandler { call, result in
        switch call.method {
        case "moviesDirectory":
          result(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path)
        case "concurrentCameraPair": result(CameraBridge.concurrentCameraPair())
        case "pairingLanInterfaces":
          let interfaces = self.network.currentPath.availableInterfaces
          let wifi = interfaces.filter { $0.type == .wifi }
          let ethernet = interfaces.filter { $0.type == .wiredEthernet }
          result((wifi + ethernet).map(\.name))
        case "getDeviceName": result(UIDevice.current.name)
        default: result(FlutterMethodNotImplemented)
        }
      }
    FlutterMethodChannel(name: "cribcall/camera_light", binaryMessenger: messenger)
      .setMethodCallHandler { [self] call, result in
        let args = call.arguments as? [String: Any]
        guard let session = args?["session"] as? String else {
          result(FlutterError(code: "session", message: "Camera session missing.", details: nil)); return
        }
        let level = args?["level"] as? Int
        if let level = level, !(0...100).contains(level) {
          result(FlutterError(code: "level", message: "Brightness must be between 0 and 100.", details: nil)); return
        }
        switch call.method {
        case "clear":
          if screenSession == session { clearScreen() }
          result(nil)
        case "screen":
          if let level = level {
            guard screenSession == nil || screenSession == session else {
              result(FlutterError(code: "busy", message: "Another viewer controls the screen light.", details: nil)); return
            }
            if level == 0 { clearScreen() }
            else {
              guard UIApplication.shared.applicationState == .active,
                    let window = (UIApplication.shared.delegate as? AppDelegate)?.window else {
                result(FlutterError(code: "screen", message: "Unlock the room iPhone to use its screen light.", details: nil)); return
              }
              if overlay == nil {
                brightness = window.screen.brightness
                let view = UIView(frame: window.bounds)
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.backgroundColor = .white
                let tap = UITapGestureRecognizer(target: self, action: #selector(clearScreen))
                view.addGestureRecognizer(tap)
                window.addSubview(view)
                overlay = view
              }
              window.screen.brightness = CGFloat(level) / 100
              screenSession = session
            }
          }
          result(["max": 100, "level": (overlay?.window).map { Int(($0.screen.brightness * 100).rounded()) } ?? 0])
        case "torch":
          guard let track = args?["track"] as? String, let device = CameraBridge.device(forTrack: track),
                device.hasTorch, device.isTorchAvailable else {
            result(FlutterError(code: "torch", message: "The active camera has no available flashlight.", details: nil)); return
          }
          do {
            if let level = level {
              try device.lockForConfiguration()
              defer { device.unlockForConfiguration() }
              if level == 0 { device.torchMode = .off }
              else { try device.setTorchModeOn(level: Float(level) / 100) }
            }
            result(["max": 100, "level": Int((device.torchLevel * 100).rounded())])
          } catch { result(FlutterError(code: "torch", message: error.localizedDescription, details: nil)) }
        default: result(FlutterMethodNotImplemented)
        }
      }
  }

  private func readGyro(_ callback: @escaping ([Double]?) -> Void) {
    gyroRequests.append(callback)
    guard gyroRequests.count == 1 else { return }
    sampleID += 1
    let id = sampleID
    func finish(_ values: [Double]?) {
      guard sampleID == id, !gyroRequests.isEmpty else { return }
      motion.stopGyroUpdates()
      let requests = gyroRequests
      gyroRequests.removeAll()
      for request in requests { request(values) }
    }
    motion.startGyroUpdates(to: .main) { data, _ in
      finish(data.map { [$0.rotationRate.x, $0.rotationRate.y, $0.rotationRate.z] })
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish(nil) }
  }

  @objc private func clearScreen() {
    guard let overlay = overlay else { return }
    overlay.window?.screen.brightness = brightness
    overlay.removeFromSuperview()
    self.overlay = nil
    screenSession = nil
  }
}
