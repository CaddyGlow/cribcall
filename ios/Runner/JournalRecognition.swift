import Flutter
import Foundation
import TensorFlowLite

/// All interpreters and their buffers are owned by the serial inference queue.
final class JournalRecognition {
  private let queue = DispatchQueue(label: "cribcall.recognition", qos: .utility)
  private let encoder = JournalEncoder()
  private var classifier: Interpreter?
  private var labels: [String] = []
  private static let categories = [
    "Speech": "Speech", "Conversation": "Speech", "Baby cry, infant cry": "Baby crying",
    "Doorbell": "Doorbell", "Knock": "Knocking", "Door": "Door sound", "Sliding door": "Door sound",
  ]

  static func register(with messenger: FlutterBinaryMessenger) {
    let worker = JournalRecognition()
    let channel = FlutterMethodChannel(name: "cribcall/sound_classifier", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard let arg = call.arguments as? FlutterStandardTypedData else { result(FlutterMethodNotImplemented); return }
      worker.queue.async {
        let value: Any?
        do {
          switch call.method {
          case "classify": value = try worker.classify(arg.data)
          case "voice": value = try worker.voice(arg.data)
          case "faces", "enrollmentFaces": value = try worker.detectFaces(arg.data, enrollment: call.method == "enrollmentFaces")
          default: value = FlutterMethodNotImplemented
          }
        } catch {
          value = FlutterError(code: "recognition", message: error.localizedDescription, details: nil)
        }
        DispatchQueue.main.async { result(value) }
      }
    }
  }

  func detectFaces(_ image: Data, enrollment: Bool) throws -> [[AnyHashable: Any]] {
    try encoder.faces(image, enrollment: enrollment)
  }

  private func model(_ name: String) throws -> String {
    guard let path = Bundle.main.path(forResource: name, ofType: nil, inDirectory: "cribcall") else {
      throw failure("Missing bundled model " + name)
    }
    return path
  }

  private func failure(_ reason: String) -> NSError {
    NSError(domain: "CribCall.Recognition", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
  }

  private func samples(_ pcm: Data) -> [Float] {
    pcm.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
      (0..<(pcm.count / 2)).map { i in
        let bits = UInt16(p[2 * i]) | (UInt16(p[2 * i + 1]) << 8)
        return Float(Int16(bitPattern: bits)) / 32768
      }
    }
  }

  func voice(_ pcm: Data) throws -> [Double] {
    try encoder.voice(pcm).map { $0.doubleValue }
  }

  func classify(_ pcm: Data) throws -> String? {
    if classifier == nil {
      var options = Interpreter.Options()
      options.threadCount = 2
      let interpreter = try Interpreter(modelPath: model("yamnet.tflite"), options: options)
      try interpreter.allocateTensors()
      labels = try String(contentsOfFile: model("labels.txt"), encoding: .utf8)
        .components(separatedBy: .newlines)
      classifier = interpreter
    }
    let interpreter = classifier!
    let count = try interpreter.input(at: 0).shape.dimensions.reduce(1, *)
    guard count > 1 else { throw failure("Invalid sound model window.") }
    let input = samples(pcm)
    var end = input.count
    var best: Float = 0.35
    var label: String?
    while end > 0 {
      let start = max(end - count, 0)
      var window = [Float](repeating: 0, count: count)
      window.replaceSubrange((count - end + start)..<count, with: input[start..<end])
      try interpreter.copy(window.withUnsafeBytes { Data($0) }, toInputAt: 0)
      try interpreter.invoke()
      let output = try interpreter.output(at: 0).data
      output.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        for (i, score) in raw.bindMemory(to: Float.self).enumerated() {
          guard i < labels.count, let category = Self.categories[labels[i]],
                score > best, category != "Speech" || score >= 0.8 else { continue }
          best = score
          label = category
        }
      }
      if end <= count { break }
      end -= count / 2
    }
    return label
  }
}
