import AVFoundation
import XCTest
@testable import CribCall

final class RunnerTests: XCTestCase {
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
    XCTAssertNil(AudioPlaybackService.pcmBuffer(Data([0]), format: format, gain: 1))
  }

  func testDiscoverMonitorWithBonjourHostnameAndPairingPort() {
    let id = UUID().uuidString
    let service = NetService(domain: "local.", type: "_baby-monitor._tcp.",
                             name: "CribCall Test " + String(id.prefix(8)), port: 48123)
    let txt = ["remoteDeviceId": id, "monitorName": "Test room",
               "monitorCertFingerprint": "test-fingerprint", "pairingPort": "48124"]
    service.setTXTRecord(NetService.data(fromTXTRecord: txt.mapValues { Data($0.utf8) }))
    let browser = BonjourBrowser()
    let resolved = expectation(description: "Monitor resolved on the local network")
    var received = false
    browser.startBrowse { event in
      guard !received, let record = event as? [String: Any?],
            record["remoteDeviceId"] as? String == id else { return }
      received = true
      XCTAssertEqual(record["certFingerprint"] as? String, "test-fingerprint")
      XCTAssertEqual(record["controlPort"] as? Int, 48123)
      XCTAssertEqual(record["pairingPort"] as? Int, 48124)
      let hostname = (record["mdnsHostname"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
      XCTAssertTrue(hostname?.lowercased().hasSuffix(".local") == true)
      resolved.fulfill()
    }
    defer { service.stop(); browser.stopBrowsing() }
    service.publish()
    wait(for: [resolved], timeout: 15)
  }
}
