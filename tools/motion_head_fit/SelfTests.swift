import Foundation

func check(_ condition: @autoclosure () throws -> Bool,_ text: String) throws { if try !condition() { throw AuditFixtureError.failed(text) } }
func close(_ a:Double,_ b:Double,_ tolerance:Double=1e-10) -> Bool { a.isFinite && b.isFinite && abs(a-b)<=tolerance }
enum HeadFitSelfTests {
    static func rows(identical:Bool=false) -> PeriodicRows {
        PeriodicRows(features:(0..<256).map { i in (0..<4).map { j in identical ? (j == 0 ? 1.0:0) : (j == i%4 ? 1.0:0) } },labels:(0..<256).map { $0%4 })
    }
    static func numericTests() throws -> Int {
        let rows=rows();var head=MotionReadout(width:4,seed:1);head.weights=Array(repeating:0,count:20)
        let zero=try HeadFitObjective.evaluate(head:head,rows:rows)
        try check(close(zero.score.meanCE,log(4)),"Zero head mean CE")
        try check(close(zero.gradient[0],-0.1875) && close(zero.gradient[1],0.0625) && close(zero.gradient[4],0),"Mean gradient/bias")
        try check(close(zero.gapRaw,3.4641016151377544),"Independent zero-head gap")
        for c in 0..<4 { for j in 0..<4 { head.weights[c*5+j]=c == j ? 8*sqrt(3)/4 : -8/(4*sqrt(3)) } }
        let optimum=try HeadFitObjective.evaluate(head:head,rows:rows)
        try check(close(optimum.score.meanCE,0.029164370880306496) && optimum.score.correct==256,"Analytic radius8 optimum")
        try check(abs(optimum.gapRaw)<1e-12 && close(optimum.gradientNorm,0.01659489136528606),"Analytic gradient/certificate")
        try HeadFitObjective.checkParity(head:head,rows:rows,evaluation:optimum)
        let converged=try HeadFitSolver.reference(rows:rows,initial:head)
        try check(converged.termination == "gap-tolerance" && converged.history.count==1,"Convergence at initialization")
        var large=head;large.weights[4]=20
        let projected=try HeadFitSolver.project(large)
        try check(HeadFitObjective.norm(projected.weights)<=8 && close(HeadFitObjective.norm(projected.weights),8*(1-pow(2,-40))),"Bias included in norm projection")
        let trained=try HeadFitSolver.reference(rows:rows,initial:MotionReadout(width:4,seed:1))
        try check(trained.final.score.correct==256 && trained.final.numericalGap<=1e-4 && abs(trained.final.score.meanCE-optimum.score.meanCE)<1e-4,"Synthetic one-hot fit reaches known optimum")
        let negative=try HeadFitSolver.reference(rows:self.rows(identical:true),initial:MotionReadout(width:4,seed:1))
        try check(negative.final.score.correct==64 && abs(negative.final.score.meanCE-log(4))<1e-8 && negative.termination=="gap-tolerance","Identical-feature balanced negative")
        let capped=try HeadFitSolver.reference(rows:rows,initial:MotionReadout(width:4,seed:1),limit:1)
        try check(capped.termination=="iteration-cap" && capped.history.count==2,"Cap is explicit")
        return 5
    }
    static func finiteDifferenceTests() throws -> Int {
        let x:[[Double]]=[[1,0,0,0],[0,0.6,0.8,0],[-0.5,0.5,0.5,-0.5],[0,0,0,0]],labels=[0,2,1,3]
        let rows=PeriodicRows(features:(0..<256).map { x[$0%4] },labels:(0..<256).map { labels[$0%4] })
        var head=MotionReadout(width:4,seed:0)
        head.weights=[0.2,-0.3,0.4,-0.1,0.05,-0.4,0.1,0.2,0.3,-0.1,0.3,0.2,-0.5,0.4,0.2,-0.1,0.4,0.1,-0.2,-0.15]
        let evaluated=try HeadFitObjective.evaluate(head:head,rows:rows)
        try check(close(evaluated.score.meanCE,1.415262649099525) && close(evaluated.gapRaw,3.0186997451647732),"Independent nonuniform-logit golden")
        for j in head.weights.indices {
            var plus=head,minus=head;plus.weights[j]+=1e-5;minus.weights[j]-=1e-5
            let diff=(try HeadFitObjective.evaluate(head:plus,rows:rows).score.meanCE-HeadFitObjective.evaluate(head:minus,rows:rows).score.meanCE)/2e-5
            try check(abs(diff-evaluated.gradient[j])<1e-8,"Finite difference coordinate \(j)")
        }
        return 2
    }
    static func representationTests() throws -> Int {
        let distinct=try HeadFitRepresentation.summarize(rows:rows()),negative=try HeadFitRepresentation.summarize(rows:rows(identical:true))
        try check(distinct.collisionCeilingCorrect==256 && negative.collisionCeilingCorrect==64,"Exact collision ceilings")
        try check(negative.constantColumns==4 && negative.zeroColumns==3,"Exact constant/zero coordinates")
        let near=PeriodicRows(features:(0..<256).map { i in let row=(0..<5).map { j in j==0 ? 1.0 : (j-1==i%4 ? 0.001:0) };return row.map { $0/sqrt(1.000001) } },labels:(0..<256).map { $0%4 })
        try check(try HeadFitRepresentation.summarize(rows:near).collisionCeilingCorrect==256,"Near-equal does not mean identical")
        let run=try HeadFitSolver.reference(rows:near,initial:MotionReadout(width:5,seed:1),limit:1)
        try check(run.termination=="iteration-cap","Near-collinear cap remains inconclusive")
        var invalid=MotionReadout(width:4,seed:0);invalid.weights[0] = .nan
        do { _=try HeadFitObjective.evaluate(head:invalid,rows:rows());throw AuditFixtureError.failed("NaN accepted") } catch ExperimentQueueError.invalid { }
        return 3
    }
    static func run(graphURL:URL) throws -> Int { try numericTests()+finiteDifferenceTests()+representationTests()+dataTests()+boundaryTests()+kernelTests(graphURL:graphURL) }
}

extension HeadFitSelfTests {
    static func dataTests() throws -> Int {
        let rows=rows(),bytes=HeadFitFeatureFile.encode(rows)
        let hash=MotionAuditHash.digest(bytes)
        let restored=try HeadFitFeatureFile.decode(bytes,width:4,labels:rows.labels,expectedSHA256:hash)
        try check(restored.features==rows.features && restored.labels==rows.labels,"Feature binary roundtrip")
        var corrupt=bytes;corrupt[0]^=1
        do { _=try HeadFitFeatureFile.decode(corrupt,width:4,labels:rows.labels,expectedSHA256:hash);throw AuditFixtureError.failed("Tampered features accepted") } catch ExperimentQueueError.invalid { }
        let head=MotionReadout(width:4,seed:181 ^ 0x6a09e667f3bcc909)
        var saved=[HeadFitBaselineEpoch](),updates=0
        let baseline=try HeadFitBaseline.run(rows:rows,initial:head,seed:181,onUpdate:{ updates+=1 },save:{ _,metric,_ in saved.append(metric) })
        var direct=head
        for epoch in 1...8 { for i in PeriodicProtocol.order(seed:181,epoch:epoch) { try direct.train(rows.features[i],label:rows.labels[i],rate:0.02) } }
        try check(baseline.head==direct && updates==2048 && saved.count==8,"Exact production baseline parity")
        try check(saved.first!.orderSHA256=="a297a9db57ed7199475c9ac26779109c81fd9e9e788664e3753cf1710166e935","Baseline order golden")
        try check(baseline.history.last!.headSHA256==PeriodicProtocol.doublesHash(direct.weights),"Full final head binding")
        let reference=try HeadFitSolver.reference(rows:rows,initial:head,limit:1)
        let outcome=HeadFitOutcome.make(baseline:baseline,reference:reference,representation:try HeadFitRepresentation.summarize(rows:rows))
        try check(!outcome.deviceAdmitted && !outcome.referenceConverged,"Cap cannot admit device")
        let unavailable=HeadFitBaselineRun(head:baseline.head,initial:baseline.initial,final:baseline.final,history:baseline.history,productionParityError:0.1,unclippedAgreement:false)
        let domainOnly=HeadFitOutcome.make(baseline:unavailable,reference:reference,representation:try HeadFitRepresentation.summarize(rows:rows))
        try check(baseline.final.norm<=8 && domainOnly.baselineWithinReferenceDomain,"Domain membership is distinct from loss comparability")
        let encoded=try headFitJSON(baseline),decoded=try JSONDecoder().decode(HeadFitBaselineRun.self,from:encoded)
        try check(decoded.head==baseline.head && decoded.history==baseline.history,"Full baseline state coding")
        return 3
    }
    static func boundaryTests() throws -> Int {
        var now=0.0;let limit=HeadFitLimit(seconds:1,clock:{ now },memory:{ 1 })
        try limit.check();now=1
        do { try limit.check();throw AuditFixtureError.failed("Budget accepted") } catch ExperimentQueueError.invalid { }
        let memory=HeadFitLimit(seconds:1,clock:{ 0 },memory:{ nil })
        do { try memory.check();throw AuditFixtureError.failed("RSS missing accepted") } catch ExperimentQueueError.invalid { }
        let root=URL(fileURLWithPath:"/tmp/head-fit-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false);defer { try? FileManager.default.removeItem(at:root) }
        let output=root.appendingPathComponent("state.json")
        try headFitValidatePaths(output:output,root:root)
        try headFitPublish(Data("full-state".utf8),to:output)
        do { try headFitPublish(Data("replacement".utf8),to:output);throw AuditFixtureError.failed("Overwrite accepted") } catch let failure as CocoaError where failure.code == .fileWriteFileExists { }
        try check(try Data(contentsOf:output)==Data("full-state".utf8),"Publication preserves original")
        return 2
    }
}

extension HeadFitSelfTests {
    static func kernelTests(graphURL:URL) throws -> Int {
        let graph=try VisualSNNGraph.load(graphURL),clip=try MotionAuditRaster(seed:131,panel:.reference).clip(qx:0,qy:0,label:0)
        try check(PeriodicProtocol.hash(clip.frames)=="69731427413465df71815998d39b6c441f892e18915f5df549818935889112c6","Frozen raster byte parity")
        for arm in MotionExperimentArm.allCases {
            let circuit=try MotionCircuit(graph:graph,arm:arm,recurrenceGain:0.9)
            let observed=try circuit.observe(clip,collectActivity:true),plain=try circuit.features(clip)
            try check(observed.features==plain,"Shared observation/kernel feature parity")
        }
        let oversized=HeadFitLimit(seconds:1,clock:{0},memory:{512*1024*1024+1})
        do { try oversized.check();throw AuditFixtureError.failed("Excess RSS accepted") } catch ExperimentQueueError.invalid { }
        return 1
    }
}

// A complete controller/export contract test, explicitly marked as synthetic.
// It creates no seed241 raster, circuit observation or scientific invocation.
extension HeadFitSelfTests {
    static func syntheticDataset(graph:VisualSNNGraph,arm:MotionExperimentArm,boundary:() throws -> Void,encoded:() -> Void) throws -> HeadFitDataset {
        let width=arm == .direct ? 111:100
        let features=(0..<256).map { i in (0..<width).map { j in (j==width-1 ? 1.0:(j==i%4 ? 0.01:0))/sqrt(1.0001) } }
        let rows=PeriodicRows(features:features,labels:(0..<256).map { $0%4 }),moments=HeadFitMoments.calculate(features)
        var rng=MotionRNG(state:241 ^ 0x243f6a8885a308d3)
        let dx=rng.unit(),dy=rng.unit(),contrast=0.7+0.2*rng.unit();_=rng.unit()
        var balance=MotionFrameBalance(),clips=[HeadFitInputClip]()
        for q in 0..<64 { for label in 0..<4 {
            try boundary();encoded()
            let hashes=(0..<18).map { t in MotionAuditHash.digest(Data("synthetic-frame/\(MotionAuditRaster.modulo(q+t*(label%2==0 ? 1:-1),64))".utf8)) }
            try balance.add(label:label,hashes:hashes)
            clips.append(HeadFitInputClip(sourceID:"synthetic-head-fit-fixture/241/reference/\(q%8)-\(q/8)/\(label)",label:label,inputSHA256:MotionAuditHash.digest(Data("synthetic-clip/\(q)/\(label)".utf8)),frameSHA256:hashes))
        } }
        let inputs=HeadFitInputs(recipe:headFitRecipe,seed:"241",panel:"reference",deltaX:dx,deltaY:dy,contrast:contrast,speed:1,clips:clips,frameBalance:balance.evidence())
        var activity=MotionActivitySummary();activity.clips=256;activity.nonzeroClips=256;activity.rawMeanVariance=moments.meanVariance
        let wiring=arm == .direct ? "direct-no-recurrence":MotionAuditHash.digest(try headFitJSON(arm == .fly ? graph.connectome:graph.shuffled))
        return HeadFitDataset(rows:rows,activity:activity,rawMoments:moments,normalizedMoments:moments,inputs:inputs,inputIdentity:MotionAuditHash.digest(try headFitJSON(inputs)),featureSHA256:MotionAuditHash.digest(HeadFitFeatureFile.encode(rows)),wiringSHA256:wiring,representation:try HeadFitRepresentation.summarize(rows:rows))
    }
    static func export(graphURL:URL,root:URL) throws {
        try headFitValidatePaths(output:root.appendingPathComponent("study.json"),root:root)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        let graph=try VisualSNNGraph.load(graphURL)
        let report=HeadFitStudy.run(graph:graph,root:root,provenance:["execution":"synthetic controller/export fixture; no motion evidence","syntheticFixture":"true"],seconds:465,dataProvider:syntheticDataset)
        try headFitPublish(headFitJSON(report),to:root.appendingPathComponent("study.json"))
        guard report.complete,report.checksPassed else { throw AuditFixtureError.failed("Synthetic controller failed: \(report.reason ?? "unknown")") }
    }
}
