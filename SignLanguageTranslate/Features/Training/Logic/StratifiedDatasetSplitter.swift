import Foundation
import SwiftData

/// Applies a reproducible split to the clips in one dataset.
@MainActor
public struct StratifiedDatasetSplitter {
    struct Summary {
        let datasetName: String
        let train: Int
        let validation: Int
        let test: Int
        let skipped: Int
        let signsWithoutTest: Int
    }

    static func performSplit(
        context: ModelContext,
        datasetName: String,
        percentages: StratifiedSplitPolicy.Percentages = StratifiedSplitPolicy.defaultPercentages,
        seed: UInt64 = StratifiedSplitPolicy.defaultSeed
    ) throws -> Summary {
        let samples = try context.fetch(ModelQueries.videoSamples(forDataset: datasetName))
        let records = samples.map { sample in
            let id = StratifiedSplitPolicy.clipID(dataset: sample.datasetName, path: sample.localPath)
            let word = (try? TrainingWordTarget.resolve(sample, requiresEmbedding: false))?.name
            return (sample: sample, id: id, word: word)
        }
        guard Set(records.map(\.id)).count == records.count else {
            throw TrainingEvaluationError.invalid("This dataset has multiple records for the same source video path.")
        }
        let clips = records.compactMap { record in
            record.word.map { StratifiedSplitPolicy.Clip(id: record.id, word: $0) }
        }
        guard !clips.isEmpty else {
            throw TrainingEvaluationError.invalid("This dataset has no clips with a single word label.")
        }
        let assignments = try StratifiedSplitPolicy.assign(clips, percentages: percentages, seed: seed)
        let originalSplits = records.map { $0.sample.split }
        for record in records {
            record.sample.split = assignments[record.id]?.rawValue
        }
        do {
            try context.save()
        } catch {
            for (record, originalSplit) in zip(records, originalSplits) {
                record.sample.split = originalSplit
            }
            throw error
        }

        let counts = Dictionary(grouping: assignments.values, by: { $0 }).mapValues(\.count)
        let testWords = Set(clips.filter { assignments[$0.id] == .test }.map(\.word))
        return Summary(
            datasetName: datasetName,
            train: counts[.train, default: 0],
            validation: counts[.validation, default: 0],
            test: counts[.test, default: 0],
            skipped: samples.count - clips.count,
            signsWithoutTest: Set(clips.map(\.word)).subtracting(testWords).count
        )
    }

    /// Clear all split assignments
    public static func resetSplits(context: ModelContext) throws {
        let descriptor = FetchDescriptor<VideoSample>()
        let allSamples = try context.fetch(descriptor)
        for sample in allSamples {
            sample.split = nil
        }
        try context.save()
    }
}
