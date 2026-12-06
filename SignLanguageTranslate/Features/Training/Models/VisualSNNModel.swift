import Foundation
import MLX
import MLXNN

/// A bounded visual motion-motif ablation. Dense Metal execution, not an
/// event-driven neuromorphic implementation or a physiological fly simulation.
nonisolated final class VisualSNNModel: SignLanguageModelProtocol, @unchecked Sendable {
    let config: VisualSNNConfig
    let graph: VisualSNNGraph
    let adapter: Linear
    let edgeParameters: SNNEdgeParameters?
    let denseRecurrence: Linear?
    let staticBranch: Linear
    let head: Linear
    let inputScatter: MLXArray
    let outputIndices: MLXArray
    let edgeIndices: MLXArray?
    let columnX: MLXArray
    let columnY: MLXArray

    init(config: VisualSNNConfig, graph: VisualSNNGraph) throws {
        try config.validate(graph: graph)
        self.config = config; self.graph = graph
        adapter = Linear(weight: MLXArray([Float](repeating: 0.7, count: 9), [1,9]), bias: MLXArray([Float(0)]))
        staticBranch = try TrainableSNNModel.seededLinear(input: 360, output: 32, seed: 80923)
        head = try TrainableSNNModel.seededLinear(input: graph.outputIndices.count * 2 + 32, output: 384, seed: 80924)
        var mapping = [Float](repeating: 0, count: graph.inputIndices.count * graph.count)
        for (index, node) in graph.inputIndices.enumerated() { mapping[index * graph.count + node] = 1 }
        inputScatter = MLXArray(mapping, [graph.inputIndices.count, graph.count])
        outputIndices = MLXArray(graph.outputIndices.map(Int32.init))
        // Hex coordinates use q/r with distance max(|q|, |r|, |q-r|).
        // Map central patch to roughly [-1,1] in centred pose coordinates;
        // the supporting halo lies outside it. +x right, +y up in both spaces.
        let scale = Float(graph.radius + 1)
        columnX = MLXArray(graph.inputIndices.map { Float(graph.nodes[$0].column![0] - graph.center[0]) / scale })
        columnY = MLXArray(graph.inputIndices.map {
            let c = graph.nodes[$0].column!
            return (Float(c[1] - graph.center[1]) - 0.5 * Float(c[0] - graph.center[0])) * sqrt(3) / (2 * scale)
        })
        if config.arm == .conventional {
            edgeParameters = nil; edgeIndices = nil
            let seeded = try TrainableSNNModel.seededLinear(input: graph.count, output: graph.count, seed: 80925)
            denseRecurrence = Linear(weight: seeded.weight)
        } else {
            denseRecurrence = nil
            let rows = graph.edges(config.arm)
            var incoming = [Float](repeating: 0, count: graph.count)
            for row in rows { incoming[row[1]] += Float(row[2]) }
            edgeParameters = SNNEdgeParameters(rows.map { Float($0[2]) / max(1, incoming[$0[1]]) })
            edgeIndices = MLXArray(rows.map { Int32($0[0] * graph.count + $0[1]) })
        }
    }

    /// Three confidence-weighted heatmaps, then positive/negative temporal
    /// differences. A missing (confidence=0) landmark emits no heatmap signal.
    func heatmaps(_ x: MLXArray) -> MLXArray {
        let points = x.reshaped([x.dim(0), 60, 60, 3])
        let px = points[0...,0...,0...,0].expandedDimensions(axis: -1)
        let py = points[0...,0...,0...,1].expandedDimensions(axis: -1)
        let confidence = clip(points[0...,0...,0...,2], min: 0, max: 1).expandedDimensions(axis: -1)
        let dx = px - columnX, dy = py - columnY
        let kernels = exp(-(dx * dx + dy * dy) / (2 * config.heatmapSigma * config.heatmapSigma)) * confidence
        let groups = [0..<18,18..<39,39..<60].map { range in
            clip(sum(kernels[0...,0...,range,0...], axis: 2), min: 0, max: 1)
        }
        let base = stacked(groups, axis: -1)
        let previous = concatenated([MLXArray.zeros([x.dim(0),1,graph.inputIndices.count,3]), base[0...,0..<59,0...,0...]], axis: 1)
        let difference = base - previous
        return concatenated([base, maximum(difference,0), maximum(-difference,0)], axis: -1)
    }

    func recurrentMatrix() -> MLXArray {
        if let edgeParameters, let edgeIndices {
            return TrainableSNNModel.boundedRecurrentMatrix(strengths: edgeParameters.strengths, indices: edgeIndices, width: graph.count)
        }
        let matrix = tanh(denseRecurrence!.weight.transposed())
        return matrix / maximum(sum(abs(matrix),axis: 0, keepDims: true),1)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { forward(x, collect: false).embedding }

    /// Isolated diagnostics reuse this forward's activity; ordinary training
    /// builds no diagnostic graph and performs no extra model forward.
    func diagnostics(_ x: MLXArray) -> VisualSNNDiagnostics { forward(x, collect: true) }
    private func forward(_ x: MLXArray, collect: Bool) -> VisualSNNDiagnostics {
        let drive = matmul(adapter(heatmaps(x)).reshaped([x.dim(0),60,graph.inputIndices.count]), inputScatter)
        let recurrence = recurrentMatrix()
        var membrane = MLXArray.zeros([x.dim(0),graph.count]), spikes = membrane
        var sumSpike = MLXArray.zeros([x.dim(0),graph.outputIndices.count]), sumVoltage = sumSpike
        var spikeCounts = MLXArray.zeros([graph.count]), clampCount = MLXArray(Float(0))
        for time in 0..<60 {
            let voltage = clip(config.decay * membrane + drive[0...,time,0...] + config.recurrentGain * matmul(spikes,recurrence), min: -5, max: 5)
            spikes = TrainableSNNModel.spike(config.version == 1 ? voltage : voltage / config.threshold)
            if collect {
                spikeCounts = spikeCounts + sum(spikes, axis: 0)
                clampCount = clampCount + sum((abs(voltage) .>= 5).asType(.float32))
            }
            membrane = voltage * (1 - stopGradient(spikes))
            sumSpike = sumSpike + spikes.take(outputIndices,axis: 1)
            sumVoltage = sumVoltage + membrane.take(outputIndices,axis: 1)
        }
        let pooled = concatenated([(sumSpike / 60 + spikes.take(outputIndices,axis: 1)) * 0.5,
                                   (sumVoltage / 60 + membrane.take(outputIndices,axis: 1)) * 0.5],axis: -1)
        let shape = tanh(staticBranch(concatenated([mean(x,axis: 1),x[0...,59,0...]],axis: -1)))
        let embedding = head(concatenated([pooled,shape],axis: -1))
        func normalized(_ value: MLXArray) -> MLXArray { value / sqrt(sum(value * value,axis: -1,keepDims: true) + 1e-6) }
        let output = normalized(embedding)
        guard collect else { return VisualSNNDiagnostics(embedding:output) }
        let noCircuit = normalized(head(concatenated([MLXArray.zeros(like:pooled),shape],axis:-1)))
        let noStatic = normalized(head(concatenated([pooled,MLXArray.zeros(like:shape)],axis:-1)))
        let counts = spikeCounts.asArray(Float.self)
        let coreOutputs = graph.nodes.indices.filter { graph.nodes[$0].type.hasPrefix("T4") || graph.nodes[$0].type.hasPrefix("T5") }
        return VisualSNNDiagnostics(embedding:output,
            spikeRate:mean(spikeCounts).item(Float.self) / Float(x.dim(0) * 60),
            readoutSpikeRate:graph.outputIndices.reduce(Float(0)) { $0 + counts[$1] } / Float(graph.outputIndices.count * x.dim(0) * 60),
            coreOutputSpikeRate:coreOutputs.reduce(Float(0)) { $0 + counts[$1] } / Float(max(1,coreOutputs.count) * x.dim(0) * 60),
            deadFraction:mean((spikeCounts .== 0).asType(.float32)).item(Float.self),
            clampFraction:clampCount.item(Float.self) / Float(x.dim(0) * 60 * graph.count),
            circuitAblation:mean(abs(output-noCircuit)).item(Float.self),
            staticAblation:mean(abs(output-noStatic)).item(Float.self))
    }

    func modules() -> [Module] {
        var result: [Module] = [adapter]
        if let edgeParameters { result.append(edgeParameters) }
        if let denseRecurrence { result.append(denseRecurrence) }
        return result + [staticBranch,head]
    }
}

nonisolated struct VisualSNNDiagnostics {
    let embedding: MLXArray
    var spikeRate: Float = 0
    var readoutSpikeRate: Float = 0
    var coreOutputSpikeRate: Float = 0
    var deadFraction: Float = 0
    var clampFraction: Float = 0
    var circuitAblation: Float = 0
    var staticAblation: Float = 0
}
