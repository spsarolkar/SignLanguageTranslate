import Foundation
import CryptoKit
import MLX
import MLXNN
import MLXOptimizers
import SwiftData

nonisolated struct FlyBenchmarkSettings: Codable, Sendable, Equatable {
    var epochs = 10
    var batchSize = 8
    var learningRate: Float = 1e-4
    var temperature: Float = 0.1
    var smoothing: Float = 0.1
    func validate() throws {
        guard (1...50).contains(epochs), batchSize == 8, learningRate == 1e-4,
              temperature == 0.1, smoothing == 0.1 else {
            throw TrainingEvaluationError.invalid("Unsupported paired benchmark settings.")
        }
    }
}

nonisolated struct FlySample: Sendable {
    let id: UUID
    let featureURL: URL
    let wordIndex: Int
    let split: String
}
nonisolated struct FlyBenchmarkInput: Sendable {
    let dataset: String
    let samples: [FlySample]
    let vocabulary: TrainingVocabulary
    let skippedMetadata: Int

    @MainActor static func prepare(context: ModelContext, dataset: String?) throws -> Self {
        let all = try context.fetch(FetchDescriptor<VideoSample>()).filter { dataset == nil || $0.datasetName == dataset }
        let targets = all.compactMap { try? TrainingWordTarget.resolve($0, requiresEmbedding: true) }
        let vocabulary = try TrainingVocabulary(targets: targets)
        let indices = vocabulary.indices
        let samples = all.compactMap { clip -> FlySample? in
            guard let target = try? TrainingWordTarget.resolve(clip, requiresEmbedding: true), let index = indices[target.name],
                  let split = clip.split, ["train", "validation", "test"].contains(split),
                  let feature = clip.featureSets.first(where: { $0.modelName.localizedCaseInsensitiveContains("vision") || $0.modelName.localizedCaseInsensitiveContains("mediapipe") }) else { return nil }
            return FlySample(id: clip.id, featureURL: FileManager.default.datasetsDirectory.appendingPathComponent(feature.filePath), wordIndex: index, split: split)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        guard vocabulary.words.count > 1, ["train", "validation", "test"].allSatisfy({ split in samples.contains { $0.split == split } }) else {
            throw TrainingEvaluationError.invalid("This experiment requires stored word embeddings and existing train, validation and test splits. No new split will be made.")
        }
        return Self(dataset: dataset ?? "All", samples: samples, vocabulary: vocabulary, skippedMetadata: all.count - samples.count)
    }
}

nonisolated struct FlyMetrics: Codable, Sendable {
    let samples: Int
    let loss: Float
    let top1: Double
    let top5: Double
    let macroF1: Double // all fixed vocabulary classes; absent classes contribute zero
    static func summarize(expected: [Int], predicted: [Int], top5: Int, classes: Int, loss: Float) throws -> Self {
        guard !expected.isEmpty, expected.count == predicted.count, classes > 1, loss.isFinite,
              expected.allSatisfy({ (0..<classes).contains($0) }), predicted.allSatisfy({ (0..<classes).contains($0) }),
              top5 >= zip(expected, predicted).filter({ $0 == $1 }).count, top5 <= expected.count else {
            throw TrainingEvaluationError.invalid("Invalid benchmark recognition results.")
        }
        var tp = [Int](repeating: 0, count: classes), fp = tp, fn = tp
        for (truth, prediction) in zip(expected, predicted) {
            if truth == prediction { tp[truth] += 1 } else { fp[prediction] += 1; fn[truth] += 1 }
        }
        let macro = (0..<classes).reduce(Double(0)) { value, index in
            let denominator = 2 * tp[index] + fp[index] + fn[index]
            return value + (denominator == 0 ? 0 : Double(2 * tp[index]) / Double(denominator))
        } / Double(classes)
        return Self(samples: expected.count, loss: loss, top1: Double(tp.reduce(0,+)) / Double(expected.count) * 100,
            top5: Double(top5) / Double(expected.count) * 100, macroF1: macro * 100)
    }
}
nonisolated struct FlyArmResult: Codable, Sendable {
    let arm: FlyArm
    let bestEpoch: Int
    let validation: FlyMetrics
    let test: FlyMetrics
    let reservoirSeconds: Double
    let fitSeconds: Double
    let testSeconds: Double
    let meanSpikeRate: Double
    let trainableParameters: Int
}
nonisolated struct FlyBenchmarkReport: Codable, Sendable {
    let version: Int
    let dataset: String
    let nodeCount: Int
    let edgeCount: Int
    let sourceGraph: String
    let controlGraph: String
    let inputSHA256: String
    let splitSHA256: String
    let settings: FlyBenchmarkSettings
    let words: [String]
    let trainSamples: Int
    let validationSamples: Int
    let testSampleIDs: [String]
    let skippedSamples: Int
    let arms: [FlyArmResult]
}
nonisolated struct FlyReadoutRecord: Codable, Sendable, Equatable {
    let version: Int
    let graphSHA256: String
    let inputSHA256: String
    let splitSHA256: String
    let adapterSeed: UInt64
    let featureCount: Int
    let selectedEpoch: Int
    let weightsSHA256: String
}

nonisolated enum FlyReadoutStore {
    static func save(_ wrapper: SignLanguageModuleWrapper, folder: URL, graphSHA: String, inputSHA: String, splitSHA: String, features: Int, epoch: Int) throws -> FlyReadoutRecord {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let weights = folder.appendingPathComponent("readout.safetensors")
        try MLX.save(arrays: Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened()), url: weights)
        let record = FlyReadoutRecord(version: 1, graphSHA256: graphSHA, inputSHA256: inputSHA, splitSHA256: splitSHA,
            adapterSeed: FlySpikingReservoir.adapterSeed, featureCount: features, selectedEpoch: epoch,
            weightsSHA256: try CheckpointCompatibility.fingerprint(weights))
        try JSONEncoder().encode(record).write(to: folder.appendingPathComponent("model.json"), options: .atomic)
        return record
    }
    static func load(folder: URL, expected: FlyReadoutRecord) throws -> SignLanguageModuleWrapper {
        let data = try Data(contentsOf: folder.appendingPathComponent("model.json"))
        guard data.count <= 64 * 1024 else { throw TrainingEvaluationError.invalid("Oversized reservoir model record.") }
        let record = try JSONDecoder().decode(FlyReadoutRecord.self, from: data)
        guard record == expected, record.version == 1, record.adapterSeed == FlySpikingReservoir.adapterSeed,
              (4...1024).contains(record.featureCount) else { throw TrainingEvaluationError.invalid("Reservoir provenance/configuration mismatch.") }
        let url = folder.appendingPathComponent("readout.safetensors")
        guard try CheckpointCompatibility.fingerprint(url) == record.weightsSHA256 else { throw TrainingEvaluationError.invalid("Readout fingerprint mismatch.") }
        let wrapper = SignLanguageModuleWrapper(model: try FlyReadout(featureCount: record.featureCount))
        let shapes = Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened().map { ($0.0, $0.1.shape) })
        try CheckpointCompatibility.validateShapes(expected: shapes, actual: CheckpointCompatibility.readShapes(at: url))
        let arrays = try loadArrays(url: url)
        try wrapper.update(parameters: ModuleParameters.unflattened(arrays), verify: .all)
        wrapper.train(false)
        return wrapper
    }
}

actor FlyBenchmarkRunner {
    struct Progress: Sendable { let message: String; let fraction: Double }
    typealias Update = @Sendable (Progress) async -> Void

    func run(input: FlyBenchmarkInput, settings: FlyBenchmarkSettings, folder: URL, update: Update) async throws -> FlyBenchmarkReport {
        try Task.checkCancellation()
        try settings.validate()
        let graph = try FlyConnectomeGraph.bundled()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Incomplete until report.json is written. Cancellation never alters production runs.\n".utf8).write(to: folder.appendingPathComponent("INCOMPLETE.txt"), options: .atomic)
        let reservoirs = try FlyArm.allCases.map { try FlySpikingReservoir(graph: graph, arm: $0) }
        var cache = [[Float]](repeating: [], count: 2)
        var encodeSeconds = [Double](repeating: 0, count: 2)
        var retained: [FlySample] = []
        var inputHasher = SHA256()
        inputHasher.update(data: try JSONEncoder().encode(input.vocabulary.embeddings))
        var skipped = input.skippedMetadata
        for start in stride(from: 0, to: input.samples.count, by: settings.batchSize) {
            try Task.checkCancellation()
            let batch = input.samples[start..<min(start + settings.batchSize, input.samples.count)]
            var values: [Float] = []
            var clips: [FlySample] = []
            for clip in batch {
                do {
                    let data = try Data(contentsOf: clip.featureURL)
                    let frames = try JSONDecoder().decode([FrameFeatures].self, from: data)
                    guard !frames.isEmpty else { throw FeatureFileManager.ArtifactError.emptyFeatures }
                    let features = PoseSequencePreprocessor.process(frames, augment: false, temporalAugment: false)
                    guard features.count == 60 * 180, features.allSatisfy(\.isFinite) else { throw TrainingEvaluationError.invalid("Invalid pose input") }
                    values.append(contentsOf: features); clips.append(clip)
                    inputHasher.update(data: Data(clip.id.uuidString.utf8)); inputHasher.update(data: data)
                } catch { skipped += 1 }
            }
            if !clips.isEmpty {
                try autoreleasepool {
                    let tensor = MLXArray(values, [clips.count, 60, 180])
                    for arm in 0..<2 {
                        let begin = Date()
                        let result = reservoirs[arm].encode(tensor).asArray(Float.self)
                        guard result.allSatisfy(\.isFinite) else { throw TrainingEvaluationError.invalid("Reservoir produced non-finite features.") }
                        cache[arm].append(contentsOf: result)
                        encodeSeconds[arm] += Date().timeIntervalSince(begin)
                    }
                }
                retained.append(contentsOf: clips)
            }
            await update(Progress(message: "Encoding both graphs · \(min(start + settings.batchSize, input.samples.count))/\(input.samples.count) clips", fraction: Double(start) / Double(input.samples.count) * 0.5))
        }
        let train = retained.indices.filter { retained[$0].split == "train" }
        let validation = retained.indices.filter { retained[$0].split == "validation" }
        let test = retained.indices.filter { retained[$0].split == "test" }
        guard !train.isEmpty, !validation.isEmpty, !test.isEmpty else { throw TrainingEvaluationError.invalid("No readable clips remain in one or more saved splits.") }
        guard zip(cache[0], cache[1]).contains(where: { abs($0 - $1) > 1e-6 }) else {
            throw TrainingEvaluationError.invalid("The two reservoirs produced identical features; no structural comparison can be reported.")
        }
        let inputSHA = inputHasher.finalize().map { String(format: "%02x", $0) }.joined()
        let splitText = retained.map { "\($0.id.uuidString)|\($0.split)|\($0.wordIndex)\n" }.joined()
        let splitSHA = SHA256.hash(data: Data(splitText.utf8)).map { String(format: "%02x", $0) }.joined()
        let width = 2 * graph.nodeCount
        var reports: [FlyArmResult] = []
        for (index, arm) in FlyArm.allCases.enumerated() {
            try Task.checkCancellation()
            let wrapper = SignLanguageModuleWrapper(model: try FlyReadout(featureCount: width))
            let optimizer = Adam(learningRate: settings.learningRate)
            var config = TrainingConfig.default
            config.lossFunction = .contrastive; config.contrastiveTemperature = settings.temperature; config.labelSmoothing = settings.smoothing
            let gradient = RecurrentTrainingStep.gradient(model: wrapper, config: config)
            let armFolder = folder.appendingPathComponent(arm.rawValue)
            var random = FlyRandom(state: 77777) // same batch sequence in both arms
            var best: FlyReadoutRecord?
            var bestValidation: FlyMetrics?
            let beginFit = Date()
            for epoch in 1...settings.epochs {
                var order = train
                if order.count > 1 {
                    for i in stride(from: order.count - 1, through: 1, by: -1) { order.swapAt(i, Int(random.next() % UInt64(i + 1))) }
                }
                for start in stride(from: 0, to: order.count, by: settings.batchSize) {
                    try Task.checkCancellation()
                    autoreleasepool {
                        let rows = Array(order[start..<min(start + settings.batchSize, order.count)])
                        let x = featureTensor(cache[index], rows: rows, width: width)
                        let y = targetTensor(rows, samples: retained, vocabulary: input.vocabulary)
                        let (values, grads) = gradient(wrapper, [x, y])
                        optimizer.update(model: wrapper, gradients: grads)
                        MLX.eval(wrapper, optimizer, values[0])
                    }
                }
                let metrics = try evaluate(wrapper: wrapper, cache: cache[index], rows: validation, width: width, samples: retained, vocabulary: input.vocabulary, settings: settings)
                if bestValidation == nil || metrics.loss < bestValidation!.loss {
                    best = try FlyReadoutStore.save(wrapper, folder: armFolder, graphSHA: graph.fingerprint(arm), inputSHA: inputSHA, splitSHA: splitSHA, features: width, epoch: epoch)
                    bestValidation = metrics
                }
                await update(Progress(message: "\(arm.title) · epoch \(epoch)/\(settings.epochs) · validation top-1 \(String(format: "%.1f", metrics.top1))%", fraction: 0.5 + (Double(index) + Double(epoch)/Double(settings.epochs)) * 0.25))
            }
            guard let record = best, let validationResult = bestValidation else { throw TrainingEvaluationError.invalid("No valid readout checkpoint was selected.") }
            let fitSeconds = Date().timeIntervalSince(beginFit)
            let restored = try FlyReadoutStore.load(folder: armFolder, expected: record)
            try Task.checkCancellation()
            let beginTest = Date()
            let testResult = try evaluate(wrapper: restored, cache: cache[index], rows: test, width: width, samples: retained, vocabulary: input.vocabulary, settings: settings)
            let spikeSum = retained.indices.reduce(Double(0)) { total, row in
                total + cache[index][(row * width)..<(row * width + graph.nodeCount)].reduce(Double(0)) { $0 + Double($1) }
            }
            reports.append(FlyArmResult(arm: arm, bestEpoch: record.selectedEpoch, validation: validationResult, test: testResult,
                reservoirSeconds: encodeSeconds[index], fitSeconds: fitSeconds, testSeconds: Date().timeIntervalSince(beginTest),
                meanSpikeRate: spikeSum / Double(retained.count * graph.nodeCount), trainableParameters: (width + 1) * 384))
        }
        let report = FlyBenchmarkReport(version: 1, dataset: input.dataset, nodeCount: graph.nodeCount, edgeCount: graph.connectome.count,
            sourceGraph: graph.connectomeSHA256, controlGraph: graph.shuffledSHA256, inputSHA256: inputSHA, splitSHA256: splitSHA,
            settings: settings, words: input.vocabulary.words, trainSamples: train.count, validationSamples: validation.count,
            testSampleIDs: test.map { retained[$0].id.uuidString }, skippedSamples: skipped, arms: reports)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: folder.appendingPathComponent("report.json"), options: .atomic)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("INCOMPLETE.txt"))
        return report
    }

    private func featureTensor(_ cache: [Float], rows: [Int], width: Int) -> MLXArray {
        MLXArray(rows.flatMap { Array(cache[($0 * width)..<(($0 + 1) * width)]) }, [rows.count, width])
    }
    private func targetTensor(_ rows: [Int], samples: [FlySample], vocabulary: TrainingVocabulary) -> MLXArray {
        MLXArray(rows.flatMap { vocabulary.embeddings[samples[$0].wordIndex] }, [rows.count, 384])
    }
    private func evaluate(wrapper: SignLanguageModuleWrapper, cache: [Float], rows: [Int], width: Int,
                          samples: [FlySample], vocabulary: TrainingVocabulary, settings: FlyBenchmarkSettings) throws -> FlyMetrics {
        wrapper.train(false)
        let embeddings = MLXArray(vocabulary.embeddings.flatMap { $0 }, [vocabulary.words.count, 384])
        let normalized = embeddings / sqrt(sum(embeddings * embeddings, axis: -1, keepDims: true) + 1e-6)
        var expected: [Int] = [], predicted: [Int] = [], top5 = 0
        var weightedLoss: Double = 0
        for start in stride(from: 0, to: rows.count, by: settings.batchSize) {
            try Task.checkCancellation()
            try autoreleasepool {
                let batch = Array(rows[start..<min(start + settings.batchSize, rows.count)])
                let output = wrapper(featureTensor(cache, rows: batch, width: width))
                let targets = batch.map { samples[$0].wordIndex }
                let loss = LossFunctions.contrastiveLoss(predictions: output, targets: targetTensor(batch, samples: samples, vocabulary: vocabulary), temperature: settings.temperature, labelSmoothing: 0).item(Float.self)
                guard loss.isFinite else { throw TrainingEvaluationError.invalid("Non-finite readout validation loss.") }
                weightedLoss += Double(loss) * Double(batch.count)
                let scores = matmul(output, normalized.T).asArray(Float.self)
                let counts = try vocabulary.recognition(scores: scores, targets: targets)
                top5 += counts.top5
                for row in batch.indices {
                    let offset = row * vocabulary.words.count
                    let winner = vocabulary.words.indices.max { a, b in
                        scores[offset + a] == scores[offset + b] ? a > b : scores[offset + a] < scores[offset + b]
                    }!
                    predicted.append(winner)
                }
                expected.append(contentsOf: targets)
            }
        }
        return try FlyMetrics.summarize(expected: expected, predicted: predicted, top5: top5, classes: vocabulary.words.count, loss: Float(weightedLoss / Double(rows.count)))
    }
}
