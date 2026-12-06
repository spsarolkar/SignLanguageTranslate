import Foundation

enum AuditFixtureError:Error { case failed(String) }
@main struct HeadFitCLI {
    static func main() {
        do {
            let args=Array(CommandLine.arguments.dropFirst())
            if args.count==3,args[0]=="--self-test",args[1]=="--graph" { print("PASS \(try HeadFitSelfTests.run(graphURL:URL(fileURLWithPath:args[2]))) synthetic fixture groups");return }
            if args.count==5,args[0]=="--self-test-export",args[1]=="--graph",args[3]=="--root" {
                try HeadFitSelfTests.export(graphURL:URL(fileURLWithPath:args[2]),root:URL(fileURLWithPath:args[4]));print("PASS synthetic controller export (no raster241/claim)");return
            }
            guard args.count==11,args[0]=="--diagnostic" else { throw AuditFixtureError.failed("Expected self-test or internal diagnostic options") }
            var options=[String:String]()
            for i in stride(from:1,to:11,by:2) { guard options[args[i]]==nil else { throw AuditFixtureError.failed("Duplicate option") };options[args[i]]=args[i+1] }
            guard Set(options.keys)==Set(["--graph","--provenance","--root","--output","--seconds"]),let seconds=Double(options["--seconds"]!),seconds.isFinite,seconds>0,seconds<=465 else { throw AuditFixtureError.failed("Invalid diagnostic arguments") }
            let root=URL(fileURLWithPath:options["--root"]!).resolvingSymlinksInPath(),output=URL(fileURLWithPath:options["--output"]!).resolvingSymlinksInPath()
            try headFitValidatePaths(output:output,root:root)
            let data=try Data(contentsOf:URL(fileURLWithPath:options["--provenance"]!));guard data.count<=65536 else { throw AuditFixtureError.failed("Provenance limit") }
            let provenance=try JSONDecoder().decode([String:String].self,from:data),graph=try VisualSNNGraph.load(URL(fileURLWithPath:options["--graph"]!))
            let report=HeadFitStudy.run(graph:graph,root:root,provenance:provenance,seconds:seconds)
            try headFitPublish(headFitJSON(report),to:output)
            if !report.complete || !report.checksPassed { exit(2) }
        } catch { FileHandle.standardError.write(Data("ERROR: \(error)\n".utf8));exit(1) }
    }
}
