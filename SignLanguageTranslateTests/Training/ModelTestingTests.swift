import XCTest
import SwiftData
import MLX
import MLXNN
@testable import SignLanguageTranslate

@MainActor
final class ModelTestingTests: XCTestCase {
    func test_familyRoutingRejectsUnknownAndSupportsBothCheckpointLayouts() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("best_metadata.json")
        for family in ["transformer", "bilstm-v2"] {
            try Data("{\"specification\":{\"family\":\"\(family)\"}}".utf8).write(to: file)
            XCTAssertEqual(try InferenceCheckpointFamily.read(at: file).rawValue, family)
        }
        try Data("{\"specification\":{\"family\":\"bilstm\"}}".utf8).write(to: file)
        XCTAssertThrowsError(try InferenceCheckpointFamily.read(at: file))
        try Data("{}".utf8).write(to: root.appendingPathComponent("checkpoint.json"))
        XCTAssertEqual(try InferenceCheckpointFamily.read(at: root), .transformer)
        try Data(repeating: 32, count: 1024 * 1024 + 1).write(to: file)
        XCTAssertThrowsError(try InferenceCheckpointFamily.read(at: file))
    }

    func test_sharedPreprocessorResamplesWholeClipAndCentersEveryFrame() {
        let sequence = frames()
        let values = PoseSequencePreprocessor.process(sequence, augment: false, temporalAugment: false)
        XCTAssertEqual(values.count, 60 * 180)
        // The neck moves between endpoints; hand position relative to it stays
        // fixed. This distinguishes per-frame centering from first-frame origin.
        for time in [0, 1, 30, 59] {
            XCTAssertEqual(values[time * 180], 0, accuracy: 1e-6)
            XCTAssertEqual(values[time * 180 + 54], 0.2, accuracy: 1e-6)
            XCTAssertEqual(values[time * 180 + 55], 0.2, accuracy: 1e-6)
            XCTAssertEqual(values[time * 180 + 56], 0.9, accuracy: 1e-6)
            XCTAssertEqual(values[time * 180 + 117], 0) // missing right hand
        }
        let long = Array(repeating: sequence[0], count: 89) + [sequence[1]]
        XCTAssertEqual(PoseSequencePreprocessor.process(long, augment: false, temporalAugment: false).suffix(180), values.suffix(180))
        XCTAssertEqual(PoseSequencePreprocessor.process([sequence[0]], augment: false, temporalAugment: false).count, 10800)
    }

    func test_sharedPreprocessorRetainsTrainingTruncationAndGroupPadding() {
        let points = (0..<70).map { UnifiedKeypoint(id: "point\($0)", x: Float($0), y: 0, z: nil, confidence: 1) }
        let frame = FrameFeatures(timestamp: 0, body: points, leftHand: nil, rightHand: nil, sourceModel: "fixture")
        let values = PoseSequencePreprocessor.process([frame], augment: false, temporalAugment: false)
        XCTAssertEqual(values.count, 10800)
        XCTAssertEqual(values[177], 59) // same positional truncation as training
        let missing = FrameFeatures(timestamp: 0, body: [], leftHand: nil, rightHand: nil, sourceModel: "fixture")
        XCTAssertTrue(PoseSequencePreprocessor.process([missing], augment: false, temporalAugment: false).allSatisfy { $0 == 0 })
    }

    func test_heldOutSelectionNeverFallsBackToTrainingOrAnotherDataset() {
        let held = sample("Dog", split: "test")
        let training = sample("Cat", split: "train")
        let validation = sample("Cat", split: "validation")
        let other = VideoSample(localPath: "other.mov", datasetName: "Other")
        other.split = "test"
        XCTAssertEqual(ModelTestingViewModel.heldOutSamples([held, training, validation, other], datasetName: "Fixture").map(\.id), [held.id])
        XCTAssertTrue(ModelTestingViewModel.heldOutSamples([training, validation], datasetName: "Fixture").isEmpty)
    }

    func test_failedSelectionClearsResultsAndCannotClaimCheckpointLoaded() async throws {
        let engine = InferenceEngine()
        let vm = ModelTestingViewModel(inferenceEngine: engine)
        vm.testResults = [.init(sampleId: UUID(), expectedLabel: "Dog", predictedLabel: "Dog", confidence: 100, isCorrect: true)]
        let cp = checkpoint(URL(fileURLWithPath: "/missing/\(UUID())/best_metadata.json"))
        await vm.loadCheckpoint(cp)
        XCTAssertTrue(vm.showingError)
        XCTAssertNil(vm.loadedCheckpoint)
        XCTAssertFalse(vm.isReady)
        XCTAssertFalse(vm.isLoadingCheckpoint)
        XCTAssertTrue(vm.testResults.isEmpty)
        XCTAssertFalse(engine.isModelLoaded)
        XCTAssertNil(engine.loadedCheckpointURL)
    }

    func test_unloadedPredictionRejectsBeforeAllocatingATensor() async {
        do {
            _ = try await InferenceEngine().predict(frames: frames())
            XCTFail("An unloaded model must reject prediction")
        } catch { XCTAssertTrue(error.localizedDescription.contains("not loaded")) }
    }

    func test_v2InferenceSupportsEmbeddingClassifierOrderAndFailedLoadInvalidationOnDevice() async throws {
        try requireDevice()
        for classifier in [false, true] {
            let root = try folder()
            defer { try? FileManager.default.removeItem(at: root) }
            let url = try saveV2(root, classifier: classifier)
            let weights = root.appendingPathComponent("best.safetensors")
            let before = try CheckpointCompatibility.fingerprint(weights)
            let engine = InferenceEngine()
            try await engine.loadModel(from: url)
            try engine.configureStoredVocabulary(targets())
            XCTAssertTrue(engine.usesEvaluationMode)
            let first = try await engine.predict(frames: frames(), topK: 3)
            let second = try await engine.predict(frames: frames(), topK: 3)
            XCTAssertEqual(first.label, classifier ? "Dog" : "Tree")
            XCTAssertEqual(first.topK.count, 3)
            XCTAssertEqual(first.confidence, second.confidence, accuracy: 1e-6)
            XCTAssertEqual(first.embedding, second.embedding)
            XCTAssertTrue((0...100).contains(first.confidence))
            if classifier {
                XCTAssertEqual(engine.vocabulary, ["Tree", "Cat", "Dog"])
                XCTAssertEqual(first.topK.reduce(Float(0)) { $0 + $1.confidence }, 100, accuracy: 1e-4)
                XCTAssertTrue(first.embedding.isEmpty)
            } else {
                let values = PoseSequencePreprocessor.process(frames(), augment: false, temporalAugment: false)
                let batch = try await engine.predictBatch(inputs: MLXArray(values, [1, 60, 180]))
                XCTAssertEqual(batch.first?.embedding, first.embedding)
                XCTAssertThrowsError(try engine.configureStoredVocabulary([targets()[0]]))
            }
            do {
                try await engine.loadModel(from: root.appendingPathComponent("missing.json"))
                XCTFail("Bad selection must fail closed")
            } catch { }
            XCTAssertFalse(engine.isModelLoaded)
            XCTAssertNil(engine.lastPrediction)
            XCTAssertTrue(engine.vocabulary.isEmpty)
            XCTAssertEqual(try CheckpointCompatibility.fingerprint(weights), before)
        }
    }

    func test_transformerInferenceKeepsStrictLoadingAndDisablesDropoutOnDevice() async throws {
        try requireDevice()
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        var training = TrainingConfig.default
        training.hiddenDim = 8
        training.numHeads = 2
        training.numLayers = 1
        training.dropout = 0.5
        let config = try CheckpointCompatibility.effectiveConfig(training: training, numClasses: 0)
        let model = SignLanguageModel(config: config)
        let url = try await ModelPersistence(modelsDirectory: root).saveModel(SignLanguageModuleWrapper(model: model), config: config, epoch: 1, step: 1, loss: 1, name: "fixture")
        let engine = InferenceEngine()
        try await engine.loadModel(from: url)
        try engine.configureStoredVocabulary(targets())
        let a = try await engine.predict(frames: frames())
        let b = try await engine.predict(frames: frames())
        XCTAssertEqual(a.embedding, b.embedding)
        XCTAssertEqual(a.label, b.label)
        XCTAssertTrue(engine.usesEvaluationMode)
    }

    func test_testingFlowUsesFullVocabularyAndSkipsUnusableClipsOnDevice() async throws {
        try requireDevice()
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try saveV2(root)
        let container = try TestContainerFactory.makeContainer()
        let context = container.mainContext
        let good = sample("Dog", split: "test")
        let bad = sample("Dog", split: "test")
        let train = sample("Cat", split: "train")
        let tree = sample("Tree", split: "train")
        for clip in [good, bad, train, tree] { context.insert(clip) }
        let path = "testing-fixture-\(UUID())/clip.json"
        let featureURL = FileManager.default.datasetsDirectory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: featureURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: featureURL.deletingLastPathComponent()) }
        try JSONEncoder().encode(frames()).write(to: featureURL)
        good.featureSets = [FeatureSet(modelName: "AppleVision", filePath: path, frameCount: 2)]
        let engine = InferenceEngine()
        let vm = ModelTestingViewModel(inferenceEngine: engine, datasetName: "Fixture")
        await vm.loadCheckpoint(checkpoint(url))
        XCTAssertTrue(vm.isReady)
        await vm.startEvaluation(modelContext: context)
        XCTAssertEqual(engine.vocabulary.count, 3)
        XCTAssertEqual(vm.totalTestSamples, 2)
        XCTAssertEqual(vm.evaluatedSamples, 1)
        XCTAssertEqual(vm.skippedSamples, 1)
        XCTAssertEqual(vm.accuracy, 0)
        XCTAssertEqual(vm.testResults.first?.predictedLabel, "Tree") // answer Dog was not the only candidate
        XCTAssertFalse(vm.isTesting)
        vm.currentTestSample = good
        await vm.testSingleSample(modelContext: context)
        XCTAssertEqual(vm.singlePrediction?.label, "Tree")
        good.split = "train"
        bad.split = "train"
        await vm.startEvaluation(modelContext: context)
        XCTAssertTrue(vm.showingError)
        XCTAssertTrue(vm.errorMessage.contains("No saved test split"))
        XCTAssertEqual(vm.evaluatedSamples, 0)
        XCTAssertFalse(vm.isTesting)
    }

    private func saveV2(_ root: URL, classifier: Bool = false) throws -> URL {
        let config = BiLSTMModelConfig(hiddenDim: 32, numLayers: 1, dropout: 0.5, numClasses: 3,
            outputMode: classifier ? .classification : .embedding)
        let model = try BiLSTMSignLanguageModel(config: config)
        let output = classifier ? [Float(0), 0, 3] : vector(2)
        try model.outputProjection.update(parameters: ModuleParameters.unflattened([
            "weight": MLXArray.zeros([output.count, 64]), "bias": MLXArray(output)]), verify: .all)
        let wrapper = SignLanguageModuleWrapper(model: model)
        let callback = ModelCheckpointCallback(checkpointDirectory: root)
        try callback.saveModelWeights(wrapper.parameters(), epoch: 2)
        let names = classifier ? ["Tree", "Cat", "Dog"] : ["Cat", "Dog", "Tree"]
        let spec = CheckpointModelSpecification(config: nil, classNames: names, family: "bilstm-v2", bilstmConfig: config)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec))
        let hash = try CheckpointCompatibility.fingerprint(root.appendingPathComponent("best.safetensors"))
        let metadata = root.appendingPathComponent("best_metadata.json")
        try JSONSerialization.data(withJSONObject: ["epoch": 2, "value": 1, "weightsSHA256": hash, "specification": object]).write(to: metadata)
        return metadata
    }

    private func frames() -> [FrameFeatures] {
        [Float(0.1), 0.6].enumerated().map { index, origin in
            FrameFeatures(timestamp: Double(index), body: [UnifiedKeypoint(id: "neck", x: origin, y: origin, z: nil, confidence: 1)],
                leftHand: [UnifiedKeypoint(id: "wrist", x: origin + 0.2, y: origin + 0.2, z: nil, confidence: 0.9)],
                rightHand: nil, sourceModel: "fixture")
        }
    }
    private func vector(_ axis: Int) -> [Float] { (0..<384).map { $0 == axis ? 1 : 0 } }
    private func targets() -> [TrainingWordTarget] {
        ["Cat", "Dog", "Tree"].enumerated().map { TrainingWordTarget(name: $0.element, embedding: vector($0.offset)) }
    }
    private func sample(_ word: String, split: String) -> VideoSample {
        let clip = VideoSample(localPath: "\(UUID()).mov", datasetName: "Fixture")
        clip.split = split
        let label = Label(name: word, type: .word)
        label.embedding = vector(["Cat", "Dog", "Tree"].firstIndex(of: word) ?? 0)
        clip.labels = [label]
        return clip
    }
    private func checkpoint(_ url: URL) -> ModelPersistence.CheckpointInfo {
        .init(url: url, epoch: 2, step: 0, loss: 1, timestamp: .now)
    }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("testing-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func requireDevice() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical GPU required")
        #endif
    }
}
