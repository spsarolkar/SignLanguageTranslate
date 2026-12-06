import Foundation

nonisolated enum MotionLearningSplit: String, Codable, CaseIterable, Sendable {
    case train, validation, idTest, shiftTest
    var count: Int { self == .train ? 128 : 64 }
}

nonisolated enum MotionLearningCondition: String, Codable, CaseIterable, Sendable {
    case fly09, shuffled09, direct, fly03, shuffled03
    var arm: MotionExperimentArm {
        switch self { case .fly09, .fly03: return .fly; case .shuffled09, .shuffled03: return .shuffled; case .direct: return .direct }
    }
    var gain: Double { switch self { case .fly09, .shuffled09: return 0.9; case .fly03, .shuffled03: return 0.3; case .direct: return 0 } }
    var dynamics: String { self == .direct ? "direct-temporal-moments-unitreadout-v2" : "lif-d0.8-r\(gain)-th1-drive2-unitreadout-v2" }
}

nonisolated enum MotionLearningProtocolV2 {
    static let executor = "motion-learning-v2"
    static let protocolID = "motion-learning-v2-train128-idval64-idtest64-shift64-sgd8"
    static let seeds: [UInt64] = [71, 89, 107]
    static let mode = "cpu-sparse-frozen-sgd-readout-v2"
    static let description = "Existing32x32 Gaussian/18-frame renderer; train128, ID validation64, ID test64, known-shift64. ID splits use original train nuisance ranges and distinct XOR source seeds; shifted test uses original test ranges. Source IDs are retained. Frozen unsigned normalized wiring; gain is condition-specific, drive2/decay0.8/threshold1. Unit-norm readout; only8-epoch SGD head learns. Fresh draws do not erase prior distribution knowledge."

    static func condition(for settings: MotionJobSettings) -> MotionLearningCondition? {
        MotionLearningCondition.allCases.first { $0.arm == settings.arm && $0.dynamics == settings.dynamicsContract }
    }

    static func jobs() -> [ExperimentJob] {
        seeds.flatMap { seed in MotionLearningCondition.allCases.map { condition in
            var job = ExperimentJob()
            job.settings.executor = executor; job.settings.protocolID = protocolID
            job.settings.arm = condition.arm; job.settings.seed = seed; job.settings.dynamicsContract = condition.dynamics
            job.budget.maxUpdates = 2048
            return job
        } }
    }

    static func rendererSeed(seed: UInt64, split: MotionLearningSplit) -> UInt64 {
        switch split {
        case .train, .shiftTest: return seed
        case .validation: return seed ^ 0xa5a5a5a5a5a5a5a5
        case .idTest: return seed ^ 0x5a5a5a5a5a5a5a5a
        }
    }
    static func clip(seed: UInt64, split: MotionLearningSplit, index: Int) -> MotionClip {
        precondition((0..<split.count).contains(index))
        return MotionDirectionTask.clip(seed: rendererSeed(seed: seed, split: split), split: split == .shiftTest ? .test : .train, index: index)
    }
    static func oppositeLabel(_ label: Int) throws -> Int {
        guard (0..<4).contains(label) else { throw ExperimentQueueError.invalid("Invalid motion direction") }
        return label ^ 1
    }
    static func permutation(seed: UInt64, split: MotionLearningSplit, index: Int) -> [Int] {
        var rng = MotionRNG(state: seed ^ rendererSeed(seed: seed, split: split) ^ UInt64(index) ^ 0x243f6a8885a308d3)
        var middle = Array(1...16)
        for i in stride(from: 15, through: 1, by: -1) { middle.swapAt(i, Int(rng.next() % UInt64(i + 1))) }
        return [0] + middle + [17]
    }
    static func permuted(_ clip: MotionClip, seed: UInt64, split: MotionLearningSplit, index: Int) -> MotionClip {
        let frames = permutation(seed: seed, split: split, index: index).flatMap { Array(clip.frames[($0 * 1024)..<(($0 + 1) * 1024)]) }
        return MotionClip(id: clip.id + "/endpoint-permutation-v2", label: clip.label, speed: clip.speed, contrast: clip.contrast, frames: frames)
    }
    static func finalRepeated(_ clip: MotionClip) -> MotionClip {
        let last = Array(clip.frames.suffix(1024))
        return MotionClip(id: clip.id + "/final-repeat-v2", label: clip.label, speed: clip.speed, contrast: clip.contrast,
                          frames: (0..<18).flatMap { _ in last })
    }
}
