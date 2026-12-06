import Foundation
import simd
import CryptoKit

nonisolated enum AtlasError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { switch self { case .invalid(let message): return message } }
}

nonisolated struct AtlasCell: Identifiable, Sendable {
    let id: String
    let type: String
    let status: String
    let superclass: String
    let cellClass: String
    let side: String
    let soma: SIMD3<Float>?
    var isTracedClassified: Bool { status == "Traced" && !superclass.isEmpty }
}

nonisolated struct ConnectomeAtlasCatalogue: Sendable {
    let cells: [AtlasCell]
    let attribution: String
    private let index: [String: Int]
    func cell(_ id: String) -> AtlasCell? { index[id].map { cells[$0] } }
    static func load(bundle: Bundle = .main) throws -> Self {
        guard let url = bundle.url(forResource: "malecns-atlas-v1", withExtension: "json") else { throw AtlasError.invalid("Atlas catalogue is missing.") }
        let data = try Data(contentsOf:url)
        guard SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == "2e0a878134d4a4191a996cc629cdc8ef9f556df3324774956f5672d3b11e9b2b" else { throw AtlasError.invalid("Bundled catalogue provenance differs.") }
        return try decode(data)
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 24 * 1024 * 1024,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["version"] as? Int == 1, root["units"] as? String == "um",
              root["dataset"] as? String == "male-cns:v1.0",
              root["sourceScale"] as? Double == 0.008,
              let attribution = root["attribution"] as? String,
              let rows = root["rows"] as? [[Any]], rows.count <= 250_000 else { throw AtlasError.invalid("Unsupported atlas release or units.") }
        var cells: [AtlasCell] = []; cells.reserveCapacity(rows.count)
        var index: [String: Int] = [:]; index.reserveCapacity(rows.count)
        for row in rows {
            guard row.count == 7, let id = row[0] as? String, validBodyID(id), index[id] == nil,
                  let type = row[1] as? String, let status = row[2] as? String,
                  let superclass = row[3] as? String, let cellClass = row[4] as? String,
                  let side = row[5] as? String else { throw AtlasError.invalid("Invalid or duplicate atlas body.") }
            let soma: SIMD3<Float>?
            if row[6] is NSNull { soma = nil }
            else if let p = row[6] as? [Double], p.count == 3, p.allSatisfy({ $0.isFinite && abs($0) < 10000 }) { soma = SIMD3(Float(p[0]),Float(p[1]),Float(p[2])) }
            else { throw AtlasError.invalid("Invalid anatomical position.") }
            index[id] = cells.count
            cells.append(AtlasCell(id: id, type: type, status: status, superclass: superclass, cellClass: cellClass, side: side, soma: soma))
        }
        return Self(cells: cells, attribution: attribution, index: index)
    }
    static func validBodyID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 20 && id.utf8.allSatisfy { (48...57).contains($0) } && UInt64(id) != nil
    }
}

nonisolated struct AtlasSegment: Sendable {
    let a: SIMD3<Float>
    let b: SIMD3<Float>
}
nonisolated struct AtlasSkeleton: Sendable {
    let segments: [AtlasSegment]
    /// Display anchor, never a measured soma or input-injection site.
    let anchor: SIMD3<Float>
    let sourceVertices: Int
    let omittedSegments: Int
    var sourceSHA256: String? = nil
    var sourceURL: String? = nil
    var sourceGeneration: String? = nil
}
nonisolated struct AtlasModelSelection: Sendable {
    enum Role: String, Sendable { case input = "Artificial input", support = "Model circuit", output = "Embedding readout" }
    struct InputSite: Sendable {
        let column: SIMD2<Int32>
        let coordinate: SIMD2<Float>
    }
    let inputSampling: [String:InputSite]
    let roles: [String: Role]
    let edges: [(String, String)]
    var identity: String { "\(graphVersion):\(arm.rawValue):\(graphHash)" }
    let graphVersion: Int
    let graphHash: String
    let arm: SNNArm
    init(graph: VisualSNNGraph, arm: SNNArm) {
        let scale = Float(graph.radius+1)
        inputSampling = Dictionary(uniqueKeysWithValues: graph.inputIndices.compactMap { index in
            let node = graph.nodes[index]
            guard let column = node.column,column.count == 2 else { return nil }
            let q = Float(column[0]-graph.center[0]),r = Float(column[1]-graph.center[1])
            return (node.bodyId,InputSite(column:SIMD2(Int32(column[0]),Int32(column[1])),coordinate:SIMD2(q/scale,(r-0.5*q)*sqrt(3)/(2*scale))))
        })
        let inputs = Set(graph.inputIndices), outputs = Set(graph.outputIndices)
        roles = Dictionary(uniqueKeysWithValues: graph.nodes.indices.map { (graph.nodes[$0].bodyId, inputs.contains($0) ? .input : outputs.contains($0) ? .output : .support) })
        edges = arm == .conventional ? [] : graph.edges(arm).map { (graph.nodes[$0[0]].bodyId,graph.nodes[$0[1]].bodyId) }
        graphHash = arm == .shuffled ? graph.shuffledSHA256 : graph.connectomeSHA256
        self.graphVersion = graph.version
        self.arm = arm
    }
}

nonisolated enum AtlasPinnedGeometry {
    static func load(graph: VisualSNNGraph, bundle: Bundle = .main) throws -> [String: AtlasSkeleton] {
        guard let url = bundle.url(forResource:"malecns-model-geometry-v\(graph.version)",withExtension:"json") else { throw AtlasError.invalid("Pinned model morphology is missing.") }
        let data = try Data(contentsOf:url)
        guard data.count <= 12 * 1024 * 1024,
              let root = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              root["units"] as? String == "um", root["version"] as? Int == 1,
              root["graphSHA256"] as? String == (graph.version == 1 ? VisualSNNGraph.artifactSHA256 : VisualSNNGraph.centralArtifactSHA256),
              let rows = root["rows"] as? [[String:Any]] else { throw AtlasError.invalid("Pinned morphology contract mismatch.") }
        let expectedHash = graph.version == 1 ? "e6eef164eec62851e47d64c3084ed41017ed0fd7f57f9151ef95a3adb5929d63" : "7a1fe38eb361e4ff0aabd9475bc7e72d6a4b60dcc55607a974ad51e0480c320a"
        guard SHA256.hash(data:data).map({ String(format:"%02x",$0) }).joined() == expectedHash else { throw AtlasError.invalid("Bundled morphology provenance differs.") }
        let known = Set(graph.nodes.map(\.bodyId))
        var result: [String: AtlasSkeleton] = [:]
        for row in rows {
            guard let id = row["bodyId"] as? String, known.contains(id) else { continue }
            guard let lines = row["segments"] as? [[Double]], !lines.isEmpty, lines.count <= 192,
                  let count = row["sourceVertices"] as? Int, count > 0 else { continue }
            var segments: [AtlasSegment] = []
            for p in lines {
                guard p.count == 6, p.allSatisfy({ $0.isFinite && abs($0) < 10000 }) else { throw AtlasError.invalid("Invalid morphology coordinates.") }
                segments.append(AtlasSegment(a: SIMD3(Float(p[0]),Float(p[1]),Float(p[2])), b: SIMD3(Float(p[3]),Float(p[4]),Float(p[5]))))
            }
            let anchor = segments.reduce(SIMD3<Float>.zero) { $0 + $1.a + $1.b } / Float(2 * segments.count)
            result[id] = AtlasSkeleton(segments:segments,anchor:anchor,sourceVertices:count,omittedSegments:max(0,count-1-segments.count),sourceSHA256:row["sha256"] as? String,sourceURL:row["sourceURL"] as? String)
        }
        return result
    }
}
