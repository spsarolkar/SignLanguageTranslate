import Foundation
import CryptoKit
import UIKit

nonisolated struct MotionLearningControlRows: Sendable {
    var normal: [MotionLearningRow], reversed: [MotionLearningRow], finalRepeated: [MotionLearningRow], permuted: [MotionLearningRow]
}
nonisolated struct MotionLearningEncodedData: Sendable {
    var training: [MotionLearningRow], validation: [MotionLearningRow]
    var idTest: MotionLearningControlRows, shiftTest: MotionLearningControlRows
    var activity: MotionActivitySummary
    var identity: MotionLearningIdentity
    func validate(for job: ExperimentJob) throws {
        let width = job.settings.arm == .direct ? 111 : 100
        for (rows, count) in [(training, 128), (validation, 64), (idTest.normal, 64), (idTest.reversed, 64), (idTest.finalRepeated, 64), (idTest.permuted, 64), (shiftTest.normal, 64), (shiftTest.reversed, 64), (shiftTest.finalRepeated, 64), (shiftTest.permuted, 64)] {
            guard rows.count == count, rows.allSatisfy({ $0.features.count == width && $0.features.allSatisfy(\.isFinite) && (0..<4).contains($0.label) }),
                  (0..<4).allSatisfy({ label in rows.filter { $0.label == label }.count == count / 4 }) else {
                throw ExperimentQueueError.invalid("Invalid encoded motion-learning rows")
            }
        }
        try identity.validate(for: job); try activity.validate(simulated: job.settings.arm != .direct)
    }
}

/// Fixed protocol: encoding never reads labels for adaptation; only training rows update the head.
@MainActor struct MotionLearningExecutor: ExperimentExecutor {
    func run(job: ExperimentJob, checkpoint: Data?, boundary: @escaping ExperimentBoundary,
             save: @escaping ExperimentCheckpointPublisher) async throws -> ExperimentResult {
        _ = try state(job: job, checkpoint: checkpoint)
        let data = try await encode(job: job, boundary: boundary)
        return try await trainEncoded(job: job, data: data, checkpoint: checkpoint, boundary: boundary, save: save)
    }

    private func initialHead(_ job: ExperimentJob) -> MotionReadout {
        MotionReadout(width: job.settings.arm == .direct ? 111 : 100, seed: job.settings.seed ^ 0x6a09e667f3bcc909)
    }
    private func state(job: ExperimentJob, checkpoint: Data?) throws -> MotionTrainingState {
        try job.validate()
        guard job.settings.isLearningV2 else { throw ExperimentQueueError.invalid("Wrong motion-learning executor version") }
        if let checkpoint {
            guard checkpoint.count <= 2 * 1024 * 1024 else { throw ExperimentQueueError.invalid("Motion state exceeds its size limit") }
            let state = try ExperimentQueueCoding.decode(MotionTrainingState.self, from: checkpoint)
            try state.validate(for: job); return state
        }
        guard job.completedEpochs == 0 else { throw ExperimentQueueError.invalid("Motion checkpoint is missing") }
        return MotionTrainingState(configurationSHA256: try job.settings.digest, completedEpoch: 0, head: initialHead(job), history: [])
    }
    private func append(_ clip: MotionClip, to hash: inout SHA256) {
        hash.update(data: Data(clip.id.utf8)); clip.frames.withUnsafeBytes { hash.update(data: Data($0)) }
    }
    private func digest(_ hash: SHA256) -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }

    private func encode(job: ExperimentJob, boundary: @escaping ExperimentBoundary) async throws -> MotionLearningEncodedData {
        let started = ContinuousClock.now
        let graph = try VisualSNNGraph.bundled(), seed = job.settings.seed
        let circuit = try MotionCircuit(graph: graph, arm: job.settings.arm, recurrenceGain: job.settings.recurrenceGain)
        var rows = [MotionLearningSplit: [MotionLearningRow]](), testRows = [MotionLearningSplit: MotionLearningControlRows]()
        var inputs = [String:String](), rendererSeeds = inputs, controls = inputs, permutations = inputs
        var ids = Set<String>(), pixels = Set<String>(), activity = MotionActivityAccumulator(width: circuit.width)
        try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: started), message: "Preparing calibrated motion encoding"))
        for split in MotionLearningSplit.allCases {
            var sourceHash = SHA256(); sourceHash.update(data: Data(job.settings.inputContract.utf8))
            var controlHashes = Dictionary(uniqueKeysWithValues: ["reversed", "finalRepeated", "permuted"].map { ($0, SHA256()) })
            for key in controlHashes.keys { controlHashes[key]!.update(data: Data(job.settings.inputContract.utf8)) }
            var normal = [MotionLearningRow](), backward = normal, frozen = normal, permuted = normal
            for index in 0..<split.count {
                let start = ContinuousClock.now, clip = MotionLearningProtocolV2.clip(seed: seed, split: split, index: index)
                let pixelHash = clip.frames.withUnsafeBytes { ExperimentQueueCoding.digest(Data($0)) }
                guard ids.insert(clip.id).inserted, pixels.insert(pixelHash).inserted else { throw ExperimentQueueError.invalid("Duplicate source ID or pixels across motion splits") }
                append(clip, to: &sourceHash)
                let observation = try circuit.observe(clip, collectActivity: split == .train)
                if split == .train { try activity.add(observation) }
                normal.append(MotionLearningRow(features: observation.features, label: clip.label))
                try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: start), message: "Encoding \(split.rawValue) \(index + 1)/\(split.count)"))
                if split == .idTest || split == .shiftTest {
                    for (key, transformed) in [("reversed", clip.reversingFrames()), ("finalRepeated", MotionLearningProtocolV2.finalRepeated(clip)), ("permuted", MotionLearningProtocolV2.permuted(clip, seed: seed, split: split, index: index))] {
                        let controlStart = ContinuousClock.now
                        append(transformed, to: &controlHashes[key]!)
                        let row = MotionLearningRow(features: try circuit.features(transformed), label: clip.label)
                        switch key { case "reversed": backward.append(row); case "finalRepeated": frozen.append(row); default: permuted.append(row) }
                        try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: controlStart), message: "Encoding \(split.rawValue) \(key) \(index + 1)/64"))
                    }
                }
            }
            rows[split] = normal; inputs[split.rawValue] = digest(sourceHash)
            rendererSeeds[split.rawValue] = String(MotionLearningProtocolV2.rendererSeed(seed: seed, split: split))
            if split == .idTest || split == .shiftTest {
                testRows[split] = MotionLearningControlRows(normal: normal, reversed: backward, finalRepeated: frozen, permuted: permuted)
                for (key, hash) in controlHashes { controls["\(split.rawValue)/\(key)"] = digest(hash) }
                permutations[split.rawValue] = MotionLearningIdentity.permutationDigest(seed: seed, split: split)
            }
        }
        let headHash = ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(initialHead(job).weights))
        let identity = MotionLearningIdentity(rendererSeeds: rendererSeeds, inputs: inputs, controls: controls, permutations: permutations,
            trainingOrderSHA256: MotionLearningIdentity.trainingOrderDigest(seed: seed), initialHeadSHA256: headHash, finalHeadSHA256: headHash,
            graphSHA256: VisualSNNGraph.artifactSHA256, wiringSHA256: job.settings.arm == .direct ? nil : (job.settings.arm == .fly ? graph.connectomeSHA256 : graph.shuffledSHA256))
        return MotionLearningEncodedData(training: rows[.train]!, validation: rows[.validation]!, idTest: testRows[.idTest]!, shiftTest: testRows[.shiftTest]!, activity: activity.summary, identity: identity)
    }

    /// Shared by production and synthetic fixtures. Recovery reconstructs the original epoch-zero head.
    func trainEncoded(job: ExperimentJob, data: MotionLearningEncodedData, checkpoint: Data?, boundary: @escaping ExperimentBoundary,
                      save: @escaping ExperimentCheckpointPublisher) async throws -> ExperimentResult {
        let setup = ContinuousClock.now, thermalStart = SNNDeviceContext.thermal
        var state = try state(job: job, checkpoint: checkpoint)
        try data.validate(for: job)
        let initial = initialHead(job), initialTrain = try MotionLearningScore.evaluate(initial, rows: data.training)
        let idZero = try MotionLearningScore.evaluate(initial, rows: data.idTest.normal), shiftZero = try MotionLearningScore.evaluate(initial, rows: data.shiftTest.normal)
        try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: setup)))
        var charged = job.updates
        if state.completedEpoch < 8 {
            for epoch in (state.completedEpoch + 1)...8 {
                var onlineLoss = 0.0
                for index in MotionDirectionTask.trainingOrder(seed: job.settings.seed, epoch: epoch) {
                    guard charged < job.budget.maxUpdates else { throw ExperimentQueueError.invalid("Update budget exhausted before completing the fixed protocol") }
                    let start = ContinuousClock.now, row = data.training[index]
                    onlineLoss += try state.head.train(row.features, label: row.label, rate: job.settings.learningRate); charged += 1
                    try await boundary(ExperimentWorkProgress(updates: 1, activeSeconds: ExperimentProcessMemory.seconds(since: start), message: "Training calibrated epoch \(epoch)/8"))
                }
                let start = ContinuousClock.now, score = try MotionLearningScore.evaluate(state.head, rows: data.validation)
                let history = state.history + [ExperimentEpochMetric(epoch: epoch, trainLoss: onlineLoss / 128, validationLoss: score.loss, validationAccuracy: score.accuracy)]
                state = MotionTrainingState(configurationSHA256: try job.settings.digest, completedEpoch: epoch, head: state.head, history: history)
                let bytes = try ExperimentQueueCoding.encode(state)
                try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: start)))
                try await save(epoch, epoch * 128, bytes)
            }
        }
        let start = ContinuousClock.now
        func scores(_ rows: MotionLearningControlRows, zero: MotionLearningScore) throws -> MotionLearningTestScores {
            let ablated = rows.normal.map { MotionLearningRow(features: Array(repeating: 0, count: state.head.width), label: $0.label) }
            return try MotionLearningTestScores(epochZero: zero, normal: .evaluate(state.head, rows: rows.normal),
                reversedOriginal: .evaluate(state.head, rows: rows.reversed), reversedOpposite: .evaluate(state.head, rows: rows.reversed, opposite: true),
                finalRepeated: .evaluate(state.head, rows: rows.finalRepeated), permuted: .evaluate(state.head, rows: rows.permuted), zero: .evaluate(state.head, rows: ablated))
        }
        var identity = data.identity; identity.finalHeadSHA256 = ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(state.head.weights))
        let payload = try MotionLearningPayload(condition: MotionLearningProtocolV2.condition(for: job.settings)!, seed: job.settings.seed,
            initialTrain: initialTrain, finalTrain: .evaluate(state.head, rows: data.training), idTest: scores(data.idTest, zero: idZero), shiftTest: scores(data.shiftTest, zero: shiftZero),
            activity: data.activity, identity: identity, featureWidth: state.head.width, trainableParameters: state.head.weights.count)
        var result = ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest, executionMode: MotionLearningProtocolV2.mode, attemptID: job.attemptID,
            metrics: ["idTestAccuracy": payload.idTest.normal.accuracy, "shiftTestAccuracy": payload.shiftTest.normal.accuracy, "initialTrainLoss": initialTrain.loss, "finalTrainLoss": payload.finalTrain.loss,
                      "trainingActivityPassed": data.activity.passesTrainingScreen ? 1 : 0, "recurrenceGain": try job.settings.recurrenceGain], history: state.history,
            context: ["condition": payload.condition.rawValue, "seed": String(job.settings.seed), "resumedEpoch": String(job.completedEpochs), "device": UIDevice.current.model, "os": UIDevice.current.systemVersion,
                      "thermalStart": thermalStart, "thermalEnd": SNNDeviceContext.thermal, "precision": "Float32 frames; Float64 CPU dynamics and SGD", "generator": MotionLearningProtocolV2.description],
            notes: ["Frozen unsigned wiring; only the readout learns. Raw activity is training-only. Passive output voltages are not output spikes.", "CPU execution; RSS covers the app; no GPU or energy measurement.", "Fixed settings, epochs and controls; validation is observational. Known-shift robustness and ID learning are separate gates.", "Recovery reconstructs the original head and replays partial epochs within charged budgets."])
        #if targetEnvironment(simulator)
        result.context["platform"] = "iOS Simulator"
        #else
        result.context["platform"] = "physical iOS device"
        #endif
        #if DEBUG
        result.context["build"] = "Debug"
        #else
        result.context["build"] = "Release"
        #endif
        result.motionLearning = payload
        try result.validate(for: job)
        try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: start), message: "Saving calibrated motion scores"))
        return result
    }
}
