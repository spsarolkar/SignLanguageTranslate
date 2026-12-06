import XCTest
@testable import SignLanguageTranslate

final class ExperimentDiagnosticsTests: XCTestCase {
    func test_eventKeepsObservationTimeRatherThanActorDrainTime() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diag-time-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnostics = ExperimentDiagnostics(root: root)
        await diagnostics.record("scene", at: Date(timeIntervalSince1970: 42))
        let data = try Data(contentsOf: root.appendingPathComponent("events.0.ndjson"))
        let event = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(event["timestamp"], "1970-01-01T00:00:42.000Z")
    }

    func test_rotatingLogsAreBoundedAndRejectUnapprovedMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diag-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnostics = ExperimentDiagnostics(root: root, maxBytes: 512)
        for _ in 0..<30 {
            await diagnostics.record("transition", values: ["state": String(repeating: "r", count: 200), "token": "do-not-export"])
        }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertLessThanOrEqual(files.count, 3)
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let data = try Data(contentsOf: file)
            XCTAssertLessThanOrEqual(data.count, 512)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("do-not-export"))
        }
    }
}
