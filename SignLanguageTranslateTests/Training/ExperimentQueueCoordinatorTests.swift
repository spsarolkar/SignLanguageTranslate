import XCTest
@testable import SignLanguageTranslate

@MainActor
final class ExperimentQueueCoordinatorTests: XCTestCase {
    private final class Fake: ExperimentExecutor {
        var starts = 0
        var allowFinish = false
        nonisolated deinit {}
        func run(job: ExperimentJob, checkpoint: Data?, boundary: @escaping ExperimentBoundary,
                 save: @escaping ExperimentCheckpointPublisher) async throws -> ExperimentResult {
            starts += 1
            while !allowFinish {
                try await boundary(ExperimentWorkProgress())
                try await Task.sleep(for: .milliseconds(5))
            }
            try await boundary(ExperimentWorkProgress(updates: 1024, activeSeconds: 0.001))
            try await save(8, 1024, Data("fake-state-not-a-learning-result".utf8))
            return ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
                executionMode: "cpu-sparse-frozen-sgd-readout-v1", notes: ["Test executor; no learning score"])
        }
    }

    private final class ThermalBox { var level: ProcessInfo.ThermalState = .nominal; nonisolated deinit {} }

    private final class Suspended: ExperimentExecutor {
        var finish: CheckedContinuation<Void, Never>?
        nonisolated deinit {}
        func run(job: ExperimentJob, checkpoint: Data?, boundary: @escaping ExperimentBoundary,
                 save: @escaping ExperimentCheckpointPublisher) async throws -> ExperimentResult {
            await withCheckedContinuation { finish = $0 }
            return ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
                executionMode: "cpu-sparse-frozen-sgd-readout-v1", notes: ["Suspended test executor"])
        }
    }

    private func fixture(budget: ExperimentBudget = ExperimentBudget()) async throws ->
        (root: URL, store: ExperimentQueueStore, fake: Fake, worker: TrainingWorkerLifecycle,
         queue: ExperimentQueueCoordinator, box: ThermalBox, center: NotificationCenter) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coordinator-\(UUID())")
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        var job = ExperimentJob(); job.budget = budget
        _ = try await store.enqueue([job, ExperimentJob()])
        let fake = Fake(), worker = TrainingWorkerLifecycle(), box = ThermalBox(), center = NotificationCenter()
        let thermal = TrainingThermalProtection(notificationCenter: center, cooldown: .milliseconds(20), thermalState: { box.level })
        let queue = ExperimentQueueCoordinator(store: store, worker: worker, thermal: thermal,
            executor: fake, foreground: true, monitorInterval: .milliseconds(10), memory: { 0 })
        await queue.restore()
        return (root, store, fake, worker, queue, box, center)
    }

    func test_duplicateStartSchedulesOnlyOneWorkerAndStopDisarmsNext() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.queue.start(); await f.queue.start()
        try await wait { f.fake.starts == 1 }
        XCTAssertTrue(f.worker.hasWorker)
        await f.queue.stop()
        try await wait { !f.queue.isBusy }
        XCTAssertEqual(f.fake.starts, 1)
        XCTAssertFalse(f.queue.snapshot.armed)
        XCTAssertEqual(f.queue.snapshot.jobs.map(\.status), [.cancelled, .pending])
    }

    func test_manualPauseSurvivesCoolingAndForegroundUntilExplicitResume() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.queue.start(); try await wait { f.fake.starts == 1 }
        await f.queue.pause(); try await wait { f.worker.isParked }
        f.queue.setForeground(false); f.queue.setForeground(true)
        f.box.level = .serious; f.center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        try await wait { f.queue.isCooling }
        f.box.level = .nominal; f.center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        try await wait { !f.queue.isCooling }
        XCTAssertTrue(f.worker.isPaused)
        XCTAssertTrue(f.queue.snapshot.manualPause)
        XCTAssertEqual(f.fake.starts, 1)
        f.fake.allowFinish = true
        await f.queue.start()
        try await wait { f.queue.snapshot.jobs[0].status == .completed }
        await f.queue.stop(); try await wait { !f.queue.isBusy }
    }

    func test_elapsedBudgetExpiresEvenWhileManuallyPaused() async throws {
        var budget = ExperimentBudget(); budget.elapsedSeconds = 0.3
        let f = try await fixture(budget: budget); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.queue.start(); try await wait { f.fake.starts == 1 }
        await f.queue.pause()
        try await wait { f.queue.snapshot.jobs[0].status == .failed && !f.queue.isBusy }
        XCTAssertFalse(f.queue.snapshot.armed)
        XCTAssertTrue(f.queue.snapshot.jobs[0].failure?.contains("Elapsed") == true)
        XCTAssertEqual(f.fake.starts, 1)
    }

    func test_armedRelaunchRecoversButPersistedManualPauseDoesNot() async throws {
        for paused in [false, true] {
            let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
            _ = try await f.store.arm(); _ = try await f.store.beginNext()
            if paused { _ = try await f.store.pause() }
            let fresh = ExperimentQueueStore(root: f.root)
            let queue = ExperimentQueueCoordinator(store: fresh, worker: f.worker, executor: f.fake,
                foreground: true, monitorInterval: .milliseconds(10), memory: { 0 })
            await queue.restore()
            if paused {
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertEqual(f.fake.starts, 0)
                XCTAssertTrue(queue.snapshot.manualPause)
            } else {
                try await wait { f.fake.starts == 1 }
                XCTAssertEqual(queue.snapshot.jobs[0].attemptCount, 2)
            }
            await queue.stop(); try await wait { !queue.isBusy }
        }
    }

    func test_manifestWriteFailureCannotStartAWorker() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let failing = ExperimentQueueStore(root: f.root, write: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        let queue = ExperimentQueueCoordinator(store: failing, worker: f.worker, executor: f.fake,
            foreground: true, monitorInterval: .milliseconds(10), memory: { 0 })
        await queue.restore(); await queue.start()
        XCTAssertNotNil(queue.error)
        XCTAssertFalse(f.worker.hasWorker)
        XCTAssertEqual(f.fake.starts, 0)
    }

    func test_invalidAddDoesNotStopCurrentWorkerOrDisarmQueue() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.queue.start(); try await wait { f.fake.starts == 1 }
        var invalid = ExperimentJob(); invalid.settings.executor = "unsupported"
        await f.queue.enqueue([invalid])
        XCTAssertNotNil(f.queue.error)
        XCTAssertTrue(f.worker.hasWorker)
        XCTAssertFalse(f.worker.isStopping, "A rejected Add request must not stop existing work")
        XCTAssertTrue(f.queue.snapshot.armed)
        await f.queue.stop(); try await wait { !f.queue.isBusy }
    }

    func test_externalComputeAdmissionWaitsWithoutConsumingAnAttempt() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        var externalBusy = true
        f.queue.setExternalAdmission { !externalBusy }
        await f.queue.start()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(f.fake.starts, 0)
        XCTAssertEqual(f.queue.snapshot.jobs[0].attemptCount, 0)
        externalBusy = false
        try await wait { f.fake.starts == 1 }
        await f.queue.stop(); try await wait { !f.queue.isBusy }
    }

    func test_addDuringArmedRunCannotExtendItsFiniteCohort() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.queue.start(); try await wait { f.fake.starts == 1 }
        await f.queue.enqueue([ExperimentJob()])
        XCTAssertEqual(f.queue.snapshot.jobs.count, 2, "New work needs a new explicit Start after this finite batch")
        XCTAssertTrue(f.queue.snapshot.armed)
        XCTAssertFalse(f.worker.isStopping)
        await f.queue.stop(); try await wait { !f.queue.isBusy }
    }

    func test_stoppingOperationKeepsHeartbeatUntilActualReturn() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let held = Suspended()
        let queue = ExperimentQueueCoordinator(store: f.store, worker: f.worker, executor: held,
            foreground: true, monitorInterval: .milliseconds(10), memory: { 0 })
        defer { held.finish?.resume(); held.finish = nil }
        await queue.restore(); await queue.start()
        try await wait { held.finish != nil }
        let id = try XCTUnwrap(queue.snapshot.jobs.first?.id).uuidString
        await queue.stop()
        XCTAssertTrue(DeviceComputeLease.shared.isBusy())
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Experiments/Queue/diagnostics")
        var found = false
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while !found, ContinuousClock.now < end {
            if let handle = try? FileHandle(forReadingFrom: folder.appendingPathComponent("events.0.ndjson")) {
                let length = try handle.seekToEnd()
                try handle.seek(toOffset: length > 65536 ? length - 65536 : 0)
                let bytes = try handle.read(upToCount: 65536) ?? Data(); try handle.close()
                for line in bytes.split(separator: 10) {
                    if let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: String],
                       row["event"] == "heartbeat", row["job"] == id, row["worker"] == "stopping" { found = true }
                }
            }
            if !found { try await Task.sleep(for: .milliseconds(10)) }
        }
        held.finish?.resume(); held.finish = nil
        try await wait { !queue.isBusy }
        XCTAssertTrue(found, "A stopping operation still owns compute and must remain visible in heartbeat evidence")
    }

    func test_realMotionExecutorCommitsFullStateAndPortableResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("real-motion-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        var job = ExperimentJob(); job.settings.arm = .direct
        // This integration verifies the CPU pipeline, using the measured host RSS.
        // The user protocol retains its smaller 512-MiB admission limit.
        job.budget.memoryBytes = 4 * 1024 * 1024 * 1024
        _ = try await store.enqueue([job])
        let queue = ExperimentQueueCoordinator(store: store, foreground: true, monitorInterval: .milliseconds(50))
        await queue.restore(); await queue.start()
        let end = ContinuousClock.now.advanced(by: .seconds(60))
        while queue.isBusy || queue.snapshot.armed {
            if ContinuousClock.now >= end { XCTFail("Bounded CPU integration timed out"); break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await queue.stop()
        try await wait { !queue.isBusy }
        let final = try XCTUnwrap(queue.snapshot.jobs.first)
        XCTAssertEqual(final.status, .completed, final.failure ?? queue.error ?? "Missing result")
        guard final.status == .completed else { return }
        let saved = try await store.checkpointData(for: final)
        let state = try ExperimentQueueCoding.decode(MotionTrainingState.self, from: XCTUnwrap(saved))
        try state.validate(for: final)
        XCTAssertEqual(state.completedEpoch, 8)
        XCTAssertLessThan(state.history.last!.trainLoss, state.history.first!.trainLoss - 0.01)
        let files = try await store.export(), bytes = try Data(contentsOf: files.json)
        let report = try ExperimentQueueCoding.decode(ExperimentExportReport.self, from: bytes)
        XCTAssertEqual(report.results.count, 1)
        XCTAssertEqual(report.results[0].metrics["trainClips"], 128)
        XCTAssertEqual(report.results[0].metrics["testClips"], 64)
        XCTAssertTrue(report.results[0].metrics.values.allSatisfy(\.isFinite))
        let attachment = XCTAttachment(data: bytes, uniformTypeIdentifier: "public.json")
        attachment.name = "CPU motion integration result"; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("Queue did not reach expected state") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
