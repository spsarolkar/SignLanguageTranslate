import Foundation
import CryptoKit

struct PopulationActivity: Codable {
    var cells = 0, spikes = 0, activeCellClipPairs = 0, clipsWithSpikes = 0, clippedVoltages = 0
    var peakPreResetVoltage = 0.0
    var spikeFraction = 0.0

    mutating func add(_ value: ActivityCounter, clips: Int) {
        cells = value.cells; spikes += value.spikes; activeCellClipPairs += value.activeCells
        if value.spikes > 0 { clipsWithSpikes += 1 }
        clippedVoltages += value.clippedVoltages
        peakPreResetVoltage = max(peakPreResetVoltage, value.peakPreResetVoltage)
        spikeFraction = cells > 0 ? Double(spikes) / Double(cells * 18 * clips) : 0
    }
}

struct RawFeatureMoments {
    private var count = 0
    private var means: [Double], sums: [Double]
    init(width: Int) { means = Array(repeating: 0, count: width); sums = means }
    mutating func add(_ row: [Double]) throws {
        guard !row.isEmpty, row.count == means.count, row.allSatisfy(\.isFinite) else {
            throw ExperimentQueueError.invalid("Invalid raw readout")
        }
        count += 1
        for index in row.indices {
            let delta = row[index] - means[index]
            means[index] += delta / Double(count)
            sums[index] += delta * (row[index] - means[index])
        }
    }
    var meanVariance: Double { count > 0 ? max(0, sums.reduce(0, +) / Double(count * means.count)) : 0 }
}

struct CalibrationCase: Codable {
    let gain: Double, arm: MotionExperimentArm, seed: UInt64
    var id: String { "gain-\(gain)/\(arm.rawValue)/seed-\(seed)" }
    var status = "pending", error: String?
    var completedClips = 0, nonzeroOutputClips = 0, zeroOutputClips = 0, baselineParityChecks = 0, clippedVoltages = 0
    var meanRawFeatureVariance = 0.0, noninputSpikeFraction = 0.0, elapsedSeconds = 0.0
    var rawNormMinimum = 0.0, rawNormMaximum = 0.0, rawNormMean = 0.0
    var inputSHA256: String?
    var input = PopulationActivity(), internalCells = PopulationActivity(), output = PopulationActivity()
    var byType = [String: PopulationActivity]()
    var passesActivityScreen: Bool {
        status == "completed" && completedClips == 128 &&
        Double(nonzeroOutputClips) / 128 >= 0.95 && meanRawFeatureVariance.isFinite && meanRawFeatureVariance > 1e-8 &&
        noninputSpikeFraction.isFinite && noninputSpikeFraction > 0 && noninputSpikeFraction <= 0.25 && clippedVoltages == 0
    }
}

struct CalibrationReport: Codable {
    var schema = 1, protocolID = "motion-signal-calibration-v1", status = "pending"
    var split = "train", labelsUsed = false, optimizerUpdates = 0
    var deadlineSeconds = 300, elapsedSeconds = 0.0, error: String?
    var nominatedGain: Double?
    var cases = CalibrationRunner.identities()
    var provenance = [String: String]()
    var decision = "Incomplete calibration; no candidate nominated"
    var finishedUTC: String?
    var screen: [String: Double] = ["minimumNonzeroFractionInclusive": 0.95, "minimumRawVarianceExclusive": 1e-8,
        "minimumNoninputSpikeFractionExclusive": 0, "maximumNoninputSpikeFractionInclusive": 0.25, "maximumClippedVoltages": 0]
}

enum CalibrationRunner {
    static let gains: [Double] = [0.3, 0.6, 0.9, 1.2]
    static let seeds: [UInt64] = [11, 29, 47]
    static func identities() -> [CalibrationCase] {
        gains.flatMap { gain in [MotionExperimentArm.fly, .shuffled].flatMap { arm in
            seeds.map { CalibrationCase(gain: gain, arm: arm, seed: $0) }
        } }
    }
    static func verifyBaseline(_ actual: [Double], expected: [Double]) throws {
        guard actual == expected else { throw ExperimentQueueError.invalid("Exact motion-v1 feature parity failed") }
    }
    static func recordInput(_ digest: String, seed: UInt64, known: inout [UInt64: String]) throws {
        if let previous = known[seed], previous != digest {
            throw ExperimentQueueError.invalid("Input digest differs across gains/wiring")
        }
        known[seed] = digest
    }
    static func nominate(_ cases: [CalibrationCase]) -> Double? {
        let ids = cases.map(\.id)
        guard cases.count == 24, Set(ids).count == 24, Set(ids) == Set(identities().map(\.id)),
              cases.allSatisfy({ $0.status == "completed" && $0.completedClips == 128 &&
                  $0.meanRawFeatureVariance.isFinite && $0.noninputSpikeFraction.isFinite &&
                  ($0.gain != 0.3 || $0.baselineParityChecks == 128) }) else { return nil }
        return gains.first { gain in
            cases.filter { $0.gain == gain && $0.arm == .fly }.allSatisfy(\.passesActivityScreen)
        }
    }

    static func run(graph: VisualSNNGraph, secondsElapsed: () -> Double) -> CalibrationReport {
        var report = CalibrationReport()
        var matchedInputs = [UInt64: String]()
        for index in report.cases.indices {
            var item = report.cases[index]
            var hash = SHA256(); hash.update(data: Data("gray32x32-t18-intensity-on-off-hex-v1".utf8))
            var moments = RawFeatureMoments(width: graph.outputIndices.count * 2)
            var started = 0.0
            do {
                let first = secondsElapsed()
                guard first.isFinite && first >= 0 else { throw ExperimentQueueError.invalid("Invalid elapsed clock") }
                started = first
                let circuit = try DiagnosticCircuit(graph: graph, arm: item.arm)
                let reference = try MotionCircuit(graph: graph, arm: item.arm)
                for clipIndex in 0..<128 {
                    let elapsed = secondsElapsed()
                    guard elapsed.isFinite && elapsed >= 0 else { throw ExperimentQueueError.invalid("Invalid elapsed clock") }
                    guard elapsed < 300 else { throw RunError.expired }
                    let clip = MotionDirectionTask.clip(seed: item.seed, split: .train, index: clipIndex)
                    let activity = try circuit.trace(frames: clip.frames, frameCount: 18, gain: item.gain)
                    if item.gain == 0.3 {
                        try verifyBaseline(activity.normalized, expected: reference.features(clip))
                        item.baselineParityChecks += 1
                    }
                    hash.update(data: Data(clip.id.utf8))
                    clip.frames.withUnsafeBytes { hash.update(data: Data($0)) }
                    try moments.add(activity.raw)
                    item.completedClips += 1
                    if activity.normalized.contains(where: { $0 != 0 }) { item.nonzeroOutputClips += 1 }
                    else { item.zeroOutputClips += 1 }
                    item.meanRawFeatureVariance = moments.meanVariance
                    let norm = sqrt(activity.raw.reduce(0) { $0 + $1 * $1 })
                    item.rawNormMinimum = item.completedClips == 1 ? norm : min(item.rawNormMinimum, norm)
                    item.rawNormMaximum = max(item.rawNormMaximum, norm)
                    item.rawNormMean += (norm - item.rawNormMean) / Double(item.completedClips)
                    item.input.add(activity.input, clips: item.completedClips)
                    item.internalCells.add(activity.internalCells, clips: item.completedClips)
                    item.output.add(activity.output, clips: item.completedClips)
                    for (type, stats) in activity.byType { item.byType[type, default: PopulationActivity()].add(stats, clips: item.completedClips) }
                    item.clippedVoltages = item.input.clippedVoltages + item.internalCells.clippedVoltages + item.output.clippedVoltages
                    let count = item.internalCells.cells + item.output.cells
                    item.noninputSpikeFraction = count > 0 ? Double(item.internalCells.spikes + item.output.spikes) / Double(count * 18 * item.completedClips) : 0
                }
                let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                try recordInput(digest, seed: item.seed, known: &matchedInputs)
                item.inputSHA256 = digest
                let elapsed = secondsElapsed()
                guard elapsed.isFinite && elapsed >= 0 else { throw ExperimentQueueError.invalid("Invalid elapsed clock") }
                guard elapsed < 300 else { throw RunError.expired }
                item.elapsedSeconds = max(0, elapsed - started); item.status = "completed"
                report.elapsedSeconds = elapsed; report.cases[index] = item
                print("Completed gain=\(item.gain) arm=\(item.arm.rawValue) seed=\(item.seed) nonzero=\(item.nonzeroOutputClips)/128")
            } catch {
                item.status = error is RunError ? "timedOut" : "failed"
                item.error = error.localizedDescription
                item.inputSHA256 = hash.finalize().map { String(format: "%02x", $0) }.joined()
                let elapsed = secondsElapsed()
                if elapsed.isFinite && elapsed >= 0 {
                    report.elapsedSeconds = elapsed; item.elapsedSeconds = max(0, elapsed - started)
                }
                report.cases[index] = item; report.status = item.status; report.error = item.error
                return report
            }
        }
        report.status = "completed"; report.nominatedGain = nominate(report.cases)
        report.decision = report.nominatedGain.map { "Training-only activity candidate: gain \($0); apply identically to shuffled. No accuracy claim or device admission." }
            ?? "No tested gain passes every fly training seed; stop without wider search."
        return report
    }
    enum RunError: LocalizedError {
        case expired
        var errorDescription: String? { "Five-minute calibration deadline expired" }
    }
}
