import XCTest
import SwiftData
import MLX
import MLXNN
import MLXOptimizers
@testable import SignLanguageTranslate

@MainActor
final class FlyReservoirTests: XCTestCase {
    func test_bundledGraphHasVerifiedSourceAndDegreeMatchedControl() throws {
        let graph = try FlyConnectomeGraph.bundled()
        XCTAssertEqual(graph.nodeCount, 512)
        XCTAssertEqual(graph.connectome.count, 16_722)
        XCTAssertEqual(graph.swaps, 167_220)
        XCTAssertEqual(graph.edgeOverlap, 2_003)
        XCTAssertEqual(graph.connectomeSHA256, "05762b022fc7d630b8998564d0a5762b421739b8a1aa7f73110bcd2c0935ef5b")
        XCTAssertEqual(graph.shuffledSHA256, "6e53ab85d134ac91f3ece126cb39b98267c12a7e5fac56756cccdc28a8290cae")
        XCTAssertNotEqual(graph.connectomeSHA256, graph.shuffledSHA256)
        XCTAssertTrue(graph.sourceURLs.allSatisfy { $0.hasPrefix("https://storage.googleapis.com/flyem-male-cns/") })
        XCTAssertEqual(graph.sourceSHA256[1], "e35da783d1c686b2b58b3b87cd6a403ae43bfcfba8bff28e08ef752c1a56afc1")
    }

    func test_graphRejectsMutatedWeightsDuplicateEdgesAndFalseProvenance() throws {
        let graph = try FlyConnectomeGraph.bundled()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(graph)) as? [String: Any])
        var edges = graph.shuffled
        edges[0][2] += 1
        object["shuffled"] = edges
        XCTAssertThrowsError(try decode(object).validate())
        edges = graph.shuffled; edges[0] = edges[1]
        object["shuffled"] = edges
        XCTAssertThrowsError(try decode(object).validate())
        object["shuffled"] = graph.shuffled
        object["licenseURL"] = "unknown"
        XCTAssertThrowsError(try decode(object).validate())
    }

    func test_metricDenominatorAndMacroF1IncludeAllVocabularyClasses() throws {
        let result = try FlyMetrics.summarize(expected: [0, 0, 1, 2], predicted: [0, 1, 1, 1], top5: 4, classes: 4, loss: 1)
        XCTAssertEqual(result.samples, 4)
        XCTAssertEqual(result.top1, 50)
        XCTAssertEqual(result.top5, 100)
        XCTAssertEqual(result.macroF1, (2.0 / 3 + 0.5) / 4 * 100, accuracy: 1e-8)
        XCTAssertThrowsError(try FlyMetrics.summarize(expected: [0], predicted: [3], top5: 0, classes: 3, loss: 1))
        XCTAssertThrowsError(try FlyMetrics.summarize(expected: [], predicted: [], top5: 0, classes: 3, loss: 1))
        XCTAssertThrowsError(try FlyMetrics.summarize(expected: [0], predicted: [0], top5: 0, classes: 3, loss: 1))
    }

    func test_settingsRejectUnpairedConfiguration() throws {
        try FlyBenchmarkSettings().validate()
        var settings = FlyBenchmarkSettings(); settings.epochs = 0
        XCTAssertThrowsError(try settings.validate())
        settings.epochs = 51
        XCTAssertThrowsError(try settings.validate())
        settings.epochs = 1; settings.learningRate = .nan
        XCTAssertThrowsError(try settings.validate())
    }

    func test_experimentRequiresExistingThreeSplitsWithoutRepartitioning() throws {
        let container = try TestContainerFactory.makeContainer()
        let context = container.mainContext
        for (index, split) in ["train", "validation", "test"].enumerated() {
            let clip = VideoSample(localPath: "fixture\(index).mov", datasetName: "FlyFixture")
            clip.split = split
            let label = Label(name: "word\(index % 2)", type: .word)
            label.embedding = vector(index % 2)
            clip.labels = [label]
            clip.featureSets = [FeatureSet(modelName: "AppleVision", filePath: "missing\(index).json", frameCount: 2)]
            context.insert(clip)
        }
        let input = try FlyBenchmarkInput.prepare(context: context, dataset: "FlyFixture")
        XCTAssertEqual(input.samples.count, 3)
        XCTAssertEqual(input.vocabulary.words.count, 2)
        let test = try XCTUnwrap(context.fetch(FetchDescriptor<VideoSample>()).first { $0.split == "test" })
        test.split = nil
        XCTAssertThrowsError(try FlyBenchmarkInput.prepare(context: context, dataset: "FlyFixture"))
        XCTAssertNil(test.split)
    }

    func test_experimentReservationBlocksNormalTrainingAndCheckpointLoading() async throws {
        XCTAssertTrue(FlyExperimentGate.begin())
        defer { FlyExperimentGate.end() }
        XCTAssertFalse(FlyExperimentGate.begin())
        let manager = TrainingSessionManager(config: .default)
        let container = try TestContainerFactory.makeContainer()
        await manager.prepare()
        manager.startTraining(datasetPath: FileManager.default.temporaryDirectory, modelContext: container.mainContext)
        do {
            try await manager.prepareCheckpointResume(load: {
                XCTFail("Reserved experiment must reject before loading")
                return 1
            }, start: { _ in XCTFail("Must not start") })
            XCTFail("Expected reservation rejection")
        } catch { }
        XCTAssertEqual(manager.state, .idle)
        XCTAssertFalse(manager.hasLiveWorker)
        XCTAssertFalse(manager.isPreparingCheckpoint)
    }

    func test_reservoirIsDeterministicResetsStateAndDistinguishesGraphsOnDevice() throws {
        try requireDevice()
        let graph = try FlyConnectomeGraph.bundled()
        let original = try FlySpikingReservoir(graph: graph, arm: .connectome)
        let control = try FlySpikingReservoir(graph: graph, arm: .shuffled)
        XCTAssertEqual(original.inputWeights.asArray(Float.self), control.inputWeights.asArray(Float.self))
        let values = (0..<(2 * 60 * 180)).map { Float(sin(Double($0) * 0.03)) }
        let x = MLXArray(values, [2, 60, 180])
        let first = original.encode(x).asArray(Float.self)
        _ = original.encode(MLXArray.zeros([1, 60, 180])).asArray(Float.self)
        XCTAssertEqual(first, original.encode(x).asArray(Float.self))
        let shuffled = control.encode(x).asArray(Float.self)
        XCTAssertEqual(first.count, 2 * 1024)
        XCTAssertTrue(first.allSatisfy(\.isFinite))
        XCTAssertTrue(zip(first, shuffled).contains { abs($0 - $1) > 1e-6 })
        XCTAssertTrue(first.prefix(512).contains { $0 > 0 })
        XCTAssertTrue(first.prefix(512).allSatisfy { (0...1).contains($0) })
        for reservoir in [original, control] {
            let columns = sum(reservoir.recurrentWeights, axis: 0).asArray(Float.self)
            XCTAssertTrue(columns.allSatisfy { $0 >= 0 && $0 <= 1.00001 })
        }
    }

    func test_onlyReadoutLearnsToyTargetsAndRestoresStrictlyOnDevice() throws {
        try requireDevice()
        let a = SignLanguageModuleWrapper(model: try FlyReadout(featureCount: 4))
        let b = SignLanguageModuleWrapper(model: try FlyReadout(featureCount: 4))
        let parameters = a.parameters().flattened()
        XCTAssertEqual(parameters.reduce(0) { $0 + $1.1.size }, 5 * 384)
        XCTAssertEqual(parameters.map(\.0), b.parameters().flattened().map(\.0))
        for (left, right) in zip(parameters, b.parameters().flattened()) {
            XCTAssertEqual(left.1.asArray(Float.self), right.1.asArray(Float.self))
        }
        let x = MLXArray([Float(1), 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1], [4, 4])
        let y = MLXArray((0..<4).flatMap(vector), [4, 384])
        var config = TrainingConfig.default
        config.lossFunction = .contrastive; config.contrastiveTemperature = 0.1; config.labelSmoothing = 0
        let gradient = RecurrentTrainingStep.gradient(model: a, config: config)
        let before = RecurrentTrainingStep.loss(predictions: a(x), targets: y, config: config).item(Float.self)
        let optimizer = Adam(learningRate: 0.01)
        for _ in 0..<40 {
            let (values, grads) = gradient(a, [x, y])
            XCTAssertTrue(RecurrentTrainingStep.gradientNorm(grads).item(Float.self).isFinite)
            optimizer.update(model: a, gradients: grads)
            MLX.eval(a, optimizer, values[0])
        }
        let after = RecurrentTrainingStep.loss(predictions: a(x), targets: y, config: config).item(Float.self)
        XCTAssertLessThan(after, before * 0.25)
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = try FlyReadoutStore.save(a, folder: root, graphSHA: "graph", inputSHA: "input", splitSHA: "split", features: 4, epoch: 2)
        let restored = try FlyReadoutStore.load(folder: root, expected: record)
        XCTAssertEqual(a(x).asArray(Float.self), restored(x).asArray(Float.self))
        try Data("corrupt".utf8).write(to: root.appendingPathComponent("readout.safetensors"))
        XCTAssertThrowsError(try FlyReadoutStore.load(folder: root, expected: record))
    }

    func test_pairedRunnerUsesSameHeldOutClipsAndWritesCompleteArtifactsOnDevice() async throws {
        try requireDevice()
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var samples: [FlySample] = []
        for (index, split) in ["train", "train", "train", "train", "validation", "validation", "test", "test"].enumerated() {
            let file = root.appendingPathComponent("\(index).json")
            try JSONEncoder().encode(frames(index)).write(to: file)
            samples.append(FlySample(id: UUID(), featureURL: file, wordIndex: index % 2, split: split))
        }
        samples.append(FlySample(id: UUID(), featureURL: root.appendingPathComponent("missing.json"), wordIndex: 0, split: "test"))
        let vocabulary = try TrainingVocabulary(targets: [TrainingWordTarget(name: "A", embedding: vector(0)), TrainingWordTarget(name: "B", embedding: vector(1))])
        let input = FlyBenchmarkInput(dataset: "Synthetic fixture only", samples: samples, vocabulary: vocabulary, skippedMetadata: 2)
        var settings = FlyBenchmarkSettings(); settings.epochs = 1
        let output = root.appendingPathComponent("output")
        let report = try await FlyBenchmarkRunner().run(input: input, settings: settings, folder: output, update: { _ in })
        XCTAssertEqual(report.arms.map(\.arm), [.connectome, .shuffled])
        XCTAssertEqual(report.trainSamples, 4)
        XCTAssertEqual(report.validationSamples, 2)
        XCTAssertEqual(report.testSampleIDs, samples.filter { $0.split == "test" }.prefix(2).map { $0.id.uuidString })
        XCTAssertEqual(report.skippedSamples, 3)
        XCTAssertEqual(report.inputSHA256.count, 64)
        XCTAssertNotEqual(report.sourceGraph, report.controlGraph)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("INCOMPLETE.txt").path))
        let saved = try JSONDecoder().decode(FlyBenchmarkReport.self, from: Data(contentsOf: output.appendingPathComponent("report.json")))
        XCTAssertEqual(saved.testSampleIDs, report.testSampleIDs)
        for arm in report.arms {
            XCTAssertEqual(arm.bestEpoch, 1)
            XCTAssertEqual(arm.test.samples, 2)
            XCTAssertEqual(arm.trainableParameters, 1025 * 384)
            XCTAssertTrue(arm.test.loss.isFinite)
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent(arm.arm.rawValue + "/readout.safetensors").path))
        }
        let cancelled = Task { try await FlyBenchmarkRunner().run(input: input, settings: settings, folder: root.appendingPathComponent("cancelled"), update: { _ in }) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Expected cancellation") } catch is CancellationError { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("cancelled/report.json").path))
    }

    private func decode(_ object: [String: Any]) throws -> FlyConnectomeGraph {
        try JSONDecoder().decode(FlyConnectomeGraph.self, from: JSONSerialization.data(withJSONObject: object))
    }
    private func vector(_ axis: Int) -> [Float] { (0..<384).map { $0 == axis ? 1 : 0 } }
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fly-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func frames(_ clip: Int) -> [FrameFeatures] {
        (0..<5).map { frame in
            let points = (0..<18).map { point in
                UnifiedKeypoint(id: "p\(point)", x: Float(sin(Double(point + frame + clip) * 0.3)), y: Float(cos(Double(point + clip) * 0.2)), z: nil, confidence: 1)
            }
            return FrameFeatures(timestamp: Double(frame) / 30, body: points, leftHand: nil, rightHand: nil, sourceModel: "fixture")
        }
    }
    private func requireDevice() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Frozen MLX reservoir/readout checks require a physical GPU")
        #endif
    }
}
