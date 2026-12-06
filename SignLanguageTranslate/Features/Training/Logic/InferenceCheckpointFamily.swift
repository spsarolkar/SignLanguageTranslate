import Foundation

/// Probe only the recorded family; the selected store still validates the
/// complete specification, fingerprint and parameter shapes before applying it.
nonisolated enum InferenceCheckpointFamily: String {
    case transformer
    case bilstmV2 = "bilstm-v2"
    case visualSNN = "visual-snn-v1"
    case visualSNNV2 = "visual-snn-v2"

    static func read(at checkpoint: URL) throws -> Self {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: checkpoint.path, isDirectory: &directory) else {
            throw TrainingEvaluationError.invalid("Checkpoint metadata is missing.")
        }
        let url = directory.boolValue ? checkpoint.appendingPathComponent("checkpoint.json") : checkpoint
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw TrainingEvaluationError.invalid("Checkpoint metadata is oversized or empty.")
        }
        struct Probe: Decodable {
            struct Specification: Decodable { let family: String }
            let specification: Specification?
        }
        let probe = try JSONDecoder().decode(Probe.self, from: data)
        // Historical Transformer layouts may lack a versioned specification;
        // ModelPersistence retains responsibility for strict legacy validation.
        guard let family = probe.specification?.family else { return .transformer }
        guard let known = Self(rawValue: family) else {
            throw TrainingEvaluationError.invalid("Unsupported checkpoint family: \(family). Legacy v1 files remain preserved.")
        }
        return known
    }
}
