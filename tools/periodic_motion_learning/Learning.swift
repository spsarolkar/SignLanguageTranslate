import Foundation

struct PeriodicRows {
    let features: [[Double]], labels: [Int]
    func validate(width: Int) throws {
        guard features.count == 256, labels.count == 256,
              (0..<4).allSatisfy({ c in labels.filter { $0 == c }.count == 64 }),
              features.allSatisfy({ $0.count == width && $0.allSatisfy(\.isFinite) }) else { throw ExperimentQueueError.invalid("Invalid complete phase feature panel") }
    }
}
struct PeriodicScore: Codable, Equatable {
    let confusion: [Int], meanCE: Double
    let total: Int, correct: Int, perClassCorrect: [Int], recalls: [Double]
    init(confusion: [Int], meanCE: Double) {
        self.confusion = confusion; self.meanCE = meanCE
        total = confusion.reduce(0,+)
        perClassCorrect = confusion.count == 16 ? (0..<4).map { confusion[$0 * 4 + $0] } : []
        correct = perClassCorrect.reduce(0,+)
        recalls = perClassCorrect.map { Double($0) / 64 }
    }
    var valid: Bool {
        confusion.count == 16 && confusion.allSatisfy { $0 >= 0 && $0 <= 64 } &&
        (0..<4).allSatisfy { confusion[($0 * 4)..<($0 * 4 + 4)].reduce(0,+) == 64 } &&
        total == 256 && correct == (0..<4).reduce(0) { $0 + confusion[$1 * 4 + $1] } &&
        perClassCorrect == (0..<4).map { confusion[$0 * 4 + $0] } && recalls == perClassCorrect.map { Double($0) / 64 } && meanCE.isFinite && meanCE >= 0
    }
    static func evaluate(_ head: MotionReadout, rows: PeriodicRows, opposite: Bool = false) throws -> Self {
        try rows.validate(width: head.width)
        var confusion = Array(repeating: 0, count: 16), loss = 0.0
        for i in rows.labels.indices {
            let label = rows.labels[i] ^ (opposite ? 1 : 0)
            confusion[label * 4 + (try head.predict(rows.features[i]))] += 1
            loss += try head.loss(rows.features[i], label: label)
        }
        let result = Self(confusion: confusion, meanCE: loss / 256)
        guard result.valid else { throw ExperimentQueueError.invalid("Invalid finite score") }; return result
    }
}
struct PeriodicPanelScores: Codable, Equatable {
    var initial: PeriodicScore, final: PeriodicScore
    var controls: [String:PeriodicScore]
}
struct PeriodicEpoch: Codable, Equatable {
    let epoch: Int, onlineTrainCE: Double, validation: PeriodicScore
    let orderSHA256: String, headSHA256: String
}
struct PeriodicCheckpoint: Codable {
    let recipe: String, seed: String, arm: MotionExperimentArm
    var inputIdentity: String
    let completedEpoch: Int, updates: Int
    let head: MotionReadout, history: [PeriodicEpoch]
}
struct PeriodicEncodedData {
    let train: PeriodicRows
    var validation: PeriodicRows
    let tests: [String:[String:PeriodicRows]]
    let activity: MotionActivitySummary, inputIdentity: String, featureHashes: [String:String], wiringSHA256: String
}
struct PeriodicResult: Codable {
    var recipe = PeriodicProtocol.recipe
    let seed: String, arm: MotionExperimentArm
    let inputIdentity: String, graphSHA256: String, wiringSHA256: String, featureHashes: [String:String]
    let configuredGain: Double, effectiveRecurrenceGain: Double
    let originalHead: MotionReadout, finalHead: MotionReadout
    let completedEpochs: Int, updates: Int, history: [PeriodicEpoch]
    let trainInitial: PeriodicScore, trainFinal: PeriodicScore
    let panels: [String:PeriodicPanelScores], activity: MotionActivitySummary
}
enum PeriodicTrainer {
    static func run(data: PeriodicEncodedData, seed: UInt64, arm: MotionExperimentArm, checkpoint: PeriodicCheckpoint? = nil,
                    boundary: () throws -> Void = {}, onUpdate: () -> Void = {}, save: (PeriodicCheckpoint) throws -> Void = { _ in }) throws -> PeriodicResult {
        let width = arm == .direct ? 111 : 100
        try data.train.validate(width: width); try data.validation.validate(width: width)
        guard Set(data.tests.keys) == Set(PeriodicSplit.tests.map(\.rawValue)) else { throw ExperimentQueueError.invalid("Missing test partitions") }
        for controls in data.tests.values {
            guard Set(controls.keys) == Set(PeriodicControl.allCases.map(\.rawValue)) else { throw ExperimentQueueError.invalid("Missing encodings") }
            for rows in controls.values { try rows.validate(width: width) }
        }
        let original = MotionReadout(width: width, seed: seed ^ 0x6a09e667f3bcc909)
        var head = original, history = [PeriodicEpoch](), completed = 0
        if let state = checkpoint {
            try state.head.validate()
            guard state.recipe == PeriodicProtocol.recipe, state.seed == String(seed), state.arm == arm,
                  state.inputIdentity == data.inputIdentity, state.head.width == width,
                  (0...8).contains(state.completedEpoch), state.updates == state.completedEpoch * 256,
                  state.history.count == state.completedEpoch,
                  state.history.enumerated().allSatisfy({ $0.element.epoch == $0.offset + 1 && $0.element.onlineTrainCE.isFinite && $0.element.onlineTrainCE >= 0 && $0.element.validation.valid && $0.element.orderSHA256 == PeriodicProtocol.indicesHash(PeriodicProtocol.order(seed: seed, epoch: $0.offset + 1)) }),
                  state.completedEpoch > 0 ? state.history.last!.headSHA256 == PeriodicProtocol.doublesHash(state.head.weights) : state.head == original else { throw ExperimentQueueError.invalid("Checkpoint identity/progress mismatch") }
            head = state.head; history = state.history; completed = state.completedEpoch
        }
        let initialTrain = try PeriodicScore.evaluate(original, rows: data.train)
        if completed < 8 { for epoch in (completed + 1)...8 {
            try boundary(); let order = PeriodicProtocol.order(seed: seed, epoch: epoch)
            var loss = 0.0
            for i in order { try boundary(); loss += try head.train(data.train.features[i], label: data.train.labels[i], rate: 0.02); onUpdate() }
            let metric = PeriodicEpoch(epoch: epoch, onlineTrainCE: loss / 256,
                                       validation: try PeriodicScore.evaluate(head, rows: data.validation),
                                       orderSHA256: PeriodicProtocol.indicesHash(order), headSHA256: PeriodicProtocol.doublesHash(head.weights))
            history.append(metric)
            try save(PeriodicCheckpoint(recipe: PeriodicProtocol.recipe, seed: String(seed), arm: arm, inputIdentity: data.inputIdentity, completedEpoch: epoch, updates: epoch * 256, head: head, history: history))
        } }
        var panels = [String:PeriodicPanelScores]()
        for split in PeriodicSplit.tests {
            try boundary(); let rows = data.tests[split.rawValue]!
            var controls = [String:PeriodicScore]()
            for kind in PeriodicControl.allCases where kind != .normal {
                try boundary(); controls[kind.rawValue] = try PeriodicScore.evaluate(head, rows: rows[kind.rawValue]!)
            }
            controls["reversedOpposite"] = try PeriodicScore.evaluate(head, rows: rows["reversed"]!, opposite: true)
            controls["zero"] = try PeriodicScore.evaluate(head, rows: PeriodicRows(features: Array(repeating: Array(repeating: 0, count: width), count: 256), labels: rows["normal"]!.labels))
            panels[split.rawValue] = PeriodicPanelScores(initial: try PeriodicScore.evaluate(original, rows: rows["normal"]!), final: try PeriodicScore.evaluate(head, rows: rows["normal"]!), controls: controls)
        }
        try boundary()
        return PeriodicResult(seed: String(seed), arm: arm, inputIdentity: data.inputIdentity, graphSHA256: VisualSNNGraph.digest, wiringSHA256: data.wiringSHA256, featureHashes: data.featureHashes,
                              configuredGain: 0.9, effectiveRecurrenceGain: arm == .direct ? 0 : 0.9,
                              originalHead: original, finalHead: head, completedEpochs: 8, updates: 2048, history: history,
                              trainInitial: initialTrain, trainFinal: try PeriodicScore.evaluate(head, rows: data.train), panels: panels, activity: data.activity)
    }
}
