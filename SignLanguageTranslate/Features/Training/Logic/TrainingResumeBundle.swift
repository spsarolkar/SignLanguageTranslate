import Foundation
import CryptoKit
import MLX
import MLXNN

nonisolated struct TrainingControlState: Codable, Equatable, Sendable {
    let scheduler: TrainingConfig.SchedulerType
    var plateau: LRSchedulerCallback.State?
    var cosine: CosineLRScheduler.State?
    let earlyStopping: EarlyStoppingCallback.State?
    let bestCheckpoint: ModelCheckpointCallback.State

    func validate(config: TrainingConfig, epoch: Int, learningRate: Float) throws {
        guard scheduler == config.scheduler, bestCheckpoint.best?.isFinite != false,
              (0...epoch).contains(bestCheckpoint.bestEpoch) else { throw TrainingEvaluationError.invalid("Checkpoint control state is inconsistent.") }
        if let earlyStopping {
            guard earlyStopping.patience == config.patience, (0...epoch).contains(earlyStopping.bestEpoch),
                  earlyStopping.wait <= epoch else {
                throw TrainingEvaluationError.invalid("Early-stopping policy differs from saved configuration.")
            }
            try earlyStopping.validate()
            guard earlyStopping.monitor == "valLoss", earlyStopping.mode == .min, earlyStopping.minDelta == 0.0001 else {
                throw TrainingEvaluationError.invalid("Unsupported saved early-stopping policy.")
            }
        }
        switch scheduler {
        case .reduceOnPlateau:
            guard let plateau, cosine == nil, plateau.patience == config.patienceLR,
                  plateau.relativeThreshold == config.plateauRelativeThreshold, plateau.learningRate == learningRate else {
                throw TrainingEvaluationError.invalid("Plateau state differs from saved configuration or optimizer LR.")
            }
            try plateau.validate()
            guard plateau.factor == 0.1, plateau.minLR == 1e-6, plateau.cooldown == 0,
                  plateau.minDelta == 0.0001, plateau.monitor == "valLoss", plateau.mode == .min else {
                throw TrainingEvaluationError.invalid("Unsupported saved plateau policy.")
            }
        case .cosineDecay:
            guard let cosine, plateau == nil, cosine.lastCompletedEpoch == epoch, cosine.learningRate == learningRate else {
                throw TrainingEvaluationError.invalid("Cosine phase differs from the saved epoch or optimizer LR.")
            }
            try cosine.validate()
        }
    }

    func retuned(config: TrainingConfig, rate: Float?, epoch: Int, additionalEpochs: Int) -> Self {
        var next = self
        if var plateau = next.plateau {
            if rate != nil || plateau.relativeThreshold != config.plateauRelativeThreshold {
                plateau.wait = 0; plateau.cooldownRemaining = 0
            }
            plateau.relativeThreshold = config.plateauRelativeThreshold
            if let rate { plateau.learningRate = rate }
            next.plateau = plateau
        }
        if let rate, next.cosine != nil {
            next.cosine = CosineLRScheduler.State(baseLR: rate, minLR: min(1e-6, rate),
                duration: additionalEpochs, warmupEpochs: 0, phaseStartEpoch: epoch,
                lastCompletedEpoch: epoch, learningRate: rate)
        }
        return next
    }
}

/// Immutable generations; the atomic pointer is the only commit point. Test's
/// best-weight files remain separate. Resume never silently downgrades corrupt state.
nonisolated enum TrainingResumeBundle {
    static let directoryName = "ResumeState"
    static let optimizerAlgorithm = "mlx-swift-0.30.6-adam-no-bias-correction-v1"
    nonisolated struct State: Codable, Sendable {
        let version: Int
        let optimizerAlgorithm: String
        let epoch: Int
        let config: TrainingConfig
        let optimizer: CheckpointableAdam.Settings
        let controls: TrainingControlState
        let weightsSHA256: String
        let optimizerSHA256: String
        let metadataSHA256: String
    }
    nonisolated private struct Pointer: Codable {
        let version: Int
        let generation: String
        let stateSHA256: String
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private static func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 2 * 1024 * 1024 + 1), data.count <= 2 * 1024 * 1024 else {
            throw TrainingEvaluationError.invalid("Invalid training-state metadata size.")
        }
        return try JSONDecoder().decode(type, from: data)
    }
    static func isFullState(_ url: URL) -> Bool {
        url.lastPathComponent == "model_metadata.json" && url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == directoryName
    }
    static func latest(in runDirectory: URL) throws -> URL? {
        let root = runDirectory.appendingPathComponent(directoryName)
        let pointerURL = root.appendingPathComponent("latest.json")
        guard FileManager.default.fileExists(atPath: pointerURL.path) else { return nil }
        let pointer = try read(Pointer.self, at: pointerURL)
        guard pointer.version == 1, UUID(uuidString: pointer.generation)?.uuidString == pointer.generation else {
            throw TrainingEvaluationError.invalid("Unsupported or unsafe training-state pointer.")
        }
        let generation = root.appendingPathComponent(pointer.generation)
        let stateURL = generation.appendingPathComponent("training-state.json")
        guard try CheckpointCompatibility.fingerprint(stateURL) == pointer.stateSHA256 else {
            throw TrainingEvaluationError.invalid("Training-state manifest fingerprint mismatch.")
        }
        let state = try read(State.self, at: stateURL)
        let metadataURL = generation.appendingPathComponent("model_metadata.json")
        guard state.version == 1, state.optimizerAlgorithm == optimizerAlgorithm, state.epoch > 0, state.optimizer.steps > 0,
              try CheckpointCompatibility.fingerprint(metadataURL) == state.metadataSHA256 else {
            throw TrainingEvaluationError.invalid("Unsupported or mismatched training-state generation.")
        }
        try state.optimizer.validate()
        try state.controls.validate(config: state.config, epoch: state.epoch, learningRate: state.optimizer.learningRate)
        let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any]
        guard metadata?["epoch"] as? Int == state.epoch, metadata?["weightsSHA256"] as? String == state.weightsSHA256 else {
            throw TrainingEvaluationError.invalid("Training state and model weights belong to different epochs.")
        }
        return metadataURL
    }
    static func preview(at metadataURL: URL, in runDirectory: URL) throws -> State? {
        guard isFullState(metadataURL) else { return nil }
        guard try latest(in: runDirectory) == metadataURL else { throw TrainingEvaluationError.invalid("Stale training-state generation.") }
        return try read(State.self, at: metadataURL.deletingLastPathComponent().appendingPathComponent("training-state.json"))
    }
    static func restore(at metadataURL: URL, in runDirectory: URL, config: TrainingConfig, model: Module) throws -> (CheckpointableAdam, State)? {
        guard let state = try preview(at: metadataURL, in: runDirectory) else { return nil }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard try encoder.encode(config) == encoder.encode(state.config) else {
            throw TrainingEvaluationError.invalid("Training-state configuration differs from its saved run.")
        }
        let folder = metadataURL.deletingLastPathComponent()
        let optimizerURL = folder.appendingPathComponent("optimizer.safetensors")
        guard try CheckpointCompatibility.fingerprint(optimizerURL) == state.optimizerSHA256,
              try CheckpointCompatibility.fingerprint(folder.appendingPathComponent("model.safetensors")) == state.weightsSHA256 else {
            throw TrainingEvaluationError.invalid("Training-state tensor fingerprint mismatch; no state was applied.")
        }
        let expected = Dictionary(uniqueKeysWithValues: model.trainableParameters().flattened().flatMap { name, value in
            [("first." + name, value.shape), ("second." + name, value.shape)]
        })
        try CheckpointCompatibility.validateShapes(expected: expected, actual: CheckpointCompatibility.readShapes(at: optimizerURL))
        let optimizer = try CheckpointableAdam.restore(settings: state.optimizer, tensors: loadArrays(url: optimizerURL), model: model)
        return (optimizer, state)
    }

    static func save(model: Module, optimizer: CheckpointableAdam, config: TrainingConfig,
                     controls: TrainingControlState, epoch: Int, loss: Float?, in runDirectory: URL,
                     beforePublish: (() throws -> Void)? = nil) throws {
        try optimizer.settings.validate()
        try controls.validate(config: config, epoch: epoch, learningRate: optimizer.learningRate)
        guard epoch > 0, optimizer.steps > 0, loss?.isFinite != false else { throw TrainingEvaluationError.invalid("Invalid completed training epoch.") }
        let fm = FileManager.default, root = runDirectory.appendingPathComponent(directoryName)
        let pointerURL = root.appendingPathComponent("latest.json")
        let previous = try? read(Pointer.self, at: pointerURL)
        let identifier = UUID().uuidString, folder = root.appendingPathComponent(identifier)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var published = false
        defer { if !published { try? fm.removeItem(at: folder) } }
        for filename in ["config.json", "classes.json", "model-specification.json", "comparison-provenance.json"] {
            let original = runDirectory.appendingPathComponent(filename)
            if fm.fileExists(atPath: original.path) { try fm.copyItem(at: original, to: folder.appendingPathComponent(filename)) }
        }
        let weights = folder.appendingPathComponent("model.safetensors"), moments = folder.appendingPathComponent("optimizer.safetensors")
        try MLX.save(arrays: Dictionary(uniqueKeysWithValues: model.parameters().flattened()), url: weights)
        try MLX.save(arrays: optimizer.tensors(), url: moments)
        let weightsHash = try CheckpointCompatibility.fingerprint(weights)
        var metadata: [String: Any] = ["epoch": epoch, "monitor": "valLoss", "timestamp": ISO8601DateFormatter().string(from: Date()),
            "weightsSHA256": weightsHash, "specification": try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("model-specification.json")))]
        if let loss { metadata["value"] = loss }
        let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        try metadataData.write(to: folder.appendingPathComponent("model_metadata.json"), options: .atomic)
        let state = State(version: 1, optimizerAlgorithm: optimizerAlgorithm, epoch: epoch, config: config,
            optimizer: optimizer.settings, controls: controls, weightsSHA256: weightsHash,
            optimizerSHA256: try CheckpointCompatibility.fingerprint(moments), metadataSHA256: digest(metadataData))
        let stateData = try JSONEncoder().encode(state)
        try stateData.write(to: folder.appendingPathComponent("training-state.json"), options: .atomic)
        try beforePublish?()
        try JSONEncoder().encode(Pointer(version: 1, generation: identifier, stateSHA256: digest(stateData))).write(to: pointerURL, options: .atomic)
        published = true
        // Keep the committed and immediately preceding generations; never touch legacy files.
        let retained = Set([identifier, previous?.generation].compactMap { $0 })
        for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            if UUID(uuidString: url.lastPathComponent) != nil, !retained.contains(url.lastPathComponent) { try? fm.removeItem(at: url) }
        }
    }
}
