import XCTest
@testable import SignLanguageTranslate

final class ExperimentQueueControlTests: XCTestCase {
    func test_oldStartDeliveredAfterStopCannotRearmQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("intent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue([ExperimentJob()])
        _ = try await store.stop(sequence: 2)
        let state = try await store.arm(sequence: 1)
        XCTAssertFalse(state.armed)
        XCTAssertEqual(state.controlSequence, 2)
        _ = try await store.pause(sequence: 4)
        let paused = try await store.arm(sequence: 3)
        XCTAssertTrue(paused.manualPause)
        XCTAssertFalse(paused.armed)
    }
}
