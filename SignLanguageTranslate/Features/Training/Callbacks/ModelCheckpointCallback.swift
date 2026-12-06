import Foundation
import MLX

/// Keras-like ModelCheckpoint callback.
/// Saves model weights when validation loss improves.
///
/// ## Usage
/// ```swift
/// let checkpoint = ModelCheckpointCallback(
///     checkpointDirectory: checkpointsURL,
///     saveBestOnly: true
/// )
/// callbackManager.register(checkpoint)
/// ```
public final class ModelCheckpointCallback: TrainingCallback, @unchecked Sendable {
    nonisolated struct State: Codable, Equatable, Sendable {
        let best: Float?
        let bestEpoch: Int
    }
    private var restored = false
    func snapshot() -> State { State(best: bestValue.isFinite ? bestValue : nil, bestEpoch: bestEpoch) }
    func restore(_ saved: State) throws {
        guard saved.best?.isFinite != false, saved.bestEpoch >= 0 else {
            throw TrainingEvaluationError.invalid("Invalid best-checkpoint state.")
        }
        bestValue = saved.best ?? (mode == .min ? .infinity : -.infinity)
        bestEpoch = saved.bestEpoch; restored = true
    }
    
    // MARK: - Configuration
    
    /// Directory to save checkpoints.
    public let checkpointDirectory: URL
    
    /// Only save when the model improves.
    public let saveBestOnly: Bool
    
    /// The metric to monitor.
    public let monitor: String
    
    /// Whether lower is better.
    public let mode: EarlyStoppingCallback.Mode
    
    /// Save frequency (every N epochs). Ignored if saveBestOnly is true.
    public let saveFreq: Int
    
    /// Callback when a checkpoint is saved (for cloud sync).
    public var onCheckpointSaved: ((URL, Int, Float) async throws -> Void)?
    
    // MARK: - State
    
    private var bestValue: Float
    private var bestEpoch: Int = 0
    
    // MARK: - Initialization
    
    public init(
        checkpointDirectory: URL,
        saveBestOnly: Bool = true,
        monitor: String = "valLoss",
        mode: EarlyStoppingCallback.Mode = .min,
        saveFreq: Int = 1
    ) {
        self.checkpointDirectory = checkpointDirectory
        self.saveBestOnly = saveBestOnly
        self.monitor = monitor
        self.mode = mode
        self.saveFreq = saveFreq
        self.bestValue = mode == .min ? Float.infinity : -Float.infinity
        
        // Ensure directory exists
        try? FileManager.default.createDirectory(at: checkpointDirectory, withIntermediateDirectories: true)
    }
    
    // MARK: - TrainingCallback
    
    public func onTrainBegin(run: TrainingRun) async {
        if restored { restored = false; return }
        bestValue = mode == .min ? Float.infinity : -Float.infinity
        bestEpoch = 0
        print("[ModelCheckpoint] Saving to: \(checkpointDirectory.path)")
    }
    
    public func onEpochEnd(epoch: Int, metrics: EpochMetrics, run: TrainingRun) async -> CallbackAction {
        guard let currentValue = getMonitoredValue(from: metrics), currentValue.isFinite else {
            return .continue
        }
        
        let shouldSave: Bool
        
        if saveBestOnly {
            shouldSave = isImproved(current: currentValue, best: bestValue)
        } else {
            shouldSave = (epoch + 1) % saveFreq == 0
        }
        
        if shouldSave {
            if await saveCheckpoint(epoch: epoch, value: currentValue, run: run), saveBestOnly {
                bestValue = currentValue
                bestEpoch = epoch
            }
        }
        
        return .continue
    }
    
    public func onTrainEnd(run: TrainingRun) async {
        print("[ModelCheckpoint] Training ended. Best checkpoint at epoch \(bestEpoch) with \(monitor)=\(bestValue)")
    }
    
    // MARK: - Checkpoint Saving
    
    private func saveCheckpoint(epoch: Int, value: Float, run: TrainingRun) async -> Bool {
        let filename = saveBestOnly ? "best.safetensors" : "epoch_\(epoch).safetensors"
        let checkpointURL = checkpointDirectory.appendingPathComponent(filename)
        
        do {
            // Get model from run (we need access to the actual model)
            // For now, we'll save a marker file and log
            // Actual weight saving requires the model reference
            
            print("[ModelCheckpoint] Epoch \(epoch): Saving checkpoint with \(monitor)=\(value) to \(checkpointURL.lastPathComponent)")
            
            // Create a metadata file as placeholder
            // Commit metadata only after a successful weights write. The digest
            // detects an interrupted overwrite paired with older metadata.
            guard let onCheckpointSaved else { throw ModelPersistence.PersistenceError.saveFailed("No weights writer registered") }
            try await onCheckpointSaved(checkpointURL, epoch, value)
            let specificationData = try Data(contentsOf: checkpointDirectory.appendingPathComponent("model-specification.json"))
            let metadata: [String: Any] = [
                "epoch": epoch,
                "monitor": monitor,
                "value": value,
                "timestamp": ISO8601DateFormatter().string(from: Date()),
                "weightsSHA256": try CheckpointCompatibility.fingerprint(checkpointURL),
                "specification": try JSONSerialization.jsonObject(with: specificationData)
            ]
            
            let metadataURL = checkpointDirectory.appendingPathComponent(
                saveBestOnly ? "best_metadata.json" : "epoch_\(epoch)_metadata.json"
            )
            let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: .prettyPrinted)
            try metadataData.write(to: metadataURL, options: .atomic)
            return true
            
        } catch {
            print("[ModelCheckpoint] Error saving checkpoint: \(error)")
            return false
        }
    }
    
    // MARK: - Public Methods
    
    /// Save model weights to the checkpoint directory.
    /// Call this from TrainingSessionManager when you have access to the model.
    public func saveModelWeights(_ parameters: NestedDictionary<String, MLXArray>, epoch: Int) throws {
        let filename = saveBestOnly ? "best.safetensors" : "epoch_\(epoch).safetensors"
        let checkpointURL = checkpointDirectory.appendingPathComponent(filename)
        
        let temporary = checkpointDirectory.appendingPathComponent(".weights-\(UUID()).safetensors")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let arrays = Dictionary(uniqueKeysWithValues: parameters.flattened())
        try save(arrays: arrays, url: temporary)
        if FileManager.default.fileExists(atPath: checkpointURL.path) {
            _ = try FileManager.default.replaceItemAt(checkpointURL, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: checkpointURL)
        }
        print("[ModelCheckpoint] Saved weights to \(checkpointURL.lastPathComponent)")
    }
    
    /// Get the best checkpoint URL.
    public var bestCheckpointURL: URL {
        checkpointDirectory.appendingPathComponent("best.safetensors")
    }
    
    // MARK: - Helpers
    
    private func getMonitoredValue(from metrics: EpochMetrics) -> Float? {
        switch monitor {
        case "valLoss":
            return metrics.valLoss
        case "trainLoss":
            return metrics.trainLoss
        default:
            return nil
        }
    }
    
    private func isImproved(current: Float, best: Float) -> Bool {
        switch mode {
        case .min:
            return current < best
        case .max:
            return current > best
        }
    }
}
