import Foundation
import MLX
import MLXNN

nonisolated struct SNNCheckpointRecord: Codable, Sendable, Equatable {
    let family: String
    let config: SNNConfig
    let configSHA256: String
    let topologySHA256: String
    let inputSHA256: String
    let splitSHA256: String
    let epoch: Int
    let weightsSHA256: String
}

nonisolated enum SNNCheckpointStore {
    static func save(_ model: TrainableSNNModel, wrapper: SignLanguageModuleWrapper, folder: URL,
                     inputSHA: String, splitSHA: String, epoch: Int) throws -> SNNCheckpointRecord {
        guard epoch > 0 else { throw TrainingEvaluationError.invalid("Invalid SNN checkpoint epoch.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let weights = folder.appendingPathComponent("best.safetensors")
        try MLX.save(arrays: Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened()), url: weights)
        let record = SNNCheckpointRecord(family: "trainable-snn-v1", config: model.config, configSHA256: try model.config.fingerprint,
            topologySHA256: model.topologySHA256, inputSHA256: inputSHA, splitSHA256: splitSHA, epoch: epoch,
            weightsSHA256: try CheckpointCompatibility.fingerprint(weights))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: folder.appendingPathComponent("model.json"), options: .atomic)
        return record
    }

    static func load(folder: URL, expected: SNNCheckpointRecord, graph: FlyConnectomeGraph?) throws -> (TrainableSNNModel, SignLanguageModuleWrapper) {
        let metadata = folder.appendingPathComponent("model.json")
        let size = try metadata.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size <= 64 * 1024 else { throw TrainingEvaluationError.invalid("Oversized SNN checkpoint metadata.") }
        let record = try JSONDecoder().decode(SNNCheckpointRecord.self, from: Data(contentsOf: metadata))
        try record.config.validate()
        guard record == expected, record.family == "trainable-snn-v1", record.epoch > 0,
              record.configSHA256 == (try record.config.fingerprint),
              [record.inputSHA256, record.splitSHA256, record.weightsSHA256].allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else {
            throw TrainingEvaluationError.invalid("SNN checkpoint family/configuration/provenance mismatch.")
        }
        let model = try TrainableSNNModel(config: record.config, graph: graph)
        guard model.topologySHA256 == record.topologySHA256 else { throw TrainingEvaluationError.invalid("SNN topology mismatch.") }
        let weights = folder.appendingPathComponent("best.safetensors")
        guard try CheckpointCompatibility.fingerprint(weights) == record.weightsSHA256 else {
            throw TrainingEvaluationError.invalid("SNN weights checksum mismatch.")
        }
        let wrapper = SignLanguageModuleWrapper(model: model)
        let shapes = Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened().map { ($0.0, $0.1.shape) })
        try CheckpointCompatibility.validateShapes(expected: shapes, actual: CheckpointCompatibility.readShapes(at: weights))
        try wrapper.update(parameters: ModuleParameters.unflattened(loadArrays(url: weights)), verify: .all)
        wrapper.train(false)
        return (model, wrapper)
    }
}
