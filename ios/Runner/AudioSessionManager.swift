import AVFoundation

final class AudioSessionManager {
  static let shared = AudioSessionManager()

  func configureForMonitoring() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
    try session.setPreferredSampleRate(16000)
    try session.setPreferredIOBufferDuration(0.02)
    try session.setActive(true)
    if #available(iOS 14.0, *),
       let input = session.currentRoute.inputs.first(where: { $0.portType == .builtInMic }),
       let source = input.dataSources?.first(where: { $0.supportedPolarPatterns?.contains(.stereo) == true }) {
      try? source.setPreferredPolarPattern(.stereo)
      try? input.setPreferredDataSource(source)
      try? session.setPreferredInputNumberOfChannels(2)
    }
  }

  func configureForListening() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    try session.setActive(true)
  }

  func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
  }
}
