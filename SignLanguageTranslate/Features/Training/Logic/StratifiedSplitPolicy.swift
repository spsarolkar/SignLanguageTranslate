import CryptoKit
import Foundation

/// Shared by the iPad dashboard and the offline dataset exporter.
nonisolated enum StratifiedSplitPolicy {
    enum Split: String, CaseIterable, Codable, Sendable {
        case train, validation, test
    }

    struct Percentages: Codable, Sendable {
        let train: Int
        let validation: Int
        let test: Int

        var values: [Int] { [train, validation, test] }
    }

    struct Clip: Sendable {
        let id: String
        let word: String
    }

    enum InputError: LocalizedError {
        case invalidPercentages, noClips, invalidIdentity, duplicateIdentity

        var errorDescription: String? {
            switch self {
            case .invalidPercentages: return "Use three positive split percentages that add up to 100."
            case .noClips: return "No clips with a single sign label are available to split."
            case .invalidIdentity: return "A clip is missing its stable identity or sign label."
            case .duplicateIdentity: return "The dataset contains duplicate clip identities."
            }
        }
    }

    static let defaultPercentages = Percentages(train: 80, validation: 10, test: 10)
    static let defaultSeed: UInt64 = 20261127

    static func clipID(dataset: String, path: String) -> String {
        digest("\(dataset)\u{0}\(path)")
    }

    static func assign(_ clips: [Clip], percentages: Percentages, seed: UInt64) throws -> [String: Split] {
        let weights = percentages.values
        guard weights.allSatisfy({ (1...98).contains($0) }), weights.reduce(0, +) == 100 else {
            throw InputError.invalidPercentages
        }
        guard !clips.isEmpty else { throw InputError.noClips }
        guard clips.allSatisfy({ !$0.id.isEmpty && !$0.word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw InputError.invalidIdentity
        }
        guard Set(clips.map(\.id)).count == clips.count else { throw InputError.duplicateIdentity }

        var assignments: [String: Split] = [:]
        assignments.reserveCapacity(clips.count)
        for group in Dictionary(grouping: clips, by: \.word).values {
            let ordered = group.map { clip in
                (id: clip.id, rank: digest("\(seed)\u{0}\(clip.id)"))
            }.sorted { ($0.rank, $0.id) < ($1.rank, $1.id) }
            let counts = allocate(count: group.count, weights: weights)
            var offset = 0
            for (split, count) in zip(Split.allCases, counts) {
                for clip in ordered[offset..<(offset + count)] {
                    assignments[clip.id] = split
                }
                offset += count
            }
        }
        return assignments
    }

    private static func allocate(count: Int, weights: [Int]) -> [Int] {
        if count == 1 { return [1, 0, 0] }
        if count == 2 { return [1, 0, 1] }

        // Reserve coverage first, then use the largest shortfall from the target.
        // Compare integer hundredths so tied quotas have stable tie breaks.
        var counts = [1, 1, 1]
        let targets = weights.map { $0 * count }
        for _ in 3..<count {
            var best = 0
            for index in 1..<counts.count {
                if targets[index] - counts[index] * 100 > targets[best] - counts[best] * 100 {
                    best = index
                }
            }
            counts[best] += 1
        }
        return counts
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
