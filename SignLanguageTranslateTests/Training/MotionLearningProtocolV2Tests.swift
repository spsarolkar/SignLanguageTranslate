import XCTest
import CryptoKit
@testable import SignLanguageTranslate

final class MotionLearningProtocolV2Tests: XCTestCase {
    func test_v1SettingsDigestAndStoredFieldsRemainProtected() throws {
        let settings = MotionJobSettings()
        XCTAssertEqual(try settings.digest, "c6f2658978b417c6a8ee77f289d0bf83a18f4e2c00a0550e9243ff50567bf80c")
        let data = try ExperimentQueueCoding.encode(settings)
        let decoded = try ExperimentQueueCoding.decode(MotionJobSettings.self, from: data)
        XCTAssertEqual(decoded, settings)
        XCTAssertFalse(decoded.isLearningV2)
        XCTAssertEqual(try decoded.recurrenceGain, 0.3)
    }

    func test_exactVersionedConditionsAndBudgetsRejectMixedContracts() throws {
        let jobs = MotionLearningProtocolV2.jobs()
        XCTAssertEqual(jobs.count, 15)
        XCTAssertEqual(Set(jobs.map(\.id)).count, 15)
        XCTAssertEqual(Set(jobs.map { $0.settings.seed }), [71, 89, 107])
        for job in jobs {
            try job.validate()
            XCTAssertTrue(job.settings.isLearningV2)
            XCTAssertEqual(job.budget.maxUpdates, 2048)
            XCTAssertEqual(job.budget.maxAttempts, 2)
            XCTAssertEqual(job.budget.memoryBytes, 512 * 1024 * 1024)
            XCTAssertEqual(try job.settings.expectedExecutionMode, "cpu-sparse-frozen-sgd-readout-v2")
        }
        XCTAssertEqual(Set(try jobs.map { try $0.settings.conditionID }).count, 5)
        var mixed = jobs[0].settings
        mixed.protocolID = MotionJobSettings().protocolID
        XCTAssertThrowsError(try mixed.validate())
        mixed = jobs[0].settings; mixed.seed = 11
        XCTAssertThrowsError(try mixed.validate())
        mixed = jobs[0].settings; mixed.dynamicsContract = "unregistered-gain"
        XCTAssertThrowsError(try mixed.recurrenceGain)
    }

    func test_splitsAreBalancedDisjointAndPreserveTruthfulRendererIdentity() throws {
        var ids = Set<String>(), pixels = Set<String>()
        for seed: UInt64 in [71, 89, 107] {
            for split in MotionLearningSplit.allCases {
                var labels = Array(repeating: 0, count: 4)
                for index in 0..<split.count {
                    let clip = MotionLearningProtocolV2.clip(seed: seed, split: split, index: index)
                    labels[clip.label] += 1
                    XCTAssertTrue(ids.insert(clip.id).inserted)
                    let hash = clip.frames.withUnsafeBytes { SHA256.hash(data: Data($0)).map { String(format: "%02x", $0) }.joined() }
                    XCTAssertTrue(pixels.insert(hash).inserted)
                }
                XCTAssertEqual(labels, Array(repeating: split.count / 4, count: 4))
            }
        }
        XCTAssertEqual(ids.count, 960)
        let actual = MotionLearningProtocolV2.clip(seed: 71, split: .idTest, index: 0)
        let expected = MotionDirectionTask.clip(seed: 71 ^ 0x5a5a5a5a5a5a5a5a, split: .train, index: 0)
        XCTAssertEqual(actual.id, expected.id)
        XCTAssertEqual(actual.frames, expected.frames)
    }

    func test_temporalControlsPreserveEndpointsFrameBagAndOppositeLabels() throws {
        let clip = MotionClip(id: "fixture", label: 0, speed: 1, contrast: 1,
            frames: (0..<18).flatMap { Array(repeating: Float($0), count: 1024) })
        let order = MotionLearningProtocolV2.permutation(seed: 71, split: .idTest, index: 0)
        XCTAssertEqual(order.first, 0); XCTAssertEqual(order.last, 17)
        XCTAssertEqual(order.sorted(), Array(0..<18))
        XCTAssertNotEqual(order, Array(0..<18))
        let altered = MotionLearningProtocolV2.permuted(clip, seed: 71, split: .idTest, index: 0)
        XCTAssertEqual(altered.frames.prefix(1024), clip.frames.prefix(1024))
        XCTAssertEqual(altered.frames.suffix(1024), clip.frames.suffix(1024))
        XCTAssertEqual((0..<18).map { altered.frames[$0 * 1024] }.sorted(), (0..<18).map(Float.init))
        XCTAssertEqual(altered.frames, MotionLearningProtocolV2.permuted(clip, seed: 71, split: .idTest, index: 0).frames)
        let frozen = MotionLearningProtocolV2.finalRepeated(clip)
        XCTAssertEqual(frozen.frames, Array(repeating: Float(17), count: 18 * 1024))
        XCTAssertEqual(try (0..<4).map(MotionLearningProtocolV2.oppositeLabel), [1, 0, 3, 2])
        XCTAssertThrowsError(try MotionLearningProtocolV2.oppositeLabel(4))
    }

    func test_defaultGainMatchesProtectedV1FeatureKernelExactly() throws {
        let graph = try VisualSNNGraph.bundled()
        for arm in MotionExperimentArm.allCases {
            let legacy = try LegacyMotionCircuitV1(graph: graph, arm: arm)
            let current = try MotionCircuit(graph: graph, arm: arm)
            for index in 0..<4 {
                let clip = MotionDirectionTask.clip(seed: 11, split: .train, index: index)
                XCTAssertEqual(try current.features(clip), try legacy.features(clip))
            }
        }
    }
}
