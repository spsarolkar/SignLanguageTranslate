import Foundation

@main struct PeriodicCLI {
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--self-test"] { print("PASS \(try PeriodicSelfTests.run()) fixture groups (no periodic neural experiment)"); return }
            guard args.count == 11, args[0] == "--study" else { throw AuditFixtureError.failed("Expected --self-test or internal --study options") }
            var options = [String:String]()
            for i in stride(from:1,to:11,by:2) { guard options[args[i]] == nil else { throw AuditFixtureError.failed("Duplicate option") }; options[args[i]] = args[i+1] }
            guard Set(options.keys) == Set(["--provenance","--seconds","--output","--root","--graph"]),
                  let seconds = Double(options["--seconds"]!), seconds.isFinite, seconds > 0, seconds <= 465 else { throw AuditFixtureError.failed("Invalid study options") }
            let output = URL(fileURLWithPath:options["--output"]!).resolvingSymlinksInPath()
            let root = URL(fileURLWithPath:options["--root"]!).resolvingSymlinksInPath()
            try periodicValidateStudyPaths(output:output,root:root)
            let bytes = try Data(contentsOf:URL(fileURLWithPath:options["--provenance"]!))
            guard bytes.count <= 65536 else { throw AuditFixtureError.failed("Provenance limit") }
            let provenance = try JSONDecoder().decode([String:String].self,from:bytes)
            let graph = try VisualSNNGraph.load(URL(fileURLWithPath:options["--graph"]!))
            let report = PeriodicStudy.run(graph:graph,root:root,provenance:provenance,seconds:seconds)
            try periodicPublish(periodicJSON(report),to:output)
            if !report.complete || !report.checksPassed { exit(2) }
        } catch { FileHandle.standardError.write(Data("ERROR: \(error)\n".utf8)); exit(1) }
    }
}
