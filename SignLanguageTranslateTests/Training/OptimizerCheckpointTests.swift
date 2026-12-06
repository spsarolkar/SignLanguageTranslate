import XCTest
import SwiftData
import MLX
import MLXNN
import MLXOptimizers
@testable import SignLanguageTranslate

private actor SavedRateProbe {
    var rates: [Float] = []
    func apply(_ rate: Float) { rates.append(rate) }
    func values() -> [Float] { rates }
}

@MainActor
final class OptimizerCheckpointTests: XCTestCase {
    private func configuration() -> TrainingConfig {
        var c = TrainingConfig.default; c.learningRate = 1e-4; c.patienceLR = 3
        c.hiddenDim = 8; c.numLayers = 1; c.numHeads = 2; c.dropout = 0; c.warmupEpochs = 0
        return c
    }
    private func metric(_ epoch: Int, _ loss: Float) -> EpochMetrics {
        EpochMetrics(epoch: epoch, trainLoss: loss, valLoss: loss, epochDuration: 0)
    }
    private func controls(_ config: TrainingConfig, best: Float = 1) async throws -> TrainingControlState {
        let scheduler = LRSchedulerCallback(patience: config.patienceLR, relativeThreshold: config.plateauRelativeThreshold) { _ in }
        let run = TrainingRun(config: config)
        await scheduler.onTrainBegin(run: run)
        _ = await scheduler.onEpochEnd(epoch: 1, metrics: metric(1, best), run: run)
        return TrainingControlState(scheduler: .reduceOnPlateau, plateau: try scheduler.snapshot(), cosine: nil,
            earlyStopping: nil, bestCheckpoint: .init(best: best, bestEpoch: 1))
    }

    func test_plateauResumeKeepsBestAndPatienceAcrossTrainBegin() async throws {
        let config = configuration(), run = TrainingRun(config: configuration()), a = SavedRateProbe(), b = SavedRateProbe()
        let original = LRSchedulerCallback(factor: 0.5, patience: 3) { await a.apply($0) }
        await original.onTrainBegin(run: run)
        for epoch in 1...3 { _ = await original.onEpochEnd(epoch: epoch, metrics: metric(epoch, 1), run: run) }
        let encoded = try JSONEncoder().encode(original.snapshot())
        let resumed = LRSchedulerCallback(factor: 0.5, patience: config.patienceLR) { await b.apply($0) }
        try resumed.restore(JSONDecoder().decode(LRSchedulerCallback.State.self, from: encoded))
        await resumed.onTrainBegin(run: run)
        for epoch in 4...8 {
            _ = await original.onEpochEnd(epoch: epoch, metrics: metric(epoch, 1), run: run)
            _ = await resumed.onEpochEnd(epoch: epoch, metrics: metric(epoch, 1), run: run)
        }
        let ar = await a.values(), br = await b.values()
        XCTAssertEqual(ar, br); XCTAssertEqual(ar.first, 5e-5)
        XCTAssertEqual(try original.snapshot(), try resumed.snapshot())
    }

    func test_plateauCooldownSurvivesDiskRoundTrip() async throws {
        let run = TrainingRun(config: configuration())
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 1, cooldown: 3) { _ in }
        await scheduler.onTrainBegin(run: run)
        for e in 1...2 { _ = await scheduler.onEpochEnd(epoch: e, metrics: metric(e, 1), run: run) }
        let saved = try scheduler.snapshot(); XCTAssertEqual(saved.cooldownRemaining, 3)
        let resumed = LRSchedulerCallback(factor: 0.5, patience: 1, cooldown: 3) { _ in }
        try resumed.restore(JSONDecoder().decode(LRSchedulerCallback.State.self, from: JSONEncoder().encode(saved)))
        await resumed.onTrainBegin(run: run)
        _ = await resumed.onEpochEnd(epoch: 3, metrics: metric(3, 0.8), run: run)
        let after = try resumed.snapshot(); XCTAssertEqual(after.cooldownRemaining, 2); XCTAssertEqual(after.best, 0.8)
    }

    func test_cosineResumePreservesPositionAndOriginalHorizonWithoutRewarmup() async throws {
        let run = TrainingRun(config: configuration()), a = SavedRateProbe(), b = SavedRateProbe()
        let original = CosineLRScheduler(baseLR: 1e-4, totalEpochs: 10, warmupEpochs: 2, updateLR: { await a.apply($0) })
        await original.onTrainBegin(run: run)
        for e in 1...5 { _ = await original.onEpochEnd(epoch: e, metrics: metric(e, 1), run: run) }
        let saved = original.snapshot()
        let resumed = CosineLRScheduler(baseLR: 0.01, totalEpochs: 20, warmupEpochs: 10, updateLR: { await b.apply($0) })
        try resumed.restore(JSONDecoder().decode(CosineLRScheduler.State.self, from: JSONEncoder().encode(saved)))
        await resumed.onTrainBegin(run: run)
        var expected: [Float] = [saved.learningRate]
        for e in 6...13 {
            _ = await original.onEpochEnd(epoch: e, metrics: metric(e, 1), run: run)
            _ = await resumed.onEpochEnd(epoch: e, metrics: metric(e, 1), run: run)
            expected.append(original.snapshot().learningRate)
        }
        let actual = await b.values()
        XCTAssertEqual(actual, expected); XCTAssertEqual(resumed.snapshot().duration, 10)
        XCTAssertEqual(resumed.snapshot().learningRate, 1e-6)
    }

    func test_explicitTuningRetainsBestButResetsPlateauWaitAndCooldown() async throws {
        var config = configuration(); var saved = try await controls(config)
        saved.plateau?.wait = 2
        config.plateauRelativeThreshold = 0.02
        let tuned = saved.retuned(config: config, rate: 5e-5, epoch: 8, additionalEpochs: 10)
        XCTAssertEqual(tuned.plateau?.best, saved.plateau?.best)
        XCTAssertEqual(tuned.plateau?.wait, 0); XCTAssertEqual(tuned.plateau?.cooldownRemaining, 0)
        XCTAssertEqual(tuned.plateau?.learningRate, 5e-5); XCTAssertEqual(tuned.plateau?.relativeThreshold, 0.02)
        try tuned.validate(config: config, epoch: 8, learningRate: 5e-5)
        let unchanged = saved.retuned(config: configuration(), rate: nil, epoch: 8, additionalEpochs: 10)
        XCTAssertEqual(unchanged, saved)
    }

    func test_cosineExplicitRateOverrideStartsNewSegmentWithoutWarmup() throws {
        var config = configuration(); config.scheduler = .cosineDecay
        let saved = TrainingControlState(scheduler: .cosineDecay, plateau: nil,
            cosine: .init(baseLR: 1e-4, minLR: 1e-6, duration: 50, warmupEpochs: 2,
                phaseStartEpoch: 0, lastCompletedEpoch: 50, learningRate: 1e-6),
            earlyStopping: nil, bestCheckpoint: .init(best: 1, bestEpoch: 49))
        let tuned = saved.retuned(config: config, rate: 5e-5, epoch: 50, additionalEpochs: 10)
        XCTAssertEqual(tuned.cosine?.phaseStartEpoch, 50); XCTAssertEqual(tuned.cosine?.duration, 10)
        XCTAssertEqual(tuned.cosine?.warmupEpochs, 0); XCTAssertEqual(tuned.cosine?.learningRate, 5e-5)
        try tuned.validate(config: config, epoch: 50, learningRate: 5e-5)
    }

    func test_earlyStoppingCountersAreNotResetByResumeBegin() async throws {
        let run = TrainingRun(config: configuration()), scheduler = EarlyStoppingCallback(patience: 3)
        await scheduler.onTrainBegin(run: run)
        for e in 1...3 { _ = await scheduler.onEpochEnd(epoch: e, metrics: metric(e, 1), run: run) }
        let resumed = EarlyStoppingCallback(patience: 3)
        try resumed.restore(JSONDecoder().decode(EarlyStoppingCallback.State.self, from: JSONEncoder().encode(scheduler.snapshot())))
        await resumed.onTrainBegin(run: run)
        let result = await resumed.onEpochEnd(epoch: 4, metrics: metric(4, 1), run: run)
        guard case .stopTraining = result else { return XCTFail("Saved early-stop patience must be retained") }
    }

    func test_invalidSchedulerAndOptimizerSettingsAreRejected() async throws {
        var control = try await controls(configuration())
        control.plateau?.wait = -1
        XCTAssertThrowsError(try control.validate(config: configuration(), epoch: 1, learningRate: 1e-4))
        for rate: Float in [0, -1, .nan, .infinity] {
            XCTAssertThrowsError(try CheckpointableAdam.Settings(learningRate: rate).validate())
        }
        XCTAssertThrowsError(try CheckpointableAdam.Settings(learningRate: 1e-4, steps: -1).validate())
    }

    func test_legacySelectionDoesNotFabricateOptimizerState() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let best = root.appendingPathComponent("best_metadata.json")
        try Data("{}".utf8).write(to: best)
        XCTAssertNil(try TrainingResumeBundle.latest(in: root))
        XCTAssertNil(try TrainingResumeBundle.preview(at: best, in: root))
        let selected = try await ModelPersistence(modelsDirectory: root).continuationCheckpointURL()
        XCTAssertEqual(selected, best)
    }

    func test_corruptPointerCannotSilentlyFallBackToLegacyWeights() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        try Data("{}".utf8).write(to: root.appendingPathComponent("best_metadata.json"))
        let state = root.appendingPathComponent(TrainingResumeBundle.directoryName)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        for generation in ["../other", "not-a-uuid"] {
            try JSONSerialization.data(withJSONObject: ["version":1,"generation":generation,"stateSHA256":"bad"]).write(to: state.appendingPathComponent("latest.json"))
            do { _ = try await ModelPersistence(modelsDirectory: root).continuationCheckpointURL(); XCTFail("Corrupt full state was downgraded") }
            catch { }
        }
    }

    func test_checkpointableAdamMatchesPinnedAdamOnDevice() throws {
        try deviceOnly()
        let a = Linear(3, 2), b = Linear(3, 2)
        b.update(parameters: a.parameters())
        let reference = Adam(learningRate: 1e-4), resumable = CheckpointableAdam(learningRate: 1e-4)
        for step in 1...20 {
            reference.update(model: a, gradients: gradients(a, step: step))
            resumable.update(model: b, gradients: gradients(b, step: step))
            MLX.eval(a, b, reference, resumable)
            compare(a.parameters(), b.parameters())
        }
        XCTAssertEqual(resumable.steps, 20)
    }

    func test_splitOptimizerRunMatchesUninterruptedUpdatesOnDevice() throws {
        try deviceOnly()
        let a = Linear(3, 2), b = Linear(3, 2); b.update(parameters: a.parameters())
        let reference = CheckpointableAdam(learningRate: 1e-4), prefix = CheckpointableAdam(learningRate: 1e-4)
        for step in 1...5 {
            reference.update(model: a, gradients: gradients(a, step: step))
            prefix.update(model: b, gradients: gradients(b, step: step))
        }
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("moments.safetensors")
        try MLX.save(arrays: prefix.tensors(), url: url)
        let restoredModel = Linear(3, 2); restoredModel.update(parameters: b.parameters())
        let resumed = try CheckpointableAdam.restore(settings: JSONDecoder().decode(CheckpointableAdam.Settings.self,
            from: JSONEncoder().encode(prefix.settings)), tensors: loadArrays(url: url), model: restoredModel)
        for step in 6...15 {
            reference.update(model: a, gradients: gradients(a, step: step))
            resumed.update(model: restoredModel, gradients: gradients(restoredModel, step: step))
            MLX.eval(a, restoredModel, reference, resumed)
            compare(a.parameters(), restoredModel.parameters())
        }
        XCTAssertEqual(resumed.steps, reference.steps)
        let actual = resumed.tensors(), expected = reference.tensors()
        XCTAssertEqual(Set(actual.keys), Set(expected.keys))
        for key in expected.keys { XCTAssertEqual(actual[key]?.asArray(Float.self), expected[key]?.asArray(Float.self)) }
        var bad = actual; bad.removeValue(forKey: try XCTUnwrap(bad.keys.first))
        XCTAssertThrowsError(try CheckpointableAdam.restore(settings: resumed.settings, tensors: bad, model: restoredModel))
        var wrongShape = actual; wrongShape[try XCTUnwrap(actual.keys.first)] = MLXArray(Float(0))
        XCTAssertThrowsError(try CheckpointableAdam.restore(settings: resumed.settings, tensors: wrongShape, model: restoredModel))
    }

    func test_bundleAtomicCommitAndModelOptimizerRoundTripOnDevice() async throws {
        try deviceOnly()
        let config = configuration(), root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let modelConfig = try CheckpointCompatibility.effectiveConfig(training: config, numClasses: 0)
        let model = SignLanguageModuleWrapper(model: SignLanguageModel(config: modelConfig))
        let optimizer = CheckpointableAdam(learningRate: config.learningRate)
        let spec = CheckpointModelSpecification(config: modelConfig, classNames: [])
        try JSONEncoder().encode(spec).write(to: root.appendingPathComponent("model-specification.json"))
        try JSONEncoder().encode(modelConfig).write(to: root.appendingPathComponent("config.json"))
        optimizer.update(model: model, gradients: gradients(model, step: 1)); MLX.eval(model, optimizer)
        let control = try await controls(config)
        try TrainingResumeBundle.save(model: model, optimizer: optimizer, config: config, controls: control, epoch: 1, loss: 1, in: root)
        let first = try XCTUnwrap(TrainingResumeBundle.latest(in: root))
        let persistence = ModelPersistence(modelsDirectory: root)
        let (loaded, _, metadata) = try await persistence.loadModel(from: first)
        XCTAssertEqual(metadata.epoch, 1)
        let wrapper = SignLanguageModuleWrapper(model: loaded)
        let (restored, saved) = try XCTUnwrap(TrainingResumeBundle.restore(at: first, in: root, config: config, model: wrapper))
        compare(model.parameters(), wrapper.parameters()); XCTAssertEqual(restored.settings, optimizer.settings)
        XCTAssertEqual(saved.controls, control)
        optimizer.update(model: model, gradients: gradients(model, step: 2)); MLX.eval(model, optimizer)
        enum SimulatedInterruption: Error { case interrupted }
        XCTAssertThrowsError(try TrainingResumeBundle.save(model: model, optimizer: optimizer, config: config, controls: control, epoch: 2, loss: 1,
            in: root, beforePublish: { throw SimulatedInterruption.interrupted }))
        XCTAssertEqual(try TrainingResumeBundle.latest(in: root), first)
        for epoch in 2...4 { try TrainingResumeBundle.save(model: model, optimizer: optimizer, config: config, controls: control, epoch: epoch, loss: 1, in: root) }
        let generations = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(TrainingResumeBundle.directoryName), includingPropertiesForKeys: nil).filter { UUID(uuidString: $0.lastPathComponent) != nil }
        XCTAssertEqual(generations.count, 2)
        let latest = try XCTUnwrap(TrainingResumeBundle.latest(in: root))
        await persistence.pruneCheckpoints(keepCount: 0)
        XCTAssertEqual(try TrainingResumeBundle.latest(in: root), latest, "Legacy pruning cannot remove a full-state bundle")
        var wrongConfig = config; wrongConfig.learningRate *= 2
        XCTAssertThrowsError(try TrainingResumeBundle.restore(at: latest, in: root, config: wrongConfig, model: wrapper))
        let moments = latest.deletingLastPathComponent().appendingPathComponent("optimizer.safetensors")
        var bytes = try Data(contentsOf: moments); bytes[bytes.count - 1] ^= 1; try bytes.write(to: moments)
        XCTAssertThrowsError(try TrainingResumeBundle.restore(at: latest, in: root, config: config, model: wrapper))
        // Corrupt a manifest: continuation must fail even if an old best marker exists.
        try Data("{}".utf8).write(to: root.appendingPathComponent("best_metadata.json"))
        try Data("{}".utf8).write(to: latest.deletingLastPathComponent().appendingPathComponent("training-state.json"))
        do { _ = try await persistence.continuationCheckpointURL(); XCTFail("Corrupt manifest was ignored") } catch { }
    }

    private func gradients(_ model: Module, step: Int) -> ModuleParameters {
        model.trainableParameters().mapValues { (name: String, value: MLXArray) in
            MLXArray.ones(like: value) * (Float(step % 5 - 2) * 0.025 + Float(name.utf8.count % 3) * 0.005)
        }
    }
    private func compare(_ a: ModuleParameters, _ b: ModuleParameters, file: StaticString = #filePath, line: UInt = #line) {
        let first = Dictionary(uniqueKeysWithValues: a.flattened()), second = Dictionary(uniqueKeysWithValues: b.flattened())
        XCTAssertEqual(Set(first.keys), Set(second.keys), file: file, line: line)
        for key in first.keys {
            let left = first[key]!.asArray(Float.self), right = second[key]!.asArray(Float.self)
            XCTAssertEqual(left.count, right.count, file: file, line: line)
            XCTAssertLessThanOrEqual(zip(left, right).map { abs($0 - $1) }.max() ?? 0, 1e-6, key, file: file, line: line)
        }
    }
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); return root
    }
    private func deviceOnly() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Actual MLX optimizer parity/restore requires the physical iPad.")
        #endif
    }
}
