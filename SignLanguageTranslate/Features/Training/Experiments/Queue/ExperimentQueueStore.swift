import Foundation

/// Serializes queue decisions and publication. No mutation awaits between reading
/// an attempt identity, writing its manifest and publishing the new actor state.
actor ExperimentQueueStore {
    typealias Writer = @Sendable (Data, URL) throws -> Void
    let root: URL
    private let write: Writer
    private var state: ExperimentQueueSnapshot?

    init(root: URL, write: @escaping Writer = { try $0.write(to: $1, options: .atomic) }) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.write = write
    }

    nonisolated static func validateRelativePath(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, path.count <= 256, parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }) else { throw ExperimentQueueError.invalid("Unsafe experiment artifact path.") }
    }

    private func url(_ path: String) throws -> URL {
        try Self.validateRelativePath(path)
        // Resolving a not-yet-existing leaf can leave an existing ancestor's
        // symlink unresolved on device. Inspect every component before mkdir.
        var component = root
        for part in path.split(separator: "/") {
            component.appendPathComponent(String(part))
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: component.path)) != nil {
                throw ExperimentQueueError.invalid("Symbolic links are not allowed in queue artifacts.")
            }
        }
        // Keep the chosen root spelling after validating every relative
        // component. Re-resolving an existing leaf can rewrite /private/var
        // container aliases differently on iOS and reject our own files.
        // The explicit component walk above still rejects every symlink.
        let candidate = root.appendingPathComponent(path)
        guard candidate.path.hasPrefix(root.path + "/") else {
            throw ExperimentQueueError.invalid("Experiment artifact escapes its queue directory.")
        }
        return candidate
    }

    private func read(_ path: String, maxBytes: Int = 8 * 1024 * 1024) throws -> Data {
        let target = try url(path)
        let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size >= 0, size <= maxBytes else { throw ExperimentQueueError.invalid("Experiment artifact exceeds its size limit.") }
        let handle = try FileHandle(forReadingFrom: target)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw ExperimentQueueError.invalid("Experiment artifact grew beyond its size limit.") }
        return data
    }

    private func publish(_ bytes: Data, path: String) throws -> ExperimentFileReference {
        guard bytes.count <= 4 * 1024 * 1024 else { throw ExperimentQueueError.invalid("Experiment generation exceeds its size limit.") }
        let target = try url(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try url(path) // Recheck after directory creation.
        try write(bytes, target)
        return ExperimentFileReference(path: path, sha256: ExperimentQueueCoding.digest(bytes))
    }

    private func commit(_ candidate: ExperimentQueueSnapshot) throws -> ExperimentQueueSnapshot {
        var next = candidate
        next.revision = (state?.revision ?? 0) + 1
        try next.validate()
        let bytes = try ExperimentQueueCoding.encode(next)
        guard bytes.count <= 8 * 1024 * 1024 else { throw ExperimentQueueError.invalid("Queue manifest exceeds its size limit.") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = try url("requires-attention")
        guard !FileManager.default.fileExists(atPath: marker.path) else {
            throw ExperimentQueueError.invalid("Interrupted queue publication requires attention. Saved files were preserved.")
        }
        // A crash during publication leaves a visible attention gate rather than
        // silently arming a partially completed state transition on relaunch.
        try write(Data("Interrupted queue publication; inspect saved artifacts before resuming.".utf8), marker)
        try write(bytes, try url("manifest.json"))
        state = next
        try FileManager.default.removeItem(at: marker)
        return next
    }

    func view() throws -> ExperimentQueueSnapshot {
        guard let state else { throw ExperimentQueueError.notLoaded }
        return state
    }

    func load(now: Date = Date()) throws -> ExperimentQueueSnapshot {
        guard !FileManager.default.fileExists(atPath: try url("requires-attention").path) else {
            throw ExperimentQueueError.invalid("Interrupted queue publication requires attention. Saved files were preserved.")
        }
        if let state { return state }
        let manifest = try url("manifest.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            state = ExperimentQueueSnapshot(); return try view()
        }
        var loaded = try ExperimentQueueCoding.decode(ExperimentQueueSnapshot.self, from: read("manifest.json"))
        try loaded.validate()
        if let started = loaded.selectedCohort?.firstStartedAt, started > now.addingTimeInterval(300) {
            throw ExperimentQueueError.invalid("Cohort start time is in the future; recovery needs attention.")
        }
        for job in loaded.jobs {
            if job.checkpoint != nil { _ = try checkpointData(for: job) }
            if let result = job.result { _ = try resultData(result, for: job) }
            if let started = job.firstStartedAt, started > now.addingTimeInterval(300) {
                throw ExperimentQueueError.invalid("Queue start time is in the future; recovery needs attention.")
            }
        }
        var recovered = false
        for index in loaded.jobs.indices where loaded.jobs[index].status.live {
            loaded.jobs[index].status = .recovering
            loaded.jobs[index].provenance.append("interrupted-attempt-\(loaded.jobs[index].attemptCount)")
            recovered = true
        }
        state = loaded
        if recovered { return try commit(loaded) }
        return loaded
    }

    func enqueue(_ jobs: [ExperimentJob]) throws -> ExperimentQueueSnapshot {
        var next = try view()
        guard !next.armed, !next.jobs.contains(where: { $0.status.live || $0.status == .recovering }) else {
            throw ExperimentQueueError.admission("Finish or Stop the current finite batch before adding jobs.")
        }
        guard !jobs.isEmpty, jobs.allSatisfy({ $0.status == .pending && $0.attemptCount == 0 && $0.attemptID == nil && $0.checkpoint == nil && $0.result == nil && $0.completedEpochs == 0 && $0.updates == 0 && $0.firstStartedAt == nil }) else {
            throw ExperimentQueueError.invalid("Only fresh pending jobs may be added.")
        }
        next.jobs.append(contentsOf: jobs)
        return try commit(next)
    }

    func enqueueCohort(_ jobs: [ExperimentJob], recipeID: String) throws -> ExperimentQueueSnapshot {
        var next = try view()
        guard !next.armed, !next.jobs.contains(where: { $0.status.live || $0.status == .recovering }),
              recipeID == MotionLearningProtocolV2.executor, jobs.count == 15, next.jobs.count + jobs.count <= 64,
              Set((next.jobs + jobs).map(\.id)).count == next.jobs.count + jobs.count,
              jobs.allSatisfy({ $0.status == .pending && $0.attemptCount == 0 }) else {
            throw ExperimentQueueError.admission("A fresh complete learning batch needs an idle queue and available capacity.")
        }
        var batch = jobs
        let cohort = ExperimentQueueCohort(recipeID: recipeID, memberIDs: jobs.map(\.id))
        for index in batch.indices { try batch[index].validate(); batch[index].provenance.append("cohort:\(cohort.id.uuidString)") }
        next.jobs.append(contentsOf: batch); next.selectedCohort = cohort
        do { try next.validate() } catch { throw ExperimentQueueError.admission(error.localizedDescription) }
        return try commit(next)
    }

    func selectLegacy(sequence: Int? = nil) throws -> ExperimentQueueSnapshot {
        var next = try view()
        let intent = sequence ?? next.controlSequence + 1
        guard intent > next.controlSequence else { return next }
        guard !next.armed, !next.jobs.contains(where: { $0.status.live || $0.status == .recovering }) else {
            throw ExperimentQueueError.admission("Stop and wait for current work before changing the selected batch.")
        }
        let ids = next.jobs.filter { !$0.settings.isLearningV2 && $0.status == .pending }.map(\.id)
        guard !ids.isEmpty else { throw ExperimentQueueError.admission("No pending legacy jobs are available.") }
        if next.selectedCohort?.recipeID != "motion-direction-v1" || !Set(ids).isSubset(of: Set(next.selectedCohort?.memberIDs ?? [])) {
            next.selectedCohort = ExperimentQueueCohort(recipeID: "motion-direction-v1", memberIDs: ids)
        }
        next.controlSequence = intent; next.manualIntent = ExperimentManualIntent(command: .selectLegacy, sequence: intent)
        return try commit(next)
    }

    func arm(sequence: Int? = nil, now: Date = Date(), source: ExperimentControlSource = .manual) throws -> ExperimentQueueSnapshot {
        var next = try view()
        let intent = sequence ?? (next.controlSequence + 1)
        guard intent > next.controlSequence else { return next }
        guard next.selectedCohort?.isExpired(now: now) != true else { throw ExperimentQueueError.admission("The selected batch elapsed-time budget is exhausted.") }
        if source == .recipe {
            guard next.manualIntent == nil, next.controlSequence == 0, !next.manualPause,
                  next.selectedCohort?.recipeID == MotionLearningProtocolV2.executor,
                  next.selectedCohort?.firstStartedAt == nil else {
                throw ExperimentQueueError.admission("Automatic recipe cannot override saved manual controls.")
            }
        }
        if next.selectedCohort != nil {
            next.selectedCohort!.firstStartedAt = next.selectedCohort!.firstStartedAt ?? now
            next.selectedCohort!.reason = nil
        }
        next.controlSequence = intent; next.armed = true; next.manualPause = false
        if source == .manual { next.manualIntent = ExperimentManualIntent(command: .start, sequence: intent) }
        return try commit(next)
    }

    func pause(sequence: Int? = nil) throws -> ExperimentQueueSnapshot {
        var next = try view()
        let intent = sequence ?? (next.controlSequence + 1)
        guard intent > next.controlSequence else { return next }
        next.controlSequence = intent; next.manualPause = true
        next.manualIntent = ExperimentManualIntent(command: .pause, sequence: intent)
        return try commit(next)
    }

    func stop(sequence: Int? = nil) throws -> ExperimentQueueSnapshot {
        var next = try view()
        let intent = sequence ?? (next.controlSequence + 1)
        guard intent > next.controlSequence else { return next }
        next.controlSequence = intent; next.armed = false; next.manualPause = false
        next.manualIntent = ExperimentManualIntent(command: .stop, sequence: intent)
        if next.selectedCohort != nil && next.selectedCohort!.reason == nil { next.selectedCohort!.reason = "Stopped by you" }
        for index in next.jobs.indices where next.jobs[index].status.live || next.jobs[index].status == .recovering {
            next.jobs[index].status = .cancelled
            next.jobs[index].provenance.append("stopped-by-user")
        }
        return try commit(next)
    }

    func beginNext(now: Date = Date()) throws -> ExperimentJob? {
        var next = try view()
        guard next.armed, !next.manualPause, !next.jobs.contains(where: { $0.status.live }) else { return nil }
        if let cohort = next.selectedCohort, cohort.isExpired(now: now) { _ = try expireCohort(id: cohort.id, now: now); return nil }
        guard let index = next.jobs.firstIndex(where: { next.includes($0) && ($0.status == .pending || $0.status == .recovering) }) else {
            if next.armed {
                next.armed = false
                if next.selectedCohort != nil { next.selectedCohort!.reason = next.selectedCohort!.reason ?? "Selected batch finished" }
                _ = try commit(next)
            }
            return nil
        }
        if next.jobs[index].attemptCount >= next.jobs[index].budget.maxAttempts || next.jobs[index].limitReason(now: now) != nil {
            next.jobs[index].failure = next.jobs[index].limitReason(now: now) ?? "Recovery-attempt budget exhausted"
            next.jobs[index].status = .failed; next.armed = false
            _ = try commit(next); return nil
        }
        next.jobs[index].attemptID = UUID(); next.jobs[index].attemptCount += 1
        next.jobs[index].firstStartedAt = next.jobs[index].firstStartedAt ?? now
        next.jobs[index].status = .preparing
        next.jobs[index].provenance.append("begin-attempt-\(next.jobs[index].attemptCount)")
        _ = try commit(next)
        return next.jobs[index]
    }

    func expireCohort(id: UUID, now: Date = Date()) throws -> ExperimentQueueSnapshot {
        var next = try view()
        guard next.armed, let cohort = next.selectedCohort, cohort.id == id, cohort.isExpired(now: now) else { return next }
        next.armed = false; next.selectedCohort!.reason = "Selected batch elapsed-time budget exhausted"
        for index in next.jobs.indices where next.includes(next.jobs[index]) && (next.jobs[index].status.live || next.jobs[index].status == .recovering) {
            next.jobs[index].status = .cancelled; next.jobs[index].provenance.append("cohort-elapsed")
        }
        return try commit(next)
    }

    private func index(_ token: ExperimentAttempt, in snapshot: ExperimentQueueSnapshot) throws -> Int {
        guard let index = snapshot.jobs.firstIndex(where: { $0.id == token.jobID && $0.attemptID == token.attemptID && $0.status.live }) else {
            throw ExperimentQueueError.staleAttempt
        }
        return index
    }

    func progress(_ token: ExperimentAttempt, updates: Int, activeSeconds: Double, wallSeconds: Double) throws -> ExperimentQueueSnapshot {
        guard updates >= 0, updates <= 1_000_000, activeSeconds.isFinite, activeSeconds >= 0,
              wallSeconds.isFinite, wallSeconds >= 0 else { throw ExperimentQueueError.invalid("Invalid progress accounting.") }
        var next = try view(); let i = try index(token, in: next)
        next.jobs[i].updates += updates
        next.jobs[i].activeSeconds += activeSeconds
        next.jobs[i].wallSeconds = max(next.jobs[i].wallSeconds, wallSeconds)
        if updates > 0 || activeSeconds > 0 { next.jobs[i].lastComputeProgressAt = Date() }
        if next.jobs[i].status == .preparing { next.jobs[i].status = .running }
        return try commit(next)
    }

    func setPaused(_ token: ExperimentAttempt, paused: Bool) throws -> ExperimentQueueSnapshot {
        var next = try view(); let i = try index(token, in: next)
        next.jobs[i].status = paused || next.manualPause ? .paused : .running
        return try commit(next)
    }

    func checkpoint(_ token: ExperimentAttempt, epoch: Int, modelUpdates: Int, payload: Data) throws -> ExperimentQueueSnapshot {
        var next = try view(); let i = try index(token, in: next); let job = next.jobs[i]
        guard epoch > job.completedEpochs, epoch <= job.settings.epochs,
              modelUpdates == epoch * 128, modelUpdates <= job.updates, payload.count <= 2 * 1024 * 1024 else {
            throw ExperimentQueueError.invalid("Checkpoint must describe a completed, accounted epoch.")
        }
        let envelope = ExperimentCheckpointEnvelope(jobID: job.id, configurationSHA256: try job.settings.digest,
            epoch: epoch, modelUpdates: modelUpdates, payload: payload)
        next.jobs[i].checkpoint = try publish(ExperimentQueueCoding.encode(envelope), path: "checkpoints/\(job.id)/\(UUID()).json")
        next.jobs[i].completedEpochs = epoch
        next.jobs[i].lastCheckpointAt = Date()
        next.jobs[i].provenance.append("committed-epoch-\(epoch)")
        return try commit(next)
    }

    func checkpointData(for job: ExperimentJob) throws -> Data? {
        guard let reference = job.checkpoint else { return nil }
        let bytes = try checked(reference)
        let envelope = try ExperimentQueueCoding.decode(ExperimentCheckpointEnvelope.self, from: bytes)
        guard envelope.schema == 1, envelope.jobID == job.id, envelope.configurationSHA256 == (try job.settings.digest),
              envelope.epoch == job.completedEpochs, envelope.modelUpdates == envelope.epoch * 128,
              envelope.payload.count <= 2 * 1024 * 1024 else {
            throw ExperimentQueueError.invalid("Checkpoint identity differs from the queue job.")
        }
        return envelope.payload
    }

    private func checked(_ reference: ExperimentFileReference) throws -> Data {
        let bytes = try read(reference.path, maxBytes: 4 * 1024 * 1024)
        guard ExperimentQueueCoding.digest(bytes) == reference.sha256 else { throw ExperimentQueueError.invalid("Experiment artifact fingerprint differs.") }
        return bytes
    }

    private func resultData(_ reference: ExperimentFileReference, for job: ExperimentJob) throws -> ExperimentResult {
        let result = try ExperimentQueueCoding.decode(ExperimentResult.self, from: checked(reference))
        try result.validate(for: job)
        try validateCommittedLearningState(result, for: job)
        return result
    }

    private func validateCommittedLearningState(_ result: ExperimentResult, for job: ExperimentJob) throws {
        guard job.settings.isLearningV2 else { return }
        guard job.completedEpochs == 8, let payload = result.motionLearning, let bytes = try checkpointData(for: job) else {
            throw ExperimentQueueError.invalid("V2 result requires its final committed checkpoint")
        }
        let state = try ExperimentQueueCoding.decode(MotionTrainingState.self, from: bytes)
        try state.validate(for: job)
        guard state.history == result.history,
              payload.identity.finalHeadSHA256 == ExperimentQueueCoding.digest(try ExperimentQueueCoding.encode(state.head.weights)) else {
            throw ExperimentQueueError.invalid("V2 result differs from its committed head/history")
        }
    }

    func stageResult(_ token: ExperimentAttempt, result: ExperimentResult) throws -> ExperimentFileReference {
        let snapshot = try view(); let i = try index(token, in: snapshot)
        var stamped = result; stamped.attemptID = token.attemptID
        try stamped.validate(for: snapshot.jobs[i])
        try validateCommittedLearningState(stamped, for: snapshot.jobs[i])
        return try publish(ExperimentQueueCoding.encode(stamped), path: "results/\(token.jobID)-\(token.attemptID)-\(UUID()).json")
    }

    /// Called only from the actual lifecycle completion callback, after result
    /// publication and operation return. Stop invalidates this attempt first.
    func complete(_ token: ExperimentAttempt, result: ExperimentFileReference) throws -> ExperimentQueueSnapshot {
        var next = try view(); let i = try index(token, in: next)
        _ = try resultData(result, for: next.jobs[i])
        next.jobs[i].result = result; next.jobs[i].status = .completed
        next.jobs[i].provenance.append("completed")
        return try commit(next)
    }

    func fail(_ token: ExperimentAttempt, message: String) throws -> ExperimentQueueSnapshot {
        var next = try view(); let i = try index(token, in: next)
        next.jobs[i].failure = String(message.prefix(1024)); next.jobs[i].status = .failed
        next.jobs[i].provenance.append("failed"); next.armed = false
        if next.selectedCohort != nil { next.selectedCohort!.reason = String(message.prefix(1024)) }
        return try commit(next)
    }

    func export() throws -> ExperimentQueueExport {
        let snapshot = try view()
        let id = UUID().uuidString
        let json = try url("exports/\(id).json"), csv = try url("exports/\(id).csv")
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
        let results = try snapshot.jobs.compactMap { job in
            try job.result.map { try resultData($0, for: job) }
        }
        var logs: URL?, warning: String?
        do {
            let target = try url("exports/\(id).ndjson")
            try Data().write(to: target, options: .atomic)
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            for index in [2, 1, 0] {
                let path = "diagnostics/events.\(index).ndjson"
                guard FileManager.default.fileExists(atPath: try url(path).path) else { continue }
                do {
                    let bytes = try read(path, maxBytes: 2 * 1024 * 1024)
                    for line in bytes.split(separator: 10) {
                        guard let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: String] else {
                            warning = "Some diagnostic events were unreadable."; continue
                        }
                        let filtered = row.filter { ExperimentDiagnostics.allowedFields.contains($0.key) }.mapValues { String($0.prefix(1024)) }
                        var encoded = try JSONSerialization.data(withJSONObject: filtered, options: [.sortedKeys]); encoded.append(10)
                        try output.write(contentsOf: encoded)
                    }
                } catch { warning = "Diagnostic copy is partial: \(String(error.localizedDescription.prefix(512)))" }
            }
            logs = target
        } catch { warning = "Diagnostics could not be copied: \(String(error.localizedDescription.prefix(512)))" }
        let evaluation = snapshot.selectedCohort?.recipeID == MotionLearningProtocolV2.executor ? MotionLearningCohortEvaluation.evaluate(snapshot: snapshot, results: results) : nil
        try ExperimentQueueCoding.encode(ExperimentExportReport(queue: snapshot, results: results,
            diagnosticFilename: logs?.lastPathComponent, diagnosticWarning: warning, motionLearningEvaluation: evaluation)).write(to: json, options: .atomic)
        try Data(ExperimentResultCSV.encode(snapshot: snapshot, results: results).utf8).write(to: csv, options: .atomic)
        return ExperimentQueueExport(json: json, csv: csv, diagnostics: logs, diagnosticWarning: warning)
    }

    func results() throws -> [ExperimentResult] {
        try view().jobs.compactMap { job in try job.result.map { try resultData($0, for: job) } }
    }
}
