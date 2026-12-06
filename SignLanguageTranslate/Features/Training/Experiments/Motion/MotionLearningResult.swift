import Foundation
import CryptoKit

nonisolated struct MotionLearningRow: Sendable {
    let features: [Double]
    let label: Int
}

nonisolated struct MotionLearningScore: Codable, Equatable, Sendable {
    var samples: Int, correct: Int, loss: Double
    var confusion: [Int] // Four true-label rows, four predicted-label columns.
    init(confusion: [Int], loss: Double) {
        self.confusion = confusion; self.loss = loss
        samples = confusion.reduce(0, +)
        correct = confusion.count == 16 ? (0..<4).reduce(0) { $0 + confusion[$1 * 4 + $1] } : 0
    }
    var accuracy: Double { samples > 0 ? Double(correct) / Double(samples) : 0 }
    var recalls: [Double] {
        guard confusion.count == 16 else { return [] }
        return (0..<4).map { c in
            let n = confusion[(c * 4)..<(c * 4 + 4)].reduce(0, +)
            return n > 0 ? Double(confusion[c * 4 + c]) / Double(n) : 0
        }
    }
    func validate(samples expected: Int) throws {
        guard [64, 128].contains(expected), samples == expected, confusion.count == 16,
              confusion.allSatisfy({ (0...expected).contains($0) }), confusion.reduce(0, +) == expected,
              correct == (0..<4).reduce(0, { $0 + confusion[$1 * 4 + $1] }),
              (0..<4).allSatisfy({ confusion[($0 * 4)..<($0 * 4 + 4)].reduce(0, +) == expected / 4 }),
              loss.isFinite, loss >= 0, loss <= 30 else { throw ExperimentQueueError.invalid("Invalid balanced motion score or confusion matrix") }
    }
    static func evaluate(_ head: MotionReadout, rows: [MotionLearningRow], opposite: Bool = false) throws -> Self {
        guard [64, 128].contains(rows.count) else { throw ExperimentQueueError.invalid("Unexpected motion score sample count") }
        var matrix = Array(repeating: 0, count: 16), loss = 0.0
        for row in rows {
            guard (0..<4).contains(row.label) else { throw ExperimentQueueError.invalid("Invalid motion row label") }
            let label = opposite ? try MotionLearningProtocolV2.oppositeLabel(row.label) : row.label
            let p = try head.probabilities(row.features), predicted = (0..<4).max { p[$0] < p[$1] }!
            matrix[label * 4 + predicted] += 1; loss -= log(max(1e-12, p[label]))
        }
        let score = Self(confusion: matrix, loss: loss / Double(rows.count)); try score.validate(samples: rows.count)
        return score
    }
}

nonisolated struct MotionLearningTestScores: Codable, Equatable, Sendable {
    var epochZero: MotionLearningScore
    var normal: MotionLearningScore
    var reversedOriginal: MotionLearningScore
    var reversedOpposite: MotionLearningScore
    var finalRepeated: MotionLearningScore
    var permuted: MotionLearningScore
    var zero: MotionLearningScore
    func validate() throws {
        for score in [epochZero, normal, reversedOriginal, reversedOpposite, finalRepeated, permuted, zero] { try score.validate(samples: 64) }
        let remapped = [1, 0, 3, 2].flatMap { row in Array(reversedOriginal.confusion[(row * 4)..<(row * 4 + 4)]) }
        guard reversedOpposite.confusion == remapped else { throw ExperimentQueueError.invalid("Reversal scores do not share the same predictions") }
    }
}

nonisolated struct MotionLearningIdentity: Codable, Equatable, Sendable {
    var rendererSeeds: [String: String] // Decimal strings preserve full UInt64 precision in JSON readers.
    var inputs: [String: String]
    var controls: [String: String]
    var permutations: [String: String]
    var trainingOrderSHA256: String
    var initialHeadSHA256: String
    var finalHeadSHA256: String
    var graphSHA256: String
    var wiringSHA256: String?

    static func isSHA(_ value: String) -> Bool { value.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit } }
    static func trainingOrderDigest(seed: UInt64) -> String {
        var hash = SHA256(); hash.update(data: Data("motion-learning-v2/training-order".utf8))
        for epoch in 1...8 { hash.update(data: Data([UInt8(epoch)] + MotionDirectionTask.trainingOrder(seed: seed, epoch: epoch).map(UInt8.init))) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func permutationDigest(seed: UInt64, split: MotionLearningSplit) -> String {
        var hash = SHA256(); hash.update(data: Data("motion-learning-v2/\(split.rawValue)/permutation".utf8))
        for index in 0..<split.count { hash.update(data: Data([UInt8(index)] + MotionLearningProtocolV2.permutation(seed: seed, split: split, index: index).map(UInt8.init))) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    func validate(for job: ExperimentJob) throws {
        let seed = job.settings.seed, splits = Set(MotionLearningSplit.allCases.map(\.rawValue))
        let tests = [MotionLearningSplit.idTest, .shiftTest]
        let controlKeys = Set(tests.flatMap { split in ["reversed", "finalRepeated", "permuted"].map { "\(split.rawValue)/\($0)" } })
        guard Set(rendererSeeds.keys) == splits, Set(inputs.keys) == splits, Set(controls.keys) == controlKeys,
              Set(permutations.keys) == Set(tests.map(\.rawValue)), Set(inputs.values).count == 4,
              (Array(inputs.values) + Array(controls.values) + Array(permutations.values) + [trainingOrderSHA256, initialHeadSHA256, finalHeadSHA256, graphSHA256]).allSatisfy(Self.isSHA),
              graphSHA256 == VisualSNNGraph.artifactSHA256, trainingOrderSHA256 == Self.trainingOrderDigest(seed: seed) else {
            throw ExperimentQueueError.invalid("Invalid motion-learning provenance identities")
        }
        for split in MotionLearningSplit.allCases {
            guard rendererSeeds[split.rawValue] == String(MotionLearningProtocolV2.rendererSeed(seed: seed, split: split)) else { throw ExperimentQueueError.invalid("Wrong renderer seed domain") }
        }
        for split in tests {
            guard permutations[split.rawValue] == Self.permutationDigest(seed: seed, split: split) else { throw ExperimentQueueError.invalid("Wrong temporal permutation identity") }
        }
        let width = job.settings.arm == .direct ? 111 : 100
        let initial = MotionReadout(width: width, seed: seed ^ 0x6a09e667f3bcc909)
        guard initialHeadSHA256 == ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(initial.weights)) else { throw ExperimentQueueError.invalid("Initial head identity differs") }
        if job.settings.arm == .direct {
            guard wiringSHA256 == nil else { throw ExperimentQueueError.invalid("Direct input cannot claim simulated wiring") }
        } else {
            let graph = try VisualSNNGraph.bundled()
            guard wiringSHA256 == (job.settings.arm == .fly ? graph.connectomeSHA256 : graph.shuffledSHA256) else { throw ExperimentQueueError.invalid("Wrong wiring fingerprint") }
        }
    }
}

nonisolated struct MotionLearningPayload: Codable, Equatable, Sendable {
    var schema = 1
    var condition: MotionLearningCondition
    var seed: UInt64
    var initialTrain: MotionLearningScore, finalTrain: MotionLearningScore
    var idTest: MotionLearningTestScores, shiftTest: MotionLearningTestScores
    var activity: MotionActivitySummary
    var identity: MotionLearningIdentity
    var featureWidth: Int, trainableParameters: Int
    func validate(for job: ExperimentJob) throws {
        guard schema == 1, job.settings.isLearningV2, condition.rawValue == (try job.settings.conditionID), seed == job.settings.seed,
              featureWidth == (condition == .direct ? 111 : 100), trainableParameters == 4 * (featureWidth + 1) else {
            throw ExperimentQueueError.invalid("Wrong motion-learning payload condition or dimensions")
        }
        try initialTrain.validate(samples: 128); try finalTrain.validate(samples: 128)
        try idTest.validate(); try shiftTest.validate(); try identity.validate(for: job)
        try activity.validate(simulated: condition != .direct)
    }
}

extension MotionActivitySummary {
    nonisolated func validate(simulated: Bool) throws {
        guard clips == 128, (0...128).contains(nonzeroClips), rawMeanVariance.isFinite, rawMeanVariance >= 0, rawMeanVariance <= 1,
              noninputSpikeFraction.isFinite, (0...1).contains(noninputSpikeFraction), clippedVoltages >= 0, byType.count <= 32 else {
            throw ExperimentQueueError.invalid("Invalid training activity metrics")
        }
        func valid(_ counter: MotionPopulationActivity, cells: Int) -> Bool {
            counter.cells == cells && (0...(cells * 18 * 128)).contains(counter.spikes) &&
            (0...(cells * 128)).contains(counter.activeCellClipPairs) && (0...128).contains(counter.clipsWithSpikes) &&
            (0...(cells * 18 * 128)).contains(counter.clippedVoltages) && counter.peakPreResetVoltage.isFinite &&
            (0...5).contains(counter.peakPreResetVoltage) &&
            (counter.spikes == 0 ? (counter.activeCellClipPairs == 0 && counter.clipsWithSpikes == 0) : (counter.activeCellClipPairs > 0 && counter.clipsWithSpikes > 0 && counter.peakPreResetVoltage >= 1))
        }
        if !simulated {
            guard byType.isEmpty, valid(input, cells: 0), valid(internalCells, cells: 0), valid(output, cells: 0),
                  noninputSpikeFraction == 0, clippedVoltages == 0 else { throw ExperimentQueueError.invalid("Direct control contains simulated activity") }
            return
        }
        let graph = try VisualSNNGraph.bundled()
        let counts = Dictionary(grouping: graph.nodes, by: \.type).mapValues(\.count)
        guard Set(byType.keys) == Set(counts.keys), byType.allSatisfy({ valid($0.value, cells: counts[$0.key]!) }),
              valid(input, cells: graph.inputIndices.count), valid(output, cells: graph.outputIndices.count),
              valid(internalCells, cells: graph.count - graph.inputIndices.count - graph.outputIndices.count),
              clippedVoltages == input.clippedVoltages + internalCells.clippedVoltages + output.clippedVoltages,
              abs(noninputSpikeFraction - Double(internalCells.spikes + output.spikes) / Double((internalCells.cells + output.cells) * 18 * 128)) < 1e-12 else {
            throw ExperimentQueueError.invalid("Training activity counters do not match the protected graph")
        }
        let inputTypes = Set(graph.inputIndices.map { graph.nodes[$0].type }), outputTypes = Set(graph.outputIndices.map { graph.nodes[$0].type })
        for (population, keys) in [(input, inputTypes), (output, outputTypes), (internalCells, Set(counts.keys).subtracting(inputTypes).subtracting(outputTypes))] {
            let rows = keys.compactMap { byType[$0] }
            guard population.cells == rows.reduce(0, { $0 + $1.cells }), population.spikes == rows.reduce(0, { $0 + $1.spikes }),
                  population.activeCellClipPairs == rows.reduce(0, { $0 + $1.activeCellClipPairs }),
                  population.clippedVoltages == rows.reduce(0, { $0 + $1.clippedVoltages }),
                  population.peakPreResetVoltage == rows.map(\.peakPreResetVoltage).max() ?? 0,
                  population.clipsWithSpikes >= rows.map(\.clipsWithSpikes).max() ?? 0,
                  population.clipsWithSpikes <= min(128, rows.reduce(0, { $0 + $1.clipsWithSpikes })) else {
                throw ExperimentQueueError.invalid("Population/type activity totals disagree")
            }
        }
    }
}
