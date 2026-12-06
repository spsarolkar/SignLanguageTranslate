import XCTest
import MLX
import MLXNN
import MLXOptimizers
@testable import SignLanguageTranslate

@MainActor
final class TrainableSNNTests: XCTestCase {
    func test_configurationAndLearningSettingsAreVersionedAndBounded() throws {
        try SNNConfig(arm: .connectome, width: 512).validate()
        var config = SNNConfig(arm: .conventional, width: 128)
        XCTAssertEqual(try config.fingerprint, try config.fingerprint)
        config.width = 0; XCTAssertThrowsError(try config.validate())
        config.width = 128; config.frames = 1; XCTAssertThrowsError(try config.validate())
        config.frames = 60; config.decay = .nan; XCTAssertThrowsError(try config.validate())
        config.decay = 0.8; config.pooling = "unversioned"; XCTAssertThrowsError(try config.validate())
        var settings = SNNSettings(); try settings.validate()
        settings.epochs = 0; XCTAssertThrowsError(try settings.validate())
        settings.epochs = 51; XCTAssertThrowsError(try settings.validate())
        settings.epochs = 1; settings.maxGradientNorm = .infinity; XCTAssertThrowsError(try settings.validate())
    }

    func test_unknownCheckpointFamilyRejectsBeforeAnyGPUAllocation() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let record = SNNCheckpointRecord(family: "bilstm-v2", config: SNNConfig(arm: .conventional, width: 128),
            configSHA256: "bad", topologySHA256: "bad", inputSHA256: fixtureSHA, splitSHA256: fixtureSHA, epoch: 1, weightsSHA256: fixtureSHA)
        try JSONEncoder().encode(record).write(to: root.appendingPathComponent("model.json"))
        XCTAssertThrowsError(try SNNCheckpointStore.load(folder: root, expected: record, graph: nil))
    }

    func test_invalidOrCancelledRunNeverProducesACompleteReport() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let input = FlyBenchmarkInput(dataset: "Invalid fixture", samples: [], vocabulary: try vocabulary(), skippedMetadata: 0)
        var settings = SNNSettings(); settings.epochs = 0
        do {
            _ = try await SNNBenchmarkRunner().run(input: input, settings: settings, folder: root, deviceStart: device(), update: { _ in })
            XCTFail("Invalid settings must fail")
        } catch { }
        let cancelled = Task { try await SNNBenchmarkRunner().run(input: input, settings: SNNSettings(), folder: root, deviceStart: device(), update: { _ in }) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("report.json").path))
    }

    func test_hardSpikeForwardUsesNonzeroAnalyticSurrogateGradientOnDevice() throws {
        try requireDevice()
        let voltage = MLXArray([Float(0), 0.9, 1, 1.1, 2])
        let spikes = TrainableSNNModel.spike(voltage).asArray(Float.self)
        for (actual, expected) in zip(spikes, [Float(0), 0, 1, 1, 1]) { XCTAssertEqual(actual, expected, accuracy: 1e-6) }
        let derivative = grad { (x: MLXArray) in sum(TrainableSNNModel.spike(x)) }(voltage).asArray(Float.self)
        for (index, value) in derivative.enumerated() {
            let s = 1 / (1 + exp(-4 * ([Float(0), 0.9, 1, 1.1, 2][index] - 1)))
            XCTAssertEqual(value, 4 * s * (1 - s), accuracy: 1e-5)
            XCTAssertGreaterThan(value, 0)
        }
        XCTAssertEqual(derivative[2], 1, accuracy: 1e-6)
    }

    func test_inputExistingEdgesAndHeadActuallyLearnAndAbsentEdgesStayZeroOnDevice() throws {
        try requireDevice()
        let graph = try tinyGraph()
        let model = try TrainableSNNModel(config: SNNConfig(arm: .connectome, width: 8), graph: graph)
        let control = try TrainableSNNModel(config: SNNConfig(arm: .shuffled, width: 8), graph: graph)
        XCTAssertEqual(model.input.weight.asArray(Float.self), control.input.weight.asArray(Float.self))
        XCTAssertEqual(model.head.weight.asArray(Float.self), control.head.weight.asArray(Float.self))
        let wrapper = SignLanguageModuleWrapper(model: model)
        let before = Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened().map { ($0.0, $0.1.asArray(Float.self)) })
        XCTAssertEqual(model.edges?.strengths.size, graph.connectome.count)
        XCTAssertFalse(wrapper.parameters().flattened().contains { $0.0.contains("Lookup") || $0.1.shape == [8, 8] })
        let x = toyInput()
        let targets = MLXArray((0..<4).flatMap { vector($0 % 2) }, [4, 384])
        var config = TrainingConfig.default; config.lossFunction = .contrastive; config.labelSmoothing = 0
        config.contrastiveTemperature = 0.1
        let gradient = RecurrentTrainingStep.gradient(model: wrapper, config: config)
        let (loss, grads) = gradient(wrapper, [x, targets])
        XCTAssertTrue(loss[0].item(Float.self).isFinite)
        let flat = grads.flattened()
        for group in ["trainableLayers.0", "trainableLayers.1", "trainableLayers.2"] {
            let norm = flat.filter { $0.0.hasPrefix(group) }.reduce(Float(0)) { $0 + sum(abs($1.1)).item(Float.self) }
            XCTAssertGreaterThan(norm, 0, "No gradient in \(group)")
            XCTAssertTrue(norm.isFinite)
        }
        let optimizer = Adam(learningRate: 0.001)
        let (clipped, _) = clipGradNorm(gradients: grads, maxNorm: 1)
        optimizer.update(model: wrapper, gradients: clipped); MLX.eval(wrapper, optimizer)
        let after = Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened().map { ($0.0, $0.1.asArray(Float.self)) })
        for group in ["trainableLayers.0", "trainableLayers.1", "trainableLayers.2"] {
            XCTAssertTrue(before.keys.filter { $0.hasPrefix(group) }.contains { before[$0] != after[$0] }, "No update in \(group)")
        }
        let matrix = try XCTUnwrap(model.recurrentMatrix()).asArray(Float.self)
        let pairs = Set(graph.connectome.map { $0[0] * 8 + $0[1] })
        for index in matrix.indices where !pairs.contains(index) { XCTAssertEqual(matrix[index], 0) }
        for column in 0..<8 { XCTAssertLessThanOrEqual((0..<8).reduce(Float(0)) { $0 + abs(matrix[$1 * 8 + column]) }, 1.00001) }
        let first = model(x).asArray(Float.self)
        _ = model(MLXArray.zeros([1, 60, 180])).asArray(Float.self)
        XCTAssertEqual(first, model(x).asArray(Float.self))
        XCTAssertTrue(first.allSatisfy(\.isFinite))
        let originalValues = x.asArray(Float.self)
        var reversedValues: [Float] = []
        for row in 0..<4 {
            for time in (0..<60).reversed() {
                let offset = (row * 60 + time) * 180
                reversedValues.append(contentsOf: originalValues[offset..<(offset + 180)])
            }
        }
        let reversed = model(MLXArray(reversedValues, [4, 60, 180])).asArray(Float.self)
        XCTAssertTrue(zip(first, reversed).contains { abs($0 - $1) > 1e-5 }, "Temporal order must survive embedding pooling")
        XCTAssertTrue(model.forward(x).activity.asArray(Float.self).allSatisfy { (0...1.00001).contains($0) })
    }

    func test_endToEndToyLearningDecreasesLossForGraphAndConventionalOnDevice() throws {
        try requireDevice()
        for arm in [SNNArm.connectome, .conventional] {
            let model = try TrainableSNNModel(config: SNNConfig(arm: arm, width: 8), graph: arm == .conventional ? nil : tinyGraph())
            let wrapper = SignLanguageModuleWrapper(model: model)
            let initialInput = model.input.weight.asArray(Float.self)
            let initialSecond = model.second?.weight.asArray(Float.self)
            var config = TrainingConfig.default; config.lossFunction = .cosine
            let x = toyInput(), y = MLXArray((0..<4).flatMap { vector($0 % 2) }, [4, 384])
            let before = RecurrentTrainingStep.loss(predictions: wrapper(x), targets: y, config: config).item(Float.self)
            let gradient = RecurrentTrainingStep.gradient(model: wrapper, config: config)
            // End-to-end input/recurrent updates need a smaller step than a
            // readout-only fit; retain the same temporal discrimination fixture.
            let optimizer = Adam(learningRate: 0.001)
            for _ in 0..<80 {
                let (values, grads) = gradient(wrapper, [x, y])
                let (clipped, norm) = clipGradNorm(gradients: grads, maxNorm: 1)
                XCTAssertTrue(norm.item(Float.self).isFinite)
                optimizer.update(model: wrapper, gradients: clipped); MLX.eval(wrapper, optimizer, values[0])
            }
            let after = RecurrentTrainingStep.loss(predictions: wrapper(x), targets: y, config: config).item(Float.self)
            print("SNN toy \(arm.rawValue): before=\(before), after=\(after), activity=\(model.forward(x).activity.asArray(Float.self))")
            XCTAssertLessThan(after, before * 0.8, arm.title)
            XCTAssertLessThan(after, 0.15, "\(arm.title) must learn distinct targets, not a constant averaged embedding")
            XCTAssertNotEqual(initialInput, model.input.weight.asArray(Float.self))
            if let initialSecond { XCTAssertNotEqual(initialSecond, model.second?.weight.asArray(Float.self)) }
            let output = wrapper(x).asArray(Float.self)
            for row in 0..<4 { XCTAssertGreaterThan(output[row * 384 + row % 2], output[row * 384 + (1 - row % 2)], arm.title) }
        }
    }

    func test_strictRoundTripRejectsTopologyMetadataAndWeightTamperingOnDevice() throws {
        try requireDevice()
        for arm in SNNArm.allCases {
            let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
            let graph: FlyConnectomeGraph? = arm == .conventional ? nil : try tinyGraph()
            let model = try TrainableSNNModel(config: SNNConfig(arm: arm, width: 8), graph: graph)
            let wrapper = SignLanguageModuleWrapper(model: model)
            let record = try SNNCheckpointStore.save(model, wrapper: wrapper, folder: root, inputSHA: fixtureSHA, splitSHA: fixtureSHA, epoch: 1)
            let (restored, _) = try SNNCheckpointStore.load(folder: root, expected: record, graph: graph)
            XCTAssertEqual(model(toyInput()).asArray(Float.self), restored(toyInput()).asArray(Float.self))
            if graph != nil { XCTAssertThrowsError(try SNNCheckpointStore.load(folder: root, expected: record, graph: nil)) }
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
            object["family"] = "fly-readout-v1"
            try JSONSerialization.data(withJSONObject: object).write(to: root.appendingPathComponent("model.json"))
            XCTAssertThrowsError(try SNNCheckpointStore.load(folder: root, expected: record, graph: graph))
            try JSONEncoder().encode(record).write(to: root.appendingPathComponent("model.json"))
            try Data("corrupt".utf8).write(to: root.appendingPathComponent("best.safetensors"))
            XCTAssertThrowsError(try SNNCheckpointStore.load(folder: root, expected: record, graph: graph))
        }
    }

    func test_threeArmRunnerUsesSavedSplitsAndStrictBestCheckpointsOnDevice() async throws {
        try requireDevice()
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        var samples: [FlySample] = []
        for (index, split) in ["train", "train", "train", "train", "validation", "validation", "test", "test"].enumerated() {
            let file = root.appendingPathComponent("\(index).json")
            let points = (0..<18).map { point in UnifiedKeypoint(id: "p\(point)", x: Float(sin(Double(point + index))), y: Float(cos(Double(point + index))), z: nil, confidence: 1) }
            let frames = [FrameFeatures(timestamp: 0, body: points, leftHand: nil, rightHand: nil, sourceModel: "fixture")]
            try JSONEncoder().encode(frames).write(to: file)
            samples.append(FlySample(id: UUID(), featureURL: file, wordIndex: index % 2, split: split))
        }
        samples.append(FlySample(id: UUID(), featureURL: root.appendingPathComponent("missing"), wordIndex: 0, split: "test"))
        let input = FlyBenchmarkInput(dataset: "Synthetic SNN fixture only", samples: samples, vocabulary: try vocabulary(), skippedMetadata: 0)
        var settings = SNNSettings(); settings.epochs = 1
        let output = root.appendingPathComponent("output")
        let report = try await SNNBenchmarkRunner().run(input: input, settings: settings, folder: output, deviceStart: device(), update: { _ in })
        XCTAssertEqual(report.arms.map(\.arm), SNNArm.allCases)
        XCTAssertEqual(report.samples.filter { $0.split == "test" }.map(\.id), samples.filter { $0.split == "test" }.prefix(2).map { $0.id.uuidString })
        XCTAssertEqual(report.skippedSamples, 1)
        XCTAssertEqual(report.words.count, 2)
        XCTAssertNotNil(report.deviceEnd)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("INCOMPLETE.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("report.json").path))
        let progress = try JSONDecoder().decode(SNNRunProgress.self, from: Data(contentsOf: output.appendingPathComponent("progress.json")))
        XCTAssertEqual(progress.phase, "complete")
        XCTAssertGreaterThan(progress.updatedAt.timeIntervalSince1970, 0)
        for result in report.arms {
            XCTAssertEqual(result.bestEpoch, 1)
            XCTAssertEqual(result.history.count, 1)
            XCTAssertEqual(result.test.samples, 2)
            XCTAssertTrue(result.test.loss.isFinite)
            XCTAssertGreaterThan(result.warmedForwardMilliseconds, 0)
            let folder = output.appendingPathComponent(result.arm.rawValue)
            let metadata = try JSONDecoder().decode(SNNCheckpointRecord.self, from: Data(contentsOf: folder.appendingPathComponent("model.json")))
            XCTAssertEqual(metadata.inputSHA256, report.inputSHA256)
            XCTAssertEqual(metadata.splitSHA256, report.splitSHA256)
        }
        let interrupted = root.appendingPathComponent("interrupted")
        let task = Task {
            try await SNNBenchmarkRunner().run(input: input, settings: settings, folder: interrupted, deviceStart: device()) { value in
                if value.message.contains("training clips") { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await task.value; XCTFail("Cancelled run must not complete") } catch is CancellationError { }
        let lastBatch = try JSONDecoder().decode(SNNRunProgress.self, from: Data(contentsOf: interrupted.appendingPathComponent("progress.json")))
        XCTAssertEqual(lastBatch.phase, "batch-complete")
        XCTAssertEqual(lastBatch.arm, .connectome)
        XCTAssertEqual(lastBatch.epoch, 1)
        XCTAssertEqual(lastBatch.batch, 1)
        XCTAssertEqual(lastBatch.completedTrainingClips, 4)
        XCTAssertNotNil(lastBatch.loss)
        XCTAssertTrue(FileManager.default.fileExists(atPath: interrupted.appendingPathComponent("INCOMPLETE.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.appendingPathComponent("report.json").path))
    }

    func test_productionGraphBatchEightRepeatedUpdatesOnDevice() throws {
        try requireDevice()
        let previousCache = Memory.cacheLimit
        Memory.cacheLimit = min(previousCache, 128 * 1024 * 1024)
        defer { Memory.cacheLimit = previousCache }
        let graph = try FlyConnectomeGraph.bundled()
        var inputs: [Float] = []
        for index in 0..<86400 {
            let time = Double(index % 10800) * 0.03
            let offset = Double(index / 10800) * 0.7
            inputs.append(Float(sin(time + offset)) * 3)
        }
        let x = MLXArray(inputs, [8, 60, 180])
        let y = MLXArray((0..<8).flatMap { vector($0) }, [8, 384])
        for arm in [SNNArm.connectome, .shuffled] {
            try autoreleasepool {
                let model = try TrainableSNNModel(config: SNNConfig(arm: arm, width: 512), graph: graph)
                let wrapper = SignLanguageModuleWrapper(model: model)
                let optimizer = Adam(learningRate: 0.0001)
                var config = TrainingConfig.default
                config.lossFunction = .contrastive; config.contrastiveTemperature = 0.1; config.labelSmoothing = 0.1
                let gradient = RecurrentTrainingStep.gradient(model: wrapper, config: config)
                var baseline = 0
                for step in 1...2048 {
                    autoreleasepool {
                        let (values, gradients) = gradient(wrapper, [x, y])
                        let (clipped, norm) = clipGradNorm(gradients: gradients, maxNorm: 1)
                        XCTAssertTrue(values[0].item(Float.self).isFinite)
                        XCTAssertTrue(norm.item(Float.self).isFinite)
                        optimizer.update(model: wrapper, gradients: clipped)
                        MLX.eval(wrapper, optimizer)
                    }
                    if step == 32 { baseline = Memory.activeMemory }
                    if step % 32 == 0 {
                        print("SNN production soak \(arm.rawValue) step \(step): active=\(Memory.activeMemory), peak=\(Memory.peakMemory)")
                        XCTAssertLessThan(Memory.activeMemory, baseline + 64 * 1024 * 1024, "Live GPU allocations grew across updates")
                    }
                }
                XCTAssertTrue(model(x).asArray(Float.self).allSatisfy(\.isFinite))
            }
        }
    }

    func test_uniqueEdgeAssemblyMatchesReferenceValuesAndGradientsOnDevice() throws {
        try requireDevice()
        let graph = try tinyGraph()
        for arm in [SNNArm.connectome, .shuffled] {
            let rows = arm == .connectome ? graph.connectome : graph.shuffled
            let indices = MLXArray(rows.map { Int32($0[0] * 8 + $0[1]) })
            let strengths = MLXArray((0..<rows.count).map { Float($0 % 5 - 2) * 0.7 })
            var lookup = [Int32](repeating: 0, count: 64)
            for (index, row) in rows.enumerated() { lookup[row[0] * 8 + row[1]] = Int32(index + 1) }
            let referenceLookup = MLXArray(lookup, [8, 8])
            let reference: (MLXArray) -> MLXArray = { values in
                let matrix = concatenated([MLXArray.zeros([1]), tanh(values)]).take(referenceLookup)
                return matrix / maximum(sum(abs(matrix), axis: 0, keepDims: true), 1)
            }
            let revised: (MLXArray) -> MLXArray = { values in
                TrainableSNNModel.boundedRecurrentMatrix(strengths: values, indices: indices, width: 8)
            }
            let weights = MLXArray((0..<64).map { Float($0 + 1) / 64 }, [8, 8])
            let oldValues = reference(strengths).asArray(Float.self)
            let newValues = revised(strengths).asArray(Float.self)
            for (old, new) in zip(oldValues, newValues) { XCTAssertEqual(old, new, accuracy: 1e-6) }
            let oldGradient = grad { (values: MLXArray) in sum(reference(values) * weights) }(strengths).asArray(Float.self)
            let newGradient = grad { (values: MLXArray) in sum(revised(values) * weights) }(strengths).asArray(Float.self)
            for (old, new) in zip(oldGradient, newGradient) { XCTAssertEqual(old, new, accuracy: 1e-5) }
        }
    }

    private var fixtureSHA: String { String(repeating: "a", count: 64) }
    private func device() -> SNNDeviceContext { .init(thermal: "fixture", batteryFraction: nil, batteryState: "unknown") }
    private func vector(_ index: Int) -> [Float] { (0..<384).map { $0 == index ? 1 : 0 } }
    private func vocabulary() throws -> TrainingVocabulary { try TrainingVocabulary(targets: [TrainingWordTarget(name: "A", embedding: vector(0)), TrainingWordTarget(name: "B", embedding: vector(1))]) }
    private func toyInput() -> MLXArray {
        var values: [Float] = []
        for index in 0..<(4 * 60 * 180) {
            let time = Double(index % 10800) * 0.03
            let offset = Double((index / 10800) % 2) * 2
            values.append(Float(sin(time + offset)) * 3)
        }
        return MLXArray(values, [4, 60, 180])
    }
    private func tinyGraph() throws -> FlyConnectomeGraph {
        let ids = (1...8).map(String.init)
        let original = (0..<8).flatMap { i in [[i, (i + 1) % 8, 1], [i, (i + 3) % 8, 1]] }
        let control = (0..<8).flatMap { i in [[i, (i + 2) % 8, 1], [i, (i + 5) % 8, 1]] }
        let graph = FlyConnectomeGraph(version: 1, dataset: "male-cns:v1.0", neuronIds: ids, connectome: original, shuffled: control,
            connectomeSHA256: FlyConnectomeGraph.digest(ids: ids, edges: original), shuffledSHA256: FlyConnectomeGraph.digest(ids: ids, edges: control),
            seed: 1, swaps: 16, edgeOverlap: 0, sourceURLs: ["fixture", "fixture"], sourceSHA256: [fixtureSHA, fixtureSHA],
            licenseURL: "https://creativecommons.org/licenses/by/4.0/", attribution: "Synthetic test fixture, not brain data", selection: "fixture")
        try graph.validate(); return graph
    }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("snn-tests-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    private func requireDevice() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Trainable SNN gradient/learning checks require a physical GPU")
        #endif
    }
}
