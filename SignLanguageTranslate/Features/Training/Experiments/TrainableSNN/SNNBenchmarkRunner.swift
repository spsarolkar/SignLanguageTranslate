import Foundation
import CryptoKit
import MLX
import MLXNN
import MLXOptimizers

nonisolated struct SNNSettings: Codable, Equatable, Sendable {
    var epochs = 10
    var batchSize = 8
    var learningRate: Float = 0.0001
    var temperature: Float = 0.1
    var smoothing: Float = 0.1
    var maxGradientNorm: Float = 1
    func validate() throws {
        guard (1...50).contains(epochs), batchSize == 8, learningRate == 0.0001,
              temperature == 0.1, smoothing == 0.1, maxGradientNorm == 1 else {
            throw TrainingEvaluationError.invalid("Unsupported trainable SNN settings.")
        }
    }
}
nonisolated struct SNNDeviceContext: Codable, Sendable {
    let thermal: String
    let batteryFraction: Float?
    let batteryState: String
    static var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
nonisolated struct SNNEpoch: Codable, Sendable {
    let epoch: Int
    let trainLoss: Float
    let validation: FlyMetrics
    let seconds: Double
    let thermal: String
}
nonisolated struct SNNArmResult: Codable, Sendable {
    let arm: SNNArm
    let config: SNNConfig
    let parameters: Int
    let bestEpoch: Int
    let validation: FlyMetrics
    let test: FlyMetrics
    let meanSpikeRate: Double
    let fitSeconds: Double
    let testSeconds: Double
    let warmedForwardMilliseconds: Double
    let mlxBaselineBytes: Int
    let mlxPeakActiveBytes: Int
    let history: [SNNEpoch]
}
nonisolated struct SNNBenchmarkReport: Codable, Sendable {
    let version: Int
    let dataset: String
    let settings: SNNSettings
    let sourceGraph: String
    let controlGraph: String
    let inputSHA256: String
    let splitSHA256: String
    let words: [String]
    let samples: [SNNSampleRecord]
    let skippedSamples: Int
    let preprocessingSeconds: Double
    let deviceStart: SNNDeviceContext
    var deviceEnd: SNNDeviceContext?
    let arms: [SNNArmResult]
}
nonisolated struct SNNSampleRecord: Codable, Sendable {
    let id: String
    let split: String
    let wordIndex: Int
}

/// Written before each major GPU phase and after each completed optimizer update.
/// A fatal Metal abort cannot be caught by Swift; this survives process loss.
nonisolated struct SNNRunProgress: Codable, Sendable {
    let phase: String
    let arm: SNNArm?
    let epoch: Int?
    let batch: Int?
    let completedTrainingClips: Int?
    let loss: Float?
    let mlxActiveBytes: Int
    let updatedAt: Date
}

actor SNNBenchmarkRunner {
    private enum PreparationError: LocalizedError {
        case capacity
        var errorDescription: String? { "SNN pose cache exceeds 512 MiB. Use a smaller dataset; no clips were silently truncated." }
    }
    struct Progress: Sendable {
        let message: String
        let fraction: Double
        let epoch: SNNEpoch?
        let arm: SNNArm?
    }
    typealias Update = @Sendable (Progress) async -> Void
    // Cache transformed poses, never trainable hidden states. All three models
    // must recompute their own recurrent state on every forward/backward pass.
    private struct DataSet {
        let samples: [FlySample]
        let values: [Float]
        let inputSHA: String
        let splitSHA: String
        let skipped: Int
        var train: [Int] { samples.indices.filter { samples[$0].split == "train" } }
        var validation: [Int] { samples.indices.filter { samples[$0].split == "validation" } }
        var test: [Int] { samples.indices.filter { samples[$0].split == "test" } }
        func tensor(_ rows: [Int]) -> MLXArray {
            MLXArray(rows.flatMap { Array(values[($0 * 10800)..<(($0 + 1) * 10800)]) }, [rows.count, 60, 180])
        }
    }

    func run(input: FlyBenchmarkInput, settings: SNNSettings, folder: URL, deviceStart: SNNDeviceContext,
             update: Update) async throws -> SNNBenchmarkReport {
        try Task.checkCancellation(); try settings.validate()
        let previousCacheLimit = Memory.cacheLimit
        Memory.cacheLimit = min(previousCacheLimit, 128 * 1024 * 1024)
        defer { Memory.cacheLimit = previousCacheLimit }
        let graph = try FlyConnectomeGraph.bundled()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Incomplete until all three arms and strict reloads succeed.\n".utf8).write(to: folder.appendingPathComponent("INCOMPLETE.txt"), options: .atomic)
        try recordProgress(folder: folder, phase: "preparing")
        let preparation = Date()
        let data = try await prepare(input, update: update)
        let preprocessingSeconds = Date().timeIntervalSince(preparation)
        var results: [SNNArmResult] = []
        for (armIndex, arm) in SNNArm.allCases.enumerated() {
            try checkBoundary()
            try recordProgress(folder: folder, phase: "initializing", arm: arm)
            let memoryBaseline = Memory.activeMemory
            Memory.peakMemory = 0
            let config = SNNConfig(arm: arm, width: arm == .conventional ? 128 : graph.nodeCount)
            let topology: FlyConnectomeGraph? = arm == .conventional ? nil : graph
            let model = try TrainableSNNModel(config: config, graph: topology)
            let wrapper = SignLanguageModuleWrapper(model: model)
            let optimizer = Adam(learningRate: settings.learningRate)
            var training = TrainingConfig.default
            training.lossFunction = .contrastive; training.contrastiveTemperature = settings.temperature; training.labelSmoothing = settings.smoothing
            let gradient = RecurrentTrainingStep.gradient(model: wrapper, config: training)
            var random = FlyRandom(state: 77777)
            var best: SNNCheckpointRecord?, bestValidation: FlyMetrics?
            var history: [SNNEpoch] = []
            let armFolder = folder.appendingPathComponent(arm.rawValue)
            let beginFit = Date()
            for epoch in 1...settings.epochs {
                let beginEpoch = Date()
                wrapper.train(true)
                var order = data.train
                for i in stride(from: order.count - 1, through: 1, by: -1) { order.swapAt(i, Int(random.next() % UInt64(i + 1))) }
                var weightedLoss: Double = 0
                for start in stride(from: 0, to: order.count, by: settings.batchSize) {
                    try checkBoundary()
                    let rows = Array(order[start..<min(start + settings.batchSize, order.count)])
                    let batch = start / settings.batchSize + 1
                    try recordProgress(folder: folder, phase: "training", arm: arm, epoch: epoch,
                                       batch: batch, clips: start)
                    let loss: Float = try autoreleasepool {
                        let x = data.tensor(rows), y = targets(rows, data: data, vocabulary: input.vocabulary)
                        let (values, gradients) = gradient(wrapper, [x, y])
                        let (clipped, norm) = clipGradNorm(gradients: gradients, maxNorm: settings.maxGradientNorm)
                        let loss = values[0].item(Float.self), magnitude = norm.item(Float.self)
                        guard loss.isFinite, magnitude.isFinite else { throw TrainingEvaluationError.invalid("Non-finite SNN training loss/gradient; no result recorded.") }
                        optimizer.update(model: wrapper, gradients: clipped)
                        MLX.eval(wrapper, optimizer)
                        return loss
                    }
                    try recordProgress(folder: folder, phase: "batch-complete", arm: arm, epoch: epoch,
                                       batch: batch, clips: start + rows.count, loss: loss)
                    weightedLoss += Double(loss) * Double(rows.count)
                    let done = (Double(epoch - 1) + Double(start + rows.count) / Double(order.count)) / Double(settings.epochs)
                    await update(Progress(message: "\(arm.title) · epoch \(epoch)/\(settings.epochs) · \(start + rows.count)/\(order.count) training clips",
                        fraction: 0.1 + (Double(armIndex) + done) * 0.3, epoch: nil, arm: arm))
                    try checkBoundary()
                }
                await update(Progress(message: "\(arm.title) · validating epoch \(epoch) on \(data.validation.count) clips",
                    fraction: min(0.99, 0.1 + (Double(armIndex) + Double(epoch) / Double(settings.epochs)) * 0.3), epoch: nil, arm: arm))
                try recordProgress(folder: folder, phase: "validation", arm: arm, epoch: epoch, clips: order.count)
                let validation = try evaluate(model, wrapper: wrapper, data: data, rows: data.validation, vocabulary: input.vocabulary, settings: settings).metrics
                let record = SNNEpoch(epoch: epoch, trainLoss: Float(weightedLoss / Double(order.count)), validation: validation,
                    seconds: Date().timeIntervalSince(beginEpoch), thermal: SNNDeviceContext.thermal)
                history.append(record)
                if bestValidation == nil || validation.loss < bestValidation!.loss {
                    try recordProgress(folder: folder, phase: "checkpoint", arm: arm, epoch: epoch, clips: order.count)
                    best = try SNNCheckpointStore.save(model, wrapper: wrapper, folder: armFolder, inputSHA: data.inputSHA, splitSHA: data.splitSHA, epoch: epoch)
                    bestValidation = validation
                }
                try write(history, to: armFolder.appendingPathComponent("history.json"))
                await update(Progress(message: "\(arm.title) · epoch \(epoch) validation top-1 \(String(format: "%.1f", validation.top1))%",
                    fraction: 0.1 + (Double(armIndex) + Double(epoch) / Double(settings.epochs)) * 0.3, epoch: record, arm: arm))
            }
            guard let checkpoint = best, let validation = bestValidation else { throw TrainingEvaluationError.invalid("No valid SNN checkpoint selected.") }
            let fitSeconds = Date().timeIntervalSince(beginFit)
            await update(Progress(message: "\(arm.title) · restoring best checkpoint and testing \(data.test.count) held-out clips",
                fraction: min(0.99, 0.1 + Double(armIndex + 1) * 0.3), epoch: nil, arm: arm))
            try recordProgress(folder: folder, phase: "restore", arm: arm, epoch: checkpoint.epoch)
            let (restored, restoredWrapper) = try SNNCheckpointStore.load(folder: armFolder, expected: checkpoint, graph: topology)
            try checkBoundary()
            let beginTest = Date()
            try recordProgress(folder: folder, phase: "test", arm: arm, epoch: checkpoint.epoch)
            let test = try evaluate(restored, wrapper: restoredWrapper, data: data, rows: data.test, vocabulary: input.vocabulary, settings: settings)
            let testSeconds = Date().timeIntervalSince(beginTest)
            // Same first held-out clip, batch 1, five forwards with one warm-up.
            try recordProgress(folder: folder, phase: "timing", arm: arm, epoch: checkpoint.epoch)
            let x = data.tensor([data.test[0]])
            _ = restored(x).asArray(Float.self)
            let beginTiming = Date()
            for _ in 0..<5 { try checkBoundary(); _ = restored(x).asArray(Float.self) }
            let milliseconds = Date().timeIntervalSince(beginTiming) / 5 * 1000
            results.append(SNNArmResult(arm: arm, config: config,
                parameters: restoredWrapper.parameters().flattened().reduce(0) { $0 + $1.1.size }, bestEpoch: checkpoint.epoch,
                validation: validation, test: test.metrics, meanSpikeRate: test.activity, fitSeconds: fitSeconds,
                testSeconds: testSeconds, warmedForwardMilliseconds: milliseconds,
                mlxBaselineBytes: memoryBaseline, mlxPeakActiveBytes: Memory.peakMemory, history: history))
        }
        let deviceEnd = await SNNDeviceContext.capture()
        try checkBoundary()
        let report = SNNBenchmarkReport(version: 1, dataset: input.dataset, settings: settings, sourceGraph: graph.connectomeSHA256,
            controlGraph: graph.shuffledSHA256, inputSHA256: data.inputSHA, splitSHA256: data.splitSHA, words: input.vocabulary.words,
            samples: data.samples.map { SNNSampleRecord(id: $0.id.uuidString, split: $0.split, wordIndex: $0.wordIndex) }, skippedSamples: data.skipped,
            preprocessingSeconds: preprocessingSeconds, deviceStart: deviceStart, deviceEnd: deviceEnd, arms: results)
        try write(report, to: folder.appendingPathComponent("report.json"))
        try recordProgress(folder: folder, phase: "complete")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("INCOMPLETE.txt"))
        return report
    }

    private func checkBoundary() throws {
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.thermalState != .critical else {
            throw TrainingEvaluationError.invalid("Device thermal state is critical. Experiment stopped; partial files remain incomplete. Let the iPad cool before starting a new run.")
        }
    }

    private func recordProgress(folder: URL, phase: String, arm: SNNArm? = nil, epoch: Int? = nil,
                                batch: Int? = nil, clips: Int? = nil, loss: Float? = nil) throws {
        let value = SNNRunProgress(phase: phase, arm: arm, epoch: epoch, batch: batch,
            completedTrainingClips: clips, loss: loss, mlxActiveBytes: Memory.activeMemory, updatedAt: Date())
        try write(value, to: folder.appendingPathComponent("progress.json"))
    }

    private func prepare(_ input: FlyBenchmarkInput, update: Update) async throws -> DataSet {
        guard input.vocabulary.words.count > 1, input.vocabulary.embeddings.allSatisfy({ $0.count == 384 && $0.allSatisfy(\.isFinite) }),
              Set(input.samples.map(\.id)).count == input.samples.count,
              input.samples.allSatisfy({ input.vocabulary.words.indices.contains($0.wordIndex) && ["train", "validation", "test"].contains($0.split) }) else {
            throw TrainingEvaluationError.invalid("Invalid SNN vocabulary, sample identities or saved split.")
        }
        var samples: [FlySample] = [], values: [Float] = [], skipped = input.skippedMetadata
        var hasher = SHA256()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        hasher.update(data: try encoder.encode(input.vocabulary.words)); hasher.update(data: try encoder.encode(input.vocabulary.embeddings))
        for (index, sample) in input.samples.enumerated() {
            try checkBoundary()
            do {
                let bytes = try Data(contentsOf: sample.featureURL)
                let frames = try JSONDecoder().decode([FrameFeatures].self, from: bytes)
                guard !frames.isEmpty else { throw FeatureFileManager.ArtifactError.emptyFeatures }
                let pose = PoseSequencePreprocessor.process(frames, augment: false, temporalAugment: false)
                guard pose.count == 10800, pose.allSatisfy(\.isFinite) else { throw TrainingEvaluationError.invalid("Invalid pose sequence.") }
                // Bound host cache to 512 MiB; refuse rather than silently truncate data.
                guard values.count + pose.count <= 128 * 1024 * 1024 else { throw PreparationError.capacity }
                values.append(contentsOf: pose); samples.append(sample)
                hasher.update(data: Data(sample.id.uuidString.utf8)); hasher.update(data: bytes)
            } catch {
                if error is PreparationError { throw error }
                skipped += 1
            }
            if index.isMultiple(of: 16) || index + 1 == input.samples.count {
                await update(Progress(message: "Preparing pose sequences · \(index + 1)/\(input.samples.count)", fraction: Double(index + 1) / Double(input.samples.count) * 0.1, epoch: nil, arm: nil))
            }
        }
        let split = samples.map { "\($0.id.uuidString)|\($0.split)|\($0.wordIndex)\n" }.joined()
        let data = DataSet(samples: samples, values: values,
            inputSHA: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            splitSHA: SHA256.hash(data: Data(split.utf8)).map { String(format: "%02x", $0) }.joined(), skipped: skipped)
        guard !data.train.isEmpty, !data.validation.isEmpty, !data.test.isEmpty else { throw TrainingEvaluationError.invalid("A saved SNN split has no usable clips.") }
        return data
    }

    private func targets(_ rows: [Int], data: DataSet, vocabulary: TrainingVocabulary) -> MLXArray {
        MLXArray(rows.flatMap { vocabulary.embeddings[data.samples[$0].wordIndex] }, [rows.count, 384])
    }
    private func evaluate(_ model: TrainableSNNModel, wrapper: SignLanguageModuleWrapper, data: DataSet, rows: [Int],
                          vocabulary: TrainingVocabulary, settings: SNNSettings) throws -> (metrics: FlyMetrics, activity: Double) {
        wrapper.train(false)
        let words = MLXArray(vocabulary.embeddings.flatMap { $0 }, [vocabulary.words.count, 384])
        let normalized = words / sqrt(sum(words * words, axis: -1, keepDims: true) + 1e-6)
        var expected: [Int] = [], predicted: [Int] = [], top5 = 0, weightedLoss: Double = 0, activity: Double = 0
        for start in stride(from: 0, to: rows.count, by: settings.batchSize) {
            try checkBoundary()
            try autoreleasepool {
                let batch = Array(rows[start..<min(start + settings.batchSize, rows.count)])
                let result = model.forward(data.tensor(batch))
                let loss = LossFunctions.contrastiveLoss(predictions: result.embedding, targets: targets(batch, data: data, vocabulary: vocabulary), temperature: settings.temperature, labelSmoothing: 0).item(Float.self)
                let rates = result.activity.asArray(Float.self)
                guard loss.isFinite, rates.allSatisfy(\.isFinite) else { throw TrainingEvaluationError.invalid("Non-finite SNN evaluation.") }
                weightedLoss += Double(loss) * Double(batch.count); activity += rates.reduce(0) { $0 + Double($1) }
                let scores = matmul(result.embedding, normalized.T).asArray(Float.self)
                let truth = batch.map { data.samples[$0].wordIndex }
                top5 += try vocabulary.recognition(scores: scores, targets: truth).top5
                for row in batch.indices {
                    let offset = row * vocabulary.words.count
                    predicted.append(vocabulary.words.indices.max { a, b in
                        scores[offset + a] == scores[offset + b] ? a > b : scores[offset + a] < scores[offset + b]
                    }!)
                }
                expected.append(contentsOf: truth)
            }
        }
        return (try FlyMetrics.summarize(expected: expected, predicted: predicted, top5: top5, classes: vocabulary.words.count, loss: Float(weightedLoss / Double(rows.count))), activity / Double(rows.count))
    }
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
