import Foundation
import CryptoKit

nonisolated struct AtlasNeighbour: Identifiable, Sendable {
    let id: String
    let weight: Int
    let direction: String
    var identity: String { direction + id }
}
nonisolated struct AtlasCacheStatistics: Sendable {
    let skeletonCount: Int
    let bytes: Int
}

/// Owns only Atlas/ cache and pack files. Never accesses dataset or run storage.
actor ConnectomeAtlasStore {
    static let shared = ConnectomeAtlasStore()
    private let root: URL
    private let packRoot: URL
    private let cacheBudget: Int
    private let session: URLSession
    private var downloads: [String: Task<AtlasSkeleton, Error>] = [:]
    private var importing = false
    private var modelGeometryCache: [Int:[String:AtlasSkeleton]] = [:]
    func modelGeometry(version:Int) throws -> [String:AtlasSkeleton] {
        if let cached = modelGeometryCache[version] { return cached }
        let geometry = try AtlasPinnedGeometry.load(graph:VisualSNNGraph.bundled(version:version))
        modelGeometryCache[version] = geometry;return geometry
    }
    private var resourcesTask: Task<(ConnectomeAtlasCatalogue,[String:AtlasSkeleton]),Error>?
    func resources() async throws -> (ConnectomeAtlasCatalogue,[String:AtlasSkeleton]) {
        if let resourcesTask { return try await resourcesTask.value }
        let task = Task.detached(priority: .utility) {
            let catalogue = try ConnectomeAtlasCatalogue.load()
            let base = try VisualSNNGraph.bundled()
            return (catalogue,try AtlasPinnedGeometry.load(graph:base))
        }
        resourcesTask = task
        do { return try await task.value } catch { resourcesTask = nil; throw error }
    }
    private let fileManager = FileManager.default
    private static let sourceHashes = ["2177e246113e4cfbf1e7772ec37c6da1955ff22e8063d0b1f833101f99a9a3b2", "e35da783d1c686b2b58b3b87cd6a403ae43bfcfba8bff28e08ef752c1a56afc1"]
    private static let origin = "https://storage.googleapis.com/flyem-male-cns/v1.0/segmentation/skeletons-malecns/skeletons-swc/"
    init(root: URL? = nil, cacheBudget: Int = 512 * 1024 * 1024) {
        self.root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ConnectomeAtlas", isDirectory: true)
        self.packRoot = root?.appendingPathComponent("packs", isDirectory: true) ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ConnectomeAtlas", isDirectory: true)
        self.cacheBudget = max(0,cacheBudget)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 2
        self.session = URLSession(configuration:configuration)
    }
    private var skeletonDirectory: URL { root.appendingPathComponent("skeletons", isDirectory: true) }
    /// Packs are application documents; evictable geometry is under Caches.
    private var packDirectory: URL { packRoot }
    private static func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined() }
    private func checkedData(_ url: URL, limit: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size >= 0, size <= limit else { throw AtlasError.invalid("Atlas object exceeds its size budget or is not a regular file.") }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { throw AtlasError.invalid("Atlas object exceeds its size budget.") }
        return data
    }
    func skeleton(bodyID: String, allowNetwork: Bool = true) async throws -> AtlasSkeleton {
        guard ConnectomeAtlasCatalogue.validBodyID(bodyID) else { throw AtlasError.invalid("Invalid neuron body ID.") }
        try Task.checkCancellation()
        let path = skeletonDirectory.appendingPathComponent(bodyID + ".swc")
        if fileManager.fileExists(atPath: path.path) {
            do {
                let data = try checkedData(path, limit: 16 * 1024 * 1024)
                let hash = try String(contentsOf: path.appendingPathExtension("sha256"), encoding: .utf8)
                guard Self.fingerprint(data) == hash else { throw AtlasError.invalid("Cached skeleton fingerprint differs.") }
                var parsed = try ConnectomeSWC.parse(data)
                parsed.sourceURL = Self.origin + bodyID + ".swc"
                try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
                return parsed
            } catch {
                try? fileManager.removeItem(at: path); try? fileManager.removeItem(at: path.appendingPathExtension("sha256"))
                if !allowNetwork { throw error }
            }
        }
        guard allowNetwork else { throw AtlasError.invalid("Skeleton is not cached. Connect to load published detail.") }
        if let task = downloads[bodyID] { return try await task.value }
        while downloads.count >= 2 {
            try await Task.sleep(for: .milliseconds(60)); try Task.checkCancellation()
            if let task = downloads[bodyID] { return try await task.value }
        }
        let task = Task { () throws -> AtlasSkeleton in
            var request = URLRequest(url: URL(string: Self.origin + bodyID + ".swc")!)
            request.timeoutInterval = 40
            let (bytes,response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  response.expectedContentLength <= 16 * 1024 * 1024 else { throw AtlasError.invalid("Published skeleton is unavailable or oversized.") }
            var data = Data(); data.reserveCapacity(min(1024 * 1024, max(0,Int(response.expectedContentLength))))
            for try await byte in bytes {
                data.append(byte)
                if data.count > 16 * 1024 * 1024 { throw AtlasError.invalid("Published skeleton exceeds the 16 MiB object limit.") }
                if data.count % 65536 == 0 { try Task.checkCancellation() }
            }
            var skeleton = try ConnectomeSWC.parse(data)
            skeleton.sourceURL = Self.origin + bodyID + ".swc"
            skeleton.sourceGeneration = http.value(forHTTPHeaderField:"x-goog-generation")
            try fileManager.createDirectory(at: skeletonDirectory, withIntermediateDirectories: true)
            try data.write(to: path, options: .atomic)
            try Data(Self.fingerprint(data).utf8).write(to: path.appendingPathExtension("sha256"), options: .atomic)
            try evictCache()
            return skeleton
        }
        downloads[bodyID] = task
        defer { downloads[bodyID] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    private func allocatedBytes(_ url: URL) -> Int {
        let values = try? url.resourceValues(forKeys:[.totalFileAllocatedSizeKey,.fileSizeKey])
        return values?.totalFileAllocatedSize ?? values?.fileSize ?? 0
    }
    private func evictCache() throws {
        let files = (try? fileManager.contentsOfDirectory(at:skeletonDirectory,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "sha256" && !fileManager.fileExists(atPath:file.deletingPathExtension().path) {
            try? fileManager.removeItem(at:file)
        }
        var rows: [(url:URL,size:Int,date:Date)] = []
        for url in files where url.pathExtension == "swc" {
            let values: URLResourceValues? = try? url.resourceValues(forKeys:[.contentModificationDateKey])
            let date: Date = values?.contentModificationDate ?? Date.distantPast
            let dataBytes: Int = allocatedBytes(url)
            let hashBytes: Int = allocatedBytes(url.appendingPathExtension("sha256"))
            rows.append((url:url,size:dataBytes+hashBytes,date:date))
        }
        rows.sort { a,b in
            if a.date == b.date { return a.url.lastPathComponent < b.url.lastPathComponent }
            return a.date < b.date
        }
        var total = rows.reduce(0) { $0+$1.1 }
        for (url,size,_) in rows where total > cacheBudget {
            try fileManager.removeItem(at:url);try? fileManager.removeItem(at:url.appendingPathExtension("sha256"));total -= size
        }
    }
    func cacheStatistics() throws -> AtlasCacheStatistics {
        try evictCache()
        let files = (try? fileManager.contentsOfDirectory(at:skeletonDirectory,includingPropertiesForKeys:[.totalFileAllocatedSizeKey])) ?? []
        return AtlasCacheStatistics(skeletonCount:files.filter { $0.pathExtension == "swc" }.count,bytes:files.reduce(0) { $0+allocatedBytes($1) })
    }
    private static let chunkLimit = 4 * 1024 * 1024
    private struct PackConnection: Decodable {
        let id: String
        let weight: Int
        let direction: String
        init(from decoder: Decoder) throws {
            var row = try decoder.unkeyedContainer()
            id = try row.decode(String.self)
            weight = try row.decode(Int.self)
            direction = try row.decode(String.self)
            guard row.isAtEnd, ConnectomeAtlasCatalogue.validBodyID(id), weight > 0,
                  direction == "in" || direction == "out" else { throw AtlasError.invalid("Invalid atlas connection.") }
        }
    }
    private func validatedChunk(_ data: Data, bucket: Int, bucketCount: Int) throws -> [String:[PackConnection]] {
        let rows = try JSONDecoder().decode([String:[PackConnection]].self,from:data)
        for (id,_) in rows {
            try Task.checkCancellation()
            guard ConnectomeAtlasCatalogue.validBodyID(id), let value = UInt64(id),
                  Int(value % UInt64(bucketCount)) == bucket else { throw AtlasError.invalid("Invalid atlas body bucket.") }
        }
        return rows
    }
    private struct PackManifest: Codable {
        struct Entry: Codable { let name: String; let bytes: Int; let sha256: String }
        let version: Int
        let dataset: String
        let bucketCount: Int
        let sourceSHA256: [String]
        let files: [Entry]
        func validate() throws {
            guard version == 1, dataset == "male-cns:v1.0", (1...4096).contains(bucketCount),
                  sourceSHA256 == ConnectomeAtlasStore.sourceHashes, files.count == bucketCount,
                  Set(files.map(\.name)).count == bucketCount,
                  files.enumerated().allSatisfy({ i,e in e.name == "\(i).json" && (0...ConnectomeAtlasStore.chunkLimit).contains(e.bytes) && e.sha256.count == 64 && e.sha256.allSatisfy(\.isHexDigit) }) else { throw AtlasError.invalid("Atlas connectivity pack release, paths or sizes are invalid.") }
        }
    }
    func packByteCount(at source: URL) throws -> Int64 {
        let data = try checkedData(source.appendingPathComponent("manifest.json"), limit: 2 * 1024 * 1024)
        let manifest = try JSONDecoder().decode(PackManifest.self, from: data); try manifest.validate()
        return manifest.files.reduce(Int64(data.count)) { $0 + Int64($1.bytes) }
    }
    func importPack(from source: URL) async throws {
        guard !importing else { throw AtlasError.invalid("Another atlas pack import is active.") }
        importing = true; defer { importing = false }
        let data = try checkedData(source.appendingPathComponent("manifest.json"), limit: 2 * 1024 * 1024)
        let manifest = try JSONDecoder().decode(PackManifest.self, from: data); try manifest.validate()
        try fileManager.createDirectory(at: packDirectory, withIntermediateDirectories: true)
        let bytes = manifest.files.reduce(Int64(data.count)) { $0 + Int64($1.bytes) }
        let capacity = try fileManager.attributesOfFileSystem(forPath: packDirectory.path)[.systemFreeSize] as? NSNumber
        guard let capacity, capacity.int64Value > bytes + 64 * 1024 * 1024 else { throw AtlasError.invalid("Insufficient free storage for this measured atlas pack.") }
        let identity = UUID().uuidString
        let staging = packDirectory.appendingPathComponent(identity, isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        var published = false
        defer { if !published { try? fileManager.removeItem(at: staging) } }
        for (bucket,entry) in manifest.files.enumerated() {
            try Task.checkCancellation()
            let chunk = try checkedData(source.appendingPathComponent(entry.name), limit: Self.chunkLimit)
            guard chunk.count == entry.bytes, Self.fingerprint(chunk) == entry.sha256 else { throw AtlasError.invalid("Atlas pack fingerprint mismatch; previous pack retained.") }
            _ = try validatedChunk(chunk,bucket:bucket,bucketCount:manifest.bucketCount)
            try Task.checkCancellation()
            try chunk.write(to: staging.appendingPathComponent(entry.name), options: .atomic)
            await Task.yield()
        }
        try data.write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
        try Task.checkCancellation()
        let marker = packDirectory.appendingPathComponent("active-pack")
        let previous = try? String(contentsOf: marker, encoding: .utf8)
        try Data(identity.utf8).write(to: marker, options: .atomic); published = true
        if let previous, UUID(uuidString: previous) != nil { try? fileManager.removeItem(at: packDirectory.appendingPathComponent(previous)) }
    }
    func neighbours(bodyID: String) throws -> [AtlasNeighbour] {
        guard ConnectomeAtlasCatalogue.validBodyID(bodyID), let value = UInt64(bodyID) else { throw AtlasError.invalid("Invalid neuron body ID.") }
        let marker = packDirectory.appendingPathComponent("active-pack")
        guard let identity = try? String(contentsOf: marker, encoding: .utf8), UUID(uuidString: identity) != nil else { throw AtlasError.invalid("Atlas connectivity pack not installed. Import the generated pack to inspect all anatomical partners.") }
        let directory = packDirectory.appendingPathComponent(identity)
        let data = try checkedData(directory.appendingPathComponent("manifest.json"), limit: 2 * 1024 * 1024)
        let manifest = try JSONDecoder().decode(PackManifest.self, from: data); try manifest.validate()
        let entry = manifest.files[Int(value % UInt64(manifest.bucketCount))]
        let chunk = try checkedData(directory.appendingPathComponent(entry.name), limit: Self.chunkLimit)
        guard chunk.count == entry.bytes, Self.fingerprint(chunk) == entry.sha256 else { throw AtlasError.invalid("Atlas adjacency chunk is corrupt.") }
        let rows = try validatedChunk(chunk,bucket:Int(value % UInt64(manifest.bucketCount)),bucketCount:manifest.bucketCount)
        return (rows[bodyID] ?? []).map { AtlasNeighbour(id:$0.id,weight:$0.weight,direction:$0.direction) }
    }
}
