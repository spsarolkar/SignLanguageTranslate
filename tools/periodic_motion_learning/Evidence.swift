import Foundation
import CryptoKit

func periodicJSON<T: Encodable>(_ value: T) throws -> Data { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(value) }
func isSHA(_ value: String) -> Bool { value.count == 64 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
struct PeriodicClipIdentity: Codable {
    let sourceID: String, label: Int, frameSHA256: [String], controlSHA256: [String:String]
}
struct PeriodicPartitionIdentity: Codable {
    let partition: PeriodicSplit, actualRasterSeed: String, rasterPanel: MotionAuditPanel
    let deltaX: Double, deltaY: Double, contrast: Double, speed: Int, permutation: [Int]
    let clips: [PeriodicClipIdentity], frameBalance: MotionBalanceEvidence
}
struct PeriodicManifest: Codable {
    var recipe = PeriodicProtocol.recipe
    let nominalSeed: String, partitions: [PeriodicPartitionIdentity]
    func validate() throws {
        guard recipe == PeriodicProtocol.recipe, let seed = UInt64(nominalSeed), PeriodicProtocol.seeds.contains(seed),
              partitions.map(\.partition) == PeriodicSplit.allCases else { throw ExperimentQueueError.invalid("Manifest partition recipe mismatch") }
        var allPixels = Set<String>()
        for part in partitions {
            let split = part.partition
            guard part.actualRasterSeed == String(split.actualSeed(seed)), part.rasterPanel == split.panel,
                  part.permutation == PeriodicProtocol.permutation(seed: seed, split: split), part.clips.count == 256,
                  part.deltaX.isFinite, part.deltaY.isFinite, part.contrast.isFinite,
                  part.frameBalance.balanced,
                  part.frameBalance.counts.count == 18, part.frameBalance.uniqueCounts.count == 18, part.frameBalance.digests.count == 18,
                  part.frameBalance.counts.allSatisfy({ $0 == [64,64,64,64] }), part.frameBalance.uniqueCounts.allSatisfy({ $0 == [64,64,64,64] }),
                  part.frameBalance.digests.allSatisfy({ $0.count == 4 && Set($0).count == 1 && $0.allSatisfy(isSHA) }) else { throw ExperimentQueueError.invalid("Invalid balanced raster partition") }
            var balance = MotionFrameBalance()
            for (i,clip) in part.clips.enumerated() {
                let label = i % 4, phase = i / 4
                guard clip.label == label, clip.sourceID == "motion-benchmark-audit-v1/\(part.actualRasterSeed)/\(part.rasterPanel.rawValue)/\(phase % 8)-\(phase / 8)/\(label)",
                      clip.frameSHA256.count == 18, clip.frameSHA256.allSatisfy(isSHA),
                      Set(clip.controlSHA256.keys) == Set((PeriodicSplit.tests.contains(split) ? PeriodicControl.allCases : [.normal]).map(\.rawValue)),
                      clip.controlSHA256.values.allSatisfy(isSHA), allPixels.insert(clip.controlSHA256["normal"]!).inserted else { throw ExperimentQueueError.invalid("Duplicate/disjointness/source identity failure") }
                try balance.add(label: label, hashes: clip.frameSHA256)
            }
            let rebuilt = balance.evidence()
            guard rebuilt.balanced, rebuilt.digests == part.frameBalance.digests else { throw ExperimentQueueError.invalid("Frame balance not bound to clips") }
            if PeriodicSplit.tests.contains(split) {
                func hashes(_ control: String, _ label: Int) -> [String] { part.clips.filter { $0.label == label }.map { $0.controlSHA256[control]! }.sorted() }
                for label in 0..<4 {
                    guard hashes("reversed",label) == hashes("normal",label ^ 1), hashes("first",label) == hashes("first",0), hashes("final",label) == hashes("final",0), hashes("sorted",label) == hashes("sorted",label ^ 1) else { throw ExperimentQueueError.invalid("Temporal control pixel integrity failure") }
                }
            }
        }
    }
}
enum PeriodicBuilder {
    static func encode(graph: VisualSNNGraph, seed: UInt64, arm: MotionExperimentArm, boundary: () throws -> Void, onEncoding: () -> Void = {}) throws -> (PeriodicEncodedData,PeriodicManifest) {
        let circuit = try MotionCircuit(graph: graph, arm: arm, recurrenceGain: 0.9)
        var activity = MotionActivityAccumulator(width: circuit.width), partitions = [PeriodicPartitionIdentity](), datasets = [String:[String:PeriodicRows]](), featureHashes = [String:String]()
        for split in PeriodicSplit.allCases {
            try boundary()
            let raster = try MotionAuditRaster(seed: split.actualSeed(seed), panel: split.panel)
            let permutation = PeriodicProtocol.permutation(seed: seed, split: split)
            let kinds: [PeriodicControl] = PeriodicSplit.tests.contains(split) ? PeriodicControl.allCases : [.normal]
            var rows = Dictionary(uniqueKeysWithValues: kinds.map { ($0.rawValue, [[Double]]()) }), ids = [PeriodicClipIdentity](), balance = MotionFrameBalance()
            var featureDigests = Dictionary(uniqueKeysWithValues: kinds.map { ($0.rawValue, SHA256()) })
            for qy in 0..<8 { for qx in 0..<8 { for label in 0..<4 {
                try boundary()
                let clip = try raster.clip(qx: qx, qy: qy, label: label)
                let frames = PeriodicProtocol.frameData(clip).map(MotionAuditHash.digest)
                try balance.add(label: label, hashes: frames)
                var hashes = [String:String]()
                for kind in kinds {
                    try boundary()
                    let actual = try PeriodicProtocol.control(clip, kind: kind, permutation: permutation)
                    hashes[kind.rawValue] = PeriodicProtocol.hash(actual.frames)
                    let observation = try circuit.observe(actual, collectActivity: split == .train)
                    onEncoding()
                    if split == .train { try activity.add(observation) }
                    rows[kind.rawValue]!.append(observation.features)
                    featureDigests[kind.rawValue]!.update(data: Data(PeriodicProtocol.doublesHash(observation.features).utf8))
                }
                ids.append(PeriodicClipIdentity(sourceID: clip.id, label: label, frameSHA256: frames, controlSHA256: hashes))
            } } }
            let labels = ids.map(\.label)
            datasets[split.rawValue] = rows.mapValues { PeriodicRows(features: $0, labels: labels) }
            for kind in kinds { featureHashes[split.rawValue + "/" + kind.rawValue] = MotionAuditHash.finish(featureDigests[kind.rawValue]!) }
            partitions.append(PeriodicPartitionIdentity(partition: split, actualRasterSeed: String(raster.seed), rasterPanel: raster.panel, deltaX: raster.deltaX, deltaY: raster.deltaY, contrast: raster.contrast, speed: raster.speed, permutation: permutation, clips: ids, frameBalance: balance.evidence()))
        }
        let manifest = PeriodicManifest(nominalSeed: String(seed), partitions: partitions); try manifest.validate()
        let wiring = arm == .direct ? "direct-no-recurrence" : MotionAuditHash.digest(try periodicJSON(arm == .fly ? graph.connectome : graph.shuffled))
        let data = PeriodicEncodedData(train: datasets["train"]!["normal"]!, validation: datasets["validation"]!["normal"]!, tests: Dictionary(uniqueKeysWithValues: PeriodicSplit.tests.map { ($0.rawValue,datasets[$0.rawValue]!) }), activity: activity.summary, inputIdentity: MotionAuditHash.digest(try periodicJSON(manifest)), featureHashes: featureHashes, wiringSHA256: wiring)
        return (data,manifest)
    }
}
struct PeriodicGateReport: Codable {
    var valid: Bool, deviceAdmitted: Bool
    var reasons: [String], flyPanels: [String:[String:[String]]]
}
enum PeriodicGate {
    static func activityReasons(_ activity: MotionActivitySummary) -> [String] {
        var reasons = [String]()
        if activity.clips != 256 || !(244...256).contains(activity.nonzeroClips) { reasons.append("activity-nonzero") }
        if !activity.rawMeanVariance.isFinite || activity.rawMeanVariance <= 1e-8 { reasons.append("activity-variance") }
        if !activity.noninputSpikeFraction.isFinite || activity.noninputSpikeFraction <= 0 || activity.noninputSpikeFraction > 0.25 { reasons.append("activity-spikes") }
        if activity.clippedVoltages != 0 { reasons.append("activity-clipping") }; return reasons
    }
    static func structuralReasons(_ panel: PeriodicPanelScores) -> [String] {
        var reasons = [String]()
        let expected: Set<String> = ["reversed","reversedOpposite","first","final","sorted","permuted","zero"]
        guard panel.initial.valid, panel.final.valid, Set(panel.controls.keys) == expected, panel.controls.values.allSatisfy(\.valid) else { return ["invalid-score"] }
        for name in ["first","final","zero"] where panel.controls[name]!.correct != 64 { reasons.append(name + "-balance") }
        let opposite = panel.controls["reversedOpposite"]!, reversed = panel.controls["reversed"]!
        var rowsMatch = true
        for row in 0..<4 { for column in 0..<4 {
            if reversed.confusion[row * 4 + column] != opposite.confusion[(row ^ 1) * 4 + column] { rowsMatch = false }
        } }
        if opposite.confusion != panel.final.confusion || abs(opposite.meanCE - panel.final.meanCE) > 1e-10 || !rowsMatch { reasons.append("reversal-identity") }
        if panel.controls["sorted"]!.correct > 128 { reasons.append("sorted-bound") }
        return reasons
    }
    static func panelReasons(_ panel: PeriodicPanelScores) -> [String] {
        var reasons = structuralReasons(panel)
        guard !reasons.contains("invalid-score") else { return reasons }
        if panel.final.correct < 192 { reasons.append("accuracy") }
        if panel.final.perClassCorrect.contains(where: { $0 < 40 }) { reasons.append("class-recall") }
        if panel.final.correct - panel.initial.correct < 32 { reasons.append("initial-gain") }
        if panel.final.meanCE >= panel.initial.meanCE { reasons.append("test-ce") }
        if panel.final.correct - panel.controls["sorted"]!.correct < 64 { reasons.append("sorted-margin") }
        return reasons
    }
    static func resultReasons(_ result: PeriodicResult) -> [String] {
        var reasons = [String]()
        guard let seed = UInt64(result.seed), PeriodicProtocol.seeds.contains(seed) else { return ["seed"] }
        let width = result.arm == .direct ? 111 : 100
        if result.recipe != PeriodicProtocol.recipe || result.graphSHA256 != VisualSNNGraph.digest || !isSHA(result.inputIdentity) || (result.arm != .direct && !isSHA(result.wiringSHA256)) || (result.arm == .direct && result.wiringSHA256 != "direct-no-recurrence") || result.configuredGain != 0.9 || result.effectiveRecurrenceGain != (result.arm == .direct ? 0 : 0.9) { reasons.append("identity") }
        let keys = Set(["train/normal","validation/normal"] + PeriodicSplit.tests.flatMap { split in PeriodicControl.allCases.map { split.rawValue + "/" + $0.rawValue } })
        if Set(result.featureHashes.keys) != keys || !result.featureHashes.values.allSatisfy(isSHA) { reasons.append("feature-identities") }
        if result.originalHead != MotionReadout(width: width, seed: seed ^ 0x6a09e667f3bcc909) || result.finalHead.width != width || (try? result.finalHead.validate()) == nil { reasons.append("head") }
        if result.completedEpochs != 8 || result.updates != 2048 || result.history.count != 8 || !result.history.enumerated().allSatisfy({ $0.element.epoch == $0.offset + 1 && $0.element.onlineTrainCE.isFinite && $0.element.onlineTrainCE >= 0 && $0.element.validation.valid && $0.element.orderSHA256 == PeriodicProtocol.indicesHash(PeriodicProtocol.order(seed: seed, epoch: $0.offset + 1)) && isSHA($0.element.headSHA256) }) || result.history.last?.headSHA256 != PeriodicProtocol.doublesHash(result.finalHead.weights) { reasons.append("progress") }
        if !result.trainInitial.valid || !result.trainFinal.valid || Set(result.panels.keys) != Set(PeriodicSplit.tests.map(\.rawValue)) { reasons.append("score-panels") }
        for (name,panel) in result.panels { reasons += structuralReasons(panel).map { name + "/" + $0 } }
        return reasons
    }
    static func evaluate(_ results: [PeriodicResult]) -> PeriodicGateReport {
        var reasons = [String](), flyPanels = [String:[String:[String]]]()
        let expected = PeriodicProtocol.seeds.flatMap { seed in MotionExperimentArm.allCases.map { "\(seed)/\($0.rawValue)" } }
        if results.map({ $0.seed + "/" + $0.arm.rawValue }) != expected { reasons.append("missing-duplicate-or-out-of-order-jobs") }
        for result in results { reasons += resultReasons(result).map { result.seed + "/" + result.arm.rawValue + "/" + $0 } }
        for seed in PeriodicProtocol.seeds {
            let matched = results.filter { $0.seed == String(seed) }
            if matched.count != 3 || Set(matched.map(\.inputIdentity)).count != 1 { reasons.append("\(seed)/matched-inputs") }
            let circuit = matched.filter { $0.arm != .direct }
            if circuit.count != 2 || circuit[0].originalHead != circuit[1].originalHead { reasons.append("\(seed)/matched-original-heads") }
        }
        let valid = reasons.isEmpty
        for result in results where result.arm == .fly {
            var shared = activityReasons(result.activity)
            if !result.trainInitial.valid || !result.trainFinal.valid || result.trainFinal.meanCE >= result.trainInitial.meanCE { shared.append("train-ce") }
            var panels = [String:[String]]()
            for split in PeriodicSplit.tests {
                panels[split.rawValue] = shared + (result.panels[split.rawValue].map(panelReasons) ?? ["missing-panel"])
            }
            flyPanels[result.seed] = panels
        }
        let pass = flyPanels.count == 3 && flyPanels.values.allSatisfy { $0.count == 5 && $0.values.allSatisfy(\.isEmpty) }
        return PeriodicGateReport(valid: valid, deviceAdmitted: valid && pass, reasons: reasons, flyPanels: flyPanels)
    }
}
