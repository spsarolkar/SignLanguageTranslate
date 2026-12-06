import SwiftUI
import SwiftData
import Combine

extension SNNDeviceContext {
    @MainActor static func capture() -> Self {
        let device = UIDevice.current
        let level = device.batteryLevel
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        return Self(thermal: thermal, batteryFraction: level >= 0 ? level : nil, batteryState: state)
    }
}

@MainActor
final class SNNBenchmarkViewModel: ObservableObject {
    @Published var running = false
    @Published var message = "Ready to train all three SNNs"
    @Published var progress: Double = 0
    @Published var error: String?
    @Published var report: SNNBenchmarkReport?
    @Published var liveEpochs: [SNNArm: SNNEpoch] = [:]
    @Published var artifactPath: String?
    private var job: Task<Void, Never>?
    nonisolated deinit {}

    func start(context: ModelContext, dataset: String?, epochs: Int) {
        guard !running, !TrainingSessionManager.shared.hasLiveWorker, !TrainingSessionManager.shared.isPreparingCheckpoint else {
            error = "Stop normal training before starting the SNN experiment."; return
        }
        do {
            let input = try FlyBenchmarkInput.prepare(context: context, dataset: dataset)
            var settings = SNNSettings(); settings.epochs = epochs
            try settings.validate()
            guard FlyExperimentGate.begin() else { error = "Another neural experiment is still running."; return }
            let folder = FileManager.default.documentsDirectory.appendingPathComponent("Experiments/TrainableSNN/\(UUID().uuidString)")
            artifactPath = folder.path; running = true; report = nil; error = nil; progress = 0; liveEpochs = [:]
            message = "Preparing trainable SNNs"
            let awakeOwner = UUID()
            let previousBattery = UIDevice.current.isBatteryMonitoringEnabled
            TrainingKeepAwake.shared.acquire(awakeOwner); UIDevice.current.isBatteryMonitoringEnabled = true
            let deviceStart = SNNDeviceContext.capture()
            job = Task { [weak self] in
                defer {
                    FlyExperimentGate.end(); TrainingKeepAwake.shared.release(awakeOwner)
                    UIDevice.current.isBatteryMonitoringEnabled = previousBattery
                    self?.running = false; self?.job = nil
                }
                guard let self else { return }
                do {
                    self.report = try await SNNBenchmarkRunner().run(input: input, settings: settings, folder: folder, deviceStart: deviceStart) { [self] value in
                        await self.receive(value)
                    }
                    self.message = "Three-arm SNN training and test complete"; self.progress = 1
                } catch is CancellationError { self.message = "Stopped · partial artifacts are incomplete" }
                catch { self.error = error.localizedDescription; self.message = "Experiment failed · no complete comparison" }
            }
        } catch { self.error = error.localizedDescription }
    }
    private func receive(_ value: SNNBenchmarkRunner.Progress) {
        message = value.message; progress = value.fraction
        if let epoch = value.epoch, let arm = value.arm { liveEpochs[arm] = epoch }
    }
    func stop() { if running { message = "Stopping after the current batch…"; job?.cancel() } }
}

struct SNNBenchmarkView: View {
    let datasetName: String?
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var model = SNNBenchmarkViewModel()
    @State private var epochs = 10

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.lg) {
                    Text("Train the spiking network end to end").font(Typo.title2)
                    Text("Keypoint sequences drive hard-spiking units. Input mappings, existing connection strengths and the 384-value embedding output learn together using surrogate gradients.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    Text("All three arms run: MaleCNS topology, its shuffled control, and a smaller conventional two-layer SNN. The previous frozen-reservoir experiment remains separate.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    Stepper("Training epochs per arm: \(epochs)", value: $epochs, in: 1...50)
                        .font(Typo.monoCaption).disabled(model.running)
                    Text("Uses saved training, validation and test splits, batch 8 and Adam LR 0.0001. The best validation checkpoint is reloaded before testing. Keep the app foreground. Stop/background cancels after the current operation; critical device heat stops the run.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    Text("Training loss uses label smoothing; validation loss is unsmoothed. Each new run starts fresh. Saved best checkpoints remain available in local experiment files.")
                        .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                    if model.running {
                        ProgressView(value: model.progress)
                        Button(role: .destructive, action: { model.stop() }) {
                            Text("Stop SNN training").font(Typo.controlStrong)
                                .frame(minHeight: Metrics.touchTarget).contentShape(Rectangle())
                        }.buttonStyle(.bordered)
                    } else {
                        PrimaryButton(title: "Train and evaluate all three SNNs") {
                            model.start(context: context, dataset: datasetName, epochs: epochs)
                        }
                    }
                    Text(model.message).font(Typo.caption)
                    if let error = model.error { Text(error).font(Typo.caption).foregroundStyle(Palette.danger) }
                    ForEach(SNNArm.allCases, id: \.self) { arm in
                        if let epoch = model.liveEpochs[arm], model.running {
                            VStack(alignment: .leading, spacing: Spacing.sm) {
                                Text(arm.title).font(Typo.headline)
                                metric("Epoch", "\(epoch.epoch)")
                                metric("Train / validation loss", String(format: "%.4f / %.4f", epoch.trainLoss, epoch.validation.loss))
                                metric("Validation top-1", String(format: "%.1f%%", epoch.validation.top1))
                            }.padding(Spacing.md).background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.card))
                        }
                    }
                    if let report = model.report {
                        metric("Usable / skipped clips", "\(report.samples.count) / \(report.skippedSamples)")
                        metric("Candidate words", "\(report.words.count)")
                        ForEach(report.arms, id: \.arm) { result in
                            VStack(alignment: .leading, spacing: Spacing.sm) {
                                Text(result.arm.title).font(Typo.title2)
                                metric("Best validation epoch", "\(result.bestEpoch)")
                                metric("Test clips", "\(result.test.samples)")
                                metric("Test top-1 / top-5", String(format: "%.1f%% / %.1f%%", result.test.top1, result.test.top5))
                                metric("Test macro-F1", String(format: "%.1f%%", result.test.macroF1))
                                metric("Learned parameters", "\(result.parameters)")
                                metric("Fit / test seconds", String(format: "%.1f / %.2f", result.fitSeconds, result.testSeconds))
                                metric("Warmed forward ms / clip", String(format: "%.2f", result.warmedForwardMilliseconds))
                                metric("MLX baseline / peak MiB", String(format: "%.1f / %.1f", Double(result.mlxBaselineBytes) / 1_048_576, Double(result.mlxPeakActiveBytes) / 1_048_576))
                                metric("Final-layer spike rate", String(format: "%.4f", result.meanSpikeRate))
                            }.padding(Spacing.md).background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.card))
                        }
                        Text("Macro-F1 averages all candidate words, including zero-support classes. Forward latency excludes pose extraction/preprocessing. All arms use dense MLX execution. Timing, activity and battery context do not establish energy savings.")
                            .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                    }
                    if let path = model.artifactPath { Text("Artifacts: \(path)").font(Typo.monoCaption).textSelection(.enabled) }
                }.padding(Spacing.lg)
            }.background(Palette.ground).foregroundStyle(Palette.textPrimary)
                .navigationTitle("Trainable SNN")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(model.running) } }
        }.interactiveDismissDisabled(model.running)
            .onChange(of: phase) { _, value in if value != .active { model.stop() } }
            .onDisappear { model.stop() }
    }
    private func metric(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).font(Typo.monoCaption) }
    }
}
