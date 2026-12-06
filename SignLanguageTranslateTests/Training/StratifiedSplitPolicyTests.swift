import XCTest
@testable import SignLanguageTranslate

final class StratifiedSplitPolicyTests: XCTestCase {
    func testEachWordWithEnoughClipsAppearsInAllThreeSplits() throws {
        let clips = (1...22).flatMap { support in
            (0..<support).map { index in
                StratifiedSplitPolicy.Clip(id: "\(support)-\(index)", word: "Word \(support)")
            }
        }
        let assignments = try StratifiedSplitPolicy.assign(
            clips, percentages: .init(train: 80, validation: 10, test: 10), seed: 42
        )
        XCTAssertEqual(assignments.count, clips.count)
        for support in 1...22 {
            let splits = Set((0..<support).compactMap { assignments["\(support)-\($0)"] })
            switch support {
            case 1: XCTAssertEqual(splits, [.train])
            case 2: XCTAssertEqual(splits, [.train, .test])
            default: XCTAssertEqual(splits, [.train, .validation, .test])
            }
        }
        // The original allocator gave a 20-clip word zero test clips.
        XCTAssertEqual((0..<20).filter { assignments["20-\($0)"] == .test }.count, 2)
    }

    func testSplitIsIndependentOfInputOrder() throws {
        let clips = (0..<20).map { StratifiedSplitPolicy.Clip(id: "clip-\($0)", word: "Word") }
        let percentages = StratifiedSplitPolicy.defaultPercentages
        let forward = try StratifiedSplitPolicy.assign(clips, percentages: percentages, seed: 42)
        let backward = try StratifiedSplitPolicy.assign(Array(clips.reversed()), percentages: percentages, seed: 42)
        XCTAssertEqual(forward, backward)
        XCTAssertNotEqual(forward, try StratifiedSplitPolicy.assign(clips, percentages: percentages, seed: 43))
    }

    func testInvalidRatiosAndRepeatedIdentityFailBeforeAssignment() throws {
        let clip = StratifiedSplitPolicy.Clip(id: "clip", word: "Word")
        XCTAssertThrowsError(try StratifiedSplitPolicy.assign(
            [clip], percentages: .init(train: 80, validation: 20, test: 0), seed: 42
        ))
        XCTAssertThrowsError(try StratifiedSplitPolicy.assign(
            [clip], percentages: .init(train: 80, validation: 10, test: 20), seed: 42
        ))
        XCTAssertThrowsError(try StratifiedSplitPolicy.assign(
            [clip, clip], percentages: StratifiedSplitPolicy.defaultPercentages, seed: 42
        ))
    }
}
