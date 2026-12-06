import Foundation
import MLX
import MLXNN

/// A connectome-derived frozen LIF experiment, not a biological brain emulator.
/// Arrays are plain immutable values outside any Module/optimizer parameter tree.
nonisolated final class FlySpikingReservoir: @unchecked Sendable {
    let nodeCount: Int
    let inputWeights: MLXArray
    let recurrentWeights: MLXArray
    static let adapterSeed: UInt64 = 71817
    static let decay: Float = 0.8
    static let inputGain: Float = 0.6
    static let recurrentGain: Float = 0.7
    static let threshold: Float = 1

    init(graph: FlyConnectomeGraph, arm: FlyArm) throws {
        try graph.validate()
        nodeCount = graph.nodeCount
        var random = FlyRandom(state: Self.adapterSeed)
        var input = [Float](repeating: 0, count: 180 * nodeCount)
        for neuron in 0..<nodeCount {
            var selected = Set<Int>()
            while selected.count < 8 {
                let feature = Int(random.next() % 180)
                if selected.insert(feature).inserted {
                    input[feature * nodeCount + neuron] = (random.next() & 1 == 0 ? Float(-1) : 1) / sqrt(8)
                }
            }
        }
        inputWeights = MLXArray(input, [180, nodeCount])
        var weights = [Float](repeating: 0, count: nodeCount * nodeCount)
        var incoming = [Float](repeating: 0, count: nodeCount)
        for edge in graph.edges(arm) { incoming[edge[1]] += Float(edge[2]) }
        for edge in graph.edges(arm) { weights[edge[0] * nodeCount + edge[1]] = Float(edge[2]) / max(1, incoming[edge[1]]) }
        recurrentWeights = MLXArray(weights, [nodeCount, nodeCount])
    }

    /// Input [B,60,180]; output [B,2N]: mean spike rate, mean membrane.
    /// Local state is zeroed for every clip batch, including repeated predictions.
    func encode(_ input: MLXArray) -> MLXArray {
        var voltage = MLXArray.zeros([input.dim(0), nodeCount])
        var spikes = MLXArray.zeros([input.dim(0), nodeCount])
        var spikeSum = MLXArray.zeros([input.dim(0), nodeCount])
        var voltageSum = MLXArray.zeros([input.dim(0), nodeCount])
        let drive = matmul(input, inputWeights) * Self.inputGain
        for frame in 0..<60 {
            voltage = Self.decay * voltage + drive[0..., frame, 0...] + Self.recurrentGain * matmul(spikes, recurrentWeights)
            spikes = (voltage .>= Self.threshold).asType(Float.self)
            voltage = voltage * (1 - spikes) // reset fired neurons to zero
            spikeSum = spikeSum + spikes
            voltageSum = voltageSum + voltage
        }
        return stopGradient(concatenated([spikeSum / 60, voltageSum / 60], axis: -1))
    }
}

/// Only this readout is trainable. The frozen reservoir is computed/cached once.
nonisolated final class FlyReadout: @unchecked Sendable, SignLanguageModelProtocol {
    let linear: Linear
    init(featureCount: Int, seed: UInt64 = 91919) throws {
        linear = Linear(featureCount, 384)
        var random = FlyRandom(state: seed)
        let scale = 1 / sqrt(Float(featureCount))
        let weights = (0..<(384 * featureCount)).map { _ in random.signed() * scale }
        try linear.update(parameters: ModuleParameters.unflattened([
            "weight": MLXArray(weights, [384, featureCount]), "bias": MLXArray.zeros([384])]), verify: .all)
    }
    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let output = linear(x)
        return output / sqrt(sum(output * output, axis: -1, keepDims: true) + 1e-6)
    }
    nonisolated func modules() -> [Module] { [linear] }
}
