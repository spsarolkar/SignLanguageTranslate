import XCTest
@testable import SignLanguageTranslate

@MainActor
final class DeviceComputeLeaseTests: XCTestCase {
    func test_visionEntryRejectsForeignComputeBeforeReadingVideo() async throws {
        let owner = UUID()
        XCTAssertTrue(DeviceComputeLease.shared.acquire(owner))
        defer { DeviceComputeLease.shared.release(owner) }
        do {
            _ = try await VideoFeatureExtractionService().extractFeatures(from: URL(fileURLWithPath: "/__missing_video__"))
            XCTFail("Vision must reject overlap")
        } catch DeviceComputeError.busy { }
        catch { XCTFail("Admission must precede decoding: \(error)") }
    }
    func test_unknownOrOldOwnerCannotReleaseCurrentReservation() {
        let lease = DeviceComputeLease()
        let first = UUID(), second = UUID()
        XCTAssertTrue(lease.acquire(first))
        XCTAssertTrue(lease.acquire(first))
        XCTAssertFalse(lease.acquire(second))
        lease.release(second)
        XCTAssertTrue(lease.isBusy())
        lease.release(first)
        XCTAssertTrue(lease.acquire(second))
        lease.release(first)
        XCTAssertTrue(lease.isBusy())
        lease.release(second)
        XCTAssertFalse(lease.isBusy())
    }

    func test_inferenceLoadRejectsForeignComputeBeforeReadingCheckpoint() async throws {
        let owner = UUID()
        XCTAssertTrue(DeviceComputeLease.shared.acquire(owner))
        defer { DeviceComputeLease.shared.release(owner) }
        do {
            try await InferenceEngine().loadModel(from: URL(fileURLWithPath: "/__missing_checkpoint__"))
            XCTFail("Must reject foreign computation")
        } catch DeviceComputeError.busy { }
        catch { XCTFail("Admission must precede checkpoint reading: \(error)") }
    }

    func test_twoLifecycleInstancesCannotOwnDeviceWorkTogether() async throws {
        let first = TrainingWorkerLifecycle(), second = TrainingWorkerLifecycle()
        XCTAssertTrue(first.start { while await first.waitUntilRunnable() { try? await Task.sleep(for: .milliseconds(5)) } })
        defer { first.stop(); second.stop() }
        XCTAssertFalse(second.start {}, "A second lifecycle must not schedule compute")
        first.stop()
        try await wait { !first.hasWorker }
        XCTAssertTrue(second.start {})
        try await wait { !second.hasWorker }
    }

    func test_benchmarkCannotReserveDeviceUntilStoppedOperationActuallyReturns() async throws {
        let worker = TrainingWorkerLifecycle()
        var finish: CheckedContinuation<Void, Never>?
        XCTAssertTrue(worker.start { await withCheckedContinuation { finish = $0 } })
        try await wait { finish != nil }
        worker.stop()
        let admitted = FlyExperimentGate.begin()
        XCTAssertFalse(admitted, "Stop is a request, not proof that computation has returned")
        if admitted { FlyExperimentGate.end() }
        finish?.resume()
        try await wait { !worker.hasWorker }
        XCTAssertTrue(FlyExperimentGate.begin())
        FlyExperimentGate.end()
    }

    func test_checkpointPreparationRejectsDifferentWorkerBeforeLoading() async throws {
        let worker = TrainingWorkerLifecycle()
        let manager = TrainingSessionManager(config: .default)
        worker.start { while await worker.waitUntilRunnable() { try? await Task.sleep(for: .milliseconds(5)) } }
        defer { worker.stop() }
        var loaded = false
        do {
            try await manager.prepareCheckpointResume(load: { loaded = true; return 1 }, start: { _ in })
            XCTFail("Foreign worker must block checkpoint allocation")
        } catch { }
        XCTAssertFalse(loaded)
        worker.stop()
        try await wait { !worker.hasWorker }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("Worker did not reach expected state") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
