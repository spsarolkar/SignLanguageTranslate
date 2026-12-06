import Foundation

struct DiagnosticInput { let node: Int; let pixel: Int; let type: String }
struct ActivityCounter: Codable {
    var cells = 0, spikes = 0, activeCells = 0, clippedVoltages = 0
    var peakPreResetVoltage = 0.0
}
struct ClipActivity {
    let raw: [Double], normalized: [Double]
    let byType: [String: ActivityCounter]
    let input: ActivityCounter, internalCells: ActivityCounter, output: ActivityCounter
}

struct DiagnosticCircuit {
    let types: [String], inputs: [DiagnosticInput], outputs: [Int], edges: [MotionCircuit.Edge]

    init(types: [String], inputs: [DiagnosticInput], outputs: [Int], edges: [MotionCircuit.Edge]) throws {
        guard !types.isEmpty, !inputs.isEmpty, !outputs.isEmpty,
              Set(inputs.map(\.node)).count == inputs.count, Set(outputs).count == outputs.count,
              Set(inputs.map(\.node)).isDisjoint(with: outputs),
              inputs.allSatisfy({ types.indices.contains($0.node) && (0..<1024).contains($0.pixel) && ["L1", "L2", "L3"].contains($0.type) }),
              outputs.allSatisfy({ types.indices.contains($0) }),
              edges.allSatisfy({ types.indices.contains($0.source) && types.indices.contains($0.destination) && $0.source != $0.destination && $0.strength.isFinite && $0.strength > 0 }) else {
            throw ExperimentQueueError.invalid("Invalid diagnostic circuit")
        }
        self.types = types; self.inputs = inputs; self.outputs = outputs; self.edges = edges
    }

    init(graph: VisualSNNGraph, arm: MotionExperimentArm) throws {
        try graph.validate()
        guard arm != .direct else { throw ExperimentQueueError.invalid("Calibration requires a wiring arm") }
        let scale = Double(graph.radius + graph.halo)
        let mapped = graph.inputIndices.map { node -> DiagnosticInput in
            let cell = graph.nodes[node], column = cell.column!
            let q = Double(column[0] - graph.center[0]), r = Double(column[1] - graph.center[1])
            let x = max(0, min(31, Int((15.5 + 11 * q / scale).rounded())))
            let y = max(0, min(31, Int((15.5 - 11 * (r - q * 0.5) * sqrt(3) / (2 * scale)).rounded())))
            return DiagnosticInput(node: node, pixel: y * 32 + x, type: cell.type)
        }
        let rows = arm == .shuffled ? graph.shuffled : graph.connectome
        var incoming = Array(repeating: 0.0, count: graph.count)
        for row in rows { incoming[row[1]] += Double(row[2]) }
        let normalized = rows.map { MotionCircuit.Edge(source: $0[0], destination: $0[1], strength: Double($0[2]) / max(1, incoming[$0[1]])) }
        try self.init(types: graph.nodes.map(\.type), inputs: mapped, outputs: graph.outputIndices, edges: normalized)
    }

    func trace(frames: [Float], frameCount: Int, gain: Double) throws -> ClipActivity {
        guard (1...18).contains(frameCount), frames.count == frameCount * 1024,
              frames.allSatisfy(\.isFinite), gain.isFinite, gain >= 0 else {
            throw ExperimentQueueError.invalid("Invalid diagnostic frames or gain")
        }
        let inputNodes = Set(inputs.map(\.node)), outputNodes = Set(outputs)
        var membrane = Array(repeating: 0.0, count: types.count), spikes = membrane
        var totals = Array(repeating: 0.0, count: outputs.count)
        var counters = Array(repeating: ActivityCounter(cells: 1), count: types.count)
        for time in 0..<frameCount {
            var drive = Array(repeating: 0.0, count: types.count)
            for input in inputs {
                let current = Double(frames[time * 1024 + input.pixel])
                let previous = time == 0 ? 0 : Double(frames[(time - 1) * 1024 + input.pixel])
                let value = input.type == "L1" ? current : (input.type == "L2" ? max(current - previous, 0) : max(previous - current, 0))
                drive[input.node] = 2 * value
            }
            let recurrence = MotionCircuit.propagate(spikes, edges: edges, count: types.count)
            for node in types.indices {
                let rawVoltage = 0.8 * membrane[node] + drive[node] + gain * recurrence[node]
                guard rawVoltage.isFinite else { throw ExperimentQueueError.invalid("Nonfinite diagnostic voltage") }
                let voltage = min(5, max(-5, rawVoltage))
                counters[node].peakPreResetVoltage = max(counters[node].peakPreResetVoltage, voltage)
                if rawVoltage > 5 || rawVoltage < -5 { counters[node].clippedVoltages += 1 }
                spikes[node] = voltage >= 1 ? 1 : 0
                membrane[node] = voltage * (1 - spikes[node])
                if spikes[node] != 0 { counters[node].spikes += 1; counters[node].activeCells = 1 }
            }
            for (index, node) in outputs.enumerated() { totals[index] += spikes[node] / Double(frameCount) }
        }
        var byType = [String: ActivityCounter](), input = ActivityCounter(), internalCells = input, output = input
        func add(_ source: ActivityCounter, to target: inout ActivityCounter) {
            target.cells += source.cells; target.spikes += source.spikes; target.activeCells += source.activeCells
            target.clippedVoltages += source.clippedVoltages
            target.peakPreResetVoltage = max(target.peakPreResetVoltage, source.peakPreResetVoltage)
        }
        for node in types.indices {
            add(counters[node], to: &byType[types[node], default: ActivityCounter()])
            if inputNodes.contains(node) { add(counters[node], to: &input) }
            else if outputNodes.contains(node) { add(counters[node], to: &output) }
            else { add(counters[node], to: &internalCells) }
        }
        let raw = totals + outputs.map { membrane[$0] }
        let norm = sqrt(raw.reduce(0) { $0 + $1 * $1 })
        let normalized = norm > 1e-12 ? raw.map { $0 / norm } : Array(repeating: 0, count: raw.count)
        return ClipActivity(raw: raw, normalized: normalized, byType: byType, input: input, internalCells: internalCells, output: output)
    }
}
