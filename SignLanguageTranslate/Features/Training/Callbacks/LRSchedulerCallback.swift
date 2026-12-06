import Foundation

/// Reduce LR after epochs without a significant improvement over retained best.
/// One training worker serializes callback calls. LR application is awaited.
public final class LRSchedulerCallback: TrainingCallback, @unchecked Sendable {
    nonisolated struct State: Codable, Equatable, Sendable {
        var best: Float?
        var wait: Int
        var cooldownRemaining: Int
        var learningRate: Float
        var factor: Float
        var patience: Int
        var minLR: Float
        var cooldown: Int
        var relativeThreshold: Float
        var minDelta: Float
        var monitor: String
        var mode: EarlyStoppingCallback.Mode

        func validate() throws {
            guard best?.isFinite != false, factor.isFinite, factor > 0, factor < 1,
                  patience > 0, minLR.isFinite, minLR >= 0, cooldown >= 0,
                  relativeThreshold.isFinite, (0...1).contains(relativeThreshold), minDelta.isFinite, minDelta >= 0,
                  wait >= 0, wait < patience, (0...cooldown).contains(cooldownRemaining),
                  learningRate.isFinite, learningRate > 0 else {
                throw TrainingEvaluationError.invalid("Invalid plateau scheduler counters or policy.")
            }
        }
    }
    public let factor: Float
    public let patience: Int
    public let minLR: Float
    public let cooldown: Int
    public let monitor: String
    public let mode: EarlyStoppingCallback.Mode
    public let relativeThreshold: Float
    public let minDelta: Float
    public let updateLR: @Sendable (Float) async -> Void
    public let onLog: (@Sendable (String) async -> Void)?

    private var bestValue: Float
    private var waitCount = 0
    private var cooldownCount = 0
    private var currentLR: Float?
    private var restored = false

    func snapshot() throws -> State {
        guard let currentLR, currentLR.isFinite, currentLR > 0 else {
            throw TrainingEvaluationError.invalid("Plateau scheduler has no effective LR.")
        }
        return State(best: bestValue.isFinite ? bestValue : nil, wait: waitCount,
            cooldownRemaining: cooldownCount, learningRate: currentLR, factor: factor,
            patience: patience, minLR: minLR, cooldown: cooldown,
            relativeThreshold: relativeThreshold, minDelta: minDelta, monitor: monitor, mode: mode)
    }

    func restore(_ saved: State) throws {
        try saved.validate()
        guard saved.best?.isFinite != false, saved.wait >= 0, saved.wait < patience,
              (0...cooldown).contains(saved.cooldownRemaining), saved.learningRate.isFinite, saved.learningRate > 0,
              saved.factor == factor, saved.patience == patience, saved.minLR == minLR,
              saved.cooldown == cooldown, saved.relativeThreshold == relativeThreshold,
              saved.minDelta == minDelta, saved.monitor == monitor, saved.mode == mode else {
            throw TrainingEvaluationError.invalid("Incompatible plateau scheduler state.")
        }
        bestValue = saved.best ?? (mode == .min ? .infinity : -.infinity)
        waitCount = saved.wait; cooldownCount = saved.cooldownRemaining; currentLR = saved.learningRate
        restored = true
    }

    public init(
        monitor: String = "valLoss", factor: Float = 0.1, patience: Int = 10,
        minLR: Float = 1e-6, cooldown: Int = 0, mode: EarlyStoppingCallback.Mode = .min,
        relativeThreshold: Float = 0.01, minDelta: Float = 0.0001,
        onLog: (@Sendable (String) async -> Void)? = nil,
        updateLR: @escaping @Sendable (Float) async -> Void
    ) {
        self.monitor = monitor; self.factor = factor; self.patience = patience
        self.minLR = minLR; self.cooldown = cooldown; self.mode = mode
        self.relativeThreshold = relativeThreshold; self.minDelta = minDelta
        self.onLog = onLog; self.updateLR = updateLR
        self.bestValue = mode == .min ? Float.infinity : -Float.infinity
    }

    public func onTrainBegin(run: TrainingRun) async {
        if restored {
            restored = false
            await emit("Restored significant best, patience \(waitCount)/\(patience), cooldown \(cooldownCount), LR \(currentLR ?? 0).")
            return
        }
        bestValue = mode == .min ? Float.infinity : -Float.infinity
        waitCount = 0; cooldownCount = 0
        currentLR = run.config?.learningRate
        await emit("Monitoring \(monitor): patience=\(patience), relative threshold=\(relativeThreshold * 100)%, absolute floor=\(minDelta), factor=\(factor), initial LR=\(currentLR.map(String.init(describing:)) ?? "unknown")")
    }

    public func onEpochEnd(epoch: Int, metrics: EpochMetrics, run: TrainingRun) async -> CallbackAction {
        guard factor.isFinite, factor > 0, factor < 1, patience > 0,
              minLR.isFinite, minLR >= 0, cooldown >= 0,
              relativeThreshold.isFinite, (0...1).contains(relativeThreshold),
              minDelta.isFinite, minDelta >= 0 else {
            await emit("Invalid scheduler configuration; no LR update applied.")
            return .continue
        }
        guard let value = getMonitoredValue(from: metrics), value.isFinite else {
            await emit("Epoch \(epoch): missing/nonfinite \(monitor); patience unchanged.")
            return .continue
        }
        // Honor actual LR after warmup/other updates instead of a stale base LR.
        if let effective = metrics.learningRate {
            guard effective.isFinite, effective > 0 else {
                await emit("Epoch \(epoch): invalid effective optimizer LR; no update applied.")
                return .continue
            }
            currentLR = effective
        }
        guard let rate = currentLR, rate.isFinite, rate > 0 else {
            await emit("Epoch \(epoch): no valid optimizer LR; no update applied.")
            return .continue
        }
        let improved = isImproved(value)
        if improved {
            bestValue = value
            waitCount = 0
        }
        // Still record a new significant best during cooldown, but do not count stalls.
        if cooldownCount > 0 {
            cooldownCount -= 1
            waitCount = 0
            return .continue
        }
        if improved {
            await emit("Epoch \(epoch): \(monitor) significantly improved to \(value). Patience reset.")
            return .continue
        }
        waitCount += 1
        await emit("Epoch \(epoch): \(monitor) stalled (\(waitCount)/\(patience)); significant best=\(bestValue).")
        guard waitCount >= patience else { return .continue }
        waitCount = 0
        let newLR = max(rate * factor, minLR)
        guard newLR < rate else {
            await emit("Epoch \(epoch): LR \(rate) is at/below its floor; unchanged.")
            return .continue
        }
        // Callback completion guarantees the next epoch sees the optimizer change.
        await updateLR(newLR)
        currentLR = newLR
        cooldownCount = cooldown
        await emit("Epoch \(epoch): plateaued. Reducing LR from \(rate) to \(newLR).")
        return .continue
    }

    public func onBatchEnd(batch: Int, metrics: BatchMetrics, run: TrainingRun) async {
        if metrics.learningRate.isFinite, metrics.learningRate > 0 { currentLR = metrics.learningRate }
    }

    private func isImproved(_ value: Float) -> Bool {
        guard bestValue.isFinite else { return true }
        let required = max(minDelta, abs(bestValue) * relativeThreshold)
        switch mode {
        case .min: return value < bestValue - required
        case .max: return value > bestValue + required
        }
    }
    private func emit(_ message: String) async {
        let line = "[LRScheduler] " + message
        print(line)
        await onLog?(line)
    }
    private func getMonitoredValue(from metrics: EpochMetrics) -> Float? {
        switch monitor {
        case "valLoss": return metrics.valLoss
        case "trainLoss": return metrics.trainLoss
        case "valAccuracy": return metrics.valAccuracy
        case "trainAccuracy": return metrics.trainAccuracy
        default: return nil
        }
    }
}
