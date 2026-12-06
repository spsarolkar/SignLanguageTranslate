import Foundation

nonisolated struct ModelTestReport: Codable, Sendable {
    struct Row: Codable, Equatable, Sendable {
        let sampleID: String
        let expected: String
        let predicted: String
        let top5: [String]
        let inputSHA256: String
    }
    let version: Int
    let family: String
    let modelDescription: String
    let arm: String?
    let checkpointSHA256: String
    let comparisonIdentity: String?
    let vocabulary: [String]
    let vocabularySHA256: String
    let rows: [Row]
    let total: Int
    let skipped: Int
    let epoch: Int
    let meanPreprocessingSeconds: Double
    let warmedMeanForwardSeconds: Double?
    let thermal: String
    let createdAt: Date
    var top1: Double { 100 * Double(rows.filter { $0.expected == $0.predicted }.count) / Double(max(1,rows.count)) }
    var top5: Double { 100 * Double(rows.filter { $0.top5.contains($0.expected) }.count) / Double(max(1,rows.count)) }
    var macroF1: Double {
        vocabulary.reduce(0.0) { result, word in
            let tp = rows.filter { $0.expected == word && $0.predicted == word }.count
            let fp = rows.filter { $0.expected != word && $0.predicted == word }.count
            let fn = rows.filter { $0.expected == word && $0.predicted != word }.count
            let denominator = 2*tp+fp+fn
            return result + (denominator == 0 ? 0 : 100 * Double(2*tp)/Double(denominator))
        } / Double(max(1,vocabulary.count))
    }
    func permitsRanking(with other: Self) -> Bool {
        guard let identity = comparisonIdentity, identity == other.comparisonIdentity,
              version == other.version, vocabulary == other.vocabulary,
              vocabularySHA256 == other.vocabularySHA256, !rows.isEmpty else { return false }
        let a = rows.sorted { $0.sampleID < $1.sampleID }, b = other.rows.sorted { $0.sampleID < $1.sampleID }
        return a.count == b.count && zip(a,b).allSatisfy { $0.sampleID == $1.sampleID && $0.expected == $1.expected && $0.inputSHA256 == $1.inputSHA256 }
    }
}
