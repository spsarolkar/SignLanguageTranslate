import Foundation
import UIKit
import CryptoKit

@MainActor
struct MotionExperimentExecutor: ExperimentExecutor {
    private struct Row { let features: [Double]; let label: Int }

    func run(job: ExperimentJob, checkpoint: Data?, boundary: @escaping ExperimentBoundary,
             save: @escaping ExperimentCheckpointPublisher) async throws -> ExperimentResult {
        if job.settings.isLearningV2 { return try await MotionLearningExecutor().run(job: job, checkpoint: checkpoint, boundary: boundary, save: save) }
        try job.settings.validate(); try job.budget.validate()
        try await boundary(ExperimentWorkProgress(message: "Preparing motion experiment"))
        let initialization = ContinuousClock.now
        var state: MotionTrainingState
        if let checkpoint {
            guard checkpoint.count <= 2 * 1024 * 1024 else { throw ExperimentQueueError.invalid("Motion state exceeds its size limit.") }
            state = try ExperimentQueueCoding.decode(MotionTrainingState.self, from: checkpoint)
            try state.validate(for: job)
        } else {
            guard job.completedEpochs == 0 else { throw ExperimentQueueError.invalid("Motion checkpoint is missing.") }
            state = MotionTrainingState(configurationSHA256: try job.settings.digest, completedEpoch: 0,
                head: MotionReadout(width: job.settings.arm == .direct ? 111 : 100, seed: job.settings.seed ^ 0x6a09e667f3bcc909), history: [])
        }
        let graph = try VisualSNNGraph.bundled(), model = try MotionCircuit(graph: graph, arm: job.settings.arm)
        let startingReadoutSHA256 = ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(state.head.weights))
        try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: initialization)))
        var training = [Row](), validation = [Row](), test = [Row](), reversed = [Row]()
        var inputDigests = [String: String]()
        let thermalStart = SNNDeviceContext.thermal
        for split in MotionSplit.allCases {
            var hash = SHA256()
            hash.update(data: Data(job.settings.inputContract.utf8))
            for index in 0..<split.count {
                let started = ContinuousClock.now
                let clip = MotionDirectionTask.clip(seed: job.settings.seed, split: split, index: index)
                hash.update(data: Data(clip.id.utf8))
                clip.frames.withUnsafeBytes { hash.update(data: Data($0)) }
                let row = Row(features: try model.features(clip), label: clip.label)
                switch split {
                case .train: training.append(row)
                case .validation: validation.append(row)
                case .test:
                    test.append(row)
                    reversed.append(Row(features: try model.features(clip.reversingFrames()), label: clip.label))
                }
                try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: started),
                    message: "Encoding \(split.rawValue) \(index + 1)/\(split.count)"))
            }
            inputDigests[split.rawValue] = hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
        var chargedUpdates = job.updates
        if state.completedEpoch < job.settings.epochs {
            for epoch in (state.completedEpoch + 1)...job.settings.epochs {
                var trainLoss = 0.0
                for index in MotionDirectionTask.trainingOrder(seed: job.settings.seed, epoch: epoch) {
                    guard chargedUpdates < job.budget.maxUpdates else { throw ExperimentQueueError.invalid("Update budget exhausted before completing the fixed protocol.") }
                    let started = ContinuousClock.now
                    trainLoss += try state.head.train(training[index].features, label: training[index].label, rate: job.settings.learningRate)
                    chargedUpdates += 1
                    try await boundary(ExperimentWorkProgress(updates: 1, activeSeconds: ExperimentProcessMemory.seconds(since: started),
                        message: "Training epoch \(epoch)/\(job.settings.epochs)"))
                }
                let started = ContinuousClock.now
                let score = try evaluate(state.head, rows: validation)
                let history = state.history + [ExperimentEpochMetric(epoch: epoch, trainLoss: trainLoss / 128,
                    validationLoss: score.loss, validationAccuracy: score.accuracy)]
                state = MotionTrainingState(configurationSHA256: try job.settings.digest, completedEpoch: epoch, head: state.head, history: history)
                try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: started)))
                try await save(epoch, epoch * 128, ExperimentQueueCoding.encode(state))
            }
        }
        let started = ContinuousClock.now
        let normal = try evaluate(state.head, rows: test), backward = try evaluate(state.head, rows: reversed)
        let zeroRows = test.map { Row(features: Array(repeating: 0, count: model.width), label: $0.label) }
        let zero = try evaluate(state.head, rows: zeroRows)
        let validationScore = try evaluate(state.head, rows: validation)
        let nonzeroTraining = training.filter { $0.features.contains(where: { $0 != 0 }) }.count
        var variance = 0.0
        for column in 0..<model.width {
            let mean = training.reduce(0) { $0 + $1.features[column] } / Double(training.count)
            variance += training.reduce(0) { $0 + pow($1.features[column] - mean, 2) } / Double(training.count * model.width)
        }
        try await boundary(ExperimentWorkProgress(activeSeconds: ExperimentProcessMemory.seconds(since: started), message: "Saving motion results"))
        let gate = normal.accuracy > 0.25 && normal.accuracy - backward.accuracy >= 0.05 && normal.accuracy - zero.accuracy >= 0.05
        var context = ["arm": job.settings.arm.rawValue, "seed": String(job.settings.seed),
            "startingReadoutSHA256": startingReadoutSHA256, "resumedEpoch": String(job.completedEpochs),
            "graphSHA256": job.settings.graphSHA256,
            "wiringSHA256": job.settings.arm == .shuffled ? graph.shuffledSHA256 : graph.connectomeSHA256,
            "trainInputSHA256": inputDigests["train"]!, "validationInputSHA256": inputDigests["validation"]!,
            "testInputSHA256": inputDigests["test"]!, "device": UIDevice.current.model,
            "os": UIDevice.current.systemVersion, "thermalStart": thermalStart, "thermalEnd": SNNDeviceContext.thermal,
            "precision": "Float32 grayscale frames; Float64 CPU dynamics and SGD", "generator": MotionDirectionTask.description]
        #if targetEnvironment(simulator)
        context["platform"] = "iOS Simulator"
        #else
        context["platform"] = "physical iOS device"
        #endif
        #if DEBUG
        context["build"] = "Debug"
        #else
        context["build"] = "Release"
        #endif
        return ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
            executionMode: "cpu-sparse-frozen-sgd-readout-v1",
            metrics: ["testAccuracy": normal.accuracy, "testLoss": normal.loss,
                "validationAccuracy": validationScore.accuracy, "validationLoss": validationScore.loss,
                "reversedOriginalLabelAccuracy": backward.accuracy, "zeroFeatureAccuracy": zero.accuracy,
                "motionGatePassed": gate ? 1 : 0, "readoutFeatures": Double(model.width),
                "trainingClipsWithNonzeroReadoutFeatures": Double(nonzeroTraining), "trainingReadoutFeatureVariance": variance,
                "trainableParameters": Double(state.head.weights.count), "referenceGraphNodes": Double(graph.count),
                "simulatedCircuitCells": Double(job.settings.arm == .direct ? 0 : graph.count),
                "edges": Double(job.settings.arm == .direct ? 0 : graph.connectome.count),
                "trainClips": 128, "validationClips": 64, "testClips": 64],
            history: state.history, context: context,
            notes: ["Frozen unsigned incoming-normalized circuit; only the softmax SGD readout learns. Photoreceptors are bypassed.",
                "CPU execution; sampled process RSS includes the whole app. No GPU or energy measurement.",
                "Fixed eight epochs; validation is observational and test scores never choose settings.",
                "Reversed-frame accuracy is against the original labels; zero features remove the entire model input.",
                "Direct baseline has a different feature/parameter count. Fly and shuffled arms have identical dimensions, initialization and order.",
                "Recovery replays partial epochs from the last committed full state within remaining budgets."])
    }

    private func evaluate(_ head: MotionReadout, rows: [Row]) throws -> (loss: Double, accuracy: Double) {
        guard !rows.isEmpty else { throw ExperimentQueueError.invalid("Empty motion evaluation split.") }
        var loss = 0.0, correct = 0
        for row in rows {
            let p = try head.probabilities(row.features)
            loss -= log(max(1e-12, p[row.label]))
            let predicted = (0..<4).max { p[$0] < p[$1] }!
            if predicted == row.label { correct += 1 }
        }
        return (loss / Double(rows.count), Double(correct) / Double(rows.count))
    }
}
