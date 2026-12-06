import XCTest
@testable import SignLanguageTranslate

final class ExperimentQueueExportTests: XCTestCase {
    func test_diagnosticExportIncludesLifecycleAndDropsUnapprovedFields() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-diag-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        let folder = root.appendingPathComponent("diagnostics")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let row = ["event": "scene", "timestamp": "2026-10-31T00:00:00.000Z", "state": "active", "token": "fixture-secret"]
        var bytes = try JSONSerialization.data(withJSONObject: row); bytes.append(10)
        try bytes.write(to: folder.appendingPathComponent("events.0.ndjson"))
        let exported = try await store.export()
        let logs = try XCTUnwrap(exported.diagnostics)
        let text = try String(contentsOf: logs, encoding: .utf8)
        XCTAssertTrue(text.contains("scene")); XCTAssertTrue(text.contains("active"))
        XCTAssertFalse(text.contains("fixture-secret"))
    }

    func test_exportEmbedsResultsAndQuotesFailedCancelledAndPendingJobsWithoutMutatingQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue((0..<4).map { _ in ExperimentJob() }); _ = try await store.arm()
        let first = try await store.beginNext(), job = try XCTUnwrap(first)
        let token = try XCTUnwrap(job.token)
        _ = try await store.progress(token, updates: 1024, activeSeconds: 1, wallSeconds: 2)
        _ = try await store.checkpoint(token, epoch: 8, modelUpdates: 1024, payload: Data("fixture-state".utf8))
        let result = ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
            executionMode: "cpu-sparse-frozen-sgd-readout-v1", metrics: ["testAccuracy": 0.75], notes: ["Export fixture; no learning measurement"])
        let file = try await store.stageResult(token, result: result)
        _ = try await store.complete(token, result: file)
        let next = try await store.beginNext(), second = try XCTUnwrap(next?.token)
        _ = try await store.fail(second, message: "reason, \"quoted\"\nnext line")
        _ = try await store.arm()
        _ = try await store.beginNext(); _ = try await store.stop()
        let before = try await store.view()
        let exported = try await store.export()
        let report = try ExperimentQueueCoding.decode(ExperimentExportReport.self, from: Data(contentsOf: exported.json))
        XCTAssertEqual(report.queue.jobs.map(\.status), [.completed, .failed, .cancelled, .pending])
        XCTAssertEqual(report.results[0].metrics["testAccuracy"], 0.75)
        XCTAssertEqual(report.results[0].attemptID, token.attemptID)
        let csv = try String(contentsOf: exported.csv, encoding: .utf8)
        XCTAssertTrue(csv.contains("\"reason, \"\"quoted\"\"\nnext line\""))
        let after = try await store.view()
        XCTAssertEqual(after, before)
    }
}
