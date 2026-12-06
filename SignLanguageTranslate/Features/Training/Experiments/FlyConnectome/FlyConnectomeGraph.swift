import Foundation
import CryptoKit

nonisolated enum FlyArm: String, Codable, CaseIterable, Sendable, Hashable {
    case connectome, shuffled
    var title: String { self == .connectome ? "MaleCNS subgraph" : "Shuffled control" }
}

nonisolated struct FlyConnectomeGraph: Codable, Sendable {
    let version: Int
    let dataset: String
    let neuronIds: [String]
    let connectome: [[Int]] // [source index, target index, synapse count]
    let shuffled: [[Int]]
    let connectomeSHA256: String
    let shuffledSHA256: String
    let seed: Int
    let swaps: Int
    let edgeOverlap: Int
    let sourceURLs: [String]
    let sourceSHA256: [String]
    let licenseURL: String
    let attribution: String
    let selection: String
    var nodeCount: Int { neuronIds.count }
    func edges(_ arm: FlyArm) -> [[Int]] { arm == .connectome ? connectome : shuffled }
    func fingerprint(_ arm: FlyArm) -> String { arm == .connectome ? connectomeSHA256 : shuffledSHA256 }

    static func digest(ids: [String], edges: [[Int]]) -> String {
        let text = ids.joined(separator: ",") + "\n" + edges.map { $0.map(String.init).joined(separator: ",") + "\n" }.joined()
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func validate() throws {
        guard version == 1, dataset == "male-cns:v1.0", (2...512).contains(nodeCount),
              Set(neuronIds).count == nodeCount, neuronIds.allSatisfy({ UInt64($0) != nil }),
              !connectome.isEmpty, connectome.count <= nodeCount * (nodeCount - 1),
              shuffled.count == connectome.count, swaps >= connectome.count,
              sourceURLs.count == 2, sourceSHA256.count == 2,
              sourceSHA256.allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }),
              licenseURL == "https://creativecommons.org/licenses/by/4.0/", !attribution.isEmpty else {
            throw TrainingEvaluationError.invalid("Invalid connectome provenance or dimensions.")
        }
        func signature(_ edges: [[Int]]) throws -> ([Int], [Int], [[Int]]) {
            var input = [Int](repeating: 0, count: nodeCount)
            var output = input
            var weights = [[Int]](repeating: [], count: nodeCount)
            var pairs = Set<Int>()
            for row in edges {
                guard row.count == 3, neuronIds.indices.contains(row[0]), neuronIds.indices.contains(row[1]),
                      row[0] != row[1], row[2] > 0, row[2] <= 1_000_000_000,
                      pairs.insert(row[0] * nodeCount + row[1]).inserted else {
                    throw TrainingEvaluationError.invalid("Invalid or duplicated connectome edge.")
                }
                output[row[0]] += 1; input[row[1]] += 1; weights[row[0]].append(row[2])
            }
            return (input, output, weights.map { $0.sorted() })
        }
        let original = try signature(connectome)
        let control = try signature(shuffled)
        let pairs = Set(connectome.map { $0[0] * nodeCount + $0[1] })
        let overlap = shuffled.filter { pairs.contains($0[0] * nodeCount + $0[1]) }.count
        guard original.0 == control.0, original.1 == control.1, original.2 == control.2,
              overlap == edgeOverlap, overlap < connectome.count,
              Self.digest(ids: neuronIds, edges: connectome) == connectomeSHA256,
              Self.digest(ids: neuronIds, edges: shuffled) == shuffledSHA256 else {
            throw TrainingEvaluationError.invalid("Connectome/control checksum or degree-preservation check failed.")
        }
    }

    static func bundled() throws -> Self {
        guard let url = Bundle.main.url(forResource: "malecns-v1-512", withExtension: "json") else {
            throw TrainingEvaluationError.invalid("The derived MaleCNS graph is missing from this build.")
        }
        let data = try Data(contentsOf: url)
        guard data.count <= 12 * 1024 * 1024 else { throw TrainingEvaluationError.invalid("Connectome artifact is too large.") }
        let graph = try JSONDecoder().decode(Self.self, from: data)
        try graph.validate()
        return graph
    }
}

/// Local deterministic generator; never touches MLX or global random state.
nonisolated struct FlyRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
    mutating func signed() -> Float { Float(next() >> 40) / Float(1 << 24) * 2 - 1 }
}
