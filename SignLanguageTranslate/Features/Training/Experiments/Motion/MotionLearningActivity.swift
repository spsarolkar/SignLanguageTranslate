import Foundation

nonisolated struct MotionNeuronCounter: Codable, Equatable, Sendable {
    var cells = 0, spikes = 0, activeCells = 0, clippedVoltages = 0
    var peakPreResetVoltage = 0.0
    mutating func merge(_ other: Self) {
        cells += other.cells; spikes += other.spikes; activeCells += other.activeCells; clippedVoltages += other.clippedVoltages
        peakPreResetVoltage = max(peakPreResetVoltage, other.peakPreResetVoltage)
    }
}
nonisolated struct MotionClipActivity: Sendable {
    var input = MotionNeuronCounter(), internalCells = MotionNeuronCounter(), output = MotionNeuronCounter()
    var byType: [String: MotionNeuronCounter] = [:]
}
nonisolated struct MotionCircuitObservation: Sendable {
    let raw: [Double], features: [Double]
    let activity: MotionClipActivity?
}
nonisolated struct MotionFeatureMoments: Sendable {
    private(set) var count = 0
    private var mean: [Double], m2: [Double]
    init(width: Int) { mean = Array(repeating: 0, count: max(0, width)); m2 = mean }
    mutating func add(_ row: [Double]) throws {
        guard !row.isEmpty, row.count == mean.count, row.allSatisfy(\.isFinite) else { throw ExperimentQueueError.invalid("Invalid raw motion features") }
        count += 1
        for i in row.indices { let delta = row[i] - mean[i]; mean[i] += delta / Double(count); m2[i] += delta * (row[i] - mean[i]) }
    }
    var meanVariance: Double { count > 0 ? max(0, m2.reduce(0, +) / Double(count * mean.count)) : 0 }
}
nonisolated struct MotionPopulationActivity: Codable, Equatable, Sendable {
    var cells = 0, spikes = 0, activeCellClipPairs = 0, clipsWithSpikes = 0, clippedVoltages = 0
    var peakPreResetVoltage = 0.0
    mutating func add(_ counter: MotionNeuronCounter) {
        cells = counter.cells; spikes += counter.spikes; activeCellClipPairs += counter.activeCells
        if counter.spikes > 0 { clipsWithSpikes += 1 }
        clippedVoltages += counter.clippedVoltages
        peakPreResetVoltage = max(peakPreResetVoltage, counter.peakPreResetVoltage)
    }
}
nonisolated struct MotionActivitySummary: Codable, Equatable, Sendable {
    var clips = 0, nonzeroClips = 0, clippedVoltages = 0
    var rawMeanVariance = 0.0, noninputSpikeFraction = 0.0
    var input = MotionPopulationActivity(), internalCells = MotionPopulationActivity(), output = MotionPopulationActivity()
    var byType: [String: MotionPopulationActivity] = [:]
    var passesTrainingScreen: Bool {
        clips == 128 && (0...128).contains(nonzeroClips) && Double(nonzeroClips) / 128 >= 0.95 && rawMeanVariance.isFinite && rawMeanVariance > 1e-8 &&
        noninputSpikeFraction.isFinite && noninputSpikeFraction > 0 && noninputSpikeFraction <= 0.25 && clippedVoltages == 0
    }
}
nonisolated struct MotionActivityAccumulator: Sendable {
    private var moments: MotionFeatureMoments
    private(set) var summary = MotionActivitySummary()
    init(width: Int) { moments = MotionFeatureMoments(width: width) }
    mutating func add(_ observation: MotionCircuitObservation) throws {
        try moments.add(observation.raw)
        summary.clips += 1
        if observation.features.contains(where: { $0 != 0 }) { summary.nonzeroClips += 1 }
        summary.rawMeanVariance = moments.meanVariance
        if let activity = observation.activity {
            summary.input.add(activity.input); summary.internalCells.add(activity.internalCells); summary.output.add(activity.output)
            for (type, counter) in activity.byType { summary.byType[type, default: MotionPopulationActivity()].add(counter) }
        }
        summary.clippedVoltages = summary.input.clippedVoltages + summary.internalCells.clippedVoltages + summary.output.clippedVoltages
        let cells = summary.internalCells.cells + summary.output.cells
        summary.noninputSpikeFraction = cells > 0 ? Double(summary.internalCells.spikes + summary.output.spikes) / Double(cells * 18 * summary.clips) : 0
    }
}
