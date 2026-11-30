import AVFoundation
import UIKit
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  @MainActor
  func testVideoKeepsMonitorAwakeUntilLastViewerStops() {
    let display = MonitorVideoDisplay()
    let app = UIApplication.shared
    let original = app.isIdleTimerDisabled
    defer { app.isIdleTimerDisabled = original }
    for baseline in [false, true] {
      app.isIdleTimerDisabled = baseline
      XCTAssertFalse(display.start("locked", foreground: false))
      display.stop("locked")
      XCTAssertEqual(app.isIdleTimerDisabled, baseline)
      XCTAssertTrue(display.start("pixel", foreground: true))
      XCTAssertTrue(display.start("pixel", foreground: true))
      XCTAssertTrue(display.start("mac", foreground: true))
      display.stop("pixel")
      display.stop("pixel")
      XCTAssertTrue(app.isIdleTimerDisabled)
      display.stop("mac")
      XCTAssertEqual(app.isIdleTimerDisabled, baseline)
    }
  }

  func testStereoPlaybackPreservesChannelsAndClipsGain() throws {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 2))
    let pcm = Data([0x00, 0x80, 0xff, 0x7f, 0x00, 0x20, 0x00, 0xe0])
    let buffer = try XCTUnwrap(AudioPlaybackService.pcmBuffer(pcm, format: format, gain: 2))
    let samples = try XCTUnwrap(buffer.floatChannelData)
    XCTAssertEqual(buffer.frameLength, 2)
    XCTAssertEqual(samples[0][0], -1)
    XCTAssertEqual(samples[1][0], 1)
    XCTAssertEqual(samples[0][1], 0.5)
    XCTAssertEqual(samples[1][1], -0.5)
    XCTAssertNil(AudioPlaybackService.pcmBuffer(Data([0, 0]), format: format, gain: 1))
  }

  func testBundledRecognitionModelsRunOffline() throws {
    let inference = JournalRecognition()
    let pcm = Data(repeating: 0, count: 32000)
    XCTAssertNil(try inference.classify(pcm))
    XCTAssertFalse(try inference.voice(pcm).isEmpty)
    let image = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 320)).jpegData(withCompressionQuality: 0.8) { ctx in
      UIColor.black.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
    }
    XCTAssertTrue(try inference.detectFaces(image, enrollment: false).isEmpty)
  }
}
