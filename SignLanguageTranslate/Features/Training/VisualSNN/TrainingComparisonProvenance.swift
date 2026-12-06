import Foundation
import CryptoKit

/// Portable identity for comparisons; old runs without this evidence are not
/// assumed comparable. File paths never enter the identity.
nonisolated struct TrainingComparisonProvenance: Codable, Equatable, Sendable {
    struct Sample: Codable, Equatable, Sendable {
        let id: String
        let split: String
        let featureSHA256: String
        let targetSHA256: String
    }
    let version: Int
    let preprocessing: String
    let vocabularySHA256: String
    let samples: [Sample]
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func capture(samples: [TrainingDataPipeline.SampleInfo], train: [TrainingDataPipeline.SampleInfo], validation: [TrainingDataPipeline.SampleInfo], vocabulary: TrainingVocabulary) throws -> Self {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let trainIDs = Set(train.map(\.id)), validationIDs = Set(validation.map(\.id))
        guard trainIDs.isDisjoint(with: validationIDs), Set(samples.map(\.id)).count == samples.count else {
            throw TrainingEvaluationError.invalid("Comparison split contains duplicate or overlapping sample IDs.")
        }
        let rows = try samples.sorted { $0.id.uuidString < $1.id.uuidString }.map { sample in
            Sample(id: sample.id.uuidString,
                   split: trainIDs.contains(sample.id) ? "train" : (validationIDs.contains(sample.id) ? "validation" : (sample.split ?? "unassigned")),
                   featureSHA256: try CheckpointCompatibility.fingerprint(sample.featurePath),
                   targetSHA256: digest(try encoder.encode(sample.embedding)))
        }
        let vocabularyData = try encoder.encode(Vocabulary(words: vocabulary.words, embeddings: vocabulary.embeddings))
        return Self(version: 1, preprocessing: "neck-centered-xy-confidence-resample60-v1", vocabularySHA256: digest(vocabularyData), samples: rows)
    }
    private struct Vocabulary: Encodable { let words: [String]; let embeddings: [[Float]] }
    var fingerprint: String {
        get throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return Self.digest(try encoder.encode(self))
        }
    }
    func permitsRanking(with other: Self) -> Bool {
        version == other.version && preprocessing == other.preprocessing && vocabularySHA256 == other.vocabularySHA256 && samples == other.samples
    }
}
