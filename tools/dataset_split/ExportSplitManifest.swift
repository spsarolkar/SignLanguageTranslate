import Foundation

// Compile this with the app's StratifiedSplitPolicy.swift. It reads metadata only.
@main
struct ExportSplitManifest {
    private struct Metadata: Decodable {
        struct Label: Decodable { let name: String; let type: String }
        let video_id: String
        let dataset: String
        let source_video_path: String
        let labels: [Label]
    }

    private struct Manifest: Encodable {
        struct Assignment: Encodable {
            let video_id: String
            let word: String
            let split: StratifiedSplitPolicy.Split
        }

        let version = 2
        let source_revision: String
        let seed = StratifiedSplitPolicy.defaultSeed
        let percentages = StratifiedSplitPolicy.defaultPercentages
        let assignments: [Assignment]
    }

    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 3, args[1].count == 40, args[1].allSatisfy(\.isHexDigit) else {
            throw failure("Usage: export-split-manifest CLIPS.jsonl SOURCE_COMMIT OUTPUT.json")
        }
        let decoder = JSONDecoder()
        let text = try String(contentsOfFile: args[0], encoding: .utf8)
        let rows = try text.split(whereSeparator: \.isNewline).map { line in
            try decoder.decode(Metadata.self, from: Data(line.utf8))
        }
        let datasets = Set(rows.map(\.dataset))
        guard datasets.count == 1 else { throw failure("Supply metadata for one dataset per split manifest.") }
        let clips = try rows.map { row in
            let words = row.labels.filter { $0.type == "word" }
            guard words.count == 1 else { throw failure("Every clip must have exactly one sign label.") }
            guard row.video_id == StratifiedSplitPolicy.clipID(dataset: row.dataset, path: row.source_video_path) else {
                throw failure("A clip ID does not match its dataset and source path.")
            }
            return StratifiedSplitPolicy.Clip(id: row.video_id, word: words[0].name)
        }
        let assignments = try StratifiedSplitPolicy.assign(
            clips, percentages: StratifiedSplitPolicy.defaultPercentages, seed: StratifiedSplitPolicy.defaultSeed
        )
        let manifest = Manifest(source_revision: args[1], assignments: try clips.sorted { $0.id < $1.id }.map { clip in
            guard let split = assignments[clip.id] else { throw failure("A clip has no split assignment.") }
            return Manifest.Assignment(video_id: clip.id, word: clip.word, split: split)
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(to: URL(fileURLWithPath: args[2]), options: .withoutOverwriting)
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "ExportSplitManifest", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
