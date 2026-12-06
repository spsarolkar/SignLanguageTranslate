import UIKit
import SwiftUI
import OSLog

/// Shared ownership keeps idle windows and active workers from clearing each
/// other's automatic-lock prevention request.
@MainActor
final class TrainingKeepAwake {
    static let shared = TrainingKeepAwake()
    private var owners = Set<UUID>()
    private var previousValue = false
    private let read: () -> Bool
    private let write: (Bool) -> Void
    private let logger = Logger(subsystem: "in.sunilsarolkar.signlanguagetranslate", category: "KeepAwake")
    init(read: @escaping () -> Bool = { UIApplication.shared.isIdleTimerDisabled },
         write: @escaping (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }) {
        self.read = read; self.write = write
    }
    nonisolated deinit {}
    func acquire(_ owner: UUID) {
        if owners.isEmpty { previousValue = read() }
        owners.insert(owner); write(true)
        record("acquire")
    }
    func release(_ owner: UUID) {
        guard owners.remove(owner) != nil else { return }
        if owners.isEmpty { write(previousValue) }
        record("release")
    }

    func updateScene(_ phase: ScenePhase, owner: UUID) {
        switch phase {
        case .active: acquire(owner)
        case .background: release(owner)
        case .inactive: break // Retain an existing claim through interruptions.
        @unknown default: break
        }
        record("scene-\(phase)")
    }

    private func record(_ event: String) {
        let count = owners.count, requested = !owners.isEmpty, actual = read()
        logger.info("\(event, privacy: .public) owners=\(count) requested=\(requested) actual=\(actual)")
        let values = ["ownerCount": String(count), "requested": String(requested), "actual": String(actual),
                      "phase": self === Self.shared ? "shared-UIKit" : "injected-adapter"]
        let observed = Date()
        Task { await ExperimentDiagnostics.shared.record("keep-awake-\(event)", values: values, at: observed) }
    }
}
