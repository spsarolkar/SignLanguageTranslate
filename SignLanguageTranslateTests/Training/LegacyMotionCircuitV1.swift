// Frozen v1 compatibility reference; do not update with the production kernel.
import Foundation
@testable import SignLanguageTranslate

nonisolated struct LegacyMotionCircuitV1: Sendable {
    struct Edge: Sendable { let source: Int; let destination: Int; let strength: Double }
    private struct Input: Sendable { let node: Int; let pixel: Int; let type: String }
    private let count: Int
    private let inputs: [Input]
    private let outputs: [Int]
    private let edges: [Edge]
    let arm: MotionExperimentArm
    var width: Int { arm == .direct ? inputs.count : outputs.count * 2 }

    init(graph: VisualSNNGraph, arm: MotionExperimentArm) throws {
        try graph.validate()
        guard graph.version == 1 else { throw ExperimentQueueError.invalid("Motion v1 requires the protected 560-cell graph.") }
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
        guard clip.frames.count == 18 * 1024, clip.frames.allSatisfy(\.isFinite) else {
            throw ExperimentQueueError.invalid("Motion clip differs from the fixed frame contract.")
        }
        if ablated { return Array(repeating: 0, count: width) }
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
                let voltage = min(5, max(-5, 0.8 * membrane[node] + drive[node] + 0.3 * recurrence[node]))
                spikes[node] = voltage >= 1 ? 1 : 0
                membrane[node] = voltage * (1 - spikes[node])
            }
            for (index, node) in outputs.enumerated() { totals[index] += spikes[node] / 18 }
        }
        let raw = arm == .direct ? moments : totals + outputs.map { membrane[$0] }
        let norm = sqrt(raw.reduce(0) { $0 + $1 * $1 })
        return norm > 1e-12 ? raw.map { $0 / norm } : Array(repeating: 0, count: width)
    }
}
