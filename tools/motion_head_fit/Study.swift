import Foundation
import Darwin

func headFitPublish(_ data:Data,to path:URL) throws {
    let temporary=path.deletingLastPathComponent().appendingPathComponent(".head-state-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:temporary) }
    try data.write(to:temporary,options:.withoutOverwriting)
    let fd=open(temporary.path,O_RDONLY);guard fd>=0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
    let synced=fsync(fd),error=errno;close(fd);guard synced==0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(error)) }
    try FileManager.default.linkItem(at:temporary,to:path)
    let directory=open(path.deletingLastPathComponent().path,O_RDONLY);guard directory>=0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno)) }
    let result=fsync(directory),directoryError=errno;close(directory);guard result==0 else { throw NSError(domain:NSPOSIXErrorDomain,code:Int(directoryError)) }
}
func headFitValidatePaths(output:URL,root:URL) throws {
    let allowed=["/tmp/","/private/tmp/"],a=output.resolvingSymlinksInPath().path,b=root.resolvingSymlinksInPath().path
    guard allowed.contains(where:{ a.hasPrefix($0) }),allowed.contains(where:{ b.hasPrefix($0) }),!FileManager.default.fileExists(atPath:a) else { throw ExperimentQueueError.invalid("Fresh canonical/tmp paths required") }
}
final class HeadFitLimit {
    let seconds:Double,start:Double,clock:() -> Double,memory:() -> Int?
    private(set) var peakResidentBytes=0
    init(seconds:Double,clock:@escaping () -> Double={ ProcessInfo.processInfo.systemUptime },memory:@escaping () -> Int?=MotionAudit.residentBytes) { self.seconds=seconds;self.clock=clock;self.memory=memory;start=clock() }
    func check() throws {
        let now=clock()
        guard seconds.isFinite,seconds>0,seconds<=465,start.isFinite,now.isFinite,now>=start,now-start<seconds else { throw ExperimentQueueError.invalid("Diagnostic time limit invalid/exhausted") }
        guard let bytes=memory(),bytes>=0 else { throw ExperimentQueueError.invalid("Diagnostic RSS unavailable") }
        peakResidentBytes=max(peakResidentBytes,bytes);guard bytes<=512*1024*1024 else { throw ExperimentQueueError.invalid("Diagnostic RSS limit") }
    }
    var elapsed:Double { max(0,clock()-start) }
}
struct HeadFitArtifact:Codable,Equatable { let filename:String,sha256:String,kind:String }
struct HeadFitBaselineState:Codable {
    var recipe=headFitRecipe,seed="241",solver="baseline"
    let arm:MotionExperimentArm,inputIdentity:String,featureSHA256:String,head:MotionReadout,epoch:HeadFitBaselineEpoch,history:[HeadFitBaselineEpoch]
}
struct HeadFitReferenceState:Codable {
    var recipe=headFitRecipe,seed="241",solver="reference"
    let arm:MotionExperimentArm,inputIdentity:String,featureSHA256:String,head:MotionReadout,iteration:Int,evaluation:HeadFitEvaluation,historySegments:[HeadFitArtifact]
}
struct HeadFitComparison:Codable {
    var recipe=headFitRecipe,seed="241"
    let arm:MotionExperimentArm,inputIdentity:String,featureSHA256:String,originalHead:MotionReadout,baseline:HeadFitBaselineRun,reference:HeadFitRun,outcome:HeadFitOutcome
}
struct HeadFitReport:Codable {
    var schema=1,recipe=headFitRecipe,seed="241",complete=false,checksPassed=false
    let deviceAdmitted=false
    var reason:String?,completedFits=0,featureEncodings=0,productiveUpdates=0,referenceSteps=0,baselineGradientEvaluations=0,referenceGradientEvaluations=0,productionScoreEvaluations=0
    var elapsedSeconds=0.0,peakResidentBytes=0
    var comparisons=[HeadFitComparison](),artifacts=[HeadFitArtifact]()
    let provenance:[String:String]
}
typealias HeadFitDataProvider=(VisualSNNGraph,MotionExperimentArm,() throws -> Void,() -> Void) throws -> HeadFitDataset
enum HeadFitStudy {
    static func run(graph:VisualSNNGraph,root:URL,provenance:[String:String],seconds:Double,dataProvider:HeadFitDataProvider={ graph,arm,boundary,encoded in try HeadFitData.encode(graph:graph,arm:arm,boundary:boundary,onEncoding:encoded) }) -> HeadFitReport {
        let limit=HeadFitLimit(seconds:seconds);var report=HeadFitReport(provenance:provenance),expectedIdentity:String?
        func bytes(_ data:Data,filename:String,kind:String) throws -> HeadFitArtifact {
            try limit.check();try headFitPublish(data,to:root.appendingPathComponent(filename));let ref=HeadFitArtifact(filename:filename,sha256:MotionAuditHash.digest(data),kind:kind);report.artifacts.append(ref);try limit.check();return ref
        }
        func retain<T:Encodable>(_ value:T,filename:String,kind:String) throws -> HeadFitArtifact { try bytes(headFitJSON(value),filename:filename,kind:kind) }
        do {
            try limit.check()
            for arm in MotionExperimentArm.allCases {
                print("ENCODE \(arm.rawValue) training only");fflush(stdout)
                let data=try dataProvider(graph,arm,limit.check,{ report.featureEncodings+=1 })
                if let expected=expectedIdentity { guard data.inputIdentity==expected else { throw ExperimentQueueError.invalid("Matched training inputs differ") } }
                else { expectedIdentity=data.inputIdentity;_=try retain(data.inputs,filename:"241-inputs.json",kind:"input-manifest") }
                let featureBytes=HeadFitFeatureFile.encode(data.rows)
                _=try bytes(featureBytes,filename:"\(arm.rawValue)-features.bin",kind:"features")
                let rows=try HeadFitFeatureFile.decode(featureBytes,width:data.rows.features[0].count,labels:data.rows.labels,expectedSHA256:data.featureSHA256)
                let meta=HeadFitFeatureMetadata(arm:arm,width:rows.features[0].count,labels:rows.labels,inputIdentity:data.inputIdentity,featureSHA256:data.featureSHA256,wiringSHA256:data.wiringSHA256,rawMoments:data.rawMoments,normalizedMoments:data.normalizedMoments,activity:data.activity,representation:data.representation)
                _=try retain(meta,filename:"\(arm.rawValue)-features.json",kind:"feature-metadata")
                let initial=MotionReadout(width:rows.features[0].count,seed:241 ^ 0x6a09e667f3bcc909)
                let baseline=try HeadFitBaseline.run(rows:rows,initial:initial,seed:241,boundary:limit.check,onUpdate:{ report.productiveUpdates+=1 },onEvaluation:{ report.baselineGradientEvaluations+=1 },save:{ head,epoch,history in
                    _=try retain(HeadFitBaselineState(arm:arm,inputIdentity:data.inputIdentity,featureSHA256:data.featureSHA256,head:head,epoch:epoch,history:history),filename:"\(arm.rawValue)-baseline-epoch\(epoch.epoch).json",kind:"baseline-state")
                })
                report.productionScoreEvaluations+=1
                _=try retain(baseline,filename:"\(arm.rawValue)-baseline-result.json",kind:"fit-result");report.completedFits+=1
                print("BASELINE \(arm.rawValue) \(baseline.final.score.correct)/256");fflush(stdout)
                var segments=[HeadFitArtifact]()
                let reference=try HeadFitSolver.reference(rows:rows,initial:initial,boundary:limit.check,onStep:{ report.referenceSteps+=1 },onEvaluation:{ report.referenceGradientEvaluations+=1 },save:{ head,evaluation,iteration,segment in
                    segments.append(try retain(segment,filename:"\(arm.rawValue)-reference-history-\(iteration).json",kind:"reference-history"))
                    _=try retain(HeadFitReferenceState(arm:arm,inputIdentity:data.inputIdentity,featureSHA256:data.featureSHA256,head:head,iteration:iteration,evaluation:evaluation,historySegments:segments),filename:"\(arm.rawValue)-reference-step\(iteration).json",kind:"reference-state")
                })
                report.productionScoreEvaluations+=2
                _=try retain(reference,filename:"\(arm.rawValue)-reference-result.json",kind:"fit-result");report.completedFits+=1
                let comparison=HeadFitComparison(arm:arm,inputIdentity:data.inputIdentity,featureSHA256:data.featureSHA256,originalHead:initial,baseline:baseline,reference:reference,outcome:HeadFitOutcome.make(baseline:baseline,reference:reference,representation:data.representation))
                report.comparisons.append(comparison)
                print("REFERENCE \(arm.rawValue) \(reference.final.score.correct)/256 gap=\(reference.final.numericalGap) \(reference.termination)");fflush(stdout)
            }
            try limit.check();report.complete=report.completedFits==6
            report.checksPassed=report.complete && report.featureEncodings==768 && report.productiveUpdates==6144 && report.referenceSteps<=24576 && report.baselineGradientEvaluations==27 && report.referenceGradientEvaluations==report.referenceSteps+3 && report.productionScoreEvaluations==9
            if !report.checksPassed { report.reason="Diagnostic completion/counters inconsistent" }
        } catch { report.reason=String(String(describing:error).prefix(2048)) }
        report.elapsedSeconds=limit.elapsed;report.peakResidentBytes=limit.peakResidentBytes;return report
    }
}
