import Foundation
import Darwin

func periodicPublish(_ data: Data, to path: URL) throws {
    let temporary = path.deletingLastPathComponent().appendingPathComponent(".state-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try data.write(to: temporary, options: .withoutOverwriting)
    let descriptor = open(temporary.path, O_RDONLY)
    guard descriptor >= 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
    let status = fsync(descriptor), savedError = errno; close(descriptor)
    guard status == 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(savedError)) }
    try FileManager.default.linkItem(at: temporary, to: path)
    let directory = open(path.deletingLastPathComponent().path, O_RDONLY)
    guard directory >= 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
    let synced = fsync(directory), directoryError = errno; close(directory)
    guard synced == 0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(directoryError)) }
}
final class PeriodicResourceLimit {
    let seconds: Double, start: Double, clock: () -> Double, memory: () -> Int?
    private(set) var peakResidentBytes = 0
    init(seconds: Double, clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, memory: @escaping () -> Int? = MotionAudit.residentBytes) {
        self.seconds = seconds; self.clock = clock; self.memory = memory; start = clock()
    }
    func check() throws {
        let now = clock()
        guard seconds.isFinite, seconds > 0, seconds <= 465, start.isFinite, now.isFinite, now >= start, now - start < seconds else { throw ExperimentQueueError.invalid("Study time budget exhausted/invalid") }
        guard let bytes = memory(), bytes >= 0 else { throw ExperimentQueueError.invalid("Study RSS probe unavailable") }
        peakResidentBytes = max(peakResidentBytes,bytes)
        guard bytes <= 512 * 1024 * 1024 else { throw ExperimentQueueError.invalid("Study RSS limit exceeded") }
    }
    var elapsed: Double { let now = clock(); return start.isFinite && now.isFinite ? max(0,now-start) : 0 }
}
struct PeriodicArtifact: Codable { let filename: String, sha256: String, kind: String }
struct PeriodicStudyReport: Codable {
    var schema = 1, recipe = PeriodicProtocol.recipe
    var complete = false, checksPassed = false, deviceAdmitted = false
    var reason: String?
    var completedJobs = 0, featureEncodings = 0, productiveUpdates = 0
    var elapsedSeconds = 0.0, peakResidentBytes = 0
    var results = [PeriodicResult](), artifacts = [PeriodicArtifact]()
    var gates = PeriodicGate.evaluate([])
    let provenance: [String:String]
}
enum PeriodicStudy {
    static func run(graph: VisualSNNGraph, root: URL, provenance: [String:String], seconds: Double) -> PeriodicStudyReport {
        let limit = PeriodicResourceLimit(seconds:seconds)
        var report = PeriodicStudyReport(provenance:provenance)
        func retain<T:Encodable>(_ value: T, filename: String, kind: String) throws {
            try limit.check(); let bytes = try periodicJSON(value)
            try periodicPublish(bytes,to:root.appendingPathComponent(filename))
            report.artifacts.append(PeriodicArtifact(filename:filename,sha256:MotionAuditHash.digest(bytes),kind:kind)); try limit.check()
        }
        do {
            try limit.check()
            for seed in PeriodicProtocol.seeds {
                var expectedIdentity: String?
                for arm in MotionExperimentArm.allCases {
                    try limit.check()
                    print("START \(seed)/\(arm.rawValue)"); fflush(stdout)
                    let (data,manifest) = try PeriodicBuilder.encode(graph:graph,seed:seed,arm:arm,boundary:limit.check,onEncoding:{ report.featureEncodings += 1 })
                    if let expected = expectedIdentity {
                        guard data.inputIdentity == expected else { throw ExperimentQueueError.invalid("Matched arm input identities differ") }
                    } else { expectedIdentity = data.inputIdentity; try retain(manifest,filename:"\(seed)-inputs.json",kind:"input-manifest") }
                    let result = try PeriodicTrainer.run(data:data,seed:seed,arm:arm,boundary:limit.check,onUpdate:{ report.productiveUpdates += 1 },save:{ checkpoint in
                        try retain(checkpoint,filename:"\(seed)-\(arm.rawValue)-epoch\(checkpoint.completedEpoch).json",kind:"epoch-checkpoint")
                    })
                    let errors = PeriodicGate.resultReasons(result)
                    guard errors.isEmpty else { throw ExperimentQueueError.invalid("Invalid result: " + errors.joined(separator:",")) }
                    try retain(result,filename:"\(seed)-\(arm.rawValue)-result.json",kind:"result")
                    report.results.append(result); report.completedJobs = report.results.count
                    let counts = PeriodicSplit.tests.map { "\($0.rawValue)=\(result.panels[$0.rawValue]!.final.correct)/256" }.joined(separator:" ")
                    print("DONE \(seed)/\(arm.rawValue) \(counts)"); fflush(stdout)
                }
            }
            try limit.check()
            report.gates = PeriodicGate.evaluate(report.results)
            report.complete = report.completedJobs == 9
            report.checksPassed = report.complete && report.gates.valid && report.featureEncodings == 73728 && report.productiveUpdates == 18432
            report.deviceAdmitted = report.checksPassed && report.gates.deviceAdmitted
            if !report.checksPassed { report.reason = "Completed study failed protocol/identity checks" }
        } catch { report.reason = String(String(describing:error).prefix(2048)); report.gates = PeriodicGate.evaluate(report.results) }
        report.elapsedSeconds = limit.elapsed; report.peakResidentBytes = limit.peakResidentBytes
        return report
    }
}

// Shared by actual CLI and its non-scientific path-contract fixture.
func periodicValidateStudyPaths(output: URL, root: URL) throws {
    let allowed = ["/tmp/", "/private/tmp/"]
    let outputPath = output.resolvingSymlinksInPath().path, rootPath = root.resolvingSymlinksInPath().path
    guard allowed.contains(where: { outputPath.hasPrefix($0) }), allowed.contains(where: { rootPath.hasPrefix($0) }), !FileManager.default.fileExists(atPath:outputPath) else { throw AuditFixtureError.failed("Fresh temporary study paths required") }
}
