import XCTest
@testable import SignLanguageTranslate

final class MotionExperimentTests: XCTestCase {
    func test_generatorIsDeterministicBalancedAndSplitIdentitiesAreDisjoint() throws {
        let train = (0..<128).map { MotionDirectionTask.clip(seed: 11, split: .train, index: $0) }
        XCTAssertEqual(train.map(\.label).filter { $0 == 0 }.count, 32)
        for label in 0..<4 { XCTAssertEqual(train.filter { $0.label == label }.count, 32) }
        XCTAssertEqual(train[0].frames, MotionDirectionTask.clip(seed: 11, split: .train, index: 0).frames)
        let test = (0..<64).map { MotionDirectionTask.clip(seed: 11, split: .test, index: $0) }
        XCTAssertTrue(Set(train.map(\.id)).isDisjoint(with: test.map(\.id)))
        XCTAssertTrue(train.allSatisfy { $0.frames.count == 32 * 32 * 18 && $0.frames.allSatisfy(\.isFinite) })
        XCTAssertLessThan(train.map(\.speed).max()!, test.map(\.speed).min()!)
        XCTAssertGreaterThan(train.map(\.contrast).min()!, test.map(\.contrast).max()!)
    }

    func test_rightLeftAndReversedFrameControlsRespectDirection() {
        let right = MotionDirectionTask.clip(seed: 29, split: .train, index: 0)
        let left = MotionDirectionTask.clip(seed: 29, split: .train, index: 1)
        func centerX(_ clip: MotionClip, frame: Int) -> Double {
            var total: Double = 0, weighted: Double = 0
            for y in 0..<32 { for x in 0..<32 {
                let value = max(0, Double(clip.frames[frame * 1024 + y * 32 + x]) - 0.03)
                total += value; weighted += value * Double(x)
            } }
            return weighted / total
        }
        XCTAssertGreaterThan(centerX(right, frame: 17), centerX(right, frame: 0))
        XCTAssertLessThan(centerX(left, frame: 17), centerX(left, frame: 0))
        let reversed = right.reversingFrames()
        XCTAssertEqual(reversed.label, right.label, "The perturbation score uses original labels")
        XCTAssertEqual(Array(reversed.frames.prefix(1024)), Array(right.frames.suffix(1024)))
    }

    func test_sparsePropagationMatchesHandCalculatedDenseResult() {
        let edges = [MotionCircuit.Edge(source: 0, destination: 1, strength: 0.5),
                     MotionCircuit.Edge(source: 1, destination: 0, strength: 0.25)]
        XCTAssertEqual(MotionCircuit.propagate([1, 2], edges: edges, count: 2), [0.5, 0.5])
    }

    func test_frozenCircuitResetsBetweenClipsAndAblationRemovesAllFeatures() throws {
        let graph = try VisualSNNGraph.bundled()
        let model = try MotionCircuit(graph: graph, arm: .fly)
        let first = MotionDirectionTask.clip(seed: 11, split: .train, index: 0)
        let other = MotionDirectionTask.clip(seed: 11, split: .train, index: 1)
        let a = try model.features(first)
        _ = try model.features(other)
        XCTAssertEqual(a, try model.features(first))
        XCTAssertEqual(a.count, 100)
        XCTAssertTrue(a.allSatisfy(\.isFinite))
        XCTAssertEqual(try model.features(first, ablated: true), Array(repeating: 0, count: 100))
    }

    func test_softmaxReadoutLearnsSeparableFixtureAndRejectsMalformedState() throws {
        var head = MotionReadout(width: 4, seed: 47)
        let inputs = (0..<4).map { label in (0..<4).map { $0 == label ? 1.0 : 0.0 } }
        let before = try head.loss(inputs[0], label: 0)
        for _ in 0..<80 { for i in 0..<4 { _ = try head.train(inputs[i], label: i, rate: 0.1) } }
        XCTAssertLessThan(try head.loss(inputs[0], label: 0), before * 0.5)
        for i in 0..<4 { XCTAssertEqual(try head.predict(inputs[i]), i) }
        head.weights.removeLast()
        XCTAssertThrowsError(try head.validate())
    }

    func test_sgdCheckpointRoundTripPreservesExactContinuation() throws {
        var job = ExperimentJob()
        job.completedEpochs = 1; job.updates = 128
        let inputs = (0..<4).map { label in (0..<100).map { $0 == label ? 1.0 : 0.0 } }
        var continuous = MotionReadout(width: 100, seed: 11)
        func epoch(_ head: inout MotionReadout, _ number: Int) throws {
            for index in MotionDirectionTask.trainingOrder(seed: 11, epoch: number) {
                _ = try head.train(inputs[index % 4], label: index % 4, rate: 0.02)
            }
        }
        try epoch(&continuous, 1)
        let history = [ExperimentEpochMetric(epoch: 1, trainLoss: 1, validationLoss: 1, validationAccuracy: 0.25)]
        let state = MotionTrainingState(configurationSHA256: try job.settings.digest, completedEpoch: 1,
                                        head: continuous, history: history)
        var restored = try ExperimentQueueCoding.decode(MotionTrainingState.self, from: ExperimentQueueCoding.encode(state))
        try restored.validate(for: job)
        for number in 2...8 { try epoch(&continuous, number); try epoch(&restored.head, number) }
        XCTAssertEqual(continuous.weights, restored.head.weights)
        restored.configurationSHA256 = "wrong"
        XCTAssertThrowsError(try restored.validate(for: job))
    }
}
