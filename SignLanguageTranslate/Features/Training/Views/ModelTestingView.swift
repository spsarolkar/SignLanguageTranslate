import SwiftUI
import SwiftData

struct ModelTestingView: View {
    @Environment(\.modelContext) private var modelContext
    @StateObject private var viewModel: ModelTestingViewModel
    @State private var showingFlyBenchmark = false
    @State private var showingTrainableSNN = false
    private let datasetName: String?
    
    init(engine: InferenceEngine, modelsDirectory: URL? = nil, datasetName: String? = nil) {
        self.datasetName = datasetName
        _viewModel = StateObject(wrappedValue: ModelTestingViewModel(
            inferenceEngine: engine,
            modelsDirectory: modelsDirectory,
            datasetName: datasetName
        ))
        // engine is typically passed down or shared, here we assume it's passed in
    }
    
    var body: some View {
        Form {
            Section("Previous standalone experiments") {
                Text("Visual SNN is available alongside Transformer and BiLSTM under Training → Configuration.")
                    .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                Button("Trainable SNN: train and compare three models") { showingTrainableSNN = true }
                    .disabled(viewModel.isBusy)
                Button("Fly connectome and shuffled-control benchmark") { showingFlyBenchmark = true }
                    .disabled(viewModel.isBusy)
            }
            Section("Model Selection") {
                if viewModel.availableCheckpoints.isEmpty {
                    Text("No checkpoints found")
                        .foregroundStyle(.secondary)
                    Button("Refresh") {
                        Task { await viewModel.fetchCheckpoints() }
                    }
                } else {
                    Picker("Checkpoint", selection: $viewModel.selectedCheckpoint) {
                        ForEach(viewModel.availableCheckpoints) { cp in
                            Text("Epoch \(cp.epoch) (Loss: \(cp.loss.map { String(format: "%.3f", $0) } ?? "N/A"))")
                                .tag(cp as ModelPersistence.CheckpointInfo?)
                        }
                    }
                    .onChange(of: viewModel.selectedCheckpoint) { newValue in
                        if let cp = newValue, cp.url != viewModel.loadedCheckpoint?.url {
                            Task { await viewModel.loadCheckpoint(cp) }
                        }
                    }
                    
                    if viewModel.isLoadingCheckpoint { ProgressView("Loading checkpoint…") }
                    if let selected = viewModel.loadedCheckpoint {
                        Text("Loaded epoch \(selected.epoch)")
                            .font(Typo.monoCaption)
                            .foregroundStyle(.secondary)
                        Text(viewModel.loadedModelDescription).font(Typo.caption).foregroundStyle(Palette.textSecondary)
                        Text(viewModel.scoreDescription)
                            .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    }
                }
            }.disabled(viewModel.isBusy)
            
            Section("Test Set Evaluation") {
                if viewModel.isTesting {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: viewModel.progress)
                        Text("Processing sample \(viewModel.processedSamples) of \(viewModel.totalTestSamples)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button(action: {
                        Task { await viewModel.startEvaluation(modelContext: modelContext) }
                    }) {
                        Text("Evaluate Test Set")
                    }.disabled(!viewModel.isReady || viewModel.activeTraining)
                }
                Text("Uses only the saved test split. All recorded candidate words are ranked; skipped clips are excluded from accuracy.")
                    .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                HStack {
                    Text("Total Samples")
                    Spacer()
                    Text("\(viewModel.totalTestSamples)")
                        .foregroundStyle(.secondary)
                }
                
                HStack {
                    Text("Test word top-1")
                    Spacer()
                    Text(viewModel.evaluatedSamples > 0 ? String(format: "%.1f%%", viewModel.accuracy) : "—")
                        .font(Typo.monoMetric)
                        .bold()
                        .foregroundStyle(viewModel.accuracy > 80 ? .green : .orange)
                }
                
                if let report = viewModel.testReport {
                    LabeledContent("Test word top-5", value: String(format: "%.1f%%", report.top5)).font(Typo.monoCaption)
                    LabeledContent("Macro-F1 (all candidate words)", value: String(format: "%.1f%%", report.macroF1)).font(Typo.monoCaption)
                    if let seconds = report.warmedMeanForwardSeconds {
                        LabeledContent("Mean forward, excluding first clip", value: String(format: "%.2f ms", seconds * 1000)).font(Typo.monoCaption)
                    }
                    Text(report.comparisonIdentity == nil ? "This run lacks comparison provenance; do not rank it against another model." : "Comparison evidence saved. Rankings require matching split/input/vocabulary identities and identical evaluated test IDs. Timing is contextual; no energy measurement was made.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    if let path = viewModel.testReportPath { Text(path).font(Typo.monoCaption).textSelection(.enabled) }
                }
                LabeledContent("Evaluated", value: "\(viewModel.evaluatedSamples)").font(Typo.monoCaption)
                LabeledContent("Skipped", value: "\(viewModel.skippedSamples)").font(Typo.monoCaption)
                HStack {
                    Text("Correct Predictions")
                    Spacer()
                    Text("\(viewModel.correctPredictions)")
                        .foregroundStyle(.secondary)
                }
            }
            
            if !viewModel.matchedReports.isEmpty {
                Section("Matched test comparisons") {
                    ForEach(Array(viewModel.matchedReports.enumerated()), id: \.offset) { _, report in
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text(report.family + (report.arm.map { " · " + $0 } ?? "")).font(Typo.caption)
                            Text("Top-1 \(report.top1, specifier: "%.1f")% · Top-5 \(report.top5, specifier: "%.1f")% · F1 \(report.macroF1, specifier: "%.1f")% · \(report.rows.count) clips")
                                .font(Typo.monoCaption)
                        }
                    }
                    Text("Only completed reports with identical comparison evidence, word targets and evaluated inputs appear. Sequential timing and different parameter counts do not establish energy efficiency or a causal wiring advantage.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                }
            }
            Section("Single Sample Verification") {
                Button(action: {
                    viewModel.pickRandomOneOffSample(modelContext: modelContext)
                }) {
                    HStack {
                        Image(systemName: "shuffle")
                        Text("Pick Random Test Sample")
                    }
                }
                
                if let sample = viewModel.currentTestSample {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("File: \(sample.fileName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        
                        Text("Label: \(sample.wordName ?? "No word label")")
                            .font(.headline)
                    }
                    .padding(.vertical, 4)
                    
                    Button(action: {
                        Task { await viewModel.testSingleSample(modelContext: modelContext) }
                    }) {
                        if viewModel.isPredictingSingle {
                            ProgressView()
                        } else {
                            Text("Run Prediction")
                        }
                    }
                    .disabled(!viewModel.isReady || viewModel.isBusy)
                    
                    if let result = viewModel.singlePrediction {
                        VStack(alignment: .leading) {
                            Divider()
                            HStack {
                                Text("Prediction:")
                                Spacer()
                                Text(result.label)
                                    .bold()
                                    .foregroundStyle(result.label == (sample.wordName ?? "") ? .green : .red)
                            }
                            HStack {
                                Text(viewModel.scoreDescription)
                                Spacer()
                                Text(String(format: "%.1f%%", result.confidence))
                                    .font(Typo.monoCaption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, 4)
                    }
                }
            }.disabled(viewModel.isBusy && !viewModel.isPredictingSingle)
            
            if !viewModel.testResults.isEmpty {
                Section("Detailed Results") {
                    List(viewModel.testResults) { result in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(result.expectedLabel)
                                    .font(.headline)
                                Text("Pred: \(result.predictedLabel)")
                                    .font(.subheadline)
                                    .foregroundStyle(result.isCorrect ? .green : .red)
                            }
                            Spacer()
                            Text("\(Int(result.confidence))%")
                                .font(.caption)
                        }
                    }
                }
            }
        }
        .navigationTitle("Model Testing")
        .sheet(isPresented: $showingFlyBenchmark) { FlyBenchmarkView(datasetName: datasetName) }
        .sheet(isPresented: $showingTrainableSNN) { SNNBenchmarkView(datasetName: datasetName) }
        .alert("Error", isPresented: $viewModel.showingError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(viewModel.errorMessage)
        }
        .onDisappear { viewModel.cancelEvaluation() }
        .task {
            // Initial fetch
            await viewModel.fetchCheckpoints()
        }
    }
}

#Preview {
    ModelTestingView(engine: InferenceEngine())
}
