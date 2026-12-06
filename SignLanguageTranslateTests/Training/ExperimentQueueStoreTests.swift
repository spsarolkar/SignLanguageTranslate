import XCTest
@testable import SignLanguageTranslate

final class ExperimentQueueStoreTests: XCTestCase {
    func test_newTemporaryRootCanReopenItsPublishedArtifacts() async throws {
        // Do not create the root before constructing the store. On physical
        // iOS, resolving an existing leaf can change the container path alias.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-alias-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()]); _ = try await store.arm()
        let next = try await store.beginNext(), token = try XCTUnwrap(next?.token)
        _ = try await store.progress(token, updates: 128, activeSeconds: 1, wallSeconds: 1)
        _ = try await store.checkpoint(token, epoch: 1, modelUpdates: 128, payload: Data("committed".utf8))
        let fresh = ExperimentQueueStore(root: root)
        let restored = try await fresh.load()
        let payload = try await fresh.checkpointData(for: restored.jobs[0])
        XCTAssertEqual(payload, Data("committed".utf8))
        let exported = try await fresh.export()
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.json.path))
    }

    func test_storeRejectsAppendingToAnArmedCohort() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()]); _ = try await store.arm()
        do { _ = try await store.enqueue([ExperimentJob()]); XCTFail("Armed cohort must remain fixed") } catch { }
        let state = try await store.view()
        XCTAssertEqual(state.jobs.count, 1)
        XCTAssertTrue(state.armed)
    }

    func test_computeAndCheckpointTimesSurviveReloadWithoutHeartbeatInventingProgress() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()]); _ = try await store.arm()
        let job = try await store.beginNext(), token = try XCTUnwrap(job?.token)
        let progress = try await store.progress(token, updates: 128, activeSeconds: 1, wallSeconds: 1)
        let time = try XCTUnwrap(progress.jobs[0].lastComputeProgressAt)
        let heartbeat = try await store.progress(token, updates: 0, activeSeconds: 0, wallSeconds: 2)
        XCTAssertEqual(heartbeat.jobs[0].lastComputeProgressAt, time)
        let saved = try await store.checkpoint(token, epoch: 1, modelUpdates: 128, payload: Data("state".utf8))
        XCTAssertNotNil(saved.jobs[0].lastCheckpointAt)
        let restored = try await ExperimentQueueStore(root: root).load()
        XCTAssertEqual(try XCTUnwrap(restored.jobs[0].lastComputeProgressAt).timeIntervalSince1970, time.timeIntervalSince1970, accuracy: 0.001)
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-test-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func test_manifestReloadPreservesManualPauseAndCommittedCheckpoint() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root)
        _ = try await store.load()
        let job = ExperimentJob()
        _ = try await store.enqueue([job])
        _ = try await store.arm()
        let nextJob = try await store.beginNext()
        let started = try XCTUnwrap(nextJob)
        let token = try XCTUnwrap(started.token)
        _ = try await store.progress(token, updates: 128, activeSeconds: 1, wallSeconds: 1)
        _ = try await store.checkpoint(token, epoch: 1, modelUpdates: 128, payload: Data("full-state".utf8))
        _ = try await store.pause()
        let reloadedStore = ExperimentQueueStore(root: root)
        let restored = try await reloadedStore.load()
        XCTAssertTrue(restored.manualPause)
        XCTAssertTrue(restored.armed)
        XCTAssertEqual(restored.jobs[0].completedEpochs, 1)
        XCTAssertEqual(restored.jobs[0].status, .recovering)
        let data = try await reloadedStore.checkpointData(for: restored.jobs[0])
        XCTAssertEqual(data, Data("full-state".utf8))
        let next = try await reloadedStore.beginNext()
        XCTAssertNil(next, "Persisted manual Pause must block automatic recovery")
    }

    func test_stopDisarmsAndLateCheckpointCannotAffectPendingJob() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root)
        _ = try await store.load(); _ = try await store.enqueue([ExperimentJob(), ExperimentJob()])
        _ = try await store.arm()
        let started = try await store.beginNext()
        let token = try XCTUnwrap(started?.token)
        _ = try await store.stop()
        do {
            _ = try await store.checkpoint(token, epoch: 1, modelUpdates: 128, payload: Data())
            XCTFail("Cancelled attempt must not publish a checkpoint")
        } catch { }
        let state = try await store.view()
        XCTAssertFalse(state.armed)
        XCTAssertEqual(state.jobs.map(\.status), [.cancelled, .pending])
        XCTAssertNil(state.jobs[1].checkpoint)
        let next = try await store.beginNext()
        XCTAssertNil(next)
    }

    func test_failedAtomicWriteDoesNotPublishNewControlState() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root)
        _ = try await store.load(); _ = try await store.enqueue([ExperimentJob()])
        let before = try Data(contentsOf: root.appendingPathComponent("manifest.json"))
        let failing = ExperimentQueueStore(root: root, write: { _, _ in throw CocoaError(.fileWriteNoPermission) })
        _ = try await failing.load()
        do { _ = try await failing.arm(); XCTFail("Expected write failure") } catch { }
        let state = try await failing.view()
        XCTAssertFalse(state.armed)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("manifest.json")), before)
    }

    func test_corruptManifestAndUnknownSchemaFailWithoutReplacement() async throws {
        for bytes in [Data("broken".utf8), try ExperimentQueueCoding.encode(ExperimentQueueSnapshot(schema: 99))] {
            let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("manifest.json")
            try bytes.write(to: url)
            do { _ = try await ExperimentQueueStore(root: root).load(); XCTFail("Expected rejection") } catch { }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func test_attentionMarkerBlocksCachedReloadAndRearming() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()])
        let marker = root.appendingPathComponent("requires-attention")
        try Data("interrupted publication".utf8).write(to: marker)
        do { _ = try await store.load(); XCTFail("Cached state must not bypass attention") } catch { }
        do { _ = try await store.arm(); XCTFail("Rearming must not overwrite attention marker") } catch { }
        let state = try await store.view()
        XCTAssertFalse(state.armed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func test_unsupportedExecutorAndNonfiniteOrUnlimitedBudgetsRejectBeforeAdmission() async throws {
        var invalid = [ExperimentJob]()
        var job = ExperimentJob(); job.settings.executor = "unknown"; invalid.append(job)
        job = ExperimentJob(); job.budget.activeSeconds = .infinity; invalid.append(job)
        job = ExperimentJob(); job.budget.elapsedSeconds = 0; invalid.append(job)
        job = ExperimentJob(); job.budget.maxAttempts = 0; invalid.append(job)
        job = ExperimentJob(); job.budget.memoryBytes = Int.max; invalid.append(job)
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        for job in invalid {
            do { _ = try await store.enqueue([job]); XCTFail("Expected validation failure") } catch { }
        }
        let state = try await store.view(); XCTAssertTrue(state.jobs.isEmpty)
    }

    func test_unreferencedGenerationIsIgnoredAndReferencedCorruptionFailsClosed() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()]); _ = try await store.arm()
        let started = try await store.beginNext(); let token = try XCTUnwrap(started?.token)
        _ = try await store.progress(token, updates: 128, activeSeconds: 1, wallSeconds: 1)
        let state = try await store.checkpoint(token, epoch: 1, modelUpdates: 128, payload: Data("committed".utf8))
        let reference = try XCTUnwrap(state.jobs[0].checkpoint)
        try Data("orphan".utf8).write(to: root.appendingPathComponent("orphan.json"))
        let restored = try await ExperimentQueueStore(root: root).load()
        XCTAssertEqual(restored.jobs[0].checkpoint, reference)
        try Data("corrupt".utf8).write(to: root.appendingPathComponent(reference.path))
        do { _ = try await ExperimentQueueStore(root: root).load(); XCTFail("Must reject changed generation") } catch { }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(reference.path).path))
    }

    func test_checkpointCannotEscapeThroughSymlink() async throws {
        let root = try folder(), outside = try folder()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()]); _ = try await store.arm()
        let started = try await store.beginNext(); let token = try XCTUnwrap(started?.token)
        _ = try await store.progress(token, updates: 128, activeSeconds: 1, wallSeconds: 1)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("checkpoints"), withDestinationURL: outside)
        do {
            _ = try await store.checkpoint(token, epoch: 1, modelUpdates: 128, payload: Data())
            XCTFail("Symlink escape must fail")
        } catch { }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    func test_attemptLimitAndElapsedBudgetCannotResetOnRelaunch() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        var job = ExperimentJob(); job.budget.maxAttempts = 1
        _ = try await store.enqueue([job]); _ = try await store.arm()
        _ = try await store.beginNext()
        let recovered = ExperimentQueueStore(root: root); _ = try await recovered.load()
        let next = try await recovered.beginNext()
        XCTAssertNil(next)
        let state = try await recovered.view()
        XCTAssertFalse(state.armed); XCTAssertEqual(state.jobs[0].status, .failed)
        XCTAssertEqual(state.jobs[0].attemptCount, 1)
    }

    func test_wrongAttemptCannotCompleteOrAdvanceAndFailedResultExports() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob(), ExperimentJob()]); _ = try await store.arm()
        let started = try await store.beginNext(); let token = try XCTUnwrap(started?.token)
        let stale = ExperimentAttempt(jobID: token.jobID, attemptID: UUID())
        do { _ = try await store.fail(stale, message: "late failure"); XCTFail("Wrong attempt must fail") } catch { }
        _ = try await store.fail(token, message: "measured failure")
        let export = try await store.export()
        let bytes = try Data(contentsOf: export.json)
        let report = try ExperimentQueueCoding.decode(ExperimentExportReport.self, from: bytes)
        XCTAssertEqual(report.queue.jobs[0].failure, "measured failure")
        XCTAssertEqual(report.queue.jobs[1].status, .pending)
    }

    func test_uncommittedProgressAndPrematureSuccessAreRejected() async throws {
        var inconsistent = ExperimentJob()
        inconsistent.completedEpochs = 1
        XCTAssertThrowsError(try inconsistent.validate(), "Completed epochs require a committed state and accounted updates")
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()]); _ = try await store.arm()
        let started = try await store.beginNext(); let job = try XCTUnwrap(started)
        let token = try XCTUnwrap(job.token)
        let result = ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
            executionMode: "cpu-sparse-frozen-sgd-readout-v1", metrics: ["accuracy": 0.25])
        let reference = try await store.stageResult(token, result: result)
        do { _ = try await store.complete(token, result: reference); XCTFail("Incomplete protocol must not be marked successful") } catch { }
        let state = try await store.view()
        XCTAssertNotEqual(state.jobs[0].status, .completed)
    }

    func test_previousAttemptResultCannotBeAttachedToRecoveredAttempt() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()]); _ = try await store.arm()
        let first = try await store.beginNext(); let job = try XCTUnwrap(first)
        let old = try XCTUnwrap(job.token)
        _ = try await store.progress(old, updates: 1024, activeSeconds: 1, wallSeconds: 1)
        _ = try await store.checkpoint(old, epoch: 8, modelUpdates: 1024, payload: Data("state".utf8))
        let result = ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
            executionMode: "cpu-sparse-frozen-sgd-readout-v1")
        let oldReference = try await store.stageResult(old, result: result)
        let recovered = ExperimentQueueStore(root: root); _ = try await recovered.load()
        let second = try await recovered.beginNext(); let current = try XCTUnwrap(second?.token)
        do { _ = try await recovered.complete(current, result: oldReference); XCTFail("Result from an older attempt must fail identity checks") } catch { }
    }
}
