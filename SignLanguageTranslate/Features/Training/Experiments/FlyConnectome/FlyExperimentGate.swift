import Foundation

/// Main-actor reservation spanning the separate experiment task. Prevents a
/// second window from allocating a training model while the benchmark owns GPU work.
@MainActor
enum FlyExperimentGate {
    private(set) static var isRunning = false
    private static let owner = UUID()
    static func begin() -> Bool {
        guard !isRunning, DeviceComputeLease.shared.acquire(owner) else { return false }
        isRunning = true
        return true
    }
    static func end() { isRunning = false; DeviceComputeLease.shared.release(owner) }
}
