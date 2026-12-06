import Foundation
import CryptoKit

nonisolated struct VisualSNNGraph: Decodable, Sendable {
    struct Node: Decodable, Equatable, Sendable {
        let bodyId: String
        let type: String
        let somaSide: String?
        let column: [Int]?
        let columnMethod: String
        let superclass: String?
    }
    static let artifactSHA256 = "c11ef04eb73e7ba621177c454dce2cd7ca532a40c2bbc0bd395c714ef5576cc6"
    let baseArtifactSHA256: String?
    let version: Int
    let selection: String
    let nodes: [Node]
    let center: [Int]
    let radius: Int
    let halo: Int
    let inputIndices: [Int]
    let outputIndices: [Int]
    let connectome: [[Int]]
    let shuffled: [[Int]]
    let connectomeSHA256: String
    let shuffledSHA256: String
    let boundary: [String: Int]
    let attribution: String
    let limitations: [String]
    var count: Int { nodes.count }
    func edges(_ arm: SNNArm) -> [[Int]] { arm == .shuffled ? shuffled : connectome }

    func validate() throws {
        guard ((version == 1 && selection == "right-motion-patch-v1") || (version == 2 && selection == "visual-central-extension-v2")), (2...1024).contains(count),
              center.count == 2, radius > 0, halo > 0, Set(nodes.map(\.bodyId)).count == count,
              !inputIndices.isEmpty, !outputIndices.isEmpty,
              Set(inputIndices).count == inputIndices.count, Set(outputIndices).count == outputIndices.count,
              Set(inputIndices).isDisjoint(with: outputIndices),
              inputIndices.allSatisfy({ nodes.indices.contains($0) && ["L1","L2","L3"].contains(nodes[$0].type) && nodes[$0].column?.count == 2 }),
              outputIndices.allSatisfy({ nodes.indices.contains($0) && (version == 1 ? ["T4a","T4b","T4c","T4d","T5a","T5b","T5c","T5d"].contains(nodes[$0].type) : nodes[$0].superclass == "cb_intrinsic") }),
              !connectome.isEmpty, connectome.count == shuffled.count else {
            throw TrainingEvaluationError.invalid("Invalid visual patch dimensions, cell types or input/output mapping.")
        }
        if version == 2 {
            let base = try Self.bundled()
            let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.bodyId,$0) })
            let baseIDs = Set(base.nodes.map(\.bodyId))
            guard baseArtifactSHA256 == Self.artifactSHA256, count > base.count, outputIndices.count <= 50,
                  center == base.center, radius == base.radius, halo == base.halo,
                  base.nodes.allSatisfy({ byID[$0.bodyId] == $0 }),
                  inputIndices.map({ nodes[$0].bodyId }) == base.inputIndices.map({ base.nodes[$0].bodyId }),
                  nodes.filter({ !baseIDs.contains($0.bodyId) }).allSatisfy({ ["visual_projection","cb_intrinsic","ol_intrinsic"].contains($0.superclass ?? "") }) else {
                throw TrainingEvaluationError.invalid("Visual central extension does not preserve its protected v1 input/core contract.")
            }
        }
        func signature(_ edges: [[Int]]) throws -> ([Int], [Int], [[Int]]) {
            var incoming = Array(repeating: 0, count: count), outgoing = incoming
            var weights = Array(repeating: [Int](), count: count), pairs = Set<Int>()
            var adjacency = Array(repeating: [Int](), count: count)
            for row in edges {
                guard row.count == 3, nodes.indices.contains(row[0]), nodes.indices.contains(row[1]),
                      row[0] != row[1], row[2] > 0, row[2] <= 1_000_000,
                      pairs.insert(row[0] * count + row[1]).inserted else {
                    throw TrainingEvaluationError.invalid("Invalid visual patch edge.")
                }
                incoming[row[1]] += 1; outgoing[row[0]] += 1
                weights[row[0]].append(row[2]); adjacency[row[0]].append(row[1])
            }
            var seen = Set(inputIndices), queue = inputIndices, cursor = 0
            while cursor < queue.count {
                for next in adjacency[queue[cursor]] where seen.insert(next).inserted { queue.append(next) }
                cursor += 1
            }
            guard Set(outputIndices).isSubset(of: seen) else { throw TrainingEvaluationError.invalid("Visual outputs are disconnected from the input population.") }
            return (incoming, outgoing, weights.map { $0.sorted() })
        }
        let original = try signature(connectome), control = try signature(shuffled)
        guard original.0 == control.0, original.1 == control.1, original.2 == control.2,
              FlyConnectomeGraph.digest(ids: nodes.map(\.bodyId), edges: connectome) == connectomeSHA256,
              FlyConnectomeGraph.digest(ids: nodes.map(\.bodyId), edges: shuffled) == shuffledSHA256 else {
            throw TrainingEvaluationError.invalid("Visual patch or shuffled control fingerprint/invariants differ.")
        }
    }

    // Immutable registry: only the physically profiled, selected v2 graph ships.
    static let centralArtifacts: [String:String] = [
        "603f3e0ac3e76626fb049343d2d59e3c90cfc06a5b0e97da5bebbd93f10e7dbd":"malecns-visual-central-v2"
    ]
    static let centralArtifactSHA256 = "603f3e0ac3e76626fb049343d2d59e3c90cfc06a5b0e97da5bebbd93f10e7dbd"
    static func bundled(version: Int = 1, artifactSHA256: String? = nil) throws -> Self {
        let digest = artifactSHA256 ?? (version == 1 ? Self.artifactSHA256 : centralArtifactSHA256)
        let name: String
        if version == 1 && digest == Self.artifactSHA256 { name = "malecns-visual-patch-v1" }
        else if version == 2, let registered = centralArtifacts[digest] { name = registered }
        else { throw TrainingEvaluationError.invalid("Unknown visual SNN graph version or fingerprint.") }
        guard let url = Bundle.main.url(forResource:name,withExtension:"json") else { throw TrainingEvaluationError.invalid("Visual patch artifact is missing.") }
        let data = try Data(contentsOf:url)
        guard data.count <= 2 * 1024 * 1024,
              SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == digest else { throw TrainingEvaluationError.invalid("Visual patch provenance fingerprint differs from this model version.") }
        let graph = try JSONDecoder().decode(Self.self,from:data)
        guard graph.version == version else { throw TrainingEvaluationError.invalid("Visual graph version differs from its registration.") }
        try graph.validate(); return graph
    }
    static func artifactJSON(config: VisualSNNConfig) throws -> String {
        _ = try config.graph()
        let name = config.version == 1 ? "malecns-visual-patch-v1" : centralArtifacts[config.graphArtifactSHA256]
        guard let name, let url = Bundle.main.url(forResource:name,withExtension:"json") else { throw TrainingEvaluationError.invalid("Exact visual graph is not registered.") }
        let data = try Data(contentsOf:url)
        guard SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == config.graphArtifactSHA256,
              let json = String(data:data,encoding:.utf8) else { throw TrainingEvaluationError.invalid("Visual graph fingerprint differs.") }
        return json
    }

}

nonisolated struct VisualSNNConfig: Codable, Equatable, Sendable {
    var version = 1
    var arm: SNNArm = .connectome
    var graphArtifactSHA256 = VisualSNNGraph.artifactSHA256
    var inputContract = "neck-centered-xy-confidence-60x180-heatmap9-v1"
    var readoutContract = "T4T5-mean-final-spike-voltage-plus-static32-L2-384-v1"
    var decay: Float = 0.8
    var threshold: Float = 1
    var recurrentGain: Float = 0.7
    var heatmapSigma: Float = 0.18
    func validate() throws {
        guard ((version == 1 && graphArtifactSHA256 == VisualSNNGraph.artifactSHA256) || (version == 2 && VisualSNNGraph.centralArtifacts[graphArtifactSHA256] != nil)),
              inputContract == "neck-centered-xy-confidence-60x180-heatmap9-v1",
              readoutContract == (version == 1 ? "T4T5-mean-final-spike-voltage-plus-static32-L2-384-v1" : "central-mean-final-spike-voltage-plus-static32-L2-384-v2"),
              decay == 0.8, (version == 1 ? threshold == 1 : threshold == 0.5), recurrentGain == 0.7, heatmapSigma == 0.18 else {
            throw TrainingEvaluationError.invalid("Unsupported visual SNN graph, input or model contract.")
        }
    }
    func validate(graph: VisualSNNGraph) throws {
        try validate(); try graph.validate()
        let expected = try self.graph()
        guard graph.version == version, graph.nodes == expected.nodes,
              graph.inputIndices == expected.inputIndices, graph.outputIndices == expected.outputIndices,
              graph.connectomeSHA256 == expected.connectomeSHA256, graph.shuffledSHA256 == expected.shuffledSHA256 else {
            throw TrainingEvaluationError.invalid("Visual SNN weights/config refer to a different exact neuron graph.")
        }
    }
    var checkpointFamily: String { "visual-snn-v\(version)" }
    func graph() throws -> VisualSNNGraph { try Self.validateGraph(self) }
    private static func validateGraph(_ config: Self) throws -> VisualSNNGraph {
        try config.validate(); return try VisualSNNGraph.bundled(version:config.version,artifactSHA256:config.graphArtifactSHA256)
    }
    static func effective(training: TrainingConfig) throws -> Self {
        guard training.isVisualSNN, !training.augmentData, training.lossFunction != .crossEntropy,
              let arm = SNNArm(rawValue: training.visualSNNArm ?? "connectome"),
              (1...8).contains(training.batchSize) else {
            throw TrainingEvaluationError.invalid("Visual SNN v1 requires augmentation off, embedding loss and batch size 1–8. Choose a valid topology/control.")
        }
        var config = Self(arm: arm)
        config.version = training.visualSNNVersion ?? 1
        if config.version == 2 {
            config.threshold = 0.5
            config.graphArtifactSHA256 = VisualSNNGraph.centralArtifactSHA256
            config.readoutContract = "central-mean-final-spike-voltage-plus-static32-L2-384-v2"
        }
        try config.validate(); return config
    }
}
