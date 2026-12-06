import Foundation
import CryptoKit

enum CalibrationSelfTests {
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw ExperimentQueueError.invalid("SELF-TEST: " + message) }
    }

    static func chain() throws -> DiagnosticCircuit {
        try DiagnosticCircuit(types: ["L1", "T4a"],
            inputs: [DiagnosticInput(node: 0, pixel: 0, type: "L1")], outputs: [1],
            edges: [MotionCircuit.Edge(source: 0, destination: 1, strength: 1)])
    }

    static func frames() -> [Float] {
        var values = Array(repeating: Float(0), count: 3 * 1024)
        for time in 0..<3 { values[time * 1024] = 1 }
        return values
    }

    static func run(graph: VisualSNNGraph) throws {
        let circuit = try chain()
        let a = try circuit.trace(frames: frames(), frameCount: 3, gain: 0.3)
        try expect(a.input.spikes == 3 && a.output.spikes == 0, "Spike propagation counts differ")
        try expect(a.input.activeCells == 1 && a.output.activeCells == 0, "Active cell counts differ")
        try expect(abs(a.raw[1] - 0.54) < 1e-12 && a.raw[0] == 0, "Three-frame passive output must be [0,0.54]")
        try expect(a.normalized == [0, 1], "Passive output normalization differs")
        try expect(abs(a.output.peakPreResetVoltage - 0.54) < 1e-12, "Output voltage peak differs")
        try expect(a.byType["L1"]?.spikes == 3 && a.byType["T4a"]?.spikes == 0, "Per-type counts differ")

        let b = try circuit.trace(frames: frames(), frameCount: 3, gain: 1.2)
        try expect(b.output.spikes == 2 && b.output.activeCells == 1, "Delayed output/reset counts differ")
        try expect(abs(b.raw[0] - 2.0 / 3) < 1e-12 && b.raw[1] == 0, "Spikes must reset final voltage")
        try expect(b.normalized == [1, 0], "Spiking output normalization differs")

        let deeper = try DiagnosticCircuit(types: ["L1", "Mi1", "T4a"],
            inputs: [DiagnosticInput(node: 0, pixel: 0, type: "L1")], outputs: [2],
            edges: [MotionCircuit.Edge(source: 0, destination: 1, strength: 1),
                    MotionCircuit.Edge(source: 1, destination: 2, strength: 1)])
        let deep = try deeper.trace(frames: frames(), frameCount: 3, gain: 1.2)
        try expect(deep.input.spikes == 3 && deep.internalCells.spikes == 2 && deep.output.spikes == 1,
                   "Three-layer spike counts must be 3/2/1")
        try expect(deep.internalCells.cells == 1 && deep.internalCells.activeCells == 1 && deep.byType["Mi1"]?.spikes == 2,
                   "Intermediate population/type activity was lost")
        try expect(abs(deep.internalCells.peakPreResetVoltage - 1.2) < 1e-12 && deep.internalCells.clippedVoltages == 0,
                   "Intermediate voltage/clipping counters differ")
        try expect(abs(deep.raw[0] - 1.0 / 3) < 1e-12 && deep.raw[1] == 0,
                   "Three-layer output must be [1/3,0]")
        let passiveDeep = try deeper.trace(frames: frames(), frameCount: 3, gain: 0.3)
        try expect(passiveDeep.raw == [0, 0] && abs(passiveDeep.internalCells.peakPreResetVoltage - 0.54) < 1e-12,
                   "Silent output must not hide passive intermediate voltage")

        let clipped = try circuit.trace(frames: frames(), frameCount: 3, gain: 10)
        try expect(clipped.output.clippedVoltages == 2, "Clipped voltages were not counted")
        try expect(clipped.output.peakPreResetVoltage == 5, "Voltage clamp differs")
        var invalid = frames(); invalid[0] = .nan
        do { _ = try circuit.trace(frames: invalid, frameCount: 3, gain: 0.3); throw TestFailure.missingRejection }
        catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        do { _ = try circuit.trace(frames: [1], frameCount: 3, gain: 0.3); throw TestFailure.missingRejection }
        catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        do {
            _ = try DiagnosticCircuit(types: ["L1", "T4a"], inputs: [DiagnosticInput(node: 3, pixel: 0, type: "L1")], outputs: [1], edges: [])
            throw TestFailure.missingRejection
        } catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        try calibrationContracts()
        try partialProgress(graph: graph)
        let expired = CalibrationRunner.run(graph: graph, secondsElapsed: { 301 })
        try expect(expired.status == "timedOut" && expired.cases.count == 24, "Timeout must preserve every case")
        try expect(expired.cases[0].status == "timedOut" && expired.cases[0].completedClips == 0,
                   "Deadline must be checked before generating a clip")
        try expect(expired.cases.dropFirst().allSatisfy { $0.status == "pending" } && expired.nominatedGain == nil,
                   "Timeout must not continue or select")
        _ = try JSONEncoder().encode(expired)
        var invalidClockCalls = 0
        let invalidClock = CalibrationRunner.run(graph: graph, secondsElapsed: {
            invalidClockCalls += 1; return invalidClockCalls == 1 ? .nan : 0
        })
        try expect(invalidClock.status == "failed", "Invalid clock must fail closed")
        _ = try JSONEncoder().encode(invalidClock)
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("calibration-export-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("report.json")
        try CalibrationCLI.publish(expired, to: target)
        let original = try Data(contentsOf: target)
        do { try CalibrationCLI.publish(expired, to: target); throw TestFailure.missingRejection }
        catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        try expect(try Data(contentsOf: target) == original, "Publishing must never replace an existing report")
        let canonicalDirectory = URL(fileURLWithPath: "/private/tmp/calibration-canonical-\(UUID())")
        defer { try? FileManager.default.removeItem(at: canonicalDirectory) }
        let canonicalTarget = canonicalDirectory.appendingPathComponent("report.json")
        try CalibrationCLI.publish(expired, to: canonicalTarget)
        try expect(FileManager.default.fileExists(atPath: canonicalTarget.path), "Canonical /private/tmp alias must work with a new parent")
        let redirect = canonicalDirectory.appendingPathComponent("redirect")
        try FileManager.default.createSymbolicLink(atPath: redirect.path, withDestinationPath: "/Users")
        do { try CalibrationCLI.publish(expired, to: redirect.appendingPathComponent("unwanted-calibration.json")); throw TestFailure.missingRejection }
        catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        let corruptGraph = directory.appendingPathComponent("corrupt-graph.json")
        try Data("{}".utf8).write(to: corruptGraph)
        do { _ = try VisualSNNGraph.load(corruptGraph); throw TestFailure.missingRejection }
        catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        print("PASS: finite partial timeout export and immutable report publication")
        print("PASS: hand-calculated propagation, reset, activity, clipping and invalid-input checks")
    }

    static func partialProgress(graph: VisualSNNGraph) throws {
        // Three full cases each read start + 128 clip boundaries + end.
        // Then allow start + two clip boundaries in the first shuffled case.
        let readsBeforeFailure = 3 * (128 + 2) + 3
        var expectedHash = SHA256()
        expectedHash.update(data: Data("gray32x32-t18-intensity-on-off-hex-v1".utf8))
        for index in 0..<2 {
            let clip = MotionDirectionTask.clip(seed: 11, split: .train, index: index)
            expectedHash.update(data: Data(clip.id.utf8))
            clip.frames.withUnsafeBytes { expectedHash.update(data: Data($0)) }
        }
        let digest = expectedHash.finalize().map { String(format: "%02x", $0) }.joined()
        for ending in [301.0, Double.nan] {
            var reads = 0
            let report = CalibrationRunner.run(graph: graph, secondsElapsed: {
                reads += 1; return reads <= readsBeforeFailure ? 0 : ending
            })
            try expect(report.status == (ending.isFinite ? "timedOut" : "failed") && report.cases.count == 24,
                       "Partial failure must retain all24 identities and its actual reason")
            try expect(report.cases.prefix(3).allSatisfy { $0.status == "completed" }, "Completed cases were discarded")
            let partial = report.cases[3]
            try expect(partial.completedClips == 2 && partial.status == report.status && partial.baselineParityChecks == 2,
                       "Partial progress or baseline comparisons were discarded")
            try expect(partial.nonzeroOutputClips == 2 && partial.meanRawFeatureVariance > 0 && partial.rawNormMinimum > 0,
                       "Partial readout moments/norms were discarded")
            try expect(partial.input.spikes > 0 && partial.byType["L1"]!.spikes > 0 && partial.inputSHA256 == digest,
                       "Partial population/type counters or input digest were discarded")
            try expect(report.cases.dropFirst(4).allSatisfy { $0.status == "pending" } && report.nominatedGain == nil,
                       "Partial failure must not continue or nominate")
            _ = try JSONEncoder().encode(report)
        }
        print("PASS: partial timeout/error preserve completed cases, moments, counters, digests and pending identities")
    }

    static func calibrationContracts() throws {
        var cases = CalibrationRunner.identities()
        try expect(cases.count == 24 && Set(cases.map(\.id)).count == 24, "Fixed cases are missing or duplicated")
        for index in cases.indices {
            cases[index].status = "completed"; cases[index].completedClips = 128
            cases[index].nonzeroOutputClips = 128; cases[index].meanRawFeatureVariance = 2e-8
            cases[index].noninputSpikeFraction = 0.1
            cases[index].baselineParityChecks = cases[index].gain == 0.3 ? 128 : 0
        }
        try expect(CalibrationRunner.nominate(cases) == 0.3, "Must select the smallest viable shared gain")
        let weak = cases.firstIndex { $0.arm == .fly && $0.gain == 0.3 && $0.seed == 47 }!
        var altered = cases; altered[weak].nonzeroOutputClips = 121
        try expect(CalibrationRunner.nominate(altered) == 0.6, "All fly seeds must pass coverage")
        altered[weak].nonzeroOutputClips = 122
        try expect(CalibrationRunner.nominate(altered) == 0.3, "Coverage passing 95 percent was rejected")
        altered = cases; altered[weak].meanRawFeatureVariance = 1e-8
        try expect(CalibrationRunner.nominate(altered) == 0.6, "Variance must be strictly greater than the cutoff")
        altered = cases; altered[weak].noninputSpikeFraction = 0
        try expect(CalibrationRunner.nominate(altered) == 0.6, "Silent noninput population cannot pass")
        altered[weak].noninputSpikeFraction = 0.25
        try expect(CalibrationRunner.nominate(altered) == 0.3, "Upper spike boundary is inclusive")
        altered[weak].noninputSpikeFraction = 0.25001
        try expect(CalibrationRunner.nominate(altered) == 0.6, "Overspiking population cannot pass")
        altered = cases; altered[weak].clippedVoltages = 1
        try expect(CalibrationRunner.nominate(altered) == 0.6, "Clipping cannot pass")
        altered = cases; altered[0].status = "pending"
        try expect(CalibrationRunner.nominate(altered) == nil, "Partial runs must not nominate a candidate")
        try expect(CalibrationRunner.nominate(Array(cases.dropLast())) == nil, "Missing controls must block selection")
        altered = cases; altered[0].meanRawFeatureVariance = .nan
        try expect(CalibrationRunner.nominate(altered) == nil, "Nonfinite metrics must fail closed")
        do { try CalibrationRunner.verifyBaseline([0, 1], expected: [1, 0]); throw TestFailure.missingRejection }
        catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        var moments = RawFeatureMoments(width: 2)
        try moments.add([1, 2]); try moments.add([3, 4])
        try expect(abs(moments.meanVariance - 1) < 1e-12, "Population variance of [1,3]/[2,4] must be 1")
        var known = [UInt64: String]()
        try CalibrationRunner.recordInput("same-pixel-input", seed: 11, known: &known)
        try CalibrationRunner.recordInput("same-pixel-input", seed: 11, known: &known)
        try CalibrationRunner.recordInput("different-seed-input", seed: 29, known: &known)
        do { try CalibrationRunner.recordInput("changed-pixel-input", seed: 11, known: &known); throw TestFailure.missingRejection }
        catch TestFailure.missingRejection { throw TestFailure.missingRejection }
        catch { }
        try expect(known[11] == "same-pixel-input", "Mismatched input must not replace reference identity")
        print("PASS: complete-case selection, strict boundaries, parity and raw-variance checks")
    }

    enum TestFailure: Error { case missingRejection }
}
