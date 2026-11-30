import AVFoundation
import Flutter

/// Captures on a single tap so sound detection and live streaming share the microphone.
final class AudioCaptureService: NSObject {
  static let shared = AudioCaptureService()
  private var engine: AVAudioEngine?
  private var requested = false
  private var generation = 0
  private var eventSink: FlutterEventSink?
  private var interruption: NSObjectProtocol?
  private var configurationChange: NSObjectProtocol?

  func hasPermission() -> Bool {
    AVAudioSession.sharedInstance().recordPermission == .granted
  }

  func requestPermission(completion: @escaping (Bool) -> Void) {
    AVAudioSession.sharedInstance().requestRecordPermission { granted in
      DispatchQueue.main.async { completion(granted) }
    }
  }

  func start() throws {
    guard !requested else { return }
    try startEngine()
    requested = true
    interruption = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let self = self, let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
      if type == AVAudioSession.InterruptionType.began.rawValue {
        self.releaseEngine()
      } else if let raw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
                AVAudioSession.InterruptionOptions(rawValue: raw).contains(.shouldResume) {
        self.resume()
      }
    }
  }

  private func resume() {
    guard requested else { return }
    releaseEngine()
    do {
      try startEngine()
    } catch {
      eventSink?(FlutterError(code: "audio_capture", message: error.localizedDescription, details: nil))
    }
  }

  private func startEngine() throws {
    try AudioSessionManager.shared.configureForMonitoring()
    do {
      let engine = AVAudioEngine()
      let input = engine.inputNode
      let format = input.outputFormat(forBus: 0)
      let channels = min(2, format.channelCount)
      guard channels > 0, format.sampleRate > 0,
            let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                       channels: channels, interleaved: true),
            let converter = AVAudioConverter(from: format, to: target) else {
        throw NSError(domain: "CribCall.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "Microphone format unavailable."])
      }

      let current = generation
      var pending = Data()
      let packetBytes = 320 * Int(channels) * MemoryLayout<Int16>.size
      input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
        let frames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / format.sampleRate))
        guard frames > 0, let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frames) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
          if supplied {
            status.pointee = .noDataNow
            return nil
          }
          supplied = true
          status.pointee = .haveData
          return buffer
        }
        guard status != .error, let bytes = output.audioBufferList.pointee.mBuffers.mData else { return }
        pending.append(bytes.assumingMemoryBound(to: UInt8.self), count: Int(output.frameLength) * Int(channels) * 2)
        while pending.count >= packetBytes {
          var packet = channels == 2 ? Data([2]) : Data()
          packet.append(contentsOf: pending.prefix(packetBytes))
          pending.removeFirst(packetBytes)
          DispatchQueue.main.async {
            guard let self = self, self.generation == current else { return }
            self.eventSink?(FlutterStandardTypedData(bytes: packet))
          }
        }
      }
      self.engine = engine
      try engine.start()
      configurationChange = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
      ) { [weak self] _ in
        guard self?.generation == current else { return }
        self?.resume()
      }
    } catch {
      releaseEngine()
      AudioSessionManager.shared.deactivate()
      throw error
    }
  }

  private func releaseEngine() {
    if let observer = configurationChange { NotificationCenter.default.removeObserver(observer) }
    configurationChange = nil
    generation += 1
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
  }

  func stop() {
    guard requested else { return }
    requested = false
    if let observer = interruption { NotificationCenter.default.removeObserver(observer) }
    interruption = nil
    releaseEngine()
    AudioSessionManager.shared.deactivate()
  }

  func setEventSink(_ sink: FlutterEventSink?) { eventSink = sink }
}

final class AudioCaptureStreamHandler: NSObject, FlutterStreamHandler {
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    AudioCaptureService.shared.setEventSink(events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    AudioCaptureService.shared.setEventSink(nil)
    return nil
  }
}
