import XCTest
@testable import SignLanguageTranslate

@MainActor final class MotionLearningExecutorTests: XCTestCase {
    private func fixture(_ job: ExperimentJob) throws -> MotionLearningEncodedData {
        let width = job.settings.arm == .direct ? 111 : 100
        func rows(_ n: Int, reversed: Bool = false, zero: Bool = false) -> [MotionLearningRow] {
            (0..<n).map { i in
                var x = Array(repeating: 0.0, count: width)
                if !zero { x[50 + (reversed ? (i % 4) ^ 1 : i % 4)] = 1 }
                return MotionLearningRow(features: x, label: i % 4)
            }
        }
        let graph = try VisualSNNGraph.bundled(), seed = job.settings.seed
        var activity = MotionActivitySummary(); activity.clips = 128; activity.nonzeroClips = 128; activity.rawMeanVariance = 0.0003
        if job.settings.arm != .direct {
            for node in graph.nodes { activity.byType[node.type, default: MotionPopulationActivity()].cells += 1 }
            for type in ["L1", "Mi1"] { activity.byType[type]!.spikes = 128; activity.byType[type]!.activeCellClipPairs = 128; activity.byType[type]!.clipsWithSpikes = 128; activity.byType[type]!.peakPreResetVoltage = 1.2 }
            activity.byType["T4a"]!.peakPreResetVoltage = 0.2
            activity.input = MotionPopulationActivity(cells: 111, spikes: 128, activeCellClipPairs: 128, clipsWithSpikes: 128, peakPreResetVoltage: 1.2)
            activity.internalCells = MotionPopulationActivity(cells: 399, spikes: 128, activeCellClipPairs: 128, clipsWithSpikes: 128, peakPreResetVoltage: 1.2)
            activity.output = MotionPopulationActivity(cells: 50, peakPreResetVoltage: 0.2); activity.noninputSpikeFraction = 1.0 / (449 * 18)
        }
        func hash(_ text: String) -> String { ExperimentQueueCoding.digest(Data(text.utf8)) }
        var inputs = [String:String](), renderers = inputs, controls = inputs, permutations = inputs
        for split in MotionLearningSplit.allCases {
            inputs[split.rawValue] = hash("fixture/\(seed)/\(split.rawValue)")
            renderers[split.rawValue] = String(MotionLearningProtocolV2.rendererSeed(seed: seed, split: split))
        }
        for split in [MotionLearningSplit.idTest, .shiftTest] {
            for control in ["reversed", "finalRepeated", "permuted"] { controls["\(split.rawValue)/\(control)"] = hash("fixture/\(seed)/\(split.rawValue)/\(control)") }
            permutations[split.rawValue] = MotionLearningIdentity.permutationDigest(seed: seed, split: split)
        }
        let identity = MotionLearningIdentity(rendererSeeds: renderers, inputs: inputs, controls: controls, permutations: permutations,
            trainingOrderSHA256: MotionLearningIdentity.trainingOrderDigest(seed: seed),
            initialHeadSHA256: ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(MotionReadout(width: width, seed: seed ^ 0x6a09e667f3bcc909).weights)), finalHeadSHA256: hash("placeholder"), graphSHA256: VisualSNNGraph.artifactSHA256,
            wiringSHA256: job.settings.arm == .direct ? nil : (job.settings.arm == .fly ? graph.connectomeSHA256 : graph.shuffledSHA256))
        let test = MotionLearningControlRows(normal: rows(64), reversed: rows(64, reversed: true), finalRepeated: rows(64, zero: true), permuted: rows(64, zero: true))
        return MotionLearningEncodedData(training: rows(128), validation: rows(64), idTest: test, shiftTest: test, activity: activity, identity: identity)
    }
    func test_fixedFinalHeadScoresAndFullCheckpoints() async throws {
        let job = MotionLearningProtocolV2.jobs()[0], data = try fixture(job)
        var updates = 0, checkpoints = [Data]()
        let result = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: nil,
            boundary: { updates += $0.updates }, save: { epoch, productive, bytes in
                XCTAssertEqual(productive, epoch * 128); checkpoints.append(bytes)
            })
        let payload = try XCTUnwrap(result.motionLearning)
        XCTAssertEqual(updates, 1024); XCTAssertEqual(checkpoints.count, 8); XCTAssertEqual(result.history.count, 8)
        XCTAssertEqual(payload.idTest.normal.correct, 64); XCTAssertEqual(payload.idTest.reversedOriginal.correct, 0)
        XCTAssertEqual(payload.idTest.reversedOpposite.correct, 64); XCTAssertEqual(payload.idTest.zero.correct, 16)
        XCTAssertEqual(payload.idTest.finalRepeated.correct, 16); XCTAssertEqual(payload.idTest.permuted.correct, 16)
        XCTAssertLessThan(payload.finalTrain.loss, payload.initialTrain.loss / 2)
        XCTAssertLessThan(payload.finalTrain.loss, try XCTUnwrap(result.history.last).trainLoss)
        XCTAssertNotEqual(payload.identity.initialHeadSHA256, payload.identity.finalHeadSHA256)
        var finished = job; finished.completedEpochs = 8
        let state = try ExperimentQueueCoding.decode(MotionTrainingState.self, from: XCTUnwrap(checkpoints.last))
        try state.validate(for: finished)
        XCTAssertEqual(payload.identity.finalHeadSHA256, ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(state.head.weights)))
        try result.validate(for: job)
    }
    private enum Interrupted: Error { case boundary }
    func test_resumeReplaysOnlyPartialEpochAndRetainsOriginalHead() async throws {
        let job = MotionLearningProtocolV2.jobs()[0], data = try fixture(job)
        var continuousCheckpoint: Data?
        let full = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: nil, boundary: { _ in }, save: { _,_,d in continuousCheckpoint = d })
        var updates = 0, committed: Data?
        do {
            _ = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: nil, boundary: { p in
                updates += p.updates; if updates == 385 { throw Interrupted.boundary }
            }, save: { _,_,d in committed = d })
            XCTFail("Expected interruption")
        } catch Interrupted.boundary { }
        var recovered = job; recovered.completedEpochs = 3; recovered.updates = 385
        recovered.status = .recovering; recovered.attemptID = UUID(); recovered.attemptCount = 2; recovered.firstStartedAt = Date()
        recovered.checkpoint = ExperimentFileReference(path: "fixtures/state.json", sha256: String(repeating: "a", count: 64))
        var replayUpdates = 0, final: Data?
        let resumed = try await MotionLearningExecutor().trainEncoded(job: recovered, data: data, checkpoint: try XCTUnwrap(committed), boundary: { replayUpdates += $0.updates }, save: { _,_,d in final = d })
        XCTAssertEqual(replayUpdates, 640); XCTAssertEqual(recovered.updates + replayUpdates, 1025)
        XCTAssertEqual(final, continuousCheckpoint); XCTAssertEqual(resumed.history, full.history)
        XCTAssertEqual(resumed.motionLearning, full.motionLearning)
    }
    func test_rejectsWrongStateAndExhaustedBudgetBeforeMutation() async throws {
        var job = MotionLearningProtocolV2.jobs()[0]; let data = try fixture(job)
        let wrong = MotionTrainingState(configurationSHA256: try MotionJobSettings().digest, completedEpoch: 0, head: MotionReadout(width: 100, seed: 1), history: [])
        var updates = 0, saves = 0
        do { _ = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: ExperimentQueueCoding.encode(wrong), boundary: { updates += $0.updates }, save: { _,_,_ in saves += 1 }); XCTFail("Wrong version") } catch { }
        job.updates = 2048; job.status = .running; job.attemptID = UUID(); job.attemptCount = 1; job.firstStartedAt = Date()
        do { _ = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: nil, boundary: { updates += $0.updates }, save: { _,_,_ in saves += 1 }); XCTFail("Exhausted") } catch { XCTAssertTrue(error.localizedDescription.contains("Update budget exhausted")) }
        XCTAssertEqual(updates, 0); XCTAssertEqual(saves, 0)
    }
    func test_validationIsObservationalAndMalformedRowsRejected() async throws {
        let job = MotionLearningProtocolV2.jobs()[0]; var data = try fixture(job)
        let original = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: nil, boundary: { _ in }, save: { _,_,_ in })
        data.validation = data.validation.map { MotionLearningRow(features: $0.features, label: $0.label ^ 1) }
        let changed = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: nil, boundary: { _ in }, save: { _,_,_ in })
        XCTAssertEqual(original.motionLearning, changed.motionLearning)
        XCTAssertNotEqual(original.history.last?.validationAccuracy, changed.history.last?.validationAccuracy)
        data.training[0] = MotionLearningRow(features: [1], label: 0)
        do { _ = try await MotionLearningExecutor().trainEncoded(job: job, data: data, checkpoint: nil, boundary: { _ in }, save: { _,_,_ in }); XCTFail("Bad shape") } catch { }
    }
}
