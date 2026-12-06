import SwiftUI
import SwiftData
import Combine

@MainActor
final class FlyBenchmarkViewModel: ObservableObject {
    @Published var graph: FlyConnectomeGraph?
    @Published var report: FlyBenchmarkReport?
    @Published var running = false
    @Published var message = "Ready"
    @Published var progress: Double = 0
    @Published var error: String?
    @Published var outputPath: String?
    private var job: Task<Void, Never>?
    nonisolated deinit {}

    func loadGraph() {
        do { graph = try FlyConnectomeGraph.bundled() }
        catch { self.error = error.localizedDescription }
    }
    func start(context: ModelContext, dataset: String?, epochs: Int) {
        guard !running, !TrainingSessionManager.shared.hasLiveWorker, !TrainingSessionManager.shared.isPreparingCheckpoint else {
            error = "Stop the normal training session before running this experiment."
            return
        }
        do {
            let input = try FlyBenchmarkInput.prepare(context: context, dataset: dataset)
            var settings = FlyBenchmarkSettings(); settings.epochs = epochs
            try settings.validate()
            guard FlyExperimentGate.begin() else {
                error = "Another fly benchmark is still running."
                return
            }
            let folder = FileManager.default.documentsDirectory.appendingPathComponent("Experiments/FlyReservoir/\(UUID().uuidString)")
            running = true; error = nil; report = nil; progress = 0; message = "Preparing both graphs"
            outputPath = folder.path
            let awakeOwner = UUID()
            TrainingKeepAwake.shared.acquire(awakeOwner)
            job = Task { [weak self] in
                guard let self else {
                    FlyExperimentGate.end(); TrainingKeepAwake.shared.release(awakeOwner)
                    return
                }
                defer { self.running = false; self.job = nil; FlyExperimentGate.end(); TrainingKeepAwake.shared.release(awakeOwner) }
                do {
                    self.report = try await FlyBenchmarkRunner().run(input: input, settings: settings, folder: folder) { [weak self] value in
                        await MainActor.run { self?.message = value.message; self?.progress = value.fraction }
                    }
                    self.message = "Paired benchmark complete"; self.progress = 1
                } catch is CancellationError { self.message = "Stopped · partial artifacts marked incomplete" }
                catch { self.error = error.localizedDescription; self.message = "Experiment failed" }
            }
        } catch { self.error = error.localizedDescription }
    }
    func stop() { if running { message = "Stopping after current operation…"; job?.cancel() } }
}

struct FlyBenchmarkView: View {
    let datasetName: String?
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = FlyBenchmarkViewModel()
    @State private var epochs = 10

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.lg) {
                    Text("Paired spiking-reservoir experiment").font(Typo.title2)
                    Text("A bounded MaleCNS wiring subgraph drives fixed integrate-and-fire units. Only the embedding readout learns. This is a connectome-derived experiment, not a full fly-brain simulation.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    if let graph = model.graph {
                        VStack(alignment: .leading, spacing: Spacing.sm) {
                            metric("Neurons in derived subset", "\(graph.nodeCount)")
                            metric("Directed edges per arm", "\(graph.connectome.count)")
                            metric("Successful control swaps", "\(graph.swaps)")
                            metric("Edges shared with control", "\(graph.edgeOverlap)")
                            Text(graph.attribution).font(Typo.caption).foregroundStyle(Palette.textTertiary)
                            Link("Source data and methods", destination: URL(string: "https://male-cns.janelia.org/download/")!)
                        }.padding(Spacing.md).background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.card))
                    }
                    Stepper("Readout epochs per arm: \(epochs)", value: $epochs, in: 1...50)
                        .font(Typo.monoCaption).disabled(model.running)
                    Text("Both graphs always run together with batch 8, LR 0.0001, InfoNCE and identical seeded input/readout settings. Uses saved train/validation/test splits and all stored word candidates. Keep the app foreground; backgrounding stops the experiment.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    if model.running {
                        ProgressView(value: model.progress)
                        Button(role: .destructive, action: { model.stop() }) {
                            Text("Stop experiment").font(Typo.controlStrong)
                                .frame(minHeight: Metrics.touchTarget).contentShape(Rectangle())
                        }.buttonStyle(.bordered)
                    } else {
                        PrimaryButton(title: "Run both graph arms") { model.start(context: context, dataset: datasetName, epochs: epochs) }
                            .disabled(model.graph == nil)
                    }
                    Text(model.message).font(Typo.caption)
                    if let error = model.error { Text(error).font(Typo.caption).foregroundStyle(Palette.danger) }
                    if let report = model.report {
                        metric("Train / validation clips", "\(report.trainSamples) / \(report.validationSamples)")
                        metric("Test clips / skipped inputs", "\(report.testSampleIDs.count) / \(report.skippedSamples)")
                        metric("Candidate words", "\(report.words.count)")
                        ForEach(report.arms, id: \.arm) { result in
                            VStack(alignment: .leading, spacing: Spacing.sm) {
                                Text(result.arm.title).font(Typo.title2)
                                metric("Best validation epoch", "\(result.bestEpoch)")
                                metric("Test top-1 / top-5", String(format: "%.1f%% / %.1f%%", result.test.top1, result.test.top5))
                                metric("Test macro-F1", String(format: "%.1f%%", result.test.macroF1))
                                metric("Validation top-1", String(format: "%.1f%%", result.validation.top1))
                                metric("Frozen encoding / fit seconds", String(format: "%.1f / %.1f", result.reservoirSeconds, result.fitSeconds))
                                metric("Cached test seconds", String(format: "%.2f", result.testSeconds))
                                metric("Trainable parameters", "\(result.trainableParameters)")
                                metric("Mean spike rate per frame", String(format: "%.4f", result.meanSpikeRate))
                            }.padding(Spacing.md).background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.card))
                        }
                        Text("Macro-F1 averages all candidate classes, including zero-support classes. Cached test timing excludes reservoir encoding. Compare test IDs and input fingerprints before ranking against other models; results from one subset/seed do not establish biological superiority.")
                            .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                    }
                    if let path = model.outputPath {
                        Text("Artifacts: \(path)").font(Typo.monoCaption).foregroundStyle(Palette.textTertiary).textSelection(.enabled)
                    }
                }.padding(Spacing.lg)
            }
            .background(Palette.ground).foregroundStyle(Palette.textPrimary)
            .navigationTitle("Fly connectome")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(model.running) } }
        }
        .interactiveDismissDisabled(model.running)
        .task { model.loadGraph() }
        .onChange(of: scenePhase) { _, value in if value != .active { model.stop() } }
        .onDisappear { model.stop() }
    }
    private func metric(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).font(Typo.monoCaption) }
    }
}
