import Flutter
import UIKit
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {

  func testSharedPathsResolveValidContainerLocations() {
    let container = SharedPaths.containerURL
    XCTAssertFalse(container.path.isEmpty)
    XCTAssertEqual(SharedPaths.configURL.lastPathComponent, "config.yaml")
    XCTAssertEqual(SharedPaths.logDirectoryURL.lastPathComponent, "logs")
    XCTAssertEqual(SharedPaths.extensionLogURL.lastPathComponent, "extension.jsonl")
    XCTAssertEqual(SharedPaths.tunnelBundleID, "com.clashforge.clashforgeMobile.PacketTunnel")
  }

  func testLogLineEncodesAndroidCompatibleJsonSchema() throws {
    let encoded = LogLine.encode(
      level: "info",
      component: "vpn",
      message: "Tunnel start requested",
      fields: ["fd": 7, "stack": "system"]
    )
    let data = try XCTUnwrap(encoded.data(using: .utf8))
    let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(obj["level"] as? String, "info")
    XCTAssertEqual(obj["component"] as? String, "vpn")
    XCTAssertEqual(obj["message"] as? String, "Tunnel start requested")
    XCTAssertNotNil(obj["ts"] as? Int)
    let fields = try XCTUnwrap(obj["fields"] as? [String: Any])
    XCTAssertEqual(fields["fd"] as? Int, 7)
    XCTAssertEqual(fields["stack"] as? String, "system")
  }

  func testLogEventBridgeStreamsAppAndExtensionEvents() throws {
    let fm = FileManager.default
    try fm.createDirectory(at: SharedPaths.logDirectoryURL, withIntermediateDirectories: true)
    try? fm.removeItem(at: SharedPaths.extensionLogURL)
    defer { try? fm.removeItem(at: SharedPaths.extensionLogURL) }

    let bridge = LogEventBridge()
    let receivedAppLog = expectation(description: "app log emitted")
    let receivedExtLog = expectation(description: "extension jsonl tailed")

    let err = bridge.onListen(withArguments: nil) { event in
      guard let text = event as? String else { return }
      if text.contains("sim-app-ping") {
        receivedAppLog.fulfill()
      }
      if text.contains("sim-ext-ping") {
        receivedExtLog.fulfill()
      }
    }
    XCTAssertNil(err)

    bridge.info("vpn", "sim-app-ping")
    let extLine = LogLine.encode(level: "info", component: "mihomo", message: "sim-ext-ping") + "\n"
    try extLine.write(to: SharedPaths.extensionLogURL, atomically: true, encoding: .utf8)

    wait(for: [receivedAppLog, receivedExtLog], timeout: 3.0)
    XCTAssertNil(bridge.onCancel(withArguments: nil))
  }
}
