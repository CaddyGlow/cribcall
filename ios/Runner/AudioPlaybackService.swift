import AVFoundation
#if os(macOS)
import FlutterMacOS
#else
import Flutter
#endif

final class AudioPlaybackService {
  static let shared = AudioPlaybackService()
  private let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 2)!
  private var engine: AVAudioEngine?
  private final class Output {
    let player = AVAudioPlayerNode()
    var queuedFrames = 0
    var gain: Float = 1
  }
  private var outputs: [String: Output] = [:]

  func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "cribcall/audio_playback", binaryMessenger: messenger)
    channel.setMethodCallHandler { [self] call, result in
      let args = call.arguments as? [String: Any]
      let id = args?["outputId"] as? String ?? ""
      do {
        switch call.method {
        case "start":
          try start(id)
          result(true)
        case "write":
          guard let packet = args?["data"] as? FlutterStandardTypedData else {
            result(FlutterError(code: "pcm", message: "Missing stereo PCM.", details: nil))
            return
          }
          try write(packet.data, id: id)
          result(nil)
        case "setVolume":
          outputs[id]?.gain = max(0, min(2, (args?["volume"] as? NSNumber)?.floatValue ?? 1))
          result(nil)
        case "stop":
          stop(id)
          result(nil)
        default: result(FlutterMethodNotImplemented)
        }
      } catch {
        result(FlutterError(code: "audio_playback", message: error.localizedDescription, details: nil))
      }
    }
  }

  private func start(_ id: String) throws {
    let engine = self.engine ?? AVAudioEngine()
    self.engine = engine
    let output = outputs[id] ?? Output()
    if outputs[id] == nil {
      engine.attach(output.player)
      engine.connect(output.player, to: engine.mainMixerNode, format: format)
      outputs[id] = output
    }
    do {
      if !engine.isRunning {
#if os(iOS)
        try AudioSessionManager.shared.configureForListening()
#endif
        try engine.start()
        for active in outputs.values { active.player.play() }
      } else if !output.player.isPlaying {
        output.player.play()
      }
    } catch {
      stop(id)
      throw error
    }
  }

  static func pcmBuffer(_ pcm: Data, format: AVAudioFormat, gain: Float) -> AVAudioPCMBuffer? {
    guard !pcm.isEmpty, pcm.count % 4 == 0, pcm.count <= 6400 else { return nil }
    let frames = pcm.count / 4
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
          let output = buffer.floatChannelData else { return nil }
    buffer.frameLength = buffer.frameCapacity
    pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      for frame in 0..<frames {
        for channel in 0..<2 {
          let offset = frame * 4 + channel * 2
          let bits = UInt16(raw[offset]) | (UInt16(raw[offset + 1]) << 8)
          output[channel][frame] = min(1, max(-1, Float(Int16(bitPattern: bits)) * gain / 32768))
        }
      }
    }
    return buffer
  }

  private func write(_ pcm: Data, id: String) throws {
    guard let output = outputs[id] else { return }
    if engine?.isRunning != true { try start(id) }
    guard output.queuedFrames + pcm.count / 4 <= 3200,
          let buffer = Self.pcmBuffer(pcm, format: format, gain: output.gain) else { return }
    let frames = Int(buffer.frameLength)
    output.queuedFrames += frames
    output.player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak output] _ in
      DispatchQueue.main.async { output?.queuedFrames -= frames }
    }
  }

  private func stop(_ id: String) {
    guard let output = outputs.removeValue(forKey: id), let engine = engine else { return }
    output.player.stop()
    engine.detach(output.player)
    if outputs.isEmpty {
      engine.stop()
      self.engine = nil
#if os(iOS)
      AudioSessionManager.shared.deactivate()
#endif
    }
  }
}
