import XCTest
@testable import SignLanguageTranslate

final class MotionLearningActivityTests: XCTestCase {
    private func graph() throws -> VisualSNNGraph {
        let ids = ["1", "2", "3"], edges = [[0, 1, 1], [1, 2, 1]]
        let digest = FlyConnectomeGraph.digest(ids: ids, edges: edges)
        let nodes: [[String: Any]] = ["L1", "Mi1", "T4a"].enumerated().map {
            ["bodyId": ids[$0.offset], "type": $0.element, "column": [0, 0], "columnMethod": "fixture"]
        }
        let json: [String: Any] = ["version": 1, "selection": "right-motion-patch-v1", "center": [0, 0],
            "radius": 1, "halo": 1, "nodes": nodes, "inputIndices": [0], "outputIndices": [2],
            "connectome": edges, "shuffled": edges, "connectomeSHA256": digest, "shuffledSHA256": digest,
            "boundary": [:], "attribution": "test fixture", "limitations": []]
        let graph = try JSONDecoder().decode(VisualSNNGraph.self, from: JSONSerialization.data(withJSONObject: json))
        try graph.validate(); return graph
    }

    func test_handComputedIntermediateSpikesResetAndPassiveVoltage() throws {
        let graph = try graph()
        var frames = Array(repeating: Float(0), count: 18 * 1024)
        for time in 15..<18 { frames[time * 1024 + 16 * 32 + 16] = 1 }
        let clip = MotionClip(id: "chain", label: 0, speed: 0, contrast: 1, frames: frames)
        let model = try MotionCircuit(graph: graph, arm: .fly, recurrenceGain: 1.2)
        let observation = try model.observe(clip, collectActivity: true)
        let activity = try XCTUnwrap(observation.activity)
        XCTAssertEqual(activity.input.spikes, 3)
        XCTAssertEqual(activity.internalCells.spikes, 2)
        XCTAssertEqual(activity.output.spikes, 1)
        XCTAssertEqual(activity.byType["Mi1"]?.activeCells, 1)
        XCTAssertEqual(activity.internalCells.peakPreResetVoltage, 1.2, accuracy: 1e-12)
        XCTAssertEqual(observation.raw[0], 1.0 / 18, accuracy: 1e-12)
        XCTAssertEqual(observation.raw[1], 0)
        XCTAssertEqual(observation.features, try model.features(clip))
        var accumulator = MotionActivityAccumulator(width: 2)
        try accumulator.add(observation); try accumulator.add(observation)
        XCTAssertEqual(accumulator.summary.clips, 2)
        XCTAssertEqual(accumulator.summary.nonzeroClips, 2)
        XCTAssertEqual(accumulator.summary.internalCells.spikes, 4)
        XCTAssertEqual(accumulator.summary.byType["Mi1"]?.spikes, 4)
        XCTAssertEqual(accumulator.summary.noninputSpikeFraction, 1.0 / 12, accuracy: 1e-12)
        XCTAssertEqual(accumulator.summary.rawMeanVariance, 0)
        XCTAssertFalse(accumulator.summary.passesTrainingScreen)
        let passive = try MotionCircuit(graph: graph, arm: .fly).observe(clip, collectActivity: true)
        XCTAssertEqual(passive.features, [0, 0])
        XCTAssertEqual(try XCTUnwrap(passive.activity).internalCells.peakPreResetVoltage, 0.54, accuracy: 1e-12)
        let clipped = try MotionCircuit(graph: graph, arm: .fly, recurrenceGain: 10).observe(clip, collectActivity: true)
        XCTAssertEqual(try XCTUnwrap(clipped.activity).internalCells.clippedVoltages, 2)
        frames[0] = .nan
        XCTAssertThrowsError(try model.features(MotionClip(id: "bad", label: 0, speed: 0, contrast: 1, frames: frames)))
    }

    func test_rawVarianceAndTrainingActivityScreen() throws {
        var moments = MotionFeatureMoments(width: 2)
        try moments.add([1, 2]); try moments.add([3, 4])
        XCTAssertEqual(moments.meanVariance, 1, accuracy: 1e-12)
        XCTAssertThrowsError(try moments.add([.infinity, 0]))
    }
}
