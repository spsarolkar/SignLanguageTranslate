import Foundation

@MainActor enum MotionLearningLaunchRecipe {
    enum Outcome: Equatable { case notRequested, refused, armed }
    static func invoke(arguments: [String], queue: ExperimentQueueCoordinator,
                       beforeStart: (@MainActor () async -> Void)? = nil) async -> Outcome {
        guard arguments.contains("--run-motion-learning-v2") else { return .notRequested }
        #if DEBUG
        let original = queue.snapshot
        guard queue.isLoaded, !queue.needsAttention, !queue.isBusy, !queue.isAdding, !original.armed,
              !DeviceComputeLease.shared.isBusy(), !original.manualPause, original.manualIntent == nil, original.controlSequence == 0,
              !original.jobs.contains(where: { $0.settings.isLearningV2 || $0.status.live || $0.status == .recovering }) else { return .refused }
        let sequence = original.controlSequence
        await queue.addLearningProtocol()
        await beforeStart?()
        guard !queue.isBusy, !queue.isAdding, queue.error == nil, !queue.snapshot.armed,
              queue.snapshot.controlSequence == sequence, queue.snapshot.manualIntent == nil, !queue.snapshot.manualPause,
              let scope = queue.snapshot.selectedCohort, scope.recipeID == MotionLearningProtocolV2.executor, scope.firstStartedAt == nil,
              queue.scopedJobs.count == 15 else { return .refused }
        await queue.start(automated: true, expectedSequence: sequence)
        return queue.snapshot.armed ? .armed : .refused
        #else
        return .refused
        #endif
    }
}
