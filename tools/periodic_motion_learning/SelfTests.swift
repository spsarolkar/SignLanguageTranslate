import Foundation

func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw AuditFixtureError.failed(message) }
}
enum PeriodicSelfTests {
    static func protocolTests() throws -> Int {
        try require(PeriodicSplit.allCases.count == 7 && PeriodicSplit.tests.count == 5, "Seven partitions/five tests")
        let seed: UInt64 = 181
        try require(PeriodicSplit.train.actualSeed(seed) == seed, "Train seed")
        try require(PeriodicSplit.validation.actualSeed(seed) == seed ^ 0xa5a5a5a5a5a5a5a5, "Validation seed")
        for split in PeriodicSplit.tests { try require(split.actualSeed(seed) == seed ^ 0x5a5a5a5a5a5a5a5a, "Test seed") }
        try require(PeriodicSplit.phase.panel == .phaseOnly && PeriodicSplit.speed.panel == .speedOnly && PeriodicSplit.contrast.panel == .contrastOnly && PeriodicSplit.combined.panel == .speedAndContrast, "Panels")
        let order = PeriodicProtocol.order(seed: seed, epoch: 1)
        try require(PeriodicProtocol.indicesHash(order) == "a297a9db57ed7199475c9ac26779109c81fd9e9e788664e3753cf1710166e935", "Independent order golden")
        try require(order.count == 256 && Set(order) == Set(0..<256) && order == PeriodicProtocol.order(seed: seed, epoch: 1), "Complete deterministic order")
        try require(order != PeriodicProtocol.order(seed: seed, epoch: 2), "Fresh epoch order")
        try require(MotionDirectionTask.trainingOrder(seed: seed, epoch: 1).count == 128, "Legacy order unchanged")
        let permutation = PeriodicProtocol.permutation(seed: seed, split: .id)
        try require(PeriodicProtocol.indicesHash(permutation) == "89fb33a0fa8f611a1785792e96891206bb71480682b5385e1e2d4d4035e1d095", "Independent permutation golden")
        try require(permutation.count == 18 && permutation.first == 0 && permutation.last == 17 && Set(permutation) == Set(0..<18), "Interior permutation")
        try require(permutation == PeriodicProtocol.permutation(seed: seed, split: .id), "Shared panel permutation")
        let raster = try MotionAuditRaster(seed: seed, panel: .reference)
        let clip = try raster.clip(qx: 0, qy: 0, label: 0)
        try require(clip.id == "motion-benchmark-audit-v1/181/reference/0-0/0", "Truthful raster identity")
        try require(PeriodicProtocol.hash(clip.frames) == "edb90117e7108c6e913908075f3dff65a4ad25980370697bb66ebe7c53f3d144", "Frozen raster canonical bytes")
        let reversed = try PeriodicProtocol.control(clip, kind: .reversed, permutation: permutation)
        try require(reversed.frames == clip.reversingFrames().frames && reversed.label == 0, "Reversal retains label")
        let sorted = try PeriodicProtocol.control(clip, kind: .sorted, permutation: permutation)
        let sortedReverse = try PeriodicProtocol.control(reversed, kind: .sorted, permutation: permutation)
        try require(sorted.frames == sortedReverse.frames, "Canonical bag invariant to reversal including repeated frames")
        let first = try PeriodicProtocol.control(clip, kind: .first, permutation: permutation)
        let final = try PeriodicProtocol.control(clip, kind: .final, permutation: permutation)
        try require(first.frames == Array(repeating: Array(clip.frames.prefix(1024)), count: 18).flatMap { $0 }, "First repeated")
        try require(final.frames == Array(repeating: Array(clip.frames.suffix(1024)), count: 18).flatMap { $0 }, "Final repeated")
        let permuted = try PeriodicProtocol.control(clip, kind: .permuted, permutation: permutation)
        try require(Array(permuted.frames.prefix(1024)) == Array(clip.frames.prefix(1024)) && Array(permuted.frames.suffix(1024)) == Array(clip.frames.suffix(1024)), "Endpoints preserved")
        do { _ = try PeriodicProtocol.control(clip, kind: .permuted, permutation: Array(repeating: 0, count: 18)); throw AuditFixtureError.failed("Bad permutation accepted") } catch ExperimentQueueError.invalid { }
        return 6
    }
    static func run() throws -> Int { try protocolTests() + learningTests() + gateTests() + completeGateTests() + boundaryTests() }
}

extension PeriodicSelfTests {
    static func learningTests() throws -> Int {
        let rows = PeriodicRows(features: (0..<256).map { i in (0..<100).map { $0 == i % 4 ? 1.0 : 0.0 } }, labels: (0..<256).map { $0 % 4 })
        let tests = Dictionary(uniqueKeysWithValues: PeriodicSplit.tests.map { split in (split.rawValue, Dictionary(uniqueKeysWithValues: PeriodicControl.allCases.map { ($0.rawValue, rows) })) })
        var data = PeriodicEncodedData(train: rows, validation: rows, tests: tests, activity: MotionActivitySummary(), inputIdentity: String(repeating: "a", count: 64), featureHashes: [:], wiringSHA256: String(repeating: "b", count: 64))
        var updateCalls = 0
        let full = try PeriodicTrainer.run(data: data, seed: 181, arm: .fly, onUpdate: { updateCalls += 1 })
        try require(updateCalls == 2048, "Actual productive update accounting")
        try require(full.trainFinal.correct == 256 && full.trainFinal.meanCE < full.trainInitial.meanCE, "Independent separable features learn")
        try require(full.completedEpochs == 8 && full.updates == 2048 && full.history.count == 8, "Fixed productive budget")
        try require(PeriodicProtocol.doublesHash(full.originalHead.weights) == "31c4e655e6259eb2fc63aaed63c8a4dd1e8ffc0a7736ed6d07e9398c5888c40f", "Original head golden parity")
        var saved: PeriodicCheckpoint?
        enum Pause: Error { case now }
        do { _ = try PeriodicTrainer.run(data: data, seed: 181, arm: .fly, save: { state in saved = state; if state.completedEpoch == 3 { throw Pause.now } }); throw AuditFixtureError.failed("Pause missing") } catch Pause.now { }
        let resumed = try PeriodicTrainer.run(data: data, seed: 181, arm: .fly, checkpoint: saved)
        try require(resumed.finalHead == full.finalHead && resumed.history == full.history, "Full-state resume matches uninterrupted SGD")
        var broken = saved!; broken.inputIdentity = String(repeating: "c", count: 64)
        do { _ = try PeriodicTrainer.run(data: data, seed: 181, arm: .fly, checkpoint: broken); throw AuditFixtureError.failed("Wrong checkpoint identity accepted") } catch ExperimentQueueError.invalid { }
        data.validation = PeriodicRows(features: Array(repeating: Array(repeating: 0.0, count: 100), count: 256), labels: rows.labels)
        let changedValidation = try PeriodicTrainer.run(data: data, seed: 181, arm: .fly)
        try require(changedValidation.finalHead == full.finalHead, "Validation cannot train/select head")
        var head = MotionReadout(width: 100, seed: 0); head.weights = Array(repeating: 0, count: 404)
        for c in 0..<4 { head.weights[c * 101 + c] = 4 }
        try require(try PeriodicScore.evaluate(head, rows: rows).correct == 256, "Confusion scorer")
        try require(try PeriodicScore.evaluate(head, rows: rows, opposite: true).correct == 0, "Opposite scoring changes labels only")
        let invalid = PeriodicRows(features: [[Double.nan]], labels: [0])
        do { _ = try PeriodicScore.evaluate(head, rows: invalid); throw AuditFixtureError.failed("Nonfinite feature accepted") } catch ExperimentQueueError.invalid { }
        return 5
    }
    static func score(_ correct: [Int], _ ce: Double) -> PeriodicScore {
        var confusion = Array(repeating: 0, count: 16)
        for c in 0..<4 { confusion[c * 4 + c] = correct[c]; confusion[c * 4 + (c + 1) % 4] = 64 - correct[c] }
        return PeriodicScore(confusion: confusion, meanCE: ce)
    }
    static func gateTests() throws -> Int {
        let initial = score([24,24,24,24], 1.4), final = score([48,48,48,48], 0.7)
        let staticScore = PeriodicScore(confusion: (0..<16).map { $0 % 4 == 0 ? 64 : 0 }, meanCE: 1.4)
        let reversed = PeriodicScore(confusion: (0..<16).map { final.confusion[(($0 / 4) ^ 1) * 4 + $0 % 4] }, meanCE: 2)
        var panel = PeriodicPanelScores(initial: initial, final: final, controls: ["reversed":reversed,"reversedOpposite":final,"first":staticScore,"final":staticScore,"sorted":score([32,32,32,32],1.2),"permuted":final,"zero":staticScore])
        try require(PeriodicGate.panelReasons(panel).isEmpty, "Exact inclusive accuracy/sorted thresholds")
        panel.final = score([47,48,48,48],0.7)
        try require(!PeriodicGate.panelReasons(panel).isEmpty, "One count below threshold rejects")
        panel.final = score([39,51,51,51],0.7)
        try require(PeriodicGate.panelReasons(panel).contains("class-recall"), "No averaging failed class")
        panel.final = final; panel.controls["first"] = score([17,16,16,16],1.4)
        try require(PeriodicGate.panelReasons(panel).contains("first-balance"), "Static control integrity")
        panel.controls["first"] = staticScore; panel.controls["reversedOpposite"] = score([48,48,48,48],0.71)
        try require(PeriodicGate.panelReasons(panel).contains("reversal-identity"), "Reversal CE identity")
        panel.controls["reversedOpposite"] = final; panel.controls["sorted"] = score([33,32,32,32],1.2)
        try require(PeriodicGate.panelReasons(panel).contains("sorted-bound"), "Sorted upper bound")
        panel.controls["sorted"] = score([32,32,32,32],1.2); panel.final = score([48,48,48,48],.nan)
        try require(PeriodicGate.panelReasons(panel).contains("invalid-score"), "Nonfinite gate rejection")
        var activity = MotionActivitySummary(); activity.clips = 256; activity.nonzeroClips = 244; activity.rawMeanVariance = 2e-8; activity.noninputSpikeFraction = 0.25
        try require(PeriodicGate.activityReasons(activity).isEmpty, "Activity inclusive limits")
        activity.nonzeroClips = 243
        try require(!PeriodicGate.activityReasons(activity).isEmpty, "Activity count boundary")
        try require(!PeriodicGate.evaluate([]).valid && !PeriodicGate.evaluate([]).deviceAdmitted, "Missing results cannot admit device")
        return 5
    }
}

extension PeriodicSelfTests {
    static func fakeResult(seed: UInt64, arm: MotionExperimentArm) -> PeriodicResult {
        let head = MotionReadout(width: arm == .direct ? 111 : 100, seed: seed ^ 0x6a09e667f3bcc909)
        let initial = score([24,24,24,24],1.4), final = score([48,48,48,48],0.7)
        let baseline = PeriodicScore(confusion: (0..<16).map { $0 % 4 == 0 ? 64 : 0 }, meanCE: 1.5)
        var reversedConfusion = [Int]()
        for row in 0..<4 { for column in 0..<4 { reversedConfusion.append(final.confusion[(row ^ 1) * 4 + column]) } }
        let panel = PeriodicPanelScores(initial: initial, final: final, controls: ["first":baseline,"final":baseline,"zero":baseline,"sorted":score([32,32,32,32],1.2),"permuted":final,"reversedOpposite":final,"reversed":PeriodicScore(confusion: reversedConfusion,meanCE:2)])
        var activity = MotionActivitySummary(); activity.clips = 256; activity.nonzeroClips = 244; activity.rawMeanVariance = 2e-8; activity.noninputSpikeFraction = 0.25
        let keys = ["train/normal","validation/normal"] + PeriodicSplit.tests.flatMap { split in PeriodicControl.allCases.map { split.rawValue + "/" + $0.rawValue } }
        let history = (1...8).map { epoch in PeriodicEpoch(epoch: epoch, onlineTrainCE: 1, validation: final, orderSHA256: PeriodicProtocol.indicesHash(PeriodicProtocol.order(seed:seed,epoch:epoch)), headSHA256: PeriodicProtocol.doublesHash(head.weights)) }
        return PeriodicResult(seed: String(seed), arm: arm, inputIdentity: String(repeating:"a",count:64), graphSHA256: VisualSNNGraph.digest, wiringSHA256: arm == .direct ? "direct-no-recurrence" : String(repeating:"b",count:64), featureHashes: Dictionary(uniqueKeysWithValues:keys.map { ($0,String(repeating:"c",count:64)) }), configuredGain:0.9,effectiveRecurrenceGain:arm == .direct ? 0 : 0.9,originalHead:head,finalHead:head,completedEpochs:8,updates:2048,history:history,trainInitial:initial,trainFinal:final,panels:Dictionary(uniqueKeysWithValues:PeriodicSplit.tests.map { ($0.rawValue,panel) }),activity:activity)
    }
    static func completeGateTests() throws -> Int {
        let nine = PeriodicProtocol.seeds.flatMap { seed in MotionExperimentArm.allCases.map { fakeResult(seed:seed,arm:$0) } }
        try require(PeriodicGate.evaluate(nine).deviceAdmitted, "Synthetic full valid gate matrix admits")
        try require(!PeriodicGate.evaluate(Array(nine.dropLast())).valid, "Missing job rejects")
        var duplicate = nine; duplicate[8] = nine[0]
        try require(!PeriodicGate.evaluate(duplicate).valid, "Duplicate job rejects")
        var objects = try JSONSerialization.jsonObject(with: periodicJSON(nine)) as! [[String:Any]]
        objects[0]["inputIdentity"] = String(repeating:"d",count:64)
        let changed = try JSONDecoder().decode([PeriodicResult].self,from:JSONSerialization.data(withJSONObject:objects))
        try require(!PeriodicGate.evaluate(changed).valid, "Valid-looking wrong input digest rejects")
        objects = try JSONSerialization.jsonObject(with: periodicJSON(nine)) as! [[String:Any]]
        objects[0]["updates"] = 2047
        let progress = try JSONDecoder().decode([PeriodicResult].self,from:JSONSerialization.data(withJSONObject:objects))
        try require(!PeriodicGate.evaluate(progress).valid, "Wrong progress rejects")
        var panel = nine[0].panels["id"]!
        panel.initial = score([40,40,40,40],1.4)
        try require(PeriodicGate.panelReasons(panel).isEmpty, "Exact32 gain passes")
        panel.initial = score([41,40,40,40],1.4)
        try require(PeriodicGate.panelReasons(panel).contains("initial-gain"), "Gain31 rejects")
        panel.initial = score([24,24,24,24],0.7)
        try require(PeriodicGate.panelReasons(panel).contains("test-ce"), "Equal CE rejects")
        let bad = PeriodicManifest(nominalSeed:"181",partitions:[])
        do { try bad.validate(); throw AuditFixtureError.failed("Missing manifest accepted") } catch ExperimentQueueError.invalid { }
        return 3
    }
}

extension PeriodicSelfTests {
    static func boundaryTests() throws -> Int {
        let root = URL(fileURLWithPath: "/tmp/periodic-path-fixture-" + UUID().uuidString).resolvingSymlinksInPath()
        try periodicValidateStudyPaths(output: root.appendingPathComponent("study.json"), root: root)
        do { try periodicValidateStudyPaths(output: URL(fileURLWithPath:"/var/not-periodic/study.json"),root:root); throw AuditFixtureError.failed("Non-tmp path accepted") } catch AuditFixtureError.failed(let text) where text == "Fresh temporary study paths required" { }
        var now = 10.0
        let limit = PeriodicResourceLimit(seconds: 5, clock: { now }, memory: { 1024 })
        try limit.check(); now = 15
        do { try limit.check(); throw AuditFixtureError.failed("Time limit accepted") } catch ExperimentQueueError.invalid { }
        let unavailable = PeriodicResourceLimit(seconds: 5, clock: { 0 }, memory: { nil })
        do { try unavailable.check(); throw AuditFixtureError.failed("Missing RSS accepted") } catch ExperimentQueueError.invalid { }
        let hot = PeriodicResourceLimit(seconds: 5, clock: { 0 }, memory: { 512 * 1024 * 1024 + 1 })
        do { try hot.check(); throw AuditFixtureError.failed("Excess RSS accepted") } catch ExperimentQueueError.invalid { }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("periodic-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false); defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("state.json"), bytes = Data("full-state-fixture".utf8)
        try periodicPublish(bytes, to: path)
        try require(try Data(contentsOf:path) == bytes, "Durable state bytes")
        do { try periodicPublish(Data("replacement".utf8),to:path); throw AuditFixtureError.failed("State overwritten") } catch let error as CocoaError where error.code == .fileWriteFileExists { }
        try require(try Data(contentsOf:path) == bytes, "No overwrite preservation")
        return 2
    }
}
