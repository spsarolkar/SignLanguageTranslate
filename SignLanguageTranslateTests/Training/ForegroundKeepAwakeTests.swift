import XCTest
import UIKit
import SwiftUI
import SwiftData
@testable import SignLanguageTranslate

@MainActor
final class ForegroundKeepAwakeTests: XCTestCase {
    override func tearDown() async throws {
        try await waitForDeviceComputeTeardown()
        try await super.tearDown()
    }
    // Match the app-owned service lifetime; this toolchain crashes in its
    // synthesized isolated deinit when a temporary instance is destroyed.
    private static let extraction = BatchExtractionService()

    func test_cancelWithoutExtractionDoesNotClearAnotherOwnersIdleTimer() {
        let initial = UIApplication.shared.isIdleTimerDisabled
        let owner = UUID()
        let extraction = Self.extraction
        TrainingKeepAwake.shared.acquire(owner)
        defer {
            TrainingKeepAwake.shared.release(owner)
            UIApplication.shared.isIdleTimerDisabled = initial
        }
        extraction.cancel()
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled,
                      "Cancelling extraction must preserve another owner's keep-awake request")
    }

    func test_extractionCannotBeginOverAnExperimentReservation() throws {
        let owner = UUID(), container = try inMemoryContainer()
        XCTAssertTrue(DeviceComputeLease.shared.acquire(owner))
        defer { Self.extraction.cancel(); DeviceComputeLease.shared.release(owner) }
        Self.extraction.extractAll(videos: [], model: .appleVision, modelContext: container.mainContext)
        XCTAssertFalse(Self.extraction.isExtracting)
        XCTAssertFalse(Self.extraction.hasLiveWork)
    }

    func test_idleSceneRetainsClaimThroughInactiveAndRestoresOnBackground() {
        var timer = false
        let service = TrainingKeepAwake(read: { timer }, write: { timer = $0 })
        let scene = UUID()
        service.updateScene(.inactive, owner: scene)
        XCTAssertFalse(timer)
        service.updateScene(.active, owner: scene)
        XCTAssertTrue(timer, "The idle workspace must stay awake without a training worker")
        service.updateScene(.inactive, owner: scene)
        XCTAssertTrue(timer)
        service.updateScene(.background, owner: scene)
        XCTAssertFalse(timer)
        service.updateScene(.active, owner: scene)
        XCTAssertTrue(timer)
        service.release(scene)
        XCTAssertFalse(timer, "Disappearing windows release their claim")
    }

    func test_repeatedAppearanceDoesNotLeakAndClosingOneWindowPreservesAnother() {
        for initial in [false, true] {
            var timer = initial
            let service = TrainingKeepAwake(read: { timer }, write: { timer = $0 })
            let first = UUID(), second = UUID()
            service.updateScene(.active, owner: first)
            service.updateScene(.active, owner: first)
            service.updateScene(.active, owner: second)
            service.release(first)
            XCTAssertTrue(timer)
            service.updateScene(.background, owner: second)
            XCTAssertEqual(timer, initial)
        }
    }

    func test_finishingWorkerPreservesIdleSceneAndBackgroundPreservesWorker() {
        var timer = false
        let service = TrainingKeepAwake(read: { timer }, write: { timer = $0 })
        let scene = UUID(), worker = UUID()
        service.updateScene(.active, owner: scene)
        service.acquire(worker)
        service.release(worker)
        XCTAssertTrue(timer)
        service.acquire(worker)
        service.updateScene(.background, owner: scene)
        XCTAssertTrue(timer)
        service.release(worker)
        XCTAssertFalse(timer)
    }

    func test_emptyExtractionCompletionPreservesForegroundClaim() async throws {
        let container = try inMemoryContainer()
        let scene = UUID()
        TrainingKeepAwake.shared.acquire(scene)
        defer {
            Self.extraction.cancel()
            TrainingKeepAwake.shared.release(scene)
        }
        Self.extraction.extractAll(videos: [], model: .appleVision, modelContext: container.mainContext)
        let deadline = Date().addingTimeInterval(2)
        while Self.extraction.isExtracting && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(Self.extraction.isExtracting)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
    }

    func test_cancelledExtractionMustReturnBeforeReplacementCanBegin() async throws {
        let container = try inMemoryContainer()
        defer { Self.extraction.cancel() }
        let videos = (0..<10).map {
            VideoSample(localPath: "__awake_missing_\(UUID())/\($0).mp4", datasetName: "awake-test")
        }
        for video in videos { container.mainContext.insert(video) }
        XCTAssertTrue(Self.extraction.extractAll(videos: [], model: .appleVision, modelContext: container.mainContext))
        XCTAssertFalse(Self.extraction.extractAll(videos: videos, model: .appleVision, modelContext: container.mainContext))
        Self.extraction.cancel()
        let stopped = Date().addingTimeInterval(2)
        while Self.extraction.hasLiveWork && Date() < stopped { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertFalse(Self.extraction.hasLiveWork)
        XCTAssertTrue(Self.extraction.extractAll(videos: videos, model: .appleVision, modelContext: container.mainContext))
        let deadline = Date().addingTimeInterval(2)
        while Self.extraction.failedVideos.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertFalse(Self.extraction.failedVideos.isEmpty, "Replacement run must begin processing")
        XCTAssertTrue(Self.extraction.isExtracting, "Stale completion must not cancel replacement resources")
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
    }

    private func inMemoryContainer() throws -> ModelContainer {
        try ModelContainer(for: VideoSample.self, FeatureSet.self, Label.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }
}
