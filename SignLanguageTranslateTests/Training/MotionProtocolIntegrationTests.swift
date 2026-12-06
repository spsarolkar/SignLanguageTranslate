import XCTest
@testable import SignLanguageTranslate

@MainActor
final class MotionProtocolIntegrationTests: XCTestCase {
    override func tearDown() async throws {
        try await waitForDeviceComputeTeardown()
        try await super.tearDown()
    }

    func test_nineJobProtocolKeepsActualInputsMatchedAndExportsEveryArm() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("motion-protocol-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        var jobs = [ExperimentJob]()
        for seed: UInt64 in [11, 29, 47] { for arm in MotionExperimentArm.allCases {
            var job = ExperimentJob(); job.settings.seed = seed; job.settings.arm = arm
            // Isolate correctness from other tests' retained host memory. Actual
            // RSS is measured/exported; the product protocol's limit is512MiB.
            job.budget.memoryBytes = 4 * 1024 * 1024 * 1024
            jobs.append(job)
        } }
        _ = try await store.enqueue(jobs)
        let queue = ExperimentQueueCoordinator(store: store, foreground: true, monitorInterval: .milliseconds(50))
        await queue.restore(); await queue.start()
        let end = ContinuousClock.now.advanced(by: .seconds(180))
        while queue.isBusy || queue.snapshot.armed {
            if ContinuousClock.now >= end { XCTFail("Fixed motion protocol exceeded integration wall limit"); break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await queue.stop()
        let drain = ContinuousClock.now.advanced(by: .seconds(3))
        while queue.isBusy, ContinuousClock.now < drain { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(queue.isBusy)
        let files = try await store.export(), bytes = try Data(contentsOf: files.json)
        let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
        attachment.name = "Fixed nine-job motion protocol"; attachment.lifetime = .keepAlways; add(attachment)
        let report = try ExperimentQueueCoding.decode(ExperimentExportReport.self, from: bytes)
        XCTAssertEqual(report.queue.jobs.filter { $0.status == .completed }.count, 9,
                       report.queue.jobs.compactMap(\.failure).joined(separator: "; "))
        XCTAssertEqual(report.results.count, 9)
        guard report.results.count == 9 else { return }
        for seed in ["11", "29", "47"] {
            let arms = report.results.filter { $0.context["seed"] == seed }
            XCTAssertEqual(Set(arms.compactMap { $0.context["arm"] }), Set(["fly", "shuffled", "direct"]))
            for key in ["trainInputSHA256", "validationInputSHA256", "testInputSHA256"] {
                XCTAssertEqual(Set(arms.compactMap { $0.context[key] }).count, 1, "Actual pixel input differs across controls")
            }
            let circuits = arms.filter { $0.context["arm"] != "direct" }
            XCTAssertEqual(Set(circuits.compactMap { $0.context["startingReadoutSHA256"] }).count, 1)
            for result in arms {
                XCTAssertEqual(result.history.count, 8)
                XCTAssertEqual(result.metrics["testClips"], 64)
                XCTAssertNotNil(result.metrics["reversedOriginalLabelAccuracy"])
                XCTAssertNotNil(result.metrics["zeroFeatureAccuracy"])
                XCTAssertTrue(result.metrics.values.allSatisfy(\.isFinite))
            }
        }
    }
}
