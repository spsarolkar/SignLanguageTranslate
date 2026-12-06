import Foundation
import CryptoKit

nonisolated enum ExperimentQueueError: LocalizedError {
    case invalid(String), admission(String), staleAttempt, notLoaded
    var errorDescription: String? {
        switch self {
        case .invalid(let reason), .admission(let reason): return reason
        case .staleAttempt: return "This experiment attempt no longer owns the queue."
        case .notLoaded: return "The experiment queue has not loaded successfully."
        }
    }
}

nonisolated enum ExperimentQueueCoding {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(value)
    }
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: data)
    }
    static func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
}

nonisolated struct ExperimentBudget: Codable, Equatable, Sendable {
    var maxEpochs = 8
    var maxUpdates = 1024
    var activeSeconds: Double = 120
    var elapsedSeconds: Double = 600
    var memoryBytes = 512 * 1024 * 1024
    var maxAttempts = 2
    func validate() throws {
        guard (1...60).contains(maxEpochs), (1...1_000_000).contains(maxUpdates),
              activeSeconds.isFinite, activeSeconds > 0, activeSeconds <= 86400,
              elapsedSeconds.isFinite, elapsedSeconds > 0, elapsedSeconds <= 86400,
              (1...4 * 1024 * 1024 * 1024).contains(memoryBytes), (1...3).contains(maxAttempts) else {
            throw ExperimentQueueError.invalid("Experiment budgets must be finite, positive and bounded.")
        }
    }
}

nonisolated enum MotionExperimentArm: String, Codable, CaseIterable, Sendable { case fly, shuffled, direct }

nonisolated struct MotionJobSettings: Codable, Equatable, Sendable {
    var executor = "motion-direction-v1"
    var graphSHA256 = VisualSNNGraph.artifactSHA256
    var inputContract = "gray32x32-t18-intensity-on-off-hex-v1"
    var protocolID = "motion-v1-train128-val64-test64-sgd8"
    var dynamicsContract = "lif-d0.8-r0.3-th1-drive2-unitreadout-v1"
    var arm: MotionExperimentArm = .fly
    var seed: UInt64 = 11
    var epochs = 8
    var learningRate: Double = 0.02
    var digest: String { get throws { ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(self)) } }
    var isLearningV2: Bool { executor == MotionLearningProtocolV2.executor }
    var recurrenceGain: Double { get throws {
        try validate()
        return isLearningV2 ? MotionLearningProtocolV2.condition(for: self)!.gain : 0.3
    } }
    var expectedExecutionMode: String { get throws { try validate(); return isLearningV2 ? MotionLearningProtocolV2.mode : "cpu-sparse-frozen-sgd-readout-v1" } }
    var conditionID: String { get throws { try validate(); return isLearningV2 ? MotionLearningProtocolV2.condition(for: self)!.rawValue : "v1-\(arm.rawValue)" } }
    func validate() throws {
        guard graphSHA256 == VisualSNNGraph.artifactSHA256,
              inputContract == "gray32x32-t18-intensity-on-off-hex-v1",
              epochs == 8, learningRate == 0.02 else {
            throw ExperimentQueueError.invalid("Unsupported motion executor, graph, encoder or protocol.")
        }
        if isLearningV2 {
            guard protocolID == MotionLearningProtocolV2.protocolID, MotionLearningProtocolV2.seeds.contains(seed),
                  MotionLearningProtocolV2.condition(for: self) != nil else { throw ExperimentQueueError.invalid("Unsupported motion-learning-v2 tuple.") }
        } else {
            guard executor == "motion-direction-v1", protocolID == "motion-v1-train128-val64-test64-sgd8",
                  dynamicsContract == "lif-d0.8-r0.3-th1-drive2-unitreadout-v1" else {
                throw ExperimentQueueError.invalid("Unsupported motion-v1 tuple.")
            }
        }
    }
}

nonisolated enum ExperimentJobStatus: String, Codable, Sendable {
    case pending, preparing, running, paused, recovering, completed, failed, cancelled
    var live: Bool { [.preparing, .running, .paused].contains(self) }
}

nonisolated struct ExperimentAttempt: Codable, Equatable, Sendable {
    let jobID: UUID
    let attemptID: UUID
}

nonisolated struct ExperimentFileReference: Codable, Equatable, Sendable {
    let path: String
    let sha256: String
}

nonisolated struct ExperimentJob: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var settings = MotionJobSettings()
    var budget = ExperimentBudget()
    var status: ExperimentJobStatus = .pending
    var attemptID: UUID?
    var attemptCount = 0
    var firstStartedAt: Date?
    var completedEpochs = 0
    var updates = 0 // Includes replayed work; checkpoint model position is separate.
    var activeSeconds: Double = 0
    var wallSeconds: Double = 0
    var lastComputeProgressAt: Date?
    var lastCheckpointAt: Date?
    var checkpoint: ExperimentFileReference?
    var result: ExperimentFileReference?
    var failure: String?
    var provenance: [String] = ["created"]
    var token: ExperimentAttempt? { attemptID.map { ExperimentAttempt(jobID: id, attemptID: $0) } }

    func validate() throws {
        try settings.validate(); try budget.validate()
        if settings.isLearningV2 {
            guard budget.maxEpochs == 8, budget.maxUpdates == 2048, budget.activeSeconds == 120,
                  budget.elapsedSeconds == 600, budget.memoryBytes == 512 * 1024 * 1024, budget.maxAttempts == 2 else {
                throw ExperimentQueueError.invalid("Motion-learning-v2 resource limits differ from its fixed recipe.")
            }
        }
        guard settings.epochs <= budget.maxEpochs, attemptCount >= 0, attemptCount <= budget.maxAttempts,
              (0...settings.epochs).contains(completedEpochs), updates >= completedEpochs * 128, updates <= 1_000_001,
              (completedEpochs == 0) == (checkpoint == nil),
              activeSeconds.isFinite, activeSeconds >= 0, wallSeconds.isFinite, wallSeconds >= 0,
              provenance.count <= 256, provenance.allSatisfy({ $0.count <= 256 }),
              (failure?.count ?? 0) <= 1024,
              firstStartedAt?.timeIntervalSince1970.isFinite != false,
              lastComputeProgressAt?.timeIntervalSince1970.isFinite != false,
              lastCheckpointAt?.timeIntervalSince1970.isFinite != false,
              status == .pending || (attemptID != nil && attemptCount > 0 && firstStartedAt != nil),
              status != .pending || (attemptID == nil && attemptCount == 0 && firstStartedAt == nil && completedEpochs == 0 && updates == 0 && activeSeconds == 0 && wallSeconds == 0 && checkpoint == nil && result == nil),
              status != .completed || (result != nil && completedEpochs == settings.epochs) else {
            throw ExperimentQueueError.invalid("Invalid experiment progress or identity.")
        }
        for reference in [checkpoint, result].compactMap({ $0 }) {
            try ExperimentQueueStore.validateRelativePath(reference.path)
            guard reference.sha256.count == 64, reference.sha256.allSatisfy({ $0.isHexDigit }) else {
                throw ExperimentQueueError.invalid("Invalid artifact fingerprint.")
            }
        }
    }

    func limitReason(now: Date = Date()) -> String? {
        let elapsed = max(wallSeconds, firstStartedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0)
        if elapsed >= budget.elapsedSeconds { return "Elapsed-time budget exhausted" }
        if activeSeconds >= budget.activeSeconds { return "Active-compute budget exhausted" }
        if updates > budget.maxUpdates { return "Update budget exhausted" }
        return nil
    }
}

nonisolated struct ExperimentQueueSnapshot: Codable, Equatable, Sendable {
    var schema = 1
    var revision = 0
    var controlSequence = 0
    var armed = false
    var manualPause = false
    var jobs: [ExperimentJob] = []
    var selectedCohort: ExperimentQueueCohort?
    var manualIntent: ExperimentManualIntent?
    func includes(_ job: ExperimentJob) -> Bool { selectedCohort?.memberIDs.contains(job.id) ?? true }
    func validate() throws {
        guard schema == 1, (0...1_000_000_000).contains(revision), (0...1_000_000_000).contains(controlSequence), jobs.count <= 64, Set(jobs.map(\.id)).count == jobs.count,
              jobs.filter({ $0.status.live || $0.status == .recovering }).count <= 1 else {
            throw ExperimentQueueError.invalid("Unsupported or invalid experiment queue manifest.")
        }
        for job in jobs { try job.validate() }
        try selectedCohort?.validate(jobs: jobs)
        if armed, let cohort = selectedCohort, cohort.firstStartedAt == nil {
            throw ExperimentQueueError.invalid("Armed cohort is missing its elapsed-time origin")
        }
        if let intent = manualIntent {
            guard intent.sequence > 0, intent.sequence <= controlSequence else { throw ExperimentQueueError.invalid("Invalid manual control identity") }
        }
    }
}

nonisolated struct ExperimentCheckpointEnvelope: Codable, Sendable {
    var schema = 1
    let jobID: UUID
    let configurationSHA256: String
    let epoch: Int
    let modelUpdates: Int
    let payload: Data
}

nonisolated struct ExperimentEpochMetric: Codable, Equatable, Sendable {
    let epoch: Int
    let trainLoss: Double
    let validationLoss: Double
    let validationAccuracy: Double
}

nonisolated struct ExperimentResult: Codable, Sendable {
    var schema = 1
    let jobID: UUID
    let configurationSHA256: String
    let executionMode: String
    var attemptID: UUID?
    var metrics: [String: Double] = [:]
    var history: [ExperimentEpochMetric] = []
    var context: [String: String] = [:]
    var notes: [String] = []
    var motionLearning: MotionLearningPayload?
    func validate(for job: ExperimentJob) throws {
        let expectedMode = try job.settings.expectedExecutionMode
        guard schema == 1, jobID == job.id, attemptID == job.attemptID, configurationSHA256 == (try job.settings.digest),
              executionMode == expectedMode, metrics.count <= 64,
              metrics.values.allSatisfy(\.isFinite), history.count <= 60,
              history.allSatisfy({ $0.trainLoss.isFinite && $0.validationLoss.isFinite && $0.validationAccuracy.isFinite }),
              metrics.keys.allSatisfy({ $0.count <= 64 }),
              context.count <= 32, context.keys.allSatisfy({ $0.count <= 64 }), context.values.allSatisfy({ $0.count <= 1024 }),
              notes.count <= 32, notes.allSatisfy({ $0.count <= 1024 }) else {
            throw ExperimentQueueError.invalid("Invalid result identity or non-finite metrics.")
        }
        if job.settings.isLearningV2 {
            guard let payload = motionLearning, history.count == 8,
                  history.enumerated().allSatisfy({ $0.element.epoch == $0.offset + 1 && $0.element.trainLoss >= 0 &&
                    $0.element.validationLoss >= 0 && (0...1).contains($0.element.validationAccuracy) }) else {
                throw ExperimentQueueError.invalid("Missing full v2 result/history")
            }
            try payload.validate(for: job)
        } else if motionLearning != nil { throw ExperimentQueueError.invalid("Legacy result cannot contain a v2 payload") }
    }
}

nonisolated struct ExperimentQueueExport: Sendable {
    let json: URL
    let csv: URL
    var diagnostics: URL?
    var diagnosticWarning: String?
}

nonisolated struct ExperimentExportReport: Codable, Sendable {
    var schema = 1
    let queue: ExperimentQueueSnapshot
    let results: [ExperimentResult]
    var diagnosticFilename: String?
    var diagnosticWarning: String?
    var dateEncoding = "milliseconds-since-Unix-epoch"
    var motionLearningEvaluation: MotionLearningCohortEvaluation?
}
