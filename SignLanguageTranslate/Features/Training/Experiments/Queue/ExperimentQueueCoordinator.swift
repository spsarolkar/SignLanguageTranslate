import Foundation
import Combine
import UIKit

/// One app-owned foreground runner. Control intents are stamped before awaits;
/// store revisions and attempt identities prevent stale replies from taking over.
@MainActor
final class ExperimentQueueCoordinator: ObservableObject {
    static let shared = ExperimentQueueCoordinator(store: ExperimentQueueStore(root:
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Experiments/Queue")))
    @Published private(set) var snapshot = ExperimentQueueSnapshot()
    @Published private(set) var error: String?
    @Published private(set) var statusMessage = "Queue not loaded"
    @Published private(set) var pauseReason = ""
    @Published private(set) var isCooling = false
    @Published private(set) var isLoaded = false
    @Published private(set) var exported: ExperimentQueueExport?
    @Published private(set) var results: [UUID: ExperimentResult] = [:]
    @Published private(set) var diagnosticWarning: String?
    @Published private(set) var isAdding = false

    @Published private(set) var learningEvaluation: MotionLearningCohortEvaluation?
    private var evaluationKey: String?
    private var settledExportKey: String?

    private let store: ExperimentQueueStore
    private let worker: TrainingWorkerLifecycle
    private let thermal: TrainingThermalProtection
    private let executor: any ExperimentExecutor
    private let memory: () -> Int?
    private let monitorInterval: Duration
    private let now: () -> Date
    private let owner = UUID()
    private var foreground: Bool
    private var restoring = false
    private var driving = false
    private var finishing = false
    private var manualPause = false
    private var stopRequested = true
    private var persistenceFailed = false
    private var sequence = 0
    private var token: ExperimentAttempt?
    private var pump: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var operationFailure: String?
    private var peakRSS = 0
    private var attemptStart = ContinuousClock.now
    private var initialWall: Double = 0
    private var externalAdmission: () -> Bool = { true }
    var isBusy: Bool { worker.hasWorker || driving || finishing }
    var needsAttention: Bool { persistenceFailed }
    var scopedJobs: [ExperimentJob] { snapshot.jobs.filter(snapshot.includes) }
    var hasRemainingScopedWork: Bool { scopedJobs.contains { $0.status == .pending || $0.status == .recovering || $0.status.live } }
    nonisolated deinit {}

    init(store: ExperimentQueueStore, worker: TrainingWorkerLifecycle? = nil,
         thermal: TrainingThermalProtection? = nil, executor: (any ExperimentExecutor)? = nil,
         foreground: Bool? = nil, monitorInterval: Duration = .seconds(1),
         memory: @escaping () -> Int? = { ExperimentProcessMemory.residentBytes() }, now: @escaping () -> Date = Date.init) {
        self.store = store; self.worker = worker ?? TrainingWorkerLifecycle()
        self.thermal = thermal ?? TrainingThermalProtection(); self.executor = executor ?? MotionExperimentExecutor()
        self.foreground = foreground ?? (UIApplication.shared.applicationState == .active)
        self.monitorInterval = monitorInterval; self.memory = memory
        self.now = now
    }

    private func accept(_ value: ExperimentQueueSnapshot) {
        guard value.revision >= snapshot.revision else { return }
        snapshot = value
        if value.controlSequence >= sequence {
            manualPause = value.manualPause; stopRequested = !value.armed
        }
        sequence = max(sequence, value.controlSequence)
        refreshLearningEvaluation()
    }

    func restore() async {
        guard !restoring, !isLoaded else { return }
        restoring = true; defer { restoring = false }
        do {
            accept(try await store.load()); isLoaded = true
            let savedResults = try await store.results()
            results = Dictionary(uniqueKeysWithValues: savedResults.map { ($0.jobID, $0) })
            statusMessage = snapshot.armed ? "Recovering armed queue" : "Ready · nothing starts until you choose Start"
            refreshLearningEvaluation()
            ensurePump(); await drive()
        } catch { failPersistence(error) }
    }

    func enqueue(_ jobs: [ExperimentJob]) async {
        guard isLoaded, !persistenceFailed else { return }
        guard !snapshot.armed, !isBusy else { error = "Finish or Stop the current finite batch before adding jobs."; return }
        error = nil
        guard !isAdding else { error = "Wait for the current Add request to finish."; return }
        isAdding = true; defer { isAdding = false }
        do {
            guard !jobs.isEmpty, jobs.allSatisfy({ $0.status == .pending }),
                  snapshot.jobs.count + jobs.count <= 64,
                  Set((snapshot.jobs + jobs).map(\.id)).count == snapshot.jobs.count + jobs.count else {
                throw ExperimentQueueError.invalid("Queue capacity or job identities are invalid; existing work was preserved.")
            }
            for job in jobs { try job.validate() }
        } catch { self.error = error.localizedDescription; return }
        do { accept(try await store.enqueue(jobs)) }
        catch ExperimentQueueError.admission(let reason) { error = reason }
        catch { failPersistence(error) }
    }

    func addMotionProtocol() async {
        let jobs = [UInt64(11), 29, 47].flatMap { seed in MotionExperimentArm.allCases.map { arm in
            var job = ExperimentJob(); job.settings.seed = seed; job.settings.arm = arm; return job
        } }
        await enqueue(jobs)
    }

    func addLearningProtocol() async {
        guard isLoaded, !persistenceFailed else { return }
        guard !snapshot.armed, !isBusy, !isAdding else { error = "Finish or Stop current work before adding a learning batch."; return }
        isAdding = true; defer { isAdding = false }
        do { accept(try await store.enqueueCohort(MotionLearningProtocolV2.jobs(), recipeID: MotionLearningProtocolV2.executor)); error = nil }
        catch ExperimentQueueError.admission(let reason) { error = reason }
        catch { failPersistence(error) }
    }

    func selectLegacy() async {
        guard isLoaded, !persistenceFailed, !snapshot.armed, !isBusy, !isAdding else { error = "Stop and wait before changing the selected batch."; return }
        sequence += 1
        do { accept(try await store.selectLegacy(sequence: sequence)); error = nil }
        catch ExperimentQueueError.admission(let reason) { error = reason }
        catch { failPersistence(error) }
    }

    func start(automated: Bool = false, expectedSequence: Int? = nil) async {
        guard isLoaded, !persistenceFailed, !driving, !finishing, !isAdding, !worker.isStopping else { return }
        if worker.hasWorker && !worker.isPaused { return }
        if automated && expectedSequence != sequence { error = "A newer manual command prevents automatic Start."; return }
        sequence += 1; let intent = sequence
        manualPause = false; stopRequested = false
        error = nil
        do {
            accept(try await store.arm(sequence: intent, now: now(), source: automated ? .recipe : .manual))
            guard intent == sequence else { return }
            reconcile(); ensurePump(); await drive()
        } catch ExperimentQueueError.admission(let reason) { error = reason; reconcile() }
        catch { failPersistence(error) }
    }

    func pause() async {
        guard isLoaded else { return }
        sequence += 1; let intent = sequence
        manualPause = true; worker.pause(); reconcile()
        do { accept(try await store.pause(sequence: intent)); reconcile() }
        catch { failPersistence(error) }
    }

    func stop() async {
        guard isLoaded else { return }
        sequence += 1; let intent = sequence
        stopRequested = true; worker.stop(); reconcile()
        statusMessage = "Stop requested · pending jobs stay queued"
        do { accept(try await store.stop(sequence: intent)); reconcile() }
        catch { failPersistence(error) }
    }

    func setForeground(_ active: Bool) {
        foreground = active; reconcile()
        let observed = Date()
        Task { await ExperimentDiagnostics.shared.record("scene", values: ["state": active ? "active" : "inactive-or-background"], at: observed) }
        if active { ensurePump(); Task { await drive() } }
    }

    func setExternalAdmission(_ allowsWork: @escaping () -> Bool) {
        externalAdmission = allowsWork
    }

    private var shouldPark: Bool {
        manualPause || snapshot.manualPause || !foreground || isCooling || stopRequested || !snapshot.armed || persistenceFailed
    }

    private func reconcile() {
        var reasons = [String]()
        if manualPause || snapshot.manualPause { reasons.append("Paused by you") }
        if !foreground { reasons.append("App inactive or background") }
        if isCooling { reasons.append("Cooling") }
        if stopRequested || persistenceFailed { reasons.append(worker.hasWorker ? "Waiting for current operation to stop" : "Queue disarmed") }
        let reason = reasons.joined(separator: " · ")
        if reason != pauseReason { pauseReason = reason }
        if worker.hasWorker, !worker.isStopping {
            if shouldPark { worker.pause() } else { worker.resume() }
        }
    }

    private func ensurePump() {
        guard pump == nil, isLoaded, snapshot.armed, !persistenceFailed else { return }
        pump = Task { [weak self] in
            while let self, self.snapshot.armed, !self.persistenceFailed, !Task.isCancelled {
                await self.enforceCohortDeadline()
                await self.drive()
                do { try await Task.sleep(for: self.monitorInterval) } catch { break }
            }
            self?.pump = nil
        }
    }

    private func drive() async {
        await enforceCohortDeadline()
        guard isLoaded, !persistenceFailed, !driving, !finishing, !worker.hasWorker,
              snapshot.armed, !shouldPark else { return }
        guard externalAdmission() else { statusMessage = "Waiting for feature extraction to finish"; return }
        guard DeviceComputeLease.shared.acquire(owner) else {
            if statusMessage != "Waiting for another device operation" { statusMessage = "Waiting for another device operation" }
            return
        }
        driving = true; objectWillChange.send()
        var handedOff = false
        defer {
            driving = false
            if !handedOff { DeviceComputeLease.shared.release(owner) }
            refreshLearningEvaluation()
            if !handedOff { Task { await self.exportSettledLearningCohort() } }
            objectWillChange.send()
        }
        do {
            let admitted = try await store.beginNext(now: now())
            accept(try await store.view())
            guard let job = admitted, let admittedToken = job.token, !stopRequested, snapshot.armed else { return }
            token = admittedToken; peakRSS = 0; operationFailure = nil
            attemptStart = .now; initialWall = job.wallSeconds
            var result: ExperimentFileReference?
            var failure: String?
            handedOff = worker.start(leaseOwner: owner, onCompletion: { [weak self] in
                guard let self else { return }
                self.finishing = true; self.monitor?.cancel(); self.monitor = nil
                self.thermal.stop(); self.isCooling = false
                self.objectWillChange.send()
                Task { await self.finished(admittedToken, result: result, failure: failure) }
            }) { [weak self] in
                guard let self else { return }
                do {
                    try await self.boundary(admittedToken, progress: ExperimentWorkProgress())
                    let saved = try await self.store.checkpointData(for: job)
                    var report = try await self.executor.run(job: job, checkpoint: saved,
                        boundary: { progress in try await self.boundary(admittedToken, progress: progress) },
                        save: { epoch, updates, payload in
                            self.accept(try await self.store.checkpoint(admittedToken, epoch: epoch, modelUpdates: updates, payload: payload))
                        })
                    guard !self.worker.isStopping, !self.stopRequested else { throw CancellationError() }
                    let latest = try await self.store.view()
                    guard let final = latest.jobs.first(where: { $0.token == admittedToken }) else { throw ExperimentQueueError.staleAttempt }
                    report.metrics["activeComputeSeconds"] = final.activeSeconds
                    report.metrics["elapsedSeconds"] = self.wallSeconds(for: final)
                    report.metrics["peakSampledProcessRSSBytes"] = Double(self.peakRSS)
                    report.context["thermalEnd"] = SNNDeviceContext.thermal
                    if let warning = await ExperimentDiagnostics.shared.lastError { report.context["diagnosticWarning"] = warning }
                    result = try await self.store.stageResult(admittedToken, result: report)
                } catch {
                    failure = self.operationFailure ?? (error is CancellationError ? nil : String(error.localizedDescription.prefix(1024)))
                }
            }
            guard handedOff else { throw DeviceComputeError.busy }
            TrainingKeepAwake.shared.acquire(owner)
            thermal.start { [weak self] cooling in self?.isCooling = cooling; self?.reconcile() }
            reconcile(); startMonitor(admittedToken)
        } catch { failPersistence(error) }
    }

    private func enforceCohortDeadline() async {
        guard isLoaded, !persistenceFailed, snapshot.armed, let cohort = snapshot.selectedCohort, cohort.isExpired(now: now()) else { return }
        worker.stop(); stopRequested = true
        do {
            accept(try await store.expireCohort(id: cohort.id, now: now()))
            statusMessage = snapshot.selectedCohort?.reason ?? "Selected batch expired"
            reconcile(); await exportSettledLearningCohort()
        } catch { failPersistence(error) }
    }

    private func wallSeconds(for job: ExperimentJob) -> Double {
        max(job.wallSeconds, initialWall + ExperimentProcessMemory.seconds(since: attemptStart),
            job.firstStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0)
    }

    private func checkLimits(_ job: ExperimentJob) throws {
        guard let bytes = memory(), bytes >= 0 else { throw ExperimentQueueError.invalid("Process RSS probe is unavailable; memory admission cannot be verified.") }
        peakRSS = max(peakRSS, bytes)
        if bytes > job.budget.memoryBytes { throw ExperimentQueueError.invalid("Process-memory admission limit exceeded") }
        if let reason = job.limitReason() { throw ExperimentQueueError.invalid(reason) }
    }

    private func boundary(_ current: ExperimentAttempt, progress: ExperimentWorkProgress) async throws {
        guard token == current else { throw ExperimentQueueError.staleAttempt }
        let prior = try await store.view()
        guard let job = prior.jobs.first(where: { $0.token == current }) else { throw ExperimentQueueError.staleAttempt }
        accept(try await store.progress(current, updates: progress.updates, activeSeconds: progress.activeSeconds, wallSeconds: wallSeconds(for: job)))
        if !progress.message.isEmpty, progress.message != statusMessage { statusMessage = progress.message }
        guard let latest = snapshot.jobs.first(where: { $0.token == current }) else { throw ExperimentQueueError.staleAttempt }
        try checkLimits(latest)
        while true {
            reconcile()
            if worker.isPaused { accept(try await store.setPaused(current, paused: true)) }
            guard await worker.waitUntilRunnable() else { throw CancellationError() }
            reconcile()
            if shouldPark { continue }
            if snapshot.jobs.first(where: { $0.token == current })?.status == .paused {
                accept(try await store.setPaused(current, paused: false))
                continue // Recheck newer controls after the actor hop.
            }
            break
        }
    }

    private func startMonitor(_ current: ExperimentAttempt) {
        monitor?.cancel()
        monitor = Task { [weak self] in
            while let self, self.worker.hasWorker, self.token == current, !Task.isCancelled {
                do { try await Task.sleep(for: self.monitorInterval) } catch { break }
                guard self.token == current, self.worker.hasWorker else { break }
                if self.worker.isStopping {
                    await ExperimentDiagnostics.shared.record("heartbeat", values: ["job": current.jobID.uuidString,
                        "attempt": current.attemptID.uuidString, "worker": "stopping",
                        "state": self.worker.isParked ? "parked" : "awaiting-operation-return",
                        "pause": self.pauseReason, "phase": self.statusMessage,
                        "thermal": SNNDeviceContext.thermal, "error": self.operationFailure ?? ""])
                    continue
                }
                do {
                    let state = try await self.store.view()
                    guard let job = state.jobs.first(where: { $0.token == current && $0.status.live }) else { continue }
                    self.accept(try await self.store.progress(current, updates: 0, activeSeconds: 0, wallSeconds: self.wallSeconds(for: job)))
                    if let latest = self.snapshot.jobs.first(where: { $0.token == current }) { try self.checkLimits(latest) }
                    await ExperimentDiagnostics.shared.record("heartbeat", values: ["job": current.jobID.uuidString,
                        "attempt": current.attemptID.uuidString, "worker": "present", "pause": self.pauseReason,
                        "thermal": SNNDeviceContext.thermal, "phase": self.statusMessage])
                    self.diagnosticWarning = await ExperimentDiagnostics.shared.lastError
                } catch ExperimentQueueError.staleAttempt { }
                catch {
                    self.operationFailure = error.localizedDescription; self.worker.stop()
                    self.statusMessage = "Stopping after budget or resource failure"
                    await ExperimentDiagnostics.shared.record("operation-stop", values: ["job": current.jobID.uuidString,
                        "attempt": current.attemptID.uuidString, "error": error.localizedDescription])
                }
            }
        }
    }

    private func finished(_ current: ExperimentAttempt, result: ExperimentFileReference?, failure: String?) async {
        defer {
            if token == current { token = nil }
            finishing = false; TrainingKeepAwake.shared.release(owner)
            reconcile(); refreshLearningEvaluation(); objectWillChange.send()
            Task { await self.exportSettledLearningCohort() }
        }
        do {
            let state = try await store.view()
            guard let job = state.jobs.first(where: { $0.token == current }), job.status.live else { accept(state); return }
            if let failure { accept(try await store.fail(current, message: failure)); statusMessage = failure }
            else if let result {
                accept(try await store.complete(current, result: result))
                let saved = try await store.results()
                results = Dictionary(uniqueKeysWithValues: saved.map { ($0.jobID, $0) })
                if !stopRequested { statusMessage = "Experiment completed" }
            }
            else { accept(try await store.fail(current, message: "Operation ended without a complete result")) }
        } catch ExperimentQueueError.staleAttempt { }
        catch { failPersistence(error) }
    }

    private func refreshLearningEvaluation() {
        guard let cohort = snapshot.selectedCohort, cohort.recipeID == MotionLearningProtocolV2.executor else {
            learningEvaluation = nil; evaluationKey = nil; return
        }
        let ready = !snapshot.armed && !isBusy && scopedJobs.allSatisfy { $0.status == .completed }
        let key = cohort.id.uuidString + "/" + String(ready) + "/" + scopedJobs.map { "\($0.id)/\($0.status.rawValue)/\(results[$0.id]?.motionLearning?.identity.finalHeadSHA256 ?? "missing")" }.joined(separator: ";")
        guard key != evaluationKey else { return }; evaluationKey = key
        learningEvaluation = ready ? .evaluate(snapshot: snapshot, results: Array(results.values)) : MotionLearningCohortEvaluation()
    }

    private func exportSettledLearningCohort() async {
        guard isLoaded, !persistenceFailed, !snapshot.armed, !isBusy,
              let cohort = snapshot.selectedCohort, cohort.recipeID == MotionLearningProtocolV2.executor,
              cohort.firstStartedAt != nil else { return }
        let key = cohort.id.uuidString + "/" + String(snapshot.revision)
        guard settledExportKey != key else { return }; settledExportKey = key
        refreshLearningEvaluation(); await export()
    }

    private func failPersistence(_ failure: Error) {
        error = String(failure.localizedDescription.prefix(1024))
        persistenceFailed = true; stopRequested = true; worker.stop()
        statusMessage = "Queue needs attention · saved files preserved"
        reconcile()
    }

    func export() async {
        do {
            exported = try await store.export()
            if let warning = exported?.diagnosticWarning { diagnosticWarning = warning }
        }
        catch { self.error = error.localizedDescription }
    }
}
