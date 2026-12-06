import Foundation
import CryptoKit

// Mac-only adapters for the unchanged iOS-independent motion source files.
enum ExperimentQueueError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let text) = self { return text }; return nil }
}
enum MotionExperimentArm: String, Codable, CaseIterable, Sendable { case fly, shuffled, direct }

struct VisualSNNGraph: Decodable {
    struct Node: Decodable { let type: String; let column: [Int]? }
    static let digest = "c11ef04eb73e7ba621177c454dce2cd7ca532a40c2bbc0bd395c714ef5576cc6"
    let version: Int, radius: Int, halo: Int
    let center: [Int], inputIndices: [Int], outputIndices: [Int]
    let nodes: [Node]
    let connectome: [[Int]], shuffled: [[Int]]
    var count: Int { nodes.count }

    static func load(_ url: URL) throws -> Self {
        let data = try Data(contentsOf: url)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw ExperimentQueueError.invalid("Protected graph checksum mismatch")
        }
        let graph = try JSONDecoder().decode(Self.self, from: data)
        try graph.validate()
        return graph
    }

    func validate() throws {
        guard version == 1, !nodes.isEmpty, center.count == 2, radius > 0, halo > 0,
              !inputIndices.isEmpty, !outputIndices.isEmpty,
              Set(inputIndices).count == inputIndices.count,
              Set(outputIndices).count == outputIndices.count,
              Set(inputIndices).isDisjoint(with: outputIndices),
              inputIndices.allSatisfy({ nodes.indices.contains($0) && nodes[$0].column?.count == 2 && ["L1", "L2", "L3"].contains(nodes[$0].type) }),
              outputIndices.allSatisfy({ nodes.indices.contains($0) }) else {
            throw ExperimentQueueError.invalid("Invalid diagnostic graph mapping")
        }
        for row in connectome + shuffled {
            guard row.count == 3, nodes.indices.contains(row[0]), nodes.indices.contains(row[1]), row[0] != row[1], row[2] > 0 else {
                throw ExperimentQueueError.invalid("Invalid diagnostic graph edge")
            }
        }
    }
}
