import Foundation
import Darwin

@main
struct CalibrationCLI {
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.first == "--self-test" {
                guard args.count == 3, args[1] == "--graph" else { throw ExperimentQueueError.invalid("Invalid self-test arguments") }
                try CalibrationSelfTests.run(graph: VisualSNNGraph.load(URL(fileURLWithPath: args[2])))
                return
            }
            guard args.count == 6, args[0] == "--output", args[2] == "--graph", args[4] == "--provenance" else {
                throw ExperimentQueueError.invalid("Invalid calibration arguments")
            }
            let output = URL(fileURLWithPath: args[1])
            let provenance = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: args[5])))
            var report: CalibrationReport
            do {
                let graph = try VisualSNNGraph.load(URL(fileURLWithPath: args[3]))
                let start = ContinuousClock.now
                report = CalibrationRunner.run(graph: graph, secondsElapsed: {
                    let elapsed = start.duration(to: ContinuousClock.now).components
                    return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                })
            } catch {
                report = CalibrationReport(); report.status = "failed"; report.error = error.localizedDescription
            }
            report.provenance = provenance
            report.finishedUTC = ISO8601DateFormatter().string(from: Date())
            try publish(report, to: output)
            print(report.decision)
            print("Report: \(output.path)")
            if report.status != "completed" { exit(1) }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func publish(_ report: CalibrationReport, to requested: URL) throws {
        // Preserve the supplied root spelling. Foundation can rewrite the
        // /tmp <-> /private/tmp alias inconsistently for nonexistent leaves.
        let output = requested.standardizedFileURL
        guard let root = ["/private/tmp", "/tmp"].first(where: { output.path.hasPrefix($0 + "/") }),
              !FileManager.default.fileExists(atPath: output.path) else {
            throw ExperimentQueueError.invalid("Export must be a new file under /tmp")
        }
        var component = URL(fileURLWithPath: root)
        for part in output.path.dropFirst(root.count + 1).split(separator: "/") {
            component.appendPathComponent(String(part))
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: component.path)) != nil {
                throw ExperimentQueueError.invalid("Symbolic links are not allowed inside the export path")
            }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(report)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        let generation = output.deletingLastPathComponent().appendingPathComponent(".calibration-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: generation) }
        try bytes.write(to: generation, options: .atomic)
        // Link publication is atomic and refuses replacement even if a second
        // invocation created the destination after the first existence check.
        try FileManager.default.linkItem(at: generation, to: output)
    }
}
