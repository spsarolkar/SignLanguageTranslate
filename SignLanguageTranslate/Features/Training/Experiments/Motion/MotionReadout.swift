import Foundation

nonisolated struct MotionReadout: Codable, Equatable, Sendable {
    let width: Int
    var weights: [Double] // Four rows, each width + bias.
    init(width: Int, seed: UInt64) {
        self.width = width
        var rng = MotionRNG(state: seed)
        weights = (0..<(4 * (width + 1))).map { _ in (rng.unit() * 2 - 1) * 0.02 }
    }
    func validate() throws {
        guard (1...4096).contains(width), weights.count == 4 * (width + 1), weights.allSatisfy(\.isFinite) else {
            throw ExperimentQueueError.invalid("Invalid motion readout shape or weights.")
        }
    }
    func probabilities(_ x: [Double]) throws -> [Double] {
        try validate()
        guard x.count == width, x.allSatisfy(\.isFinite) else { throw ExperimentQueueError.invalid("Invalid motion readout features.") }
        let logits = (0..<4).map { c in
            x.indices.reduce(weights[c * (width + 1) + width]) { $0 + weights[c * (width + 1) + $1] * x[$1] }
        }
        guard logits.allSatisfy(\.isFinite) else { throw ExperimentQueueError.invalid("Non-finite motion logits.") }
        let largest = logits.max()!
        let values = logits.map { exp($0 - largest) }, total = values.reduce(0, +)
        return values.map { $0 / total }
    }
    func predict(_ x: [Double]) throws -> Int {
        let p = try probabilities(x)
        return (0..<4).max { p[$0] < p[$1] }!
    }
    func loss(_ x: [Double], label: Int) throws -> Double {
        guard (0..<4).contains(label) else { throw ExperimentQueueError.invalid("Invalid motion class.") }
        return -log(max(1e-12, try probabilities(x)[label]))
    }
    @discardableResult mutating func train(_ x: [Double], label: Int, rate: Double) throws -> Double {
        guard (0..<4).contains(label), rate.isFinite, rate > 0, rate <= 1 else { throw ExperimentQueueError.invalid("Invalid SGD update.") }
        let p = try probabilities(x), loss = -log(max(1e-12, p[label]))
        for c in 0..<4 {
            let gradient = p[c] - (c == label ? 1 : 0), offset = c * (width + 1)
            for j in x.indices { weights[offset + j] -= rate * gradient * x[j] }
            weights[offset + width] -= rate * gradient
        }
        try validate(); return loss
    }
}

nonisolated struct MotionTrainingState: Codable, Sendable {
    var schema = 1
    var configurationSHA256: String
    let completedEpoch: Int
    var head: MotionReadout
    let history: [ExperimentEpochMetric]
    func validate(for job: ExperimentJob) throws {
        try head.validate()
        guard schema == 1, configurationSHA256 == (try job.settings.digest),
              completedEpoch == job.completedEpochs, (0...job.settings.epochs).contains(completedEpoch),
              head.width == (job.settings.arm == .direct ? 111 : 100), history.count == completedEpoch,
              history.enumerated().allSatisfy({ $0.element.epoch == $0.offset + 1 && $0.element.trainLoss.isFinite && $0.element.validationLoss.isFinite && $0.element.validationAccuracy.isFinite }) else {
            throw ExperimentQueueError.invalid("Motion full-state identity, ordering or dimensions differ.")
        }
    }
}
