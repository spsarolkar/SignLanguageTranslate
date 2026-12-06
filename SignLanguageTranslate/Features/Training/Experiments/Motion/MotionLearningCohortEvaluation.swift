import Foundation

nonisolated enum MotionLearningEvaluationState: String, Codable, Sendable { case pending, invalid, evaluated }
nonisolated struct MotionLearningSeedEvaluation: Codable, Equatable, Sendable {
    let seed: UInt64
    let withinDistributionReasons: [String]
    let knownShiftReasons: [String]
}
nonisolated struct MotionLearningCohortEvaluation: Codable, Equatable, Sendable {
    var state: MotionLearningEvaluationState = .pending
    var withinDistributionPassed = false, knownShiftPassed = false
    var reasons: [String] = []
    var seeds: [MotionLearningSeedEvaluation] = []

    static func evaluate(snapshot: ExperimentQueueSnapshot, results: [ExperimentResult]) -> Self {
        var evaluation = Self()
        guard let cohort = snapshot.selectedCohort, cohort.recipeID == MotionLearningProtocolV2.executor else {
            evaluation.reasons = ["No selected calibrated learning batch"]; return evaluation
        }
        do {
            try snapshot.validate()
            let ids = Set(cohort.memberIDs), jobs = snapshot.jobs.filter { ids.contains($0.id) }
            let selected = results.filter { ids.contains($0.jobID) }
            guard Set(selected.map(\.jobID)).count == selected.count else { throw ExperimentQueueError.invalid("Duplicate selected job results") }
            guard !snapshot.armed, jobs.allSatisfy({ $0.status == .completed }), selected.count == 15 else {
                evaluation.reasons = ["All15 selected results and actual operation return are required"]; return evaluation
            }
            var byKey = [String: MotionLearningPayload]()
            for result in selected {
                guard let job = jobs.first(where: { $0.id == result.jobID }) else { throw ExperimentQueueError.invalid("Unknown selected result") }
                try result.validate(for: job)
                guard let payload = result.motionLearning else { throw ExperimentQueueError.invalid("Missing learning payload") }
                let key = "\(payload.seed)/\(payload.condition.rawValue)"
                guard byKey[key] == nil else { throw ExperimentQueueError.invalid("Duplicate scientific condition") }
                byKey[key] = payload
            }
            for seed in MotionLearningProtocolV2.seeds {
                let rows = MotionLearningCondition.allCases.compactMap { byKey["\(seed)/\($0.rawValue)"] }
                guard rows.count == 5, let reference = rows.first else { throw ExperimentQueueError.invalid("Missing matched scientific condition") }
                guard rows.allSatisfy({ $0.identity.inputs == reference.identity.inputs && $0.identity.rendererSeeds == reference.identity.rendererSeeds &&
                    $0.identity.controls == reference.identity.controls && $0.identity.permutations == reference.identity.permutations &&
                    $0.identity.trainingOrderSHA256 == reference.identity.trainingOrderSHA256 }),
                    Set(rows.filter { $0.condition != .direct }.map { $0.identity.initialHeadSHA256 }).count == 1 else {
                    throw ExperimentQueueError.invalid("Matched input/control/order/head identities differ")
                }
                let fly = byKey["\(seed)/fly09"]!, original = byKey["\(seed)/fly03"]!, direct = byKey["\(seed)/direct"]!
                var idReasons = seedReasons(fly: fly, original: original, shifted: false)
                let shiftReasons = seedReasons(fly: fly, original: original, shifted: true)
                if direct.idTest.normal.correct < 32 { idReasons.append("Direct positive control below32/64") }
                evaluation.seeds.append(MotionLearningSeedEvaluation(seed: seed, withinDistributionReasons: idReasons, knownShiftReasons: shiftReasons))
                evaluation.reasons += idReasons.map { "Seed\(seed)/ID: \($0)" } + shiftReasons.map { "Seed\(seed)/shift: \($0)" }
            }
            evaluation.state = .evaluated
            evaluation.withinDistributionPassed = evaluation.seeds.allSatisfy { $0.withinDistributionReasons.isEmpty }
            evaluation.knownShiftPassed = evaluation.seeds.allSatisfy { $0.knownShiftReasons.isEmpty }
        } catch {
            evaluation.state = .invalid; evaluation.withinDistributionPassed = false; evaluation.knownShiftPassed = false
            evaluation.reasons = [String(error.localizedDescription.prefix(1024))]
        }
        return evaluation
    }

    private static func seedReasons(fly: MotionLearningPayload, original: MotionLearningPayload, shifted: Bool) -> [String] {
        let scores = shifted ? fly.shiftTest : fly.idTest, baseline = shifted ? original.shiftTest : original.idTest
        var reasons = [String]()
        if !fly.activity.passesTrainingScreen { reasons.append("Fresh training activity screen failed") }
        if scores.normal.correct < 32 { reasons.append("Normal accuracy below32/64") }
        if (0..<4).contains(where: { scores.normal.confusion[$0 * 4 + $0] < 5 }) { reasons.append("At least one direction below5/16") }
        if scores.normal.correct - scores.epochZero.correct < 7 { reasons.append("Epoch-zero gain below7/64") }
        if !(scores.normal.loss < scores.epochZero.loss) { reasons.append("Final test cross-entropy did not improve") }
        if !(fly.finalTrain.loss < fly.initialTrain.loss) { reasons.append("Final training cross-entropy did not improve") }
        for (name, control) in [("zero", scores.zero), ("reversed/original", scores.reversedOriginal), ("final-repeat", scores.finalRepeated), ("endpoint-permutation", scores.permuted)] {
            if scores.normal.correct - control.correct < 4 { reasons.append("\(name) drop below4/64") }
        }
        if scores.reversedOpposite.correct < 32 { reasons.append("Reversed/opposite accuracy below32/64") }
        if scores.normal.correct - baseline.normal.correct < 4 { reasons.append("Gain0.9 versus0.3 improvement below4/64") }
        return reasons
    }
}
