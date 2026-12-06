import XCTest
import CryptoKit
@testable import SignLanguageTranslate

final class MotionLearningResultTests: XCTestCase {
    // Synthetic balanced confusion fixtures, not measured experiment scores.
    private let normal = [5,11,0,0, 7,9,0,0, 0,0,9,7, 0,0,7,9]
    private let initial = [7,9,0,0, 10,6,0,0, 0,0,6,10, 0,0,10,6]
    private let control = [7,9,0,0, 9,7,0,0, 0,0,7,9, 0,0,9,7]
    private let reverse = [7,8,1,0, 8,7,0,1, 1,0,7,8, 0,1,8,7]
    private let opposite = [8,7,0,1, 7,8,1,0, 0,1,8,7, 1,0,7,8]
    private let zero = [16,0,0,0, 16,0,0,0, 16,0,0,0, 16,0,0,0]
    private let direct = [8,8,0,0, 8,8,0,0, 0,0,8,8, 0,0,8,8]
    private func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func score(_ matrix: [Int], loss: Double = 1.2) -> MotionLearningScore { MotionLearningScore(confusion: matrix, loss: loss) }

    private func testScores() -> MotionLearningTestScores {
        MotionLearningTestScores(epochZero: score(initial, loss: 1.5), normal: score(normal),
            reversedOriginal: score(reverse), reversedOpposite: score(opposite), finalRepeated: score(control),
            permuted: score(control), zero: score(zero))
    }
    private func activity(direct: Bool) throws -> MotionActivitySummary {
        var value = MotionActivitySummary(); value.clips = 128; value.nonzeroClips = 128; value.rawMeanVariance = 1e-7
        if direct { return value }
        let graph = try VisualSNNGraph.bundled()
        for node in graph.nodes { value.byType[node.type, default: MotionPopulationActivity()].cells += 1 }
        for type in ["L1", "Mi1"] {
            value.byType[type]!.spikes = 128; value.byType[type]!.activeCellClipPairs = 128
            value.byType[type]!.clipsWithSpikes = 128; value.byType[type]!.peakPreResetVoltage = 1.2
        }
        value.input = MotionPopulationActivity(cells: 111, spikes: 128, activeCellClipPairs: 128, clipsWithSpikes: 128, peakPreResetVoltage: 1.2)
        value.internalCells = MotionPopulationActivity(cells: 399, spikes: 128, activeCellClipPairs: 128, clipsWithSpikes: 128, peakPreResetVoltage: 1.2)
        value.output = MotionPopulationActivity(cells: 50, peakPreResetVoltage: 0.2)
        value.byType["T4a"]!.peakPreResetVoltage = 0.2
        value.noninputSpikeFraction = 1.0 / (449 * 18)
        return value
    }
    private func fixture() throws -> (ExperimentQueueSnapshot, [ExperimentResult]) {
        var snapshot = ExperimentQueueSnapshot()
        var jobs = MotionLearningProtocolV2.jobs()
        var cohort = ExperimentQueueCohort(recipeID: MotionLearningProtocolV2.executor, memberIDs: jobs.map(\.id))
        cohort.firstStartedAt = Date()
        let graph = try VisualSNNGraph.bundled()
        var results = [ExperimentResult]()
        for index in jobs.indices {
            jobs[index].provenance.append("cohort:\(cohort.id.uuidString)")
            jobs[index].status = .completed; jobs[index].attemptID = UUID(); jobs[index].attemptCount = 1
            jobs[index].firstStartedAt = Date(); jobs[index].completedEpochs = 8; jobs[index].updates = 1024
            jobs[index].checkpoint = ExperimentFileReference(path: "fixtures/checkpoint-\(index).json", sha256: hash("checkpoint"))
            jobs[index].result = ExperimentFileReference(path: "fixtures/result-\(index).json", sha256: hash("result"))
            let job = jobs[index], condition = try XCTUnwrap(MotionLearningProtocolV2.condition(for: job.settings))
            let seed = job.settings.seed, width = condition == .direct ? 111 : 100
            var inputs = [String: String](), rendererSeeds = inputs, controls = inputs, permutations = inputs
            for split in MotionLearningSplit.allCases {
                inputs[split.rawValue] = hash("\(seed)/\(split.rawValue)")
                rendererSeeds[split.rawValue] = String(MotionLearningProtocolV2.rendererSeed(seed: seed, split: split))
            }
            for split in [MotionLearningSplit.idTest, .shiftTest] {
                for control in ["reversed", "finalRepeated", "permuted"] { controls["\(split.rawValue)/\(control)"] = hash("\(seed)/\(split.rawValue)/\(control)") }
                permutations[split.rawValue] = MotionLearningIdentity.permutationDigest(seed: seed, split: split)
            }
            let identity = MotionLearningIdentity(rendererSeeds: rendererSeeds, inputs: inputs, controls: controls, permutations: permutations,
                trainingOrderSHA256: MotionLearningIdentity.trainingOrderDigest(seed: seed),
                initialHeadSHA256: ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(MotionReadout(width: width, seed: seed ^ 0x6a09e667f3bcc909).weights)),
                finalHeadSHA256: hash("\(seed)/\(condition.rawValue)/final"), graphSHA256: VisualSNNGraph.artifactSHA256,
                wiringSHA256: condition == .direct ? nil : (condition.arm == .fly ? graph.connectomeSHA256 : graph.shuffledSHA256))
            var payload = MotionLearningPayload(condition: condition, seed: seed,
                initialTrain: score(initial.map { $0 * 2 }, loss: 1.5), finalTrain: score(normal.map { $0 * 2 }, loss: 1),
                idTest: testScores(), shiftTest: testScores(), activity: try activity(direct: condition == .direct),
                identity: identity, featureWidth: width, trainableParameters: 4 * (width + 1))
            if condition == .fly03 { payload.idTest.normal = score(control); payload.shiftTest.normal = score(control) }
            if condition == .direct { payload.idTest.normal = score(direct); payload.shiftTest.normal = score(direct) }
            var result = ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
                executionMode: MotionLearningProtocolV2.mode, attemptID: job.attemptID,
                history: (1...8).map { ExperimentEpochMetric(epoch: $0, trainLoss: 1, validationLoss: 1.2, validationAccuracy: 0.5) })
            result.motionLearning = payload
            results.append(result)
        }
        snapshot.jobs = jobs; snapshot.selectedCohort = cohort
        return (snapshot, results)
    }

    func test_scoreConfusionAndCrossEntropyUseActualFixedHeadProbabilities() throws {
        var head = MotionReadout(width: 8, seed: 1); head.weights = Array(repeating: 0, count: 36)
        for column in 0..<8 {
            let predicted = column % 2 == 0 ? column / 2 : (column / 2) ^ 1
            for c in 0..<4 { head.weights[c * 9 + column] = log(c == predicted ? 0.7 : 0.1) }
        }
        var rows = [MotionLearningRow]()
        for label in 0..<4 { for i in 0..<16 {
            var x = Array(repeating: 0.0, count: 8); x[label * 2 + (i < 8 ? 0 : 1)] = 1
            rows.append(MotionLearningRow(features: x, label: label))
        } }
        let result = try MotionLearningScore.evaluate(head, rows: rows)
        XCTAssertEqual(result.correct, 32); XCTAssertEqual(result.confusion, direct)
        XCTAssertEqual(result.loss, 1.329630018466389, accuracy: 1e-12)
        try result.validate(samples: 64)
        var invalid = result; invalid.confusion[1] -= 1; invalid.confusion[4] += 1
        XCTAssertThrowsError(try invalid.validate(samples: 64))
        invalid = result; invalid.loss = .nan
        XCTAssertThrowsError(try invalid.validate(samples: 64))
    }

    func test_completePairedCohortPassesOnlyWithExactTypedIdentity() throws {
        let (snapshot, results) = try fixture()
        for result in results { try result.validate(for: snapshot.jobs.first { $0.id == result.jobID }!) }
        let report = MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: results)
        XCTAssertEqual(report.state, .evaluated)
        XCTAssertTrue(report.withinDistributionPassed, report.reasons.joined(separator: ";"))
        XCTAssertTrue(report.knownShiftPassed)
        var missing = results; missing.removeLast()
        let pending = MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: missing)
        XCTAssertEqual(pending.state, .pending); XCTAssertFalse(pending.withinDistributionPassed)
        var duplicate = results; duplicate[14] = results[0]
        XCTAssertEqual(MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: duplicate).state, .invalid)
        var wrong = results; wrong[1].motionLearning!.identity.inputs["idTest"] = hash("different actual pixels")
        XCTAssertEqual(MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: wrong).state, .invalid)
        wrong = results; wrong[1].motionLearning!.identity.initialHeadSHA256 = hash("wrong init")
        XCTAssertThrowsError(try wrong[1].validate(for: snapshot.jobs[1]))
    }

    func test_eachSeedClassAndControlBoundaryCannotBeAveragedAway() throws {
        let (snapshot, original) = try fixture()
        for seed: UInt64 in [71, 89, 107] {
            let i = try XCTUnwrap(original.firstIndex { $0.motionLearning?.condition == .fly09 && $0.motionLearning?.seed == seed })
            for kind in ["class", "initial", "control", "loss", "activity"] {
                var results = original
                switch kind {
                case "class": results[i].motionLearning!.idTest.normal = score([4,12,0,0, 6,10,0,0, 0,0,9,7, 0,0,7,9])
                case "initial": results[i].motionLearning!.idTest.epochZero = score([8,8,0,0, 10,6,0,0, 0,0,6,10, 0,0,10,6], loss: 1.5)
                case "control": results[i].motionLearning!.idTest.finalRepeated = score([8,8,0,0, 9,7,0,0, 0,0,7,9, 0,0,9,7])
                case "loss": results[i].motionLearning!.idTest.normal.loss = 1.5
                default: results[i].motionLearning!.activity.nonzeroClips = 121
                }
                let report = MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: results)
                XCTAssertFalse(report.withinDistributionPassed, "Seed\(seed) \(kind) must fail")
            }
        }
    }

    func test_shiftFailureAndDirectPositiveControlAreReportedSeparately() throws {
        let (snapshot, original) = try fixture()
        var results = original
        results[0].motionLearning!.shiftTest.normal.loss = 1.5
        var report = MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: results)
        XCTAssertTrue(report.withinDistributionPassed); XCTAssertFalse(report.knownShiftPassed)
        results = original
        results[2].motionLearning!.idTest.normal = score([7,9,0,0, 8,8,0,0, 0,0,8,8, 0,0,8,8])
        report = MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: results)
        XCTAssertFalse(report.withinDistributionPassed); XCTAssertTrue(report.knownShiftPassed)
    }

    func test_crossVersionModePayloadAndStateAttachmentAreRejected() throws {
        let (snapshot, results) = try fixture()
        var result = results[0]; result.motionLearning = nil
        XCTAssertThrowsError(try result.validate(for: snapshot.jobs[0]))
        result = results[0]; result.motionLearning!.condition = .direct
        XCTAssertThrowsError(try result.validate(for: snapshot.jobs[0]))
        var legacy = ExperimentJob(); legacy.settings.seed = 71
        result = ExperimentResult(jobID: legacy.id, configurationSHA256: try legacy.settings.digest,
                                  executionMode: "cpu-sparse-frozen-sgd-readout-v1")
        result.motionLearning = results[0].motionLearning
        XCTAssertThrowsError(try result.validate(for: legacy))
        let oldState = MotionTrainingState(configurationSHA256: try legacy.settings.digest, completedEpoch: 0,
            head: MotionReadout(width: 100, seed: 71), history: [])
        XCTAssertThrowsError(try oldState.validate(for: MotionLearningProtocolV2.jobs()[0]))
        var activity = try activity(direct: false); activity.rawMeanVariance = .infinity
        XCTAssertFalse(activity.passesTrainingScreen)
    }

    func test_activityPredicateHasStrictFiniteCoverageVarianceAndSpikeBoundaries() throws {
        var value = try activity(direct: false)
        value.nonzeroClips = 122; value.rawMeanVariance = 1e-8.nextUp; value.noninputSpikeFraction = 0.25
        XCTAssertTrue(value.passesTrainingScreen)
        value.nonzeroClips = 121; XCTAssertFalse(value.passesTrainingScreen)
        value.nonzeroClips = 129; XCTAssertFalse(value.passesTrainingScreen)
        value.nonzeroClips = 122; value.rawMeanVariance = 1e-8; XCTAssertFalse(value.passesTrainingScreen)
        value.rawMeanVariance = 1e-7; value.noninputSpikeFraction = 0; XCTAssertFalse(value.passesTrainingScreen)
        value.noninputSpikeFraction = 0.25.nextUp; XCTAssertFalse(value.passesTrainingScreen)
        value.noninputSpikeFraction = 0.1; value.clippedVoltages = 1; XCTAssertFalse(value.passesTrainingScreen)
    }

    func test_everyDirectionAndAdditionalControlBoundaryAreChecked() throws {
        let (snapshot, original) = try fixture()
        for direction in 0..<4 {
            var matrix = direct
            matrix[direction * 4 + direction] = 4; matrix[direction * 4 + (direction ^ 1)] = 12
            let compensating = (direction + 1) % 4
            matrix[compensating * 4 + compensating] = 12; matrix[compensating * 4 + (compensating ^ 1)] = 4
            var results = original; results[0].motionLearning!.idTest.normal = score(matrix)
            XCTAssertFalse(MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: results).withinDistributionPassed)
        }
        for name in ["permuted", "reverse", "opposite", "paired", "training"] {
            var results = original
            switch name {
            case "permuted": results[0].motionLearning!.idTest.permuted = score([8,8,0,0, 9,7,0,0, 0,0,7,9, 0,0,9,7])
            case "reverse":
                results[0].motionLearning!.idTest.reversedOriginal = score([8,8,0,0, 8,7,0,1, 1,0,7,8, 0,1,8,7])
                results[0].motionLearning!.idTest.reversedOpposite = score([8,7,0,1, 8,8,0,0, 0,1,8,7, 1,0,7,8])
            case "opposite":
                results[0].motionLearning!.idTest.reversedOriginal = score([7,7,2,0, 8,7,0,1, 1,0,7,8, 0,1,8,7])
                results[0].motionLearning!.idTest.reversedOpposite = score([8,7,0,1, 7,7,2,0, 0,1,8,7, 1,0,7,8])
            case "paired": results[3].motionLearning!.idTest.normal = score([8,8,0,0, 9,7,0,0, 0,0,7,9, 0,0,9,7])
            default: results[0].motionLearning!.finalTrain.loss = 1.5
            }
            let evaluated = MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: results)
            XCTAssertEqual(evaluated.state, .evaluated, name)
            XCTAssertFalse(evaluated.withinDistributionPassed, name)
        }
    }

    func test_publishedV2ResultMustMatchCommittedHeadAndHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v2-head-binding-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExperimentQueueStore(root: root); _ = try await store.load()
        _ = try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)
        _ = try await store.arm()
        let candidate = try await store.beginNext()
        let job = try XCTUnwrap(candidate), token = try XCTUnwrap(job.token)
        _ = try await store.progress(token, updates: 1024, activeSeconds: 0, wallSeconds: 0)
        let head = MotionReadout(width: 100, seed: 71 ^ 0x6a09e667f3bcc909)
        let history = (1...8).map { ExperimentEpochMetric(epoch: $0, trainLoss: 1, validationLoss: 1.2, validationAccuracy: 0.5) }
        let state = MotionTrainingState(configurationSHA256: try job.settings.digest, completedEpoch: 8, head: head, history: history)
        _ = try await store.checkpoint(token, epoch: 8, modelUpdates: 1024, payload: ExperimentQueueCoding.encode(state))
        let (_, templates) = try fixture()
        var result = ExperimentResult(jobID: job.id, configurationSHA256: try job.settings.digest,
            executionMode: MotionLearningProtocolV2.mode, attemptID: token.attemptID, history: history)
        result.motionLearning = templates[0].motionLearning
        do { _ = try await store.stageResult(token, result: result); XCTFail("Wrong final head must not be published") } catch { }
        result.motionLearning!.identity.finalHeadSHA256 = ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(head.weights))
        var wrongHistory = result
        wrongHistory.history[0] = ExperimentEpochMetric(epoch: 1, trainLoss: 0.9, validationLoss: 1.2, validationAccuracy: 0.5)
        do { _ = try await store.stageResult(token, result: wrongHistory); XCTFail("Wrong committed history must not be published") } catch { }
        let reference = try await store.stageResult(token, result: result)
        let completed = try await store.complete(token, result: reference)
        XCTAssertEqual(completed.jobs[0].status, .completed)
    }
    func test_v2CSVFlattensTypedScoresActivityHashesAndCohort() throws {
        let (snapshot, results) = try fixture()
        let csv = ExperimentResultCSV.encode(snapshot: snapshot, results: results)
        XCTAssertTrue(csv.contains("protocol,gain,cohort"))
        XCTAssertTrue(csv.contains("idTest.normal.confusion.0.0"))
        XCTAssertTrue(csv.contains("shiftTest.reversedOpposite.loss"))
        XCTAssertTrue(csv.contains("activity.output.spikes"))
        XCTAssertTrue(csv.contains("identity.inputs.train"))
        XCTAssertTrue(csv.contains(try XCTUnwrap(snapshot.selectedCohort).id.uuidString))
        XCTAssertTrue(csv.contains("\"0.9\"")); XCTAssertFalse(csv.contains("nan"))
        let report = ExperimentExportReport(queue: snapshot, results: results,
            motionLearningEvaluation: .evaluate(snapshot: snapshot, results: results))
        let decoded = try ExperimentQueueCoding.decode(ExperimentExportReport.self, from: ExperimentQueueCoding.encode(report))
        XCTAssertEqual(decoded.results[0].motionLearning, results[0].motionLearning)
        XCTAssertEqual(decoded.motionLearningEvaluation?.state, .evaluated)
    }

}
