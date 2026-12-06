import Foundation
import OSLog

nonisolated enum DeviceComputeError: LocalizedError {
    case busy
    var errorDescription: String? { "Another device computation is still active. Wait for it to finish before starting this operation." }
}

/// Process-wide admission, retained until the owning operation actually returns.
/// Stop requests cannot preempt a suspended loader or an in-flight GPU command.
@MainActor
final class DeviceComputeLease {
    static let shared = DeviceComputeLease()
    private var owner: UUID?
    private let logger = Logger(subsystem: "in.sunilsarolkar.signlanguagetranslate", category: "DeviceCompute")
    nonisolated deinit {}

    func isBusy(excluding candidate: UUID? = nil) -> Bool {
        owner != nil && owner != candidate
    }

    func owns(_ candidate: UUID) -> Bool { owner == candidate }

    @discardableResult func acquire(_ candidate: UUID) -> Bool {
        guard !isBusy(excluding: candidate) else { return false }
        if owner == candidate { return true }
        owner = candidate
        logger.info("compute-reserved")
        let observed = Date()
        Task { await ExperimentDiagnostics.shared.record("compute-reserved", values: ["worker": candidate.uuidString], at: observed) }
        return true
    }

    func release(_ candidate: UUID) {
        guard owner == candidate else { return }
        owner = nil
        logger.info("compute-released")
        let observed = Date()
        Task { await ExperimentDiagnostics.shared.record("compute-released", values: ["worker": candidate.uuidString], at: observed) }
    }
}
