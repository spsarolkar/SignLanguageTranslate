import XCTest
import SwiftData
@testable import SignLanguageTranslate

private actor SchedulerProbe {
    var epoch = 0
    var changes: [(Int, Float)] = []
    func setEpoch(_ value: Int) { epoch = value }
    func apply(_ rate: Float, delayed: Bool = false) async {
        if delayed { try? await Task.sleep(for: .milliseconds(30)) }
        changes.append((epoch, rate))
    }
    func rates() -> [Float] { changes.map { $0.1 } }
    func epochs() -> [Int] { changes.map { $0.0 } }
}

@MainActor
final class LRSchedulerTests: XCTestCase {
    private func fixtureRun(rate: Float = 1e-4) -> TrainingRun {
        var config = TrainingConfig.default; config.learningRate = rate
        return TrainingRun(name: "scheduler-fixture", config: config)
    }
    private func feed(_ values: [Float?], scheduler: LRSchedulerCallback, run: TrainingRun,
                      probe: SchedulerProbe, start: Int = 1, effectiveRate: Float? = nil) async {
        for (index, loss) in values.enumerated() {
            let epoch = start + index
            await probe.setEpoch(epoch)
            _ = await scheduler.onEpochEnd(epoch: epoch,
                metrics: EpochMetrics(epoch: epoch, trainLoss: 1, valLoss: loss, epochDuration: 0, learningRate: effectiveRate), run: run)
        }
    }

    func test_tinyImprovementsDoNotResetPatience() async {
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 2) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed([1.5, 1.499, 1.498], scheduler: scheduler, run: run, probe: probe)
        let epochs = await probe.epochs(), rates = await probe.rates()
        XCTAssertEqual(epochs, [3]); XCTAssertEqual(rates.first ?? 0, 5e-5, accuracy: 1e-10)
    }

    func test_smallGainsAccumulateAgainstSignificantBest() async {
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 3) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed([1.5, 1.494, 1.488, 1.48, 1.479, 1.478, 1.477], scheduler: scheduler, run: run, probe: probe)
        let epochs = await probe.epochs()
        XCTAssertEqual(epochs, [7], "Cumulative improvement at epoch 4 must reset patience")
    }

    func test_observedSNNContinuationLossesTriggerReductionAtEpoch59() async {
        // Measured validation losses from the user's completed 51–60 continuation.
        let losses: [Float?] = [1.5637944, 1.609755, 1.5534772, 1.5397081, 1.5523322,
            1.5372692, 1.5334635, 1.5310824, 1.5607587, 1.5251108]
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 0.1, patience: 5) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed(losses, scheduler: scheduler, run: run, probe: probe, start: 51)
        let epochs = await probe.epochs(), rates = await probe.rates()
        XCTAssertEqual(epochs, [59]); XCTAssertEqual(rates.first ?? 0, 1e-5, accuracy: 1e-10)
    }

    func test_cooldownTracksNewBestButDoesNotAccumulateStalls() async {
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 1, cooldown: 2) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed([1.5, 1.5, 1.2, 1.3, 1.25], scheduler: scheduler, run: run, probe: probe)
        let epochs = await probe.epochs()
        XCTAssertEqual(epochs, [2, 5])
    }

    func test_reductionClampsAtFloorAndDoesNotRaiseOrRepeatAtFloor() async {
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 0.1, patience: 1, minLR: 3e-5) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed([1.5, 1.5, 1.5, 1.5], scheduler: scheduler, run: run, probe: probe)
        let rates = await probe.rates()
        XCTAssertEqual(rates, [3e-5])
    }

    func test_missingAndNonfiniteMetricsDoNotConsumePatience() async {
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 1) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed([nil, .nan, .infinity, 1.5, -.infinity, nil, 1.5], scheduler: scheduler, run: run, probe: probe)
        let epochs = await probe.epochs()
        XCTAssertEqual(epochs, [7])
    }

    func test_epochCallbackAwaitsOptimizerApplication() async {
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 1) { await probe.apply($0, delayed: true) }
        await scheduler.onTrainBegin(run: run)
        await feed([1.5, 1.5], scheduler: scheduler, run: run, probe: probe)
        let rates = await probe.rates()
        XCTAssertEqual(rates.count, 1, "LR must be applied before callback completion")
    }

    func test_effectiveEpochRateIsUsedInsteadOfConfiguredBase() async {
        let probe = SchedulerProbe(), run = fixtureRun(rate: 1e-4)
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 1) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed([1.5, 1.5], scheduler: scheduler, run: run, probe: probe, effectiveRate: 2e-5)
        let rates = await probe.rates()
        XCTAssertEqual(rates.first ?? 0, 1e-5, accuracy: 1e-10)
    }

    func test_absoluteFloorWorksNearZeroAndMaxModeUsesAbsoluteBestMagnitude() async {
        let minProbe = SchedulerProbe(), maxProbe = SchedulerProbe(), run = fixtureRun()
        let minimum = LRSchedulerCallback(factor: 0.5, patience: 1, relativeThreshold: 0, minDelta: 0.0001) { await minProbe.apply($0) }
        await minimum.onTrainBegin(run: run)
        await feed([0, -0.00005], scheduler: minimum, run: run, probe: minProbe)
        let maximum = LRSchedulerCallback(monitor: "valLoss", factor: 0.5, patience: 1, mode: .max) { await maxProbe.apply($0) }
        await maximum.onTrainBegin(run: run)
        await feed([-1, -0.995], scheduler: maximum, run: run, probe: maxProbe)
        let minEpochs = await minProbe.epochs(), maxEpochs = await maxProbe.epochs()
        XCTAssertEqual(minEpochs, [2]); XCTAssertEqual(maxEpochs, [2])
    }

    func test_newRunResetsBestPatienceAndInitialRate() async {
        let probe = SchedulerProbe()
        let scheduler = LRSchedulerCallback(factor: 0.5, patience: 1, minLR: 1e-7) { await probe.apply($0) }
        let first = fixtureRun(rate: 1e-4), second = fixtureRun(rate: 1e-5)
        await scheduler.onTrainBegin(run: first)
        await feed([1.5, 1.5], scheduler: scheduler, run: first, probe: probe)
        await scheduler.onTrainBegin(run: second)
        await feed([1.5, 1.5], scheduler: scheduler, run: second, probe: probe, start: 3)
        let epochs = await probe.epochs(), rates = await probe.rates()
        XCTAssertEqual(epochs, [2, 4]); XCTAssertEqual(rates.count, 2)
        XCTAssertEqual(rates.last ?? 0, 5e-6, accuracy: 1e-10)
    }

    func test_invalidSchedulerConfigurationCannotApplyLearningRate() async {
        let probe = SchedulerProbe(), run = fixtureRun()
        let scheduler = LRSchedulerCallback(factor: 1.5, patience: 1, relativeThreshold: .nan) { await probe.apply($0) }
        await scheduler.onTrainBegin(run: run)
        await feed([1.5, 1.5], scheduler: scheduler, run: run, probe: probe)
        let rates = await probe.rates(); XCTAssertTrue(rates.isEmpty)
    }

    func test_oldConfigAndMetricsJSONRemainDecodable() throws {
        let decoded = try JSONDecoder().decode(TrainingConfig.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded.plateauRelativeThreshold, 0.01)
        var config = decoded; config.plateauRelativeThreshold = 0.005
        XCTAssertEqual(try JSONDecoder().decode(TrainingConfig.self, from: JSONEncoder().encode(config)).plateauRelativeThreshold, 0.005)
        let oldMetric = TrainingMetrics(epoch: 1, batchIndex: 1, trainingLoss: 1)
        XCTAssertNil(try JSONDecoder().decode(TrainingMetrics.self, from: JSONEncoder().encode(oldMetric)).learningRate)
        let measured = TrainingMetrics(epoch: 2, batchIndex: 1, trainingLoss: 1, learningRate: 5e-5)
        XCTAssertEqual(try JSONDecoder().decode(TrainingMetrics.self, from: JSONEncoder().encode(measured)).learningRate, 5e-5)
    }

    func test_overrideChangesOnlyChildTuningSettings() throws {
        var source = TrainingConfig.default; source.epochs = 60
        let tuned = try TrainingContinuationBudget.tunedSettings(from: source, learningRateOverride: 5e-5, plateauRelativeThresholdOverride: 0.02)
        let child = try TrainingContinuationBudget(checkpointEpoch: 60, additionalEpochs: 10).applying(to: tuned)
        XCTAssertEqual(child.epochs, 70); XCTAssertEqual(child.learningRate, 5e-5)
        XCTAssertEqual(child.plateauRelativeThreshold, 0.02)
        XCTAssertEqual(child.family, source.family); XCTAssertEqual(child.lossFunction, source.lossFunction)
        XCTAssertEqual(source.epochs, 60); XCTAssertEqual(source.learningRate, TrainingConfig.default.learningRate)
        let unchanged = try TrainingContinuationBudget.tunedSettings(from: source, learningRateOverride: nil, plateauRelativeThresholdOverride: nil)
        XCTAssertEqual(unchanged.learningRate, source.learningRate)
    }

    func test_invalidOverridesCannotStartCheckpointPreparation() async throws {
        let manager = TrainingSessionManager(config: .default)
        let container = try ModelContainer(for: TrainingRun.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let run = self.fixtureRun(); container.mainContext.insert(run); try container.mainContext.save()
        for rate: Float in [0, -1, .nan, .infinity] {
            do {
                try await manager.resumeFromRun(run, modelContext: container.mainContext, targetDatasetName: "Fixture", additionalEpochs: 10, learningRateOverride: rate)
                XCTFail("Invalid LR was accepted")
            } catch { }
        }
        for threshold: Float in [-1, 2, .nan, .infinity] {
            do {
                try await manager.resumeFromRun(run, modelContext: container.mainContext, targetDatasetName: "Fixture", additionalEpochs: 10, plateauRelativeThresholdOverride: threshold)
                XCTFail("Invalid threshold was accepted")
            } catch { }
        }
        XCTAssertEqual(manager.state, .idle); XCTAssertFalse(manager.hasLiveWorker)
        XCTAssertFalse(manager.isPreparingCheckpoint); XCTAssertNil(manager.currentRunId)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<TrainingRun>()), 1)
    }
}
