import XCTest
import SwiftUI
@testable import SignLanguageTranslate

@MainActor final class MotionLearningLaunchTests: XCTestCase {
    private func setup(_ root: URL) async throws -> (ExperimentQueueStore, ExperimentQueueCoordinator) {
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueue((0..<9).map { _ in ExperimentJob() })
        let queue = ExperimentQueueCoordinator(store: store, foreground: false, monitorInterval: .milliseconds(10), memory: { 100 })
        queue.setExternalAdmission { false }; await queue.restore(); return (store, queue)
    }
    func test_normalLaunchDoesNothingAndExplicitRecipeIsSingleUse() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID())"); defer { try? FileManager.default.removeItem(at: root) }
        let (_, queue) = try await setup(root); let old = queue.snapshot.jobs
        let ordinary = await MotionLearningLaunchRecipe.invoke(arguments: [], queue: queue)
        XCTAssertEqual(ordinary, .notRequested); XCTAssertEqual(queue.snapshot.jobs, old)
        let first = await MotionLearningLaunchRecipe.invoke(arguments: ["--run-motion-learning-v2"], queue: queue)
        XCTAssertEqual(first, .armed); XCTAssertEqual(queue.snapshot.jobs.count, 24); XCTAssertEqual(queue.scopedJobs.count, 15)
        XCTAssertEqual(Array(queue.snapshot.jobs.prefix(9)), old)
        let repeated = await MotionLearningLaunchRecipe.invoke(arguments: ["--run-motion-learning-v2"], queue: queue)
        XCTAssertEqual(repeated, .refused); XCTAssertEqual(queue.snapshot.jobs.count, 24)
        await queue.stop()
        let stopped = await MotionLearningLaunchRecipe.invoke(arguments: ["--run-motion-learning-v2"], queue: queue)
        XCTAssertEqual(stopped, .refused); XCTAssertFalse(queue.snapshot.armed)
    }
    func test_persistedLegacyIntentAndNewerPauseStopWin() async throws {
        for stop in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("intent-\(UUID())"); defer { try? FileManager.default.removeItem(at: root) }
            let (store, queue) = try await setup(root)
            let response = await MotionLearningLaunchRecipe.invoke(arguments: ["--run-motion-learning-v2"], queue: queue, beforeStart: {
                if stop { await queue.stop() } else { await queue.pause() }
            })
            XCTAssertEqual(response, .refused); XCTAssertFalse(queue.snapshot.armed); XCTAssertEqual(queue.snapshot.manualPause, !stop)
            let restored = ExperimentQueueCoordinator(store: store, foreground: false); await restored.restore()
            let again = await MotionLearningLaunchRecipe.invoke(arguments: ["--run-motion-learning-v2"], queue: restored)
            XCTAssertEqual(again, .refused); XCTAssertFalse(restored.snapshot.armed)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-intent-\(UUID())"); defer { try? FileManager.default.removeItem(at: root) }
        let (store, queue) = try await setup(root)
        var legacy = queue.snapshot; legacy.controlSequence = 1; legacy.manualIntent = nil
        try ExperimentQueueCoding.encode(legacy).write(to: root.appendingPathComponent("manifest.json"))
        let restoredStore = ExperimentQueueStore(root: root)
        let restored = ExperimentQueueCoordinator(store: restoredStore, foreground: false); await restored.restore()
        let response = await MotionLearningLaunchRecipe.invoke(arguments: ["--run-motion-learning-v2"], queue: restored)
        XCTAssertEqual(response, .refused); XCTAssertEqual(restored.snapshot.jobs.count, 9)
        _ = store
    }
    func test_pendingExportCarriesSummaryAndDoesNotWidenOrChangeImmutableCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scope-export-\(UUID())"); defer { try? FileManager.default.removeItem(at: root) }
        let (store, queue) = try await setup(root)
        await queue.addLearningProtocol(); await queue.export()
        let first = try XCTUnwrap(queue.exported), before = try Data(contentsOf: first.json)
        let report = try ExperimentQueueCoding.decode(ExperimentExportReport.self, from: before)
        XCTAssertEqual(report.motionLearningEvaluation?.state, .pending); XCTAssertEqual(queue.scopedJobs.count, 15)
        await queue.pause(); await queue.export()
        XCTAssertEqual(try Data(contentsOf: first.json), before)
        XCTAssertEqual(queue.scopedJobs.count, 15); XCTAssertEqual(queue.snapshot.jobs.prefix(9).map(\.status), Array(repeating: .pending, count: 9))
        let saved = try await store.view(); XCTAssertTrue(saved.manualPause)
    }
    func test_expiredCohortExportsAfterIdleWithoutStartingLegacyJobs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("expired-export-\(UUID())"); defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = try await setup(root)
        _ = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        _ = try await store.arm(now: Date().addingTimeInterval(-1801))
        let queue = ExperimentQueueCoordinator(store: store, foreground: false)
        await queue.restore()
        XCTAssertFalse(queue.snapshot.armed); XCTAssertFalse(queue.isBusy)
        XCTAssertEqual(queue.snapshot.jobs.map(\.attemptCount), Array(repeating: 0, count: 24))
        let export = try XCTUnwrap(queue.exported)
        let report = try ExperimentQueueCoding.decode(ExperimentExportReport.self, from: Data(contentsOf: export.json))
        XCTAssertEqual(report.motionLearningEvaluation?.state, .pending)
        XCTAssertTrue(try XCTUnwrap(report.queue.selectedCohort?.reason).contains("elapsed"))
    }

    func test_nativeCalibratedQueueLayouts() async throws {
        #if targetEnvironment(simulator)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-layout-\(UUID())"); defer { try? FileManager.default.removeItem(at: root) }
        let (_, queue) = try await setup(root); await queue.addLearningProtocol()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for size in [CGSize(width: 1194, height: 834), CGSize(width: 834, height: 1194), CGSize(width: 390, height: 844)] {
            let previous = scene.windows.first(where: \.isKeyWindow)
            let host = UIHostingController(rootView: ScrollView { ExperimentQueueView(queue: queue) }.preferredColorScheme(.dark))
            let window = UIWindow(windowScene: scene), container = UIViewController()
            window.rootViewController = container; container.addChild(host); container.view.addSubview(host.view); host.didMove(toParent: container)
            host.traitOverrides.horizontalSizeClass = size.width < 600 ? .compact : .regular
            window.makeKeyAndVisible(); host.view.frame = CGRect(origin: .zero, size: size); host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
            let capture = UIGraphicsImageRenderer(size: size).image { _ in host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) }
            let attachment = XCTAttachment(image: capture); attachment.name = "motion-v2-queue-\(Int(size.width))"; attachment.lifetime = .keepAlways; add(attachment)
            XCTAssertGreaterThan(try XCTUnwrap(capture.pngData()).count, 1000); XCTAssertEqual(host.view.bounds.size, size)
            host.willMove(toParent: nil); host.view.removeFromSuperview(); host.removeFromParent(); window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible()
        }
        #else
        throw XCTSkip("Native layout captures use Simulator")
        #endif
    }

}
