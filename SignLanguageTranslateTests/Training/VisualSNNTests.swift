import XCTest
import Combine
import SwiftUI
import SwiftData
import MLX
import MLXNN
import MLXOptimizers
@testable import SignLanguageTranslate

@MainActor
final class VisualSNNTests: XCTestCase {
    func test_bundledPatchIsSpatialAuditedAndControlMatched() throws {
        let graph = try VisualSNNGraph.bundled()
        XCTAssertEqual(graph.count, 560)
        XCTAssertEqual(graph.connectome.count, 9464)
        XCTAssertEqual(graph.inputIndices.count, 111)
        XCTAssertEqual(graph.outputIndices.count, 50)
        XCTAssertEqual(graph.nodes.filter { $0.type == "L5" }.count, 37)
        XCTAssertEqual(graph.nodes.filter { $0.type == "CT1" }.count, 1)
        XCTAssertNil(graph.nodes.first { $0.type == "CT1" }?.column)
        XCTAssertEqual(graph.boundary["outputIncomingOmittedWeight"], 4124)
        XCTAssertNotEqual(graph.connectomeSHA256, graph.shuffledSHA256)
        try graph.validate()
    }

    func test_modelSelectionInvalidatesTheObservedDashboard() {
        let manager = TrainingSessionManager(config: .default)
        var updates = 0
        let subscription = manager.objectWillChange.sink { updates += 1 }
        manager.config.family = .visualSNN
        XCTAssertEqual(manager.config.family, .visualSNN)
        XCTAssertGreaterThan(updates, 0)
        withExtendedLifetime(subscription) {}
    }

    func test_familyMigrationPreservesOldConfigInterpretation() throws {
        for legacy in [true, false] {
            var original = TrainingConfig.default; original.useLegacyModel = legacy
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
            json.removeValue(forKey: "modelFamily"); json.removeValue(forKey: "visualSNNArm")
            let decoded = try JSONDecoder().decode(TrainingConfig.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(decoded.family, legacy ? .bilstm : .transformer)
            XCTAssertFalse(decoded.isVisualSNN)
        }
        var visual = TrainingConfig.default; visual.family = .visualSNN; visual.visualSNNArm = "shuffled"
        let restored = try JSONDecoder().decode(TrainingConfig.self, from: JSONEncoder().encode(visual))
        XCTAssertEqual(restored.family, .visualSNN)
        XCTAssertFalse(restored.useLegacyModel)
        XCTAssertEqual(restored.visualSNNArm, "shuffled")
        XCTAssertThrowsError(try CheckpointCompatibility.effectiveConfig(training: visual, numClasses: 2))
    }

    func test_visualConfigRejectsClassificationOversizeAndUnknownArm() throws {
        var training = config()
        XCTAssertNoThrow(try VisualSNNConfig.effective(training: training))
        training.batchSize = 9
        XCTAssertThrowsError(try VisualSNNConfig.effective(training: training))
        training.batchSize = 2; training.lossFunction = .crossEntropy
        XCTAssertThrowsError(try VisualSNNConfig.effective(training: training))
        training.lossFunction = .contrastive; training.visualSNNArm = "not-an-arm"
        XCTAssertThrowsError(try VisualSNNConfig.effective(training: training))
        var invalid = VisualSNNConfig(); invalid.graphArtifactSHA256 = String(repeating: "0", count: 64)
        XCTAssertThrowsError(try invalid.validate())
        invalid = VisualSNNConfig(); invalid.heatmapSigma = .nan
        XCTAssertThrowsError(try invalid.validate())
    }

    func test_checkpointContractRejectsWrongFamilyGraphAndMissingVocabulary() throws {
        var spec = specification()
        XCTAssertEqual(try spec.validatedVisualSNNConfig(), VisualSNNConfig())
        XCTAssertThrowsError(try spec.validatedConfig())
        XCTAssertThrowsError(try spec.validatedBiLSTMConfig())
        spec.visualSNNConfig?.version = 99
        XCTAssertThrowsError(try spec.validatedVisualSNNConfig())
        let empty = CheckpointModelSpecification(config: nil, classNames: [], family: "visual-snn-v1", visualSNNConfig: VisualSNNConfig())
        XCTAssertThrowsError(try empty.validatedVisualSNNConfig())
    }

    func test_checkpointFamilyProbeAndMetadataDoNotAllocateGPU() throws {
        let folder = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("best_metadata.json")
        try writeMetadata(url, digest: String(repeating: "0", count: 64))
        XCTAssertEqual(try InferenceCheckpointFamily.read(at: url), .visualSNN)
        XCTAssertEqual(try VisualSNNCheckpointStore.readMetadata(at: url).epoch, 1)
        // Fingerprint rejection precedes allocating the MLX model.
        try Data("invalid weights".utf8).write(to: folder.appendingPathComponent("best.safetensors"))
        XCTAssertThrowsError(try VisualSNNCheckpointStore.load(metadataURL: url))
    }

    func test_keepAwakeOwnershipIsIdempotentAndRestoresOriginalState() {
        for initial in [false, true] {
            var timer = initial
            let service = TrainingKeepAwake(read: { timer }, write: { timer = $0 })
            let a = UUID(), b = UUID()
            service.acquire(a); service.acquire(a); service.acquire(b)
            XCTAssertTrue(timer)
            service.release(a); XCTAssertTrue(timer)
            service.release(UUID()); XCTAssertTrue(timer)
            service.release(b); XCTAssertEqual(timer, initial)
            service.release(a); XCTAssertEqual(timer, initial)
        }
    }

    func test_visualFineTuneCannotFallThroughToTransformerLoader() {
        let manager = TrainingSessionManager(config: config())
        manager.prepareFineTuning(run: TrainingRun(config: config()))
        XCTAssertNil(manager.continuationSourceRun)
    }

    func test_pairedBatchMembershipIsIndependentOfFetchOrderAndChangesByEpoch() {
        let rows = (0..<24).map { i in
            TrainingDataPipeline.SampleInfo(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i))!,
                featurePath: URL(fileURLWithPath: "/fixture"), embedding: [], labelIndex: nil, split: "train")
        }
        let first = TrainingDataPipeline.seededOrder(rows, seed: 20261023).map(\.id)
        XCTAssertEqual(first, TrainingDataPipeline.seededOrder(Array(rows.reversed()), seed: 20261023).map(\.id))
        XCTAssertNotEqual(first, TrainingDataPipeline.seededOrder(rows, seed: 20261024).map(\.id))
        XCTAssertEqual(Set(first), Set(rows.map(\.id)))
    }

    func test_provenanceRejectsDifferentSplitsInputsAndVocabulary() {
        let row = TrainingComparisonProvenance.Sample(id: "a", split: "train", featureSHA256: "input", targetSHA256: "target")
        let original = TrainingComparisonProvenance(version: 1, preprocessing: "pose", vocabularySHA256: "words", samples: [row])
        XCTAssertTrue(original.permitsRanking(with: original))
        let changed = TrainingComparisonProvenance.Sample(id: "a", split: "test", featureSHA256: "input", targetSHA256: "target")
        XCTAssertFalse(original.permitsRanking(with: .init(version: 1, preprocessing: "pose", vocabularySHA256: "words", samples: [changed])))
        XCTAssertFalse(original.permitsRanking(with: .init(version: 1, preprocessing: "pose", vocabularySHA256: "other", samples: [row])))
    }

    func test_heatmapsMaskMissingPointsAndPreserveSpatialTemporalSignalsOnDevice() throws {
        try requireDevice()
        let model = try model(.connectome)
        let zero = model.heatmaps(MLXArray.zeros([2,60,180]))
        XCTAssertEqual(abs(zero).max().item(Float.self), 0)
        let x = inputs(batch: 2)
        let maps = model.heatmaps(x)
        XCTAssertEqual(maps.shape, [2,60,111,9])
        XCTAssertGreaterThan(abs(maps).max().item(Float.self), 0)
        let difference = abs(maps[0..<1] - maps[1..<2]).max().item(Float.self)
        XCTAssertGreaterThan(difference, 1e-3)
        let output = model(x).asArray(Float.self)
        let alone = model(x[0..<1]).asArray(Float.self)
        XCTAssertTrue(output.allSatisfy(\.isFinite))
        XCTAssertLessThan(zip(output.prefix(384), alone).map { abs($0 - $1) }.max() ?? 1, 1e-5)
        for row in 0..<2 {
            XCTAssertEqual(output[(row*384)..<((row+1)*384)].reduce(Float(0)) { $0+$1*$1 }, 1, accuracy: 1e-4)
        }
    }

    func test_graphGradientGroupsAndAbsentEdgesOnDevice() throws {
        try requireDevice()
        for arm in [SNNArm.connectome, .shuffled] {
            let model = try model(arm), wrapper = SignLanguageModuleWrapper(model: model)
            let gradient = RecurrentTrainingStep.gradient(model: wrapper, config: config())
            let before = Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened().map { ($0.0,$0.1.asArray(Float.self)) })
            let (values, grads) = gradient(wrapper,[inputs(batch: 2),targets()])
            MLX.eval(values,grads)
            XCTAssertTrue(values[0].item(Float.self).isFinite)
            for (_,g) in grads.flattened() { XCTAssertTrue(g.asArray(Float.self).allSatisfy(\.isFinite)) }
            let optimizer = Adam(learningRate: 1e-3)
            optimizer.update(model: wrapper, gradients: grads); MLX.eval(wrapper,optimizer)
            let changed = wrapper.parameters().flattened().filter { key,value in value.asArray(Float.self) != before[key] }.map(\.0)
            for module in ["trainableLayers.0", "trainableLayers.1", "trainableLayers.2", "trainableLayers.3"] {
                XCTAssertTrue(changed.contains { $0.hasPrefix(module) }, "No update in \(module): \(changed)")
            }
            let matrix = model.recurrentMatrix().asArray(Float.self)
            let present = Set(model.graph.edges(arm).map { $0[0]*model.graph.count+$0[1] })
            XCTAssertTrue(matrix.indices.filter { !present.contains($0) }.allSatisfy { matrix[$0] == 0 })
        }
    }

    func test_checkpointRoundTripAndToyLearningAllArmsOnDevice() throws {
        try requireDevice()
        let folder = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: folder) }
        for arm in SNNArm.allCases {
            let model = try model(arm), wrapper = SignLanguageModuleWrapper(model: model)
            let parameterCount = wrapper.trainableParameters().flattened().reduce(0) { $0 + $1.1.size }
            XCTAssertEqual(parameterCount, arm == .conventional ? 376234 : 72098)
            print("Visual SNN \(arm.rawValue): \(parameterCount) trainable parameters")
            let optimizer = Adam(learningRate: 1e-3)
            let gradient = RecurrentTrainingStep.gradient(model: wrapper, config: config())
            let x = inputs(batch: 2), y = targets()
            let initial = LossFunctions.cosineSimilarityLoss(predictions: wrapper(x), targets: y).item(Float.self)
            for _ in 0..<32 {
                let (values,g) = gradient(wrapper,[x,y]); optimizer.update(model: wrapper,gradients: g)
                MLX.eval(wrapper,optimizer,values)
            }
            let final = LossFunctions.cosineSimilarityLoss(predictions: wrapper(x), targets: y).item(Float.self)
            XCTAssertLessThan(final, initial - 0.1, "\(arm) did not learn the toy mapping")
            let expected = wrapper(x).asArray(Float.self)
            let weights = folder.appendingPathComponent("best.safetensors")
            try save(arrays: Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened()),url: weights)
            let metadata = folder.appendingPathComponent("best_metadata.json")
            try writeMetadata(metadata,digest: CheckpointCompatibility.fingerprint(weights),arm: arm)
            let loaded = try VisualSNNCheckpointStore.load(metadataURL: metadata).0
            XCTAssertLessThan(zip(expected,loaded(x).asArray(Float.self)).map { abs($0-$1) }.max() ?? 1,1e-6)
        }
    }

    func test_productionSizeRepeatedUpdatesRemainFiniteOnDevice() throws {
        try requireDevice()
        let baseline = Memory.activeMemory, previousCache = Memory.cacheLimit
        Memory.cacheLimit = min(previousCache,32*1024*1024)
        defer { Memory.cacheLimit = previousCache }
        for arm in [SNNArm.connectome,.shuffled] {
            try autoreleasepool {
                Memory.peakMemory = 0
                let initialThermal = ProcessInfo.processInfo.thermalState.rawValue
                let wrapper = SignLanguageModuleWrapper(model: try model(arm)), optimizer = Adam(learningRate: 1e-4)
                let gradient = RecurrentTrainingStep.gradient(model: wrapper,config: config())
                let x = inputs(batch: 8), y = tiled(targets(),repetitions: [4,1])
                let started = Date.timeIntervalSinceReferenceDate
                for _ in 0..<256 {
                    let (v,g) = gradient(wrapper,[x,y]);optimizer.update(model: wrapper,gradients:g);MLX.eval(wrapper,optimizer,v)
                    XCTAssertTrue(v[0].item(Float.self).isFinite)
                }
                let elapsed = Date.timeIntervalSinceReferenceDate - started
                print("Visual SNN \(arm.rawValue): 256 updates, batch 8, 60 frames; \(elapsed) seconds; \(elapsed/256) seconds/update; active \(Memory.activeMemory) bytes; MLX peak \(Memory.peakMemory) bytes; thermal \(initialThermal)->\(ProcessInfo.processInfo.thermalState.rawValue)")
                XCTAssertLessThan(Memory.activeMemory-baseline,512*1024*1024)
                XCTAssertLessThan(Memory.peakMemory,512*1024*1024)
            }
        }
    }

    func test_sharedTrainerPauseCheckpointResumeAndTestWorkflowOnDevice() async throws {
        try requireDevice()
        let stateURL = FileManager.default.documentsDirectory.appendingPathComponent("TrainingState.json")
        let stateBackup = try? Data(contentsOf: stateURL)
        defer {
            if let stateBackup { try? stateBackup.write(to: stateURL, options: .atomic) }
            else { try? FileManager.default.removeItem(at: stateURL) }
        }
        let container = try ModelContainer(for: VideoSample.self, FeatureSet.self, SignLanguageTranslate.Label.self, TrainingRun.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let name = "VisualSNNFixture-" + UUID().uuidString
        let directory = FileManager.default.datasetsDirectory.appendingPathComponent("Features/" + name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var labels: [SignLanguageTranslate.Label] = []
        for word in 0..<2 {
            let label = SignLanguageTranslate.Label(name: word == 0 ? "A" : "B", type: .word)
            var embedding = [Float](repeating: 0, count: 384); embedding[word] = 1
            label.embedding = embedding; context.insert(label); labels.append(label)
        }
        for (i, split) in ["train","train","validation","validation","test","test"].enumerated() {
            let point = UnifiedKeypoint(id: "hand", x: Float(i % 2) * 0.4 + 0.2, y: 0.4, z: nil, confidence: 1)
            let frames = [FrameFeatures(timestamp: 0, body: [point], leftHand: nil, rightHand: nil, sourceModel: "fixture")]
            let relative = "Features/" + name + "/" + String(i) + ".json"
            try JSONEncoder().encode(frames).write(to: FileManager.default.datasetsDirectory.appendingPathComponent(relative))
            let sample = VideoSample(localPath: name + "/" + String(i) + ".mov", datasetName: name)
            sample.split = split; sample.labels = [labels[i % 2]]; context.insert(sample)
            let feature = FeatureSet(modelName: "AppleVision", filePath: relative, frameCount: 1)
            feature.videoSample = sample; context.insert(feature); sample.featureSets = [feature]
        }
        try context.save()
        var training = config(); training.epochs = 50; training.learningRate = 1e-4; training.augmentData = false; training.enableTemporalAugmentation = false; training.warmupEpochs = 0
        let manager = TrainingSessionManager(config: training, notificationCenter: NotificationCenter(),
            thermalProtection: TrainingThermalProtection(notificationCenter: NotificationCenter(), thermalState: { .nominal }))
        manager.earlyStoppingEnabled = false
        await manager.prepare()
        manager.startTraining(datasetPath: directory, modelContext: context, targetDatasetName: name)
        let source = try XCTUnwrap(manager.currentRunCheckpointDirectory)
        var created = [source]
        defer { for folder in created { try? FileManager.default.removeItem(at: folder) } }
        let runID = manager.currentRunId
        manager.pauseTraining(); XCTAssertTrue(manager.isManuallyPaused)
        manager.resumeTraining(); XCTAssertEqual(manager.currentRunId, runID)
        try await waitForFixture(manager)
        XCTAssertEqual(manager.state, .completed, manager.logs.joined(separator: "\n"))
        let sourceWeights = source.appendingPathComponent("best.safetensors")
        let sourceDigest = try CheckpointCompatibility.fingerprint(sourceWeights)
        let selectedSource = try XCTUnwrap(TrainingResumeBundle.latest(in: source))
        let loaded = try VisualSNNCheckpointStore.load(metadataURL: selectedSource)
        let sourceState = try XCTUnwrap(TrainingResumeBundle.preview(at: selectedSource, in: source))
        XCTAssertEqual(manager.currentEpoch, 50)
        XCTAssertTrue((1...50).contains(loaded.1.epoch))
        let engine = InferenceEngine()
        let tester = ModelTestingViewModel(inferenceEngine: engine, modelsDirectory: source, datasetName: name)
        await tester.fetchCheckpoints(); XCTAssertTrue(tester.isReady, tester.errorMessage)
        XCTAssertEqual(tester.selectedCheckpoint?.url.lastPathComponent, "best_metadata.json", "Testing keeps best-validation weights as its default")
        await tester.startEvaluation(modelContext: context)
        XCTAssertEqual(tester.testReport?.rows.count, 2, tester.errorMessage)
        XCTAssertEqual(tester.testReport?.skipped, 0)
        XCTAssertNotNil(tester.testReport?.comparisonIdentity)
        let fullCheckpoint = try XCTUnwrap(tester.availableCheckpoints.first { TrainingResumeBundle.isFullState($0.url) })
        await tester.loadCheckpoint(fullCheckpoint)
        XCTAssertTrue(tester.isReady, tester.errorMessage)
        await tester.startEvaluation(modelContext: context)
        XCTAssertEqual(tester.testReport?.rows.count, 2, tester.errorMessage)
        XCTAssertNotNil(tester.testReport?.comparisonIdentity, "Full-state snapshots preserve comparison provenance for Test")
        let run = try XCTUnwrap(context.fetch(FetchDescriptor<TrainingRun>()).first)
        let sourceTree = try treeHashes(source)
        let sourceConfig = run.configData
        let sourceFiles = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        let sourceHashes = try sourceFiles.map { try CheckpointCompatibility.fingerprint($0) }
        try await manager.resumeFromRun(run, modelContext: context, targetDatasetName: name, additionalEpochs: 10,
            learningRateOverride: 5e-5, plateauRelativeThresholdOverride: 0.01)
        XCTAssertEqual(manager.config.learningRate, 5e-5)
        XCTAssertEqual(manager.currentLearningRate, 5e-5)
        XCTAssertEqual(manager.restoredOptimizerSteps, sourceState.optimizer.steps)
        let childID = try XCTUnwrap(manager.currentRunId)
        created.append(try XCTUnwrap(manager.currentRunCheckpointDirectory))
        try await waitForFixture(manager)
        XCTAssertEqual(manager.state, .completed, manager.logs.joined(separator: "\n"))
        XCTAssertEqual(manager.currentEpoch, loaded.1.epoch + 10)
        XCTAssertEqual(manager.config.epochs, loaded.1.epoch + 10)
        XCTAssertNotEqual(childID, run.id)
        XCTAssertEqual(Set(manager.metrics.map(\.epoch)), Set((loaded.1.epoch + 1)...(loaded.1.epoch + 10)))
        XCTAssertEqual(run.configData, sourceConfig)
        XCTAssertEqual(run.config?.epochs, 50)
        XCTAssertEqual(run.config?.learningRate, 1e-4)
        XCTAssertEqual(manager.metrics.first?.learningRate, 5e-5, "The actual Adam LR must match the override")
        XCTAssertTrue(manager.metrics.allSatisfy { ($0.learningRate ?? 0) > 0 && ($0.learningRate ?? 1) <= 5e-5 })
        let child = try XCTUnwrap(context.fetch(FetchDescriptor<TrainingRun>()).first { $0.id == childID })
        XCTAssertEqual(child.config?.learningRate, 5e-5)
        XCTAssertEqual(child.config?.plateauRelativeThreshold, 0.01)
        XCTAssertEqual(try sourceFiles.map { try CheckpointCompatibility.fingerprint($0) }, sourceHashes)
        XCTAssertEqual(try CheckpointCompatibility.fingerprint(sourceWeights), sourceDigest)

        // The next continuation must advance to the completed child, not repeat the parent.
        let nextSource = try XCTUnwrap(manager.lastCompletedRun)
        XCTAssertEqual(nextSource.id, childID)
        let childDirectory = manager.getRunCheckpointDirectory(runName: nextSource.name)
        let childURL = try XCTUnwrap(TrainingResumeBundle.latest(in: childDirectory))
        let childMetadata = try VisualSNNCheckpointStore.readMetadata(at: childURL)
        let childState = try XCTUnwrap(TrainingResumeBundle.preview(at: childURL, in: childDirectory))
        let childTree = try treeHashes(childDirectory)
        XCTAssertGreaterThan(childState.optimizer.steps, sourceState.optimizer.steps)
        XCTAssertGreaterThan(childMetadata.epoch, loaded.1.epoch)
        let childFiles = try FileManager.default.contentsOfDirectory(at: childDirectory, includingPropertiesForKeys: [.isRegularFileKey])
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        let childHashes = try childFiles.map { try CheckpointCompatibility.fingerprint($0) }
        let childConfig = nextSource.configData
        try await manager.resumeFromRun(nextSource, modelContext: context, targetDatasetName: name, additionalEpochs: 10)
        XCTAssertEqual(manager.restoredOptimizerSteps, childState.optimizer.steps)
        XCTAssertEqual(manager.currentLearningRate, childState.optimizer.learningRate)
        let grandchildID = try XCTUnwrap(manager.currentRunId)
        created.append(try XCTUnwrap(manager.currentRunCheckpointDirectory))
        XCTAssertEqual(manager.config.epochs, childMetadata.epoch + 10)
        XCTAssertTrue(manager.logs.contains { $0.contains("Verified checkpoint at epoch \(childMetadata.epoch);") })
        XCTAssertEqual(manager.config.learningRate, 5e-5, "The child's configured LR follows the chain")
        try await waitForFixture(manager)
        XCTAssertEqual(manager.state, .completed, manager.logs.joined(separator: "\n"))
        XCTAssertEqual(manager.lastCompletedRun?.id, grandchildID)
        XCTAssertEqual(Set(manager.metrics.map(\.epoch)), Set((childMetadata.epoch + 1)...(childMetadata.epoch + 10)))
        XCTAssertEqual(manager.logs.filter { $0.contains("Manual resume from run:") }.count, 1)
        XCTAssertTrue(manager.logs.contains { $0.contains("Manual resume from run: \(nextSource.name)") })
        XCTAssertFalse(manager.logs.contains { $0.contains("Manual resume from run: \(run.name)") })
        XCTAssertEqual(nextSource.configData, childConfig)
        XCTAssertEqual(try childFiles.map { try CheckpointCompatibility.fingerprint($0) }, childHashes)
        XCTAssertEqual(run.configData, sourceConfig)
        XCTAssertEqual(try sourceFiles.map { try CheckpointCompatibility.fingerprint($0) }, sourceHashes)
        XCTAssertEqual(try treeHashes(source), sourceTree)
        XCTAssertEqual(try treeHashes(childDirectory), childTree)
        XCTAssertTrue(manager.logs.contains { $0.contains("Restored Adam moments at update") })
    }

    private func treeHashes(_ root: URL) throws -> [String: String] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        var hashes: [String: String] = [:]
        for case let url as URL in enumerator where (try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            hashes[String(url.path.dropFirst(root.path.count))] = try CheckpointCompatibility.fingerprint(url)
        }
        return hashes
    }

    private func waitForFixture(_ manager: TrainingSessionManager) async throws {
        let limit = Date().addingTimeInterval(45)
        while manager.hasLiveWorker && Date() < limit { try await Task.sleep(for: .milliseconds(20)) }
        if manager.hasLiveWorker { manager.stopTraining() }
        XCTAssertFalse(manager.hasLiveWorker, "Synthetic shared trainer timed out")
    }

    func test_diagramAggregatesEveryCellAndDirectedPairWithoutInventedWiring() throws {
        let graph = try VisualSNNGraph.bundled()
        for arm in [SNNArm.connectome, .shuffled] {
            let diagram = VisualSNNDiagram(graph: graph, arm: arm)
            XCTAssertEqual(diagram.populations.count, Set(graph.nodes.map(\.type)).count)
            XCTAssertEqual(diagram.populations.reduce(0) { $0 + $1.count }, graph.count)
            XCTAssertEqual(diagram.populations.filter { $0.role == .input }.reduce(0) { $0 + $1.count }, graph.inputIndices.count)
            XCTAssertEqual(diagram.populations.filter { $0.role == .output }.reduce(0) { $0 + $1.count }, graph.outputIndices.count)
            XCTAssertEqual(diagram.connections.reduce(0) { $0 + $1.pairs }, graph.edges(arm).count)
            XCTAssertEqual(diagram.connections.reduce(0) { $0 + ($1.sourceSynapses ?? 0) }, graph.edges(arm).reduce(0) { $0 + $1[2] })
            for population in diagram.populations {
                let incoming = graph.edges(arm).filter { graph.nodes[$0[1]].type == population.id }.count
                let outgoing = graph.edges(arm).filter { graph.nodes[$0[0]].type == population.id }.count
                XCTAssertEqual(diagram.incoming(population.id), incoming)
                XCTAssertEqual(diagram.outgoing(population.id), outgoing)
                let point = diagram.position(population)
                XCTAssertTrue((0...1).contains(point.x) && (0...1).contains(point.y))
            }
            let signatures = diagram.populations.map { "\(diagram.position($0).x),\(diagram.position($0).y)" }
            XCTAssertEqual(Set(signatures).count, diagram.populations.count)
        }
        let original = VisualSNNDiagram(graph: graph, arm: .connectome)
        let control = VisualSNNDiagram(graph: graph, arm: .shuffled)
        XCTAssertNotEqual(original.connections.map(\.pairs), control.connections.map(\.pairs))
    }

    func test_denseDiagramShowsFullControlInsteadOfClaimingFlyEdges() throws {
        let graph = try VisualSNNGraph.bundled()
        let dense = VisualSNNDiagram(graph: graph, arm: .conventional)
        XCTAssertEqual(dense.pairCount, graph.count * graph.count)
        XCTAssertEqual(dense.connections.reduce(0) { $0 + $1.pairs }, dense.pairCount)
        XCTAssertTrue(dense.connections.allSatisfy { $0.sourceSynapses == nil })
        XCTAssertEqual(dense.parameterCount, 376234)
        XCTAssertEqual(VisualSNNDiagram(graph: graph, arm: .connectome).parameterCount, 72098)
        XCTAssertNotEqual(dense.pairCount, graph.connectome.count)
    }

    func test_historyDiagramUsesVerifiedCheckpointArmAndRejectsIncompatibleMetadata() throws {
        let graph = try VisualSNNGraph.bundled()
        let recorded = try VisualSNNDiagram.recorded(graph: graph, specification: specification(.shuffled))
        XCTAssertEqual(recorded.arm, .shuffled)
        var corrupt = specification()
        corrupt.visualSNNConfig?.graphArtifactSHA256 = "different"
        XCTAssertThrowsError(try VisualSNNDiagram.recorded(graph: graph, specification: corrupt))
        let wrongFamily = CheckpointModelSpecification(config: nil, classNames: ["A", "B"], family: "transformer", visualSNNConfig: VisualSNNConfig())
        XCTAssertThrowsError(try VisualSNNDiagram.recorded(graph: graph, specification: wrongFamily))
    }

    func test_continuationPreviewReadsTheCheckpointEpochWithoutLoadingWeights() async throws {
        let manager = TrainingSessionManager(config: .default)
        var training = config(); training.epochs = 50
        let run = TrainingRun(name: "resume-preview-\(UUID())", config: training, status: "Completed")
        let folder = manager.getRunCheckpointDirectory(runName: run.name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeMetadata(folder.appendingPathComponent("best_metadata.json"), digest: String(repeating: "0", count: 64), epoch: 49)
        let checkpointEpoch = try await manager.savedCheckpointEpoch(for: run)
        let summary = try await manager.savedCheckpointSummary(for: run)
        XCTAssertEqual(checkpointEpoch, 49)
        XCTAssertEqual(summary.epoch, 49)
        XCTAssertEqual(summary.loss, 0.5)
        XCTAssertEqual(try TrainingContinuationBudget(checkpointEpoch: checkpointEpoch, additionalEpochs: 10).lastEpoch, 59)
        XCTAssertEqual(run.config?.epochs, 50)
        XCTAssertNil(manager.currentRunId)
        XCTAssertFalse(manager.hasLiveWorker)
        XCTAssertEqual(manager.state, .idle)
    }

    func test_continuationControlsRenderTheExtraBudgetAtCompactAndWideWidths() throws {
        #if targetEnvironment(simulator)
        for full in [false, true] { for override in [false, true] { for width in [360.0, 760.0] {
            let content = SavedRunContinuationControls(additionalEpochs: .constant(10), checkpointEpoch: 60,
                overrideLearningRate: .constant(override), learningRate: .constant(5e-5), savedLearningRate: 1e-4,
                sourceRunName: "Completed child (preview fixture)", checkpointLoss: 1.4931,
                fullTrainingState: full, savedEffectiveLearningRate: full ? 3e-5 : nil)
                .padding(Spacing.lg).frame(width: width).background(Palette.ground).preferredColorScheme(.dark)
            let renderer = ImageRenderer(content: content); renderer.scale = 1
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width, accuracy: 1)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("slt-full-state-layout-\(full)-\(override)-\(Int(width)).png")
            try XCTUnwrap(image.pngData()).write(to: url)
            print("Continuation layout image: \(url.path)")
        } } }
        #else
        throw XCTSkip("Continuation layout images are generated on Simulator.")
        #endif
    }

    func test_architectureRendersAtNarrowAndPortraitWidthsOnSimulator() throws {
        #if targetEnvironment(simulator)
        let graph = try VisualSNNGraph.bundled()
        for arm in SNNArm.allCases { for width in [360.0, 760.0] {
            var training = config(); training.visualSNNArm = arm.rawValue
            training.lossFunction = arm == .shuffled ? .cosine : .contrastive
            let content = VisualSNNArchitectureView(arm: arm.rawValue, training: training, previewGraph: graph).frame(width: width)
                .preferredColorScheme(.dark)
            let renderer = ImageRenderer(content: content); renderer.scale = 1
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size.width, width, accuracy: 1)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("slt-visual-model-\(arm.rawValue)-\(Int(width)).png")
            try XCTUnwrap(image.pngData()).write(to: url)
            print("Visual SNN layout image: \(url.path)")
        } }
        #else
        throw XCTSkip("Layout images are generated in the isolated Simulator app.")
        #endif
    }

    func test_testReportMetricsAndRankingRequireMatchingActualInputs() throws {
        let row = ModelTestReport.Row(sampleID: "a", expected: "A", predicted: "A", top5: ["A","B"], inputSHA256: "input")
        func report(_ rows: [ModelTestReport.Row], identity: String? = "split") -> ModelTestReport {
            ModelTestReport(version: 1, family: "visual-snn-v1", modelDescription: "test", arm: "connectome", checkpointSHA256: "checkpoint",
                comparisonIdentity: identity, vocabulary: ["A","B"], vocabularySHA256: "targets", rows: rows,
                total: 2, skipped: 2 - rows.count, epoch: 1, meanPreprocessingSeconds: 0,
                warmedMeanForwardSeconds: nil, thermal: "nominal", createdAt: Date())
        }
        let original = report([row])
        XCTAssertEqual(original.top1, 100)
        XCTAssertEqual(original.top5, 100)
        XCTAssertEqual(original.macroF1, 50) // absent candidate B contributes zero
        XCTAssertTrue(original.permitsRanking(with: original))
        let changed = ModelTestReport.Row(sampleID: "a", expected: "A", predicted: "B", top5: ["B","A"], inputSHA256: "changed")
        XCTAssertFalse(original.permitsRanking(with: report([changed])))
        XCTAssertFalse(original.permitsRanking(with: report([row], identity: nil)))
        XCTAssertFalse(original.permitsRanking(with: report([])))
    }

    private func requireDevice() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("MLX GPU execution is validated on the physical iPad, not Simulator.")
        #endif
    }
    private func model(_ arm: SNNArm) throws -> VisualSNNModel { try VisualSNNModel(config: VisualSNNConfig(arm:arm),graph:VisualSNNGraph.bundled()) }
    private func config() -> TrainingConfig {
        var c = TrainingConfig.default;c.family = .visualSNN;c.batchSize = 2;c.lossFunction = .cosine;c.augmentData = false;c.enableTemporalAugmentation = false
        return c
    }
    private func specification(_ arm: SNNArm = .connectome) -> CheckpointModelSpecification {
        var s = CheckpointModelSpecification(config:nil,classNames:["A","B"],family:"visual-snn-v1",visualSNNConfig:VisualSNNConfig(arm:arm))
        s.targetContract = TrainingEvaluationPolicy.targetContract;s.evaluationContract = TrainingEvaluationPolicy.evaluationContract
        return s
    }
    private func writeMetadata(_ url: URL,digest: String,arm: SNNArm = .connectome, epoch: Int = 1) throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(specification(arm)))
        try JSONSerialization.data(withJSONObject:["epoch":epoch,"value":Float(0.5),"weightsSHA256":digest,"specification":object]).write(to:url)
    }
    private func temporaryDirectory() throws -> URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true);return url
    }
    private func targets() -> MLXArray {
        var values=[Float](repeating:0,count:768);values[0]=1;values[384+1]=1
        return MLXArray(values,[2,384])
    }
    private func inputs(batch: Int) -> MLXArray {
        var values=[Float](repeating:0,count:batch*60*180)
        for b in 0..<batch { for t in 0..<60 { for p in 0..<60 {
            let i=(b*60+t)*180+p*3
            values[i]=Float(b%2)*0.4-0.2+0.15*sin(Float(t)*0.12+Float(p)*0.1)
            values[i+1]=Float(p%10)*0.05-0.25
            values[i+2]=1
        } } }
        return MLXArray(values,[batch,60,180])
    }
}
