import SwiftUI

struct ExperimentQueueView: View {
    @ObservedObject var queue: ExperimentQueueCoordinator = .shared
    @State private var showJobs = false

    private var hasRemaining: Bool {
        queue.isBusy || queue.hasRemainingScopedWork
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            Text("Experiment queue").font(Typo.headline).foregroundStyle(Palette.textPrimary)
            Text("Small motion benchmark · frozen circuit · CPU readout training")
                .font(Typo.caption).foregroundStyle(Palette.textSecondary)
            Text(queue.statusMessage).font(Typo.caption).foregroundStyle(Palette.textSecondary)
            if !queue.pauseReason.isEmpty {
                Text(queue.pauseReason).font(Typo.caption).foregroundStyle(Palette.warning)
            }
            if let error = queue.error {
                Text(error).font(Typo.caption).foregroundStyle(Palette.danger).textSelection(.enabled)
            }
            if let warning = queue.diagnosticWarning {
                Text("Diagnostics: \(warning)").font(Typo.caption).foregroundStyle(Palette.warning)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.sm) { learningButton; addButton; legacyButton; startButton; pauseButton; stopButton; exportButton }
                VStack(alignment: .leading, spacing: Spacing.sm) {
                    learningButton; addButton; legacyButton; startButton; pauseButton; stopButton; exportButton
                }
            }
            .buttonStyle(.bordered)
            .tint(Palette.accent)
            Text("Calibrated v2 adds 15 jobs: gains 0.9/0.3, fly/shuffled wiring and direct input, across 3 seeds. Add and Start are separate. The selected batch has a 30-minute elapsed limit, including cooling and pauses. Pause and Stop retain priority.")
                .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            if let cohort = queue.snapshot.selectedCohort {
                Text("Selected: \(cohort.recipeID) · \(cohort.memberIDs.count) jobs")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary)
                if let started = cohort.firstStartedAt {
                    Text("Deadline \(started.addingTimeInterval(cohort.elapsedLimit).formatted(date: .omitted, time: .standard))")
                        .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
                }
                if let reason = cohort.reason { Text(reason).font(Typo.caption).foregroundStyle(Palette.warning) }
            }
            if let evaluation = queue.learningEvaluation {
                Text(evaluation.state == .evaluated ? "ID learning: \(evaluation.withinDistributionPassed ? "passed" : "not met") · known shift: \(evaluation.knownShiftPassed ? "passed" : "not met")" : "Cohort comparison: \(evaluation.state.rawValue)")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textPrimary)
                ForEach(evaluation.reasons, id: \.self) { Text($0).font(Typo.caption2).foregroundStyle(Palette.warning) }
            }
            if let current = queue.scopedJobs.first(where: { $0.status.live || $0.status == .recovering }) {
                ExperimentQueueJobRow(job: current, result: queue.results[current.id])
            }
            DisclosureGroup(isExpanded: $showJobs) {
                ForEach(queue.scopedJobs) { job in
                    ExperimentQueueJobRow(job: job, result: queue.results[job.id])
                }
            } label: {
                Text("\(queue.scopedJobs.count) selected jobs · \(queue.scopedJobs.filter { $0.status == .completed }.count) completed · \(queue.snapshot.jobs.count) stored")
                    .font(Typo.monoCaption)
            }
            if let files = queue.exported {
                HStack(spacing: Spacing.md) {
                    ShareLink(item: files.json) { Text("Share JSON").font(Typo.control).frame(minHeight: Metrics.touchTarget) }
                    ShareLink(item: files.csv) { Text("Share CSV").font(Typo.control).frame(minHeight: Metrics.touchTarget) }
                }
                ShareLink(items: [files.json, files.csv] + [files.diagnostics].compactMap { $0 }) {
                    Text("Share results and diagnostics").font(Typo.control).frame(minHeight: Metrics.touchTarget)
                }
                Text("Exported files are snapshots. Export again to include later progress.")
                    .font(Typo.caption2).foregroundStyle(Palette.textTertiary)
            }
        }
        .padding(Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.card))
    }

    private var learningButton: some View {
        Button { Task { await queue.addLearningProtocol() } } label: {
            Text("Add calibrated 15").font(Typo.control).frame(minHeight: Metrics.touchTarget)
        }.disabled(!queue.isLoaded || queue.needsAttention || queue.isAdding || queue.snapshot.armed || queue.isBusy)
    }
    private var legacyButton: some View {
        Button { Task { await queue.selectLegacy() } } label: {
            Text("Select legacy remaining").font(Typo.control).frame(minHeight: Metrics.touchTarget)
        }.disabled(!queue.isLoaded || queue.needsAttention || queue.isAdding || queue.snapshot.armed || queue.isBusy || !queue.snapshot.jobs.contains { !$0.settings.isLearningV2 && $0.status == .pending })
    }
    private var addButton: some View {
        Button { Task { await queue.addMotionProtocol() } } label: {
            Text("Add legacy 9").font(Typo.control).frame(minHeight: Metrics.touchTarget)
        }.disabled(!queue.isLoaded || queue.needsAttention || queue.isAdding || queue.snapshot.armed || queue.isBusy)
    }
    private var startButton: some View {
        Button { Task { await queue.start() } } label: {
            Text("Start / resume remaining").font(Typo.controlStrong).frame(minHeight: Metrics.touchTarget)
        }.disabled(!queue.isLoaded || queue.needsAttention || queue.isAdding || !hasRemaining || (queue.isBusy && !queue.snapshot.manualPause))
    }
    private var pauseButton: some View {
        Button { Task { await queue.pause() } } label: {
            Text("Pause").font(Typo.control).frame(minHeight: Metrics.touchTarget)
        }.disabled(!queue.snapshot.armed || queue.snapshot.manualPause)
    }
    private var stopButton: some View {
        Button(role: .destructive) { Task { await queue.stop() } } label: {
            Text("Stop").font(Typo.controlStrong).frame(minHeight: Metrics.touchTarget)
        }.disabled(!queue.snapshot.armed && !queue.isBusy)
    }
    private var exportButton: some View {
        Button { Task { await queue.export() } } label: {
            Text("Export").font(Typo.control).frame(minHeight: Metrics.touchTarget)
        }.disabled(!queue.isLoaded)
    }
}

private struct ExperimentQueueJobRow: View {
    let job: ExperimentJob
    let result: ExperimentResult?
    private var tint: Color {
        switch job.status {
        case .failed: return StateTint.failed.color
        case .completed: return StateTint.complete.color
        case .preparing, .running: return StateTint.active.color
        case .pending, .paused, .recovering: return StateTint.queued.color
        case .cancelled: return Palette.textTertiary
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("\((try? job.settings.conditionID) ?? job.settings.arm.rawValue) · seed \(job.settings.seed) · \(job.status.rawValue)")
                .font(Typo.monoCaption).foregroundStyle(tint)
            ProgressView(value: Double(job.completedEpochs), total: Double(job.settings.epochs)).tint(Palette.accent)
            Text("Saved epoch \(job.completedEpochs)/\(job.settings.epochs) · updates \(job.updates)/\(job.budget.maxUpdates)")
                .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary)
            Text("Active \(job.activeSeconds.formatted(.number.precision(.fractionLength(1))))/\(job.budget.activeSeconds.formatted()) s · elapsed \(job.wallSeconds.formatted(.number.precision(.fractionLength(1))))/\(job.budget.elapsedSeconds.formatted()) s")
                .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            Text("RSS limit \((Double(job.budget.memoryBytes) / 1048576).formatted()) MiB · attempt \(job.attemptCount)/\(job.budget.maxAttempts)")
                .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            if let progress = job.lastComputeProgressAt {
                Text("Last compute progress \(progress.formatted(date: .omitted, time: .standard))")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            }
            if let checkpoint = job.lastCheckpointAt {
                Text("Checkpoint \(checkpoint.formatted(date: .omitted, time: .standard))")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            }
            if let learning = result?.motionLearning {
                Text("v2 · gain \((try? job.settings.recurrenceGain)?.formatted() ?? "unknown") · CPU frozen circuit/readout SGD")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary)
                Text("ID \(learning.idTest.normal.correct)/64 · known shift \(learning.shiftTest.normal.correct)/64 · epoch zero ID \(learning.idTest.epochZero.correct)/64")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textPrimary)
                Text("Fixed-head train loss \(learning.initialTrain.loss.formatted(.number.precision(.fractionLength(4)))) → \(learning.finalTrain.loss.formatted(.number.precision(.fractionLength(4))))")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary)
                Text("Training nonzero \(learning.activity.nonzeroClips)/128 · output spikes \(learning.activity.output.spikes). Full controls and confusion matrices are in Export.")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textTertiary)
            }
            if let accuracy = result?.metrics["testAccuracy"] {
                Text("Held-out motion accuracy: \(accuracy.formatted(.percent.precision(.fractionLength(1))))")
                    .font(Typo.monoCaption).foregroundStyle(Palette.textPrimary)
            }
            if let gate = result?.metrics["motionGatePassed"] {
                Text(gate == 1 ? "Motion gate passed" : "Motion gate not met; expansion remains gated")
                    .font(Typo.caption).foregroundStyle(gate == 1 ? Palette.accent : Palette.warning)
            }
            if let failure = job.failure { Text(failure).font(Typo.caption).foregroundStyle(Palette.danger).textSelection(.enabled) }
        }
        .padding(.vertical, Spacing.sm)
    }
}
