import Foundation

/// A saved absolute epoch phase prevents re-warmup or a fresh cosine curve on resume.
public final class CosineLRScheduler: TrainingCallback, @unchecked Sendable {
    nonisolated struct State: Codable, Equatable, Sendable {
        let baseLR: Float
        let minLR: Float
        let duration: Int
        let warmupEpochs: Int
        let phaseStartEpoch: Int
        var lastCompletedEpoch: Int
        var learningRate: Float

        func validate() throws {
            guard baseLR.isFinite, baseLR > 0, minLR.isFinite, minLR >= 0, minLR <= baseLR,
                  duration > 0, warmupEpochs >= 0, warmupEpochs <= duration,
                  phaseStartEpoch >= 0, lastCompletedEpoch >= phaseStartEpoch,
                  learningRate.isFinite, learningRate > 0 else {
                throw TrainingEvaluationError.invalid("Invalid cosine scheduler state.")
            }
        }
    }
    private var state: State
    private var restored = false
    private let updateLR: @Sendable (Float) async -> Void
    private let logger: (@Sendable (String) async -> Void)?

    public init(baseLR: Float, totalEpochs: Int, minLR: Float = 1e-6, warmupEpochs: Int = 0,
                updateLR: @escaping @Sendable (Float) async -> Void,
                logger: (@Sendable (String) async -> Void)? = nil) {
        state = State(baseLR: baseLR, minLR: min(minLR, baseLR), duration: max(1, totalEpochs),
            warmupEpochs: min(max(0, warmupEpochs), max(1, totalEpochs)), phaseStartEpoch: 0,
            lastCompletedEpoch: 0, learningRate: baseLR)
        self.updateLR = updateLR; self.logger = logger
    }
    func snapshot() -> State { state }
    func restore(_ saved: State) throws { try saved.validate(); state = saved; restored = true }

    public func onTrainBegin(run: TrainingRun) async {
        if !restored { state.learningRate = calculateLR(index: 0) }
        restored = false
        await updateLR(state.learningRate)
        await logger?("Cosine phase starts at epoch \(state.phaseStartEpoch); horizon \(state.duration) epochs, saved position \(state.lastCompletedEpoch), LR \(state.learningRate).")
    }
    public func onEpochEnd(epoch: Int, metrics: EpochMetrics, run: TrainingRun) async -> CallbackAction {
        state.lastCompletedEpoch = epoch
        state.learningRate = calculateLR(index: max(0, epoch - state.phaseStartEpoch))
        await updateLR(state.learningRate)
        return .continue
    }
    private func calculateLR(index: Int) -> Float {
        if index < state.warmupEpochs {
            let progress = Float(index + 1) / Float(state.warmupEpochs)
            return state.minLR + (state.baseLR - state.minLR) * progress
        }
        let effectiveTotal = state.duration - state.warmupEpochs
        guard effectiveTotal > 0 else { return max(state.minLR, Float.leastNonzeroMagnitude) }
        let progress = min(1, max(0, Float(index - state.warmupEpochs) / Float(effectiveTotal)))
        return max(Float.leastNonzeroMagnitude, state.minLR + (state.baseLR - state.minLR) * 0.5 * (1 + cos(Float.pi * progress)))
    }
}
