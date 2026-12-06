import Foundation

nonisolated struct ExperimentWorkProgress: Sendable {
    var updates = 0
    var activeSeconds: Double = 0
    var message = ""
}
typealias ExperimentBoundary = @MainActor (ExperimentWorkProgress) async throws -> Void
typealias ExperimentCheckpointPublisher = @MainActor (Int, Int, Data) async throws -> Void

@MainActor
protocol ExperimentExecutor {
    func run(job: ExperimentJob, checkpoint: Data?, boundary: @escaping ExperimentBoundary,
             save: @escaping ExperimentCheckpointPublisher) async throws -> ExperimentResult
}

nonisolated enum ExperimentProcessMemory {
    static func residentBytes() -> Int? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.resident_size) : nil
    }
    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let value = start.duration(to: .now).components
        return Double(value.seconds) + Double(value.attoseconds) / 1e18
    }
}
