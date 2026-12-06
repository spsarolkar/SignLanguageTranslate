import SwiftData
import XCTest
@testable import SignLanguageTranslate

@MainActor
final class StratifiedDatasetSplitterTests: XCTestCase {
    func testAppliesThreeWaySplitOnlyToSelectedDataset() throws {
        let (container, context) = try TestContainerFactory.makeContainerWithContext()
        let dog = Label(name: "Dog", type: .word)
        let bird = Label(name: "Bird", type: .word)
        let dogs = (0..<20).map { insert("dog-\($0)", labels: [dog], in: context) }
        let birds = (0..<2).map { insert("bird-\($0)", labels: [bird], in: context) }
        let missing = insert("missing", labels: [], in: context)
        let ambiguous = insert("ambiguous", labels: [dog, bird], in: context)
        let unrelated = insert("elsewhere", dataset: "Other", labels: [dog], in: context)
        try context.save()

        let summary = try StratifiedDatasetSplitter.performSplit(context: context, datasetName: "Fixture")

        XCTAssertEqual(summary.train, 17)
        XCTAssertEqual(summary.validation, 2)
        XCTAssertEqual(summary.test, 3)
        XCTAssertEqual(summary.skipped, 2)
        XCTAssertEqual(summary.signsWithoutTest, 0)
        XCTAssertEqual(Set(dogs.compactMap(\.split)), ["train", "validation", "test"])
        XCTAssertEqual(Set(birds.compactMap(\.split)), ["train", "test"])
        XCTAssertNil(missing.split)
        XCTAssertNil(ambiguous.split)
        XCTAssertEqual(unrelated.split, "validation")

        let savedContext = ModelContext(container)
        let savedSamples = try savedContext.fetch(FetchDescriptor<VideoSample>())
        let expected = Dictionary(uniqueKeysWithValues: (dogs + birds).map { ($0.localPath, $0.split) })
        let actual = Dictionary(uniqueKeysWithValues: savedSamples.filter { expected.keys.contains($0.localPath) }.map { ($0.localPath, $0.split) })
        XCTAssertEqual(actual, expected)
    }

    func testRebuildKeepsMembershipAcrossFreshRecordsAndInsertionOrder() throws {
        func assignments(for indices: [Int]) throws -> [String: String] {
            let (container, context) = try TestContainerFactory.makeContainerWithContext()
            let dog = Label(name: "Dog", type: .word)
            let samples = indices.map { insert("dog-\($0)", labels: [dog], in: context) }
            try context.save()
            _ = try StratifiedDatasetSplitter.performSplit(context: context, datasetName: "Fixture")
            withExtendedLifetime(container) {}
            return try Dictionary(uniqueKeysWithValues: samples.map { sample in
                (sample.localPath, try XCTUnwrap(sample.split))
            })
        }
        let indices = Array(0..<20)
        XCTAssertEqual(try assignments(for: indices), try assignments(for: Array(indices.reversed())))
    }

    func testDuplicateSourcePathsFailBeforeReplacingSavedAssignments() throws {
        let (container, context) = try TestContainerFactory.makeContainerWithContext()
        let dog = Label(name: "Dog", type: .word)
        let first = insert("duplicate", labels: [dog], in: context)
        let second = insert("duplicate", labels: [dog], in: context)
        second.split = "test"
        try context.save()

        XCTAssertThrowsError(try StratifiedDatasetSplitter.performSplit(context: context, datasetName: "Fixture"))
        XCTAssertEqual(first.split, "validation")
        XCTAssertEqual(second.split, "test")
        withExtendedLifetime(container) {}
    }

    private func insert(_ name: String, dataset: String = "Fixture", labels: [Label], in context: ModelContext) -> VideoSample {
        let sample = VideoSample(localPath: "\(dataset)/\(name).mov", datasetName: dataset)
        sample.labels = labels
        sample.split = "validation"
        context.insert(sample)
        return sample
    }
}
