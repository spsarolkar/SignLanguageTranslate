import Foundation

nonisolated struct MotionCircuit: Sendable {
    struct Edge: Sendable { let source: Int; let destination: Int; let strength: Double }
    private struct Input: Sendable { let node: Int; let pixel: Int; let type: String }
    private let count: Int
    private let inputs: [Input]
    private let outputs: [Int]
    private let edges: [Edge]
    private let nodeTypes: [String]
    private let recurrenceGain: Double
    let arm: MotionExperimentArm
    var width: Int { arm == .direct ? inputs.count : outputs.count * 2 }

    init(graph: VisualSNNGraph, arm: MotionExperimentArm, recurrenceGain: Double = 0.3) throws {
        try graph.validate()
        guard graph.version == 1, recurrenceGain.isFinite, recurrenceGain >= 0 else { throw ExperimentQueueError.invalid("Motion requires a valid v1 graph and finite gain.") }
        self.recurrenceGain = recurrenceGain; nodeTypes = graph.nodes.map(\.type)
        self.arm = arm; count = graph.count; outputs = graph.outputIndices
        let scale = Double(graph.radius + graph.halo)
        inputs = graph.inputIndices.map { node in
            let cell = graph.nodes[node], column = cell.column!
            let q = Double(column[0] - graph.center[0]), r = Double(column[1] - graph.center[1])
            let x = max(0, min(31, Int((15.5 + 11 * q / scale).rounded())))
            let y = max(0, min(31, Int((15.5 - 11 * (r - q * 0.5) * sqrt(3) / (2 * scale)).rounded())))
            return Input(node: node, pixel: y * 32 + x, type: cell.type)
        }
        let rows = arm == .shuffled ? graph.shuffled : graph.connectome
        var incoming = Array(repeating: 0.0, count: graph.count)
        for row in rows { incoming[row[1]] += Double(row[2]) }
        edges = rows.map { Edge(source: $0[0], destination: $0[1], strength: Double($0[2]) / max(1, incoming[$0[1]])) }
    }

    static func propagate(_ spikes: [Double], edges: [Edge], count: Int) -> [Double] {
        var next = Array(repeating: 0.0, count: count)
        for edge in edges where spikes[edge.source] != 0 { next[edge.destination] += spikes[edge.source] * edge.strength }
        return next
    }

    func features(_ clip: MotionClip, ablated: Bool = false) throws -> [Double] {
        try observe(clip, collectActivity: false, ablated: ablated).features
    }

    func observe(_ clip: MotionClip, collectActivity: Bool = false, ablated: Bool = false) throws -> MotionCircuitObservation {
        guard clip.frames.count == 18 * 1024, clip.frames.allSatisfy(\.isFinite) else {
            throw ExperimentQueueError.invalid("Motion clip differs from the fixed frame contract.")
        }
        if ablated { let zeros = Array(repeating: 0.0, count: width); return MotionCircuitObservation(raw: zeros, features: zeros, activity: nil) }
        let collecting = collectActivity && arm != .direct
        var counters = collecting ? Array(repeating: MotionNeuronCounter(cells: 1), count: count) : []
        var membrane = Array(repeating: 0.0, count: count), spikes = membrane
        var totals = Array(repeating: 0.0, count: outputs.count)
        var moments = Array(repeating: 0.0, count: inputs.count)
        for time in 0..<18 {
            var drive = Array(repeating: 0.0, count: count)
            for (index, input) in inputs.enumerated() {
                let current = Double(clip.frames[time * 1024 + input.pixel])
                let previous = time == 0 ? 0 : Double(clip.frames[(time - 1) * 1024 + input.pixel])
                let value = input.type == "L1" ? current : (input.type == "L2" ? max(current - previous, 0) : max(previous - current, 0))
                drive[input.node] = 2 * value
                moments[index] += (Double(time) / 17 - 0.5) * value / 18
            }
            if arm == .direct { continue }
            let recurrence = Self.propagate(spikes, edges: edges, count: count)
            for node in 0..<count {
                let rawVoltage = 0.8 * membrane[node] + drive[node] + recurrenceGain * recurrence[node]
                guard rawVoltage.isFinite else { throw ExperimentQueueError.invalid("Non-finite motion voltage") }
                let voltage = min(5, max(-5, rawVoltage))
                spikes[node] = voltage >= 1 ? 1 : 0
                membrane[node] = voltage * (1 - spikes[node])
                if collecting {
                    counters[node].peakPreResetVoltage = max(counters[node].peakPreResetVoltage, voltage)
                    if rawVoltage > 5 || rawVoltage < -5 { counters[node].clippedVoltages += 1 }
                    if spikes[node] != 0 { counters[node].spikes += 1; counters[node].activeCells = 1 }
                }
            }
            for (index, node) in outputs.enumerated() { totals[index] += spikes[node] / 18 }
        }
        let raw = arm == .direct ? moments : totals + outputs.map { membrane[$0] }
        let norm = sqrt(raw.reduce(0) { $0 + $1 * $1 })
        var activity: MotionClipActivity?
        if collecting {
            var value = MotionClipActivity()
            let inputNodes = Set(inputs.map(\.node)), outputNodes = Set(outputs)
            for node in 0..<count {
                value.byType[nodeTypes[node], default: MotionNeuronCounter()].merge(counters[node])
                if inputNodes.contains(node) { value.input.merge(counters[node]) }
                else if outputNodes.contains(node) { value.output.merge(counters[node]) }
                else { value.internalCells.merge(counters[node]) }
            }
            activity = value
        }
        return MotionCircuitObservation(raw: raw, features: norm > 1e-12 ? raw.map { $0 / norm } : Array(repeating: 0, count: width), activity: activity)
    }
}
