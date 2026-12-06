import Foundation
import simd
import CryptoKit

nonisolated enum ConnectomeSWC {
    /// Official non-mirrored MaleCNS SWC coordinates are in 8nm EM units.
    static func parse(_ data: Data, maxVertices: Int = 250_000, segmentLimit: Int = 12_000) throws -> AtlasSkeleton {
        guard data.count <= 16 * 1024 * 1024, (1...250_000).contains(maxVertices), (1...12_000).contains(segmentLimit),
              let text = String(data: data, encoding: .utf8) else { throw AtlasError.invalid("SWC size or encoding is invalid.") }
        struct Vertex { let point: SIMD3<Float>; let parent: Int }
        var vertices: [Int: Vertex] = [:]
        // Scan lines without first allocating one Substring per line/token.
        let lineLimit = maxVertices * 4 + 4096
        var cursor = text.startIndex, lineCount = 0
        while cursor < text.endIndex {
            lineCount += 1
            guard lineCount <= lineLimit else { throw AtlasError.invalid("SWC line budget exceeded.") }
            let end = text[cursor...].firstIndex(where: \.isNewline) ?? text.endIndex
            let line = text[cursor..<end].drop(while: \.isWhitespace)
            cursor = end == text.endIndex ? end : text.index(after:end)
            guard !line.isEmpty, line.first != "#" else { continue }
            guard line.utf8.count <= 512 else { throw AtlasError.invalid("SWC row budget exceeded.") }
            let fields = line.split(maxSplits:7,whereSeparator: \.isWhitespace)
            guard fields.count == 7, let id = Int(fields[0]), id > 0, vertices[id] == nil,
                  Int(fields[1]) != nil, let x = Double(fields[2]), let y = Double(fields[3]), let z = Double(fields[4]),
                  let radius = Float(fields[5]), radius.isFinite, radius >= 0,
                  let parent = Int(fields[6]), [x,y,z].allSatisfy({ $0.isFinite && abs($0 * 0.008) < 10000 }) else { throw AtlasError.invalid("Malformed SWC vertex.") }
            vertices[id] = Vertex(point: SIMD3(Float(x * 0.008),Float(y * 0.008),Float(z * 0.008)), parent: parent)
            guard vertices.count <= maxVertices else { throw AtlasError.invalid("SWC vertex budget exceeded.") }
        }
        guard !vertices.isEmpty else { throw AtlasError.invalid("No published skeleton vertices.") }
        var complete = Set<Int>()
        for id in vertices.keys {
            var chain = Set<Int>(), cursor = id
            while cursor != -1 && !complete.contains(cursor) {
                guard let vertex = vertices[cursor], chain.insert(cursor).inserted else { throw AtlasError.invalid("SWC has an unknown parent or cycle.") }
                cursor = vertex.parent
            }
            complete.formUnion(chain)
        }
        let ids = vertices.keys.sorted()
        let edgeIDs = ids.filter { vertices[$0]!.parent != -1 }
        let stride = max(1, Int(ceil(Double(edgeIDs.count) / Double(segmentLimit))))
        var segments: [AtlasSegment] = []
        for offset in Swift.stride(from: 0, to: edgeIDs.count, by: stride) {
            let v = vertices[edgeIDs[offset]]!
            segments.append(AtlasSegment(a: vertices[v.parent]!.point, b: v.point))
        }
        let anchor = ids.reduce(SIMD3<Float>.zero) { $0 + vertices[$1]!.point } / Float(ids.count)
        return AtlasSkeleton(segments: segments, anchor: anchor, sourceVertices: vertices.count, omittedSegments: edgeIDs.count - segments.count, sourceSHA256: SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined())
    }
}
