import Foundation

/// Bounded transition evidence. It is separate from model data and manifest
/// correctness; logging failures are observable but never erase saved work.
actor ExperimentDiagnostics {
    static let shared = ExperimentDiagnostics(root: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Experiments/Queue/diagnostics"))
    private let root: URL
    private let maxBytes: Int
    private(set) var lastError: String?
    nonisolated static let allowedFields: Set<String> = ["job", "attempt", "state", "phase", "thermal", "error", "ownerCount", "requested", "actual", "epoch", "updates", "worker", "pause", "event", "timestamp"]

    init(root: URL, maxBytes: Int = 2 * 1024 * 1024) {
        self.root = root
        self.maxBytes = max(256, min(2 * 1024 * 1024, maxBytes))
    }

    func record(_ event: String, values: [String: String] = [:], at observationTime: Date = Date()) {
        do {
            var row = values.filter { Self.allowedFields.contains($0.key) }.mapValues { String($0.prefix(min(1024, maxBytes / 8))) }
            row["event"] = String(event.prefix(64))
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            row["timestamp"] = formatter.string(from: observationTime)
            var bytes = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]); bytes.append(10)
            guard bytes.count <= maxBytes else { throw ExperimentQueueError.invalid("Diagnostic event exceeds its size limit.") }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let current = root.appendingPathComponent("events.0.ndjson")
            let size = (try? current.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size + bytes.count > maxBytes {
                for index in stride(from: 2, through: 1, by: -1) {
                    let target = root.appendingPathComponent("events.\(index).ndjson")
                    let source = root.appendingPathComponent("events.\(index - 1).ndjson")
                    if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                    if FileManager.default.fileExists(atPath: source.path) { try FileManager.default.moveItem(at: source, to: target) }
                }
            }
            if !FileManager.default.fileExists(atPath: current.path) {
                try bytes.write(to: current, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: current)
                defer { try? handle.close() }
                try handle.seekToEnd(); try handle.write(contentsOf: bytes)
            }
        } catch { lastError = String(error.localizedDescription.prefix(1024)) }
    }
}
