import Foundation
import CryptoKit

let headFitRecipe="motion-head-fit-v1"
func headFitJSON<T:Encodable>(_ value:T) throws -> Data { let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys];return try encoder.encode(value) }
struct HeadFitInputClip:Codable { let sourceID:String,label:Int,inputSHA256:String,frameSHA256:[String] }
struct HeadFitInputs:Codable {
    let recipe:String,seed:String,panel:String
    let deltaX:Double,deltaY:Double,contrast:Double,speed:Int
    let clips:[HeadFitInputClip],frameBalance:MotionBalanceEvidence
    func validate() throws {
        guard recipe==headFitRecipe,seed=="241",panel=="reference",speed==1,clips.count==256,frameBalance.balanced,
              (0..<1).contains(deltaX),(0..<1).contains(deltaY),(0.7...0.9).contains(contrast) else { throw ExperimentQueueError.invalid("Training-only input recipe mismatch") }
        var balance=MotionFrameBalance(),unique=Set<String>()
        for (i,clip) in clips.enumerated() {
            let phase=i/4,label=i%4
            guard clip.label==label,clip.sourceID=="motion-benchmark-audit-v1/241/reference/\(phase%8)-\(phase/8)/\(label)",unique.insert(clip.inputSHA256).inserted else { throw ExperimentQueueError.invalid("Training source order/identity mismatch") }
            try balance.add(label:label,hashes:clip.frameSHA256)
        }
        let actual=balance.evidence()
        guard actual.balanced,actual.counts==frameBalance.counts,actual.uniqueCounts==frameBalance.uniqueCounts,actual.digests==frameBalance.digests else { throw ExperimentQueueError.invalid("Actual frame balance mismatch") }
    }
}
struct HeadFitMoments:Codable {
    let count:Int,mean:[Double],variance:[Double],meanVariance:Double
    static func calculate(_ rows:[[Double]]) -> Self {
        var mean=Array(repeating:0.0,count:rows[0].count),m2=mean,count=0
        for row in rows { count+=1;for j in row.indices { let delta=row[j]-mean[j];mean[j]+=delta/Double(count);m2[j]+=delta*(row[j]-mean[j]) } }
        let variance=m2.map { max(0,$0/Double(count)) }
        return Self(count:count,mean:mean,variance:variance,meanVariance:variance.reduce(0,+)/Double(variance.count))
    }
}
struct HeadFitDataset {
    let rows:PeriodicRows,activity:MotionActivitySummary,rawMoments:HeadFitMoments,normalizedMoments:HeadFitMoments,inputs:HeadFitInputs
    let inputIdentity:String,featureSHA256:String,wiringSHA256:String,representation:HeadFitRepresentationSummary
}
struct HeadFitFeatureMetadata:Codable {
    var recipe=headFitRecipe,seed="241",count=256,graphSHA256=VisualSNNGraph.digest
    let arm:MotionExperimentArm,width:Int,labels:[Int],inputIdentity:String,featureSHA256:String,wiringSHA256:String
    let rawMoments:HeadFitMoments,normalizedMoments:HeadFitMoments,activity:MotionActivitySummary,representation:HeadFitRepresentationSummary
}
enum HeadFitFeatureFile {
    static func encode(_ rows:PeriodicRows) -> Data { HeadFitRepresentation.bytes(rows.features.flatMap { $0 }) }
    static func decode(_ bytes:Data,width:Int,labels:[Int],expectedSHA256:String) throws -> PeriodicRows {
        guard (1...4096).contains(width),bytes.count==256*width*8,MotionAuditHash.digest(bytes)==expectedSHA256 else { throw ExperimentQueueError.invalid("Feature bytes/shape/SHA mismatch") }
        let values:[Double]=bytes.withUnsafeBytes { raw in (0..<(256*width)).map { Double(bitPattern:UInt64(littleEndian:raw.loadUnaligned(fromByteOffset:$0*8,as:UInt64.self))) } }
        let rows=PeriodicRows(features:(0..<256).map { Array(values[($0*width)..<(($0+1)*width)]) },labels:labels)
        _=try HeadFitObjective(rows:rows);return rows
    }
}
enum HeadFitData {
    static func encode(graph:VisualSNNGraph,arm:MotionExperimentArm,boundary:() throws -> Void,onEncoding:() -> Void) throws -> HeadFitDataset {
        let raster=try MotionAuditRaster(seed:241,panel:.reference),circuit=try MotionCircuit(graph:graph,arm:arm,recurrenceGain:0.9)
        var rows=[[Double]](),raw=[[Double]](),clips=[HeadFitInputClip](),balance=MotionFrameBalance(),activity=MotionActivityAccumulator(width:circuit.width)
        for qy in 0..<8 { for qx in 0..<8 { for label in 0..<4 {
            try boundary();let clip=try raster.clip(qx:qx,qy:qy,label:label)
            let frameHashes=PeriodicProtocol.frameData(clip).map(MotionAuditHash.digest)
            try balance.add(label:label,hashes:frameHashes)
            let observation=try circuit.observe(clip,collectActivity:true);onEncoding();try activity.add(observation)
            rows.append(observation.features);raw.append(observation.raw)
            clips.append(HeadFitInputClip(sourceID:clip.id,label:label,inputSHA256:PeriodicProtocol.hash(clip.frames),frameSHA256:frameHashes))
        } } }
        let inputs=HeadFitInputs(recipe:headFitRecipe,seed:"241",panel:"reference",deltaX:raster.deltaX,deltaY:raster.deltaY,contrast:raster.contrast,speed:raster.speed,clips:clips,frameBalance:balance.evidence());try inputs.validate()
        let data=PeriodicRows(features:rows,labels:clips.map(\.label));_=try HeadFitObjective(rows:data)
        let wiring=arm == .direct ? "direct-no-recurrence":MotionAuditHash.digest(try headFitJSON(arm == .fly ? graph.connectome:graph.shuffled))
        return HeadFitDataset(rows:data,activity:activity.summary,rawMoments:HeadFitMoments.calculate(raw),normalizedMoments:HeadFitMoments.calculate(rows),inputs:inputs,inputIdentity:MotionAuditHash.digest(try headFitJSON(inputs)),featureSHA256:MotionAuditHash.digest(HeadFitFeatureFile.encode(data)),wiringSHA256:wiring,representation:try HeadFitRepresentation.summarize(rows:data))
    }
}
struct HeadFitBaselineEpoch:Codable,Equatable {
    let epoch:Int,updates:Int,onlineCE:Double,evaluation:HeadFitEvaluation,headSHA256:String,orderSHA256:String
}
struct HeadFitBaselineRun:Codable {
    let head:MotionReadout,initial:HeadFitEvaluation,final:HeadFitEvaluation,history:[HeadFitBaselineEpoch],productionParityError:Double,unclippedAgreement:Bool
}
enum HeadFitBaseline {
    static func run(rows:PeriodicRows,initial:MotionReadout,seed:UInt64,boundary:() throws -> Void={},onUpdate:() -> Void={},onEvaluation:() -> Void={},
                    save:(MotionReadout,HeadFitBaselineEpoch,[HeadFitBaselineEpoch]) throws -> Void={_,_,_ in}) throws -> HeadFitBaselineRun {
        let objective=try HeadFitObjective(rows:rows);var head=initial,history=[HeadFitBaselineEpoch]()
        try boundary();let zero=try objective.evaluate(head:head);onEvaluation();var value=zero
        for epoch in 1...8 {
            let order=PeriodicProtocol.order(seed:seed,epoch:epoch);var loss=0.0
            for i in order { try boundary();loss += try head.train(rows.features[i],label:rows.labels[i],rate:0.02);onUpdate() }
            value=try objective.evaluate(head:head);onEvaluation()
            let metric=HeadFitBaselineEpoch(epoch:epoch,updates:epoch*256,onlineCE:loss/256,evaluation:value,headSHA256:PeriodicProtocol.doublesHash(head.weights),orderSHA256:PeriodicProtocol.indicesHash(order))
            history.append(metric);try save(head,metric,history)
        }
        let parity=try HeadFitObjective.parityError(head:head,rows:rows,evaluation:value)
        return HeadFitBaselineRun(head:head,initial:zero,final:value,history:history,productionParityError:parity,unclippedAgreement:value.minimumTrueProbability>1e-12 && parity<=1e-12)
    }
}
struct HeadFitOutcome:Codable,Equatable {
    let baselineFits:Bool,referenceFits:Bool,referenceConverged:Bool,baselineWithinReferenceDomain:Bool,baselineObjectiveComparable:Bool,exactCollisionCeilingBelow244:Bool,optimizationWitness:Bool
    let ceReferenceMinusBaseline:Double,correctReferenceMinusBaseline:Int,interpretation:String
    let deviceAdmitted=false
    static func fits(_ score:PeriodicScore) -> Bool { score.valid && score.correct>=244 && score.perClassCorrect.allSatisfy { $0>=60 } }
    static func make(baseline:HeadFitBaselineRun,reference:HeadFitRun,representation:HeadFitRepresentationSummary) -> Self {
        let a=fits(baseline.final.score),b=fits(reference.final.score),domain=baseline.final.norm<=8,converged=reference.termination=="gap-tolerance"
        let comparable=domain && baseline.unclippedAgreement
        let delta=reference.final.score.meanCE-baseline.final.score.meanCE,witness=b && !a && comparable && delta < -1e-6
        let interpretation:String
        if a && b { interpretation="both-training-fits" }
        else if a { interpretation="baseline-training-fit" }
        else if witness { interpretation="improved-reference-training-fit" }
        else if b { interpretation="reference-training-fit-without-comparable-ce-improvement" }
        else if converged { interpretation="near-optimal-bounded-ce-without-training-fit" }
        else { interpretation="reference-cap-inconclusive" }
        return Self(baselineFits:a,referenceFits:b,referenceConverged:converged,baselineWithinReferenceDomain:domain,baselineObjectiveComparable:comparable,exactCollisionCeilingBelow244:representation.collisionCeilingCorrect<244,optimizationWitness:witness,ceReferenceMinusBaseline:delta,correctReferenceMinusBaseline:reference.final.score.correct-baseline.final.score.correct,interpretation:interpretation)
    }
}
