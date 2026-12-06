import Foundation

nonisolated enum ExperimentManualCommand: String, Codable, Sendable { case start, pause, stop, selectLegacy }
nonisolated enum ExperimentControlSource: Sendable { case manual, recipe }
nonisolated struct ExperimentManualIntent: Codable, Equatable, Sendable {
    let command: ExperimentManualCommand
    let sequence: Int
}

nonisolated struct ExperimentQueueCohort: Codable, Equatable, Sendable {
    var id = UUID()
    let recipeID: String
    let memberIDs: [UUID]
    var firstStartedAt: Date?
    var elapsedLimit: Double = 1800
    var reason: String?

    func isExpired(now: Date) -> Bool { firstStartedAt.map { now.timeIntervalSince($0) >= elapsedLimit } ?? false }
    func validate(jobs: [ExperimentJob]) throws {
        let ids = Set(memberIDs), members = jobs.filter { ids.contains($0.id) }
        guard !memberIDs.isEmpty, memberIDs.count <= 64, ids.count == memberIDs.count, members.count == memberIDs.count,
              elapsedLimit == 1800, firstStartedAt?.timeIntervalSince1970.isFinite != false,
              !members.contains(where: { $0.attemptCount > 0 }) || firstStartedAt != nil,
              (reason?.count ?? 0) <= 1024,
              jobs.filter({ $0.status.live || $0.status == .recovering }).allSatisfy({ ids.contains($0.id) }) else {
            throw ExperimentQueueError.invalid("Invalid selected experiment cohort")
        }
        if recipeID == MotionLearningProtocolV2.executor {
            let expected = Set(MotionLearningProtocolV2.seeds.flatMap { seed in MotionLearningCondition.allCases.map { "\(seed)/\($0.rawValue)" } })
            let actual = try members.map { "\($0.settings.seed)/\(try $0.settings.conditionID)" }
            guard members.count == 15, members.allSatisfy({ $0.settings.isLearningV2 && $0.provenance.contains("cohort:\(id.uuidString)") }),
                  Set(actual) == expected else { throw ExperimentQueueError.invalid("Calibrated cohort identities differ from its fixed recipe") }
        } else if recipeID == "motion-direction-v1" {
            guard members.allSatisfy({ !$0.settings.isLearningV2 }) else { throw ExperimentQueueError.invalid("Legacy selection includes a new protocol") }
        } else { throw ExperimentQueueError.invalid("Unsupported cohort recipe") }
    }
}
