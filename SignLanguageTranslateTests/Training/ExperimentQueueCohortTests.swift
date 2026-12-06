import XCTest
@testable import SignLanguageTranslate

final class ExperimentQueueCohortTests: XCTestCase {
    private func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("cohort-\(UUID())") }
    private func legacy() -> [ExperimentJob] {
        [UInt64(11), 29, 47].flatMap { seed in MotionExperimentArm.allCases.map { arm in
            var job = ExperimentJob(); job.settings.seed = seed; job.settings.arm = arm; return job
        } }
    }

    func test_oldSnapshotsDecodeWithoutCohortOrManualMetadata() throws {
        let data = Data(#"{"schema":1,"revision":2,"controlSequence":0,"armed":false,"manualPause":false,"jobs":[]}"#.utf8)
        let snapshot = try ExperimentQueueCoding.decode(ExperimentQueueSnapshot.self, from: data)
        try snapshot.validate()
        XCTAssertNil(snapshot.selectedCohort); XCTAssertNil(snapshot.manualIntent)
    }

    func test_newCohortNeverRunsOrChangesNinePendingLegacyJobs() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        let original = legacy(); _ = try await store.enqueue(original)
        let jobs = MotionLearningProtocolV2.jobs()
        let added = try await store.enqueueCohort(jobs, recipeID: MotionLearningProtocolV2.executor)
        XCTAssertFalse(added.armed)
        XCTAssertEqual(added.selectedCohort?.memberIDs, jobs.map(\.id))
        _ = try await store.arm()
        let next = try await store.beginNext()
        XCTAssertEqual(next?.id, jobs.first?.id)
        _ = try await store.pause()
        let restored = try await ExperimentQueueStore(root: root).load()
        XCTAssertEqual(Array(restored.jobs.prefix(9)), original)
        XCTAssertEqual(restored.selectedCohort?.id, added.selectedCohort?.id)
        XCTAssertEqual(restored.manualIntent?.command, .pause)
        let blocked = try await store.beginNext()
        XCTAssertNil(blocked)
        _ = try await store.stop()
    }

    func test_selectedCompletionDisarmsWithoutWideningToLegacyJobs() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        let original = legacy(); _ = try await store.enqueue(original)
        let selected = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        let id = selected.selectedCohort?.id
        for _ in 0..<15 {
            _ = try await store.arm()
            let next = try await store.beginNext()
            XCTAssertTrue(next?.settings.isLearningV2 == true)
            _ = try await store.stop()
        }
        _ = try await store.arm()
        let next = try await store.beginNext(), final = try await store.view()
        XCTAssertNil(next); XCTAssertFalse(final.armed)
        XCTAssertEqual(final.selectedCohort?.id, id)
        XCTAssertEqual(Array(final.jobs.prefix(9)), original)
    }

    func test_expiryPreservesScopeManualPauseAndUnstartedJobsWithoutReset() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        let now = Date(), armed = try await store.arm(now: now)
        let cohort = try XCTUnwrap(armed.selectedCohort)
        _ = try await store.beginNext(now: now); _ = try await store.pause()
        let expired = try await store.expireCohort(id: cohort.id, now: now.addingTimeInterval(1801))
        XCTAssertFalse(expired.armed); XCTAssertTrue(expired.manualPause)
        XCTAssertEqual(expired.selectedCohort?.id, cohort.id)
        XCTAssertEqual(expired.jobs.filter { $0.status == .pending && $0.attemptCount == 0 }.count, 14)
        do { _ = try await store.arm(now: now.addingTimeInterval(1900)); XCTFail("Expired cohort must not rearm") } catch { }
        let restored = try await ExperimentQueueStore(root: root).load(now: now.addingTimeInterval(1900))
        XCTAssertEqual(try XCTUnwrap(restored.selectedCohort?.firstStartedAt).timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(restored.manualIntent?.command, .pause)
    }

    func test_invalidCohortAddAndLateStartCannotReplaceValidManualStop() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        let original = legacy(); let before = try await store.enqueue(original)
        do { _ = try await store.enqueueCohort(Array(MotionLearningProtocolV2.jobs().dropLast()), recipeID: MotionLearningProtocolV2.executor); XCTFail("Incomplete recipe") } catch { }
        let after = try await store.view()
        XCTAssertEqual(after, before)
        _ = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        _ = try await store.arm(sequence: 2); _ = try await store.stop(sequence: 4)
        let stale = try await store.arm(sequence: 3)
        XCTAssertFalse(stale.armed); XCTAssertEqual(stale.manualIntent?.command, .stop)
        var invalid = stale
        invalid.selectedCohort = ExperimentQueueCohort(recipeID: MotionLearningProtocolV2.executor, memberIDs: [UUID()])
        XCTAssertThrowsError(try invalid.validate())
    }

    func test_armedCohortCannotOmitItsStartClock() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        var state = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        state.armed = true
        XCTAssertThrowsError(try state.validate(), "An armed batch without its start clock would bypass expiry")
    }

    func test_automaticRecipeCannotArmAnUnscopedLegacyQueue() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        let original = try await store.enqueue(legacy())
        do { _ = try await store.arm(source: .recipe); XCTFail("Recipe requires its fresh selected v2 cohort") } catch { }
        let state = try await store.view()
        XCTAssertEqual(state, original)
    }

    func test_newRecipeCannotRelaxApprovedResourceLimits() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); let original = try await store.load()
        var jobs = MotionLearningProtocolV2.jobs(); jobs[0].budget.memoryBytes = 4 * 1024 * 1024 * 1024
        XCTAssertThrowsError(try jobs[0].validate())
        do { _ = try await store.enqueueCohort(jobs, recipeID: MotionLearningProtocolV2.executor); XCTFail("Memory relaxation must be refused") } catch { }
        let state = try await store.view()
        XCTAssertEqual(state, original)
    }

    func test_expiryAfterManualStopDoesNotRewriteIntentOrScope() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        let now = Date(); let started = try await store.arm(now: now)
        let stopped = try await store.stop()
        let late = try await store.expireCohort(id: try XCTUnwrap(started.selectedCohort).id, now: now.addingTimeInterval(1801))
        XCTAssertEqual(late, stopped)
        XCTAssertEqual(late.manualIntent?.command, .stop)
    }

    func test_explicitLegacySelectionPreservesOtherJobsAndCannotResetItsClock() async throws {
        let root = folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        let old = legacy(); _ = try await store.enqueue(old)
        _ = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        let before = try await store.view()
        let selected = try await store.selectLegacy()
        XCTAssertEqual(selected.selectedCohort?.memberIDs, old.map(\.id))
        let now = Date(); let started = try await store.arm(now: now)
        let next = try await store.beginNext(now: now)
        XCTAssertEqual(next?.id, old[0].id)
        _ = try await store.stop()
        let selectedAgain = try await store.selectLegacy()
        XCTAssertEqual(selectedAgain.selectedCohort?.id, started.selectedCohort?.id)
        XCTAssertEqual(Array(selectedAgain.jobs.suffix(15)), Array(before.jobs.suffix(15)))
        do { _ = try await store.arm(now: now.addingTimeInterval(1801)); XCTFail("Selecting the same legacy remainder must not reset its budget") } catch { }
    }
}

@MainActor
final class ExperimentQueueCohortCoordinatorTests: XCTestCase {
    final class ClockBox { var now = Date() }
    override func tearDown() async throws { try await waitForDeviceComputeTeardown(); try await super.tearDown() }

    func test_cohortExpiresWhileAdmissionWaitsWithoutAWorker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cohort-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ClockBox(), worker = TrainingWorkerLifecycle()
        let queue = ExperimentQueueCoordinator(store: ExperimentQueueStore(root: root), worker: worker,
            foreground: true, monitorInterval: .milliseconds(10), memory: { 0 }, now: { clock.now })
        queue.setExternalAdmission { false }
        await queue.restore(); await queue.addLearningProtocol(); await queue.start()
        XCTAssertTrue(queue.snapshot.armed); XCTAssertFalse(worker.hasWorker)
        clock.now = clock.now.addingTimeInterval(1801)
        let end = ContinuousClock.now.advanced(by: .seconds(2))
        while queue.snapshot.armed && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(queue.snapshot.armed)
        XCTAssertFalse(queue.needsAttention)
        XCTAssertEqual(queue.snapshot.jobs.filter { $0.status == .pending && $0.attemptCount == 0 }.count, 15)
        XCTAssertNotNil(queue.snapshot.selectedCohort?.reason)
        await queue.start()
        XCTAssertFalse(queue.snapshot.armed)
        XCTAssertFalse(queue.needsAttention)
        await queue.stop()
    }
}
