import Foundation
import CryptoKit
import MLX
import MLXNN

nonisolated enum SNNArm: String, Codable, CaseIterable, Sendable, Hashable {
    case connectome, shuffled, conventional
    var title: String {
        switch self {
        case .connectome: return "Trainable MaleCNS"
        case .shuffled: return "Trainable shuffled control"
        case .conventional: return "Conventional two-layer SNN"
        }
    }
}

nonisolated struct SNNConfig: Codable, Equatable, Sendable {
    var version = 1
    var arm: SNNArm
    var width: Int
    var frames = 60
    var inputDim = 180
    var outputDim = 384
    var decay: Float = 0.8
    var threshold: Float = 1
    var surrogateSlope: Float = 4
    var inputGain: Float = 0.6
    var recurrentGain: Float = 0.7
    var membraneBound: Float = 5
    var pooling = "mean-and-final-v1"
    func validate() throws {
        guard version == 1, (2...512).contains(width), frames == 60, inputDim == 180, outputDim == 384,
              decay == 0.8, threshold == 1, surrogateSlope == 4, inputGain == 0.6,
              recurrentGain == 0.7, membraneBound == 5, pooling == "mean-and-final-v1" else {
            throw TrainingEvaluationError.invalid("Unsupported trainable SNN configuration.")
        }
    }
    var fingerprint: String {
        get throws {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
        }
    }
}

/// One parameter per actual edge. Immutable topology arrays live in the plain
/// model, outside Module reflection, and never become optimizer parameters.
nonisolated final class SNNEdgeParameters: Module, @unchecked Sendable {
    let strengths: MLXArray
    init(_ values: [Float]) { strengths = MLXArray(values); super.init() }
}

nonisolated final class TrainableSNNModel: @unchecked Sendable, SignLanguageModelProtocol {
    let config: SNNConfig
    let input: Linear
    let edges: SNNEdgeParameters?
    let second: Linear?
    let head: Linear
    let edgeIndices: MLXArray?
    let topologySHA256: String

    init(config: SNNConfig, graph: FlyConnectomeGraph?) throws {
        try config.validate()
        self.config = config
        input = try Self.seededLinear(input: 180, output: config.width, seed: 71817, sparse: true)
        head = try Self.seededLinear(input: config.width * 2, output: 384, seed: 91919)
        if config.arm == .conventional {
            guard graph == nil else { throw TrainingEvaluationError.invalid("Conventional SNN must not consume a fly graph.") }
            second = try Self.seededLinear(input: config.width, output: config.width, seed: 99221)
            edges = nil; edgeIndices = nil
            topologySHA256 = "conventional-two-layer-lif-v1"
        } else {
            guard let graph, graph.nodeCount == config.width else { throw TrainingEvaluationError.invalid("SNN graph dimensions mismatch.") }
            try graph.validate()
            let arm: FlyArm = config.arm == .connectome ? .connectome : .shuffled
            let rows = graph.edges(arm)
            var incoming = [Float](repeating: 0, count: config.width)
            for row in rows { incoming[row[1]] += Float(row[2]) }
            edges = SNNEdgeParameters(rows.map { Float($0[2]) / max(1, incoming[$0[1]]) })
            edgeIndices = MLXArray(rows.map { Int32($0[0] * config.width + $0[1]) })
            second = nil
            topologySHA256 = graph.fingerprint(arm)
        }
    }

    static func seededLinear(input: Int, output: Int, seed: UInt64, sparse: Bool = false) throws -> Linear {
        var random = FlyRandom(state: seed)
        var weights = [Float](repeating: 0, count: input * output)
        if sparse {
            for neuron in 0..<output {
                var selected = Set<Int>()
                while selected.count < min(8, input) {
                    let index = Int(random.next() % UInt64(input))
                    if selected.insert(index).inserted {
                        weights[neuron * input + index] = (random.next() & 1 == 0 ? Float(-1) : 1) / sqrt(Float(min(8, input)))
                    }
                }
            }
        } else {
            let scale = 1 / sqrt(Float(input))
            for index in weights.indices { weights[index] = random.signed() * scale }
        }
        // This initializer avoids advancing MLX's global random state.
        return Linear(weight: MLXArray(weights, [output, input]), bias: MLXArray.zeros([output]))
    }

    /// Hard forward spikes, sigmoid surrogate derivative only in the backward pass.
    static func spike(_ voltage: MLXArray, threshold: Float = 1, slope: Float = 4) -> MLXArray {
        let hard = (voltage .>= threshold).asType(Float.self)
        let soft = sigmoid(slope * (voltage - threshold))
        return stopGradient(hard - soft) + soft
    }

    func recurrentMatrix() -> MLXArray? {
        guard let edges, let edgeIndices else { return nil }
        return Self.boundedRecurrentMatrix(strengths: edges.strengths, indices: edgeIndices, width: config.width)
    }

    static func boundedRecurrentMatrix(strengths: MLXArray, indices: MLXArray, width: Int) -> MLXArray {
        // Graph validation guarantees one index per actual connection. Forward
        // scatter has unique destinations; backward gathers only those edges.
        // A dense gather through a dummy zero would instead scatter gradients
        // from every absent edge to one highly contended GPU address.
        let matrix = MLXArray.zeros([width * width]).at[indices].add(tanh(strengths)).reshaped([width, width])
        // Bound incoming absolute strength while allowing task-learned signs.
        return matrix / maximum(sum(abs(matrix), axis: 0, keepDims: true), 1)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { forward(x).embedding }

    func forward(_ x: MLXArray) -> (embedding: MLXArray, activity: MLXArray) {
        let size = [x.dim(0), config.width]
        var membrane = MLXArray.zeros(size), spikes = MLXArray.zeros(size)
        var secondMembrane = MLXArray.zeros(size)
        var outputSpikes = MLXArray.zeros(size)
        var sumSpikes = MLXArray.zeros(size), sumVoltage = MLXArray.zeros(size)
        let drive = input(x) * config.inputGain
        let recurrence = recurrentMatrix()
        for time in 0..<config.frames {
            var voltage = config.decay * membrane + drive[0..., time, 0...]
            if let recurrence { voltage = voltage + config.recurrentGain * matmul(spikes, recurrence) }
            voltage = clip(voltage, min: -config.membraneBound, max: config.membraneBound)
            spikes = Self.spike(voltage, threshold: config.threshold, slope: config.surrogateSlope)
            membrane = voltage * (1 - stopGradient(spikes))
            if let second {
                let v2 = clip(config.decay * secondMembrane + second(spikes) * config.inputGain,
                              min: -config.membraneBound, max: config.membraneBound)
                let s2 = Self.spike(v2, threshold: config.threshold, slope: config.surrogateSlope)
                secondMembrane = v2 * (1 - stopGradient(s2))
                outputSpikes = s2
                sumSpikes = sumSpikes + s2; sumVoltage = sumVoltage + secondMembrane
            } else {
                outputSpikes = spikes
                sumSpikes = sumSpikes + spikes; sumVoltage = sumVoltage + membrane
            }
        }
        // Mean activity alone can erase where a motion occurs in the clip.
        // Preserve its terminal state with the same readout width/parameter count.
        let finalVoltage = second == nil ? membrane : secondMembrane
        let pooled = concatenated([sumSpikes / Float(config.frames) + outputSpikes,
                                   sumVoltage / Float(config.frames) + finalVoltage], axis: -1) * 0.5
        let embedding = head(pooled)
        let normalized = embedding / sqrt(sum(embedding * embedding, axis: -1, keepDims: true) + 1e-6)
        return (normalized, sum(sumSpikes, axis: -1) / Float(config.frames * config.width))
    }

    nonisolated func modules() -> [Module] {
        var result: [Module] = [input]
        if let edges { result.append(edges) }
        if let second { result.append(second) }
        return result + [head]
    }
}
