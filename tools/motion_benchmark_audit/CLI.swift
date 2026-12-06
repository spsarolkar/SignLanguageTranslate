import Foundation

@main struct MotionAuditCLI {
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--self-test"] { print("PASS \(try SelfTests.run()) fixture groups"); return }
            guard args.count == 7, args[0] == "--audit" else { throw AuditFixtureError.failed("Expected --self-test or internal --audit arguments") }
            var options = [String:String]()
            for index in stride(from: 1, to: 7, by: 2) { guard options[args[index]] == nil else { throw AuditFixtureError.failed("Duplicate argument") }; options[args[index]] = args[index + 1] }
            guard Set(options.keys) == Set(["--provenance", "--seconds", "--output"]), let seconds = Double(options["--seconds"]!), seconds.isFinite, seconds > 0, seconds <= 175 else { throw AuditFixtureError.failed("Invalid audit arguments") }
            let output = URL(fileURLWithPath: options["--output"]!).resolvingSymlinksInPath()
            guard output.path.hasPrefix("/private/tmp/") || output.path.hasPrefix("/tmp/"), !FileManager.default.fileExists(atPath: output.path) else { throw AuditFixtureError.failed("Internal output must be fresh under /tmp") }
            let metadata = try Data(contentsOf: URL(fileURLWithPath: options["--provenance"]!))
            guard metadata.count <= 65536 else { throw AuditFixtureError.failed("Provenance exceeds limit") }
            let provenance = try JSONDecoder().decode([String:String].self, from: metadata)
            let report = MotionAudit.run(provenance: provenance, limit: MotionAuditLimits(seconds: seconds))
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(report).write(to: output, options: .atomic)
            if !report.complete || !report.accepted { exit(2) }
        } catch { FileHandle.standardError.write(Data("ERROR: \(error)\n".utf8)); exit(1) }
    }
}
