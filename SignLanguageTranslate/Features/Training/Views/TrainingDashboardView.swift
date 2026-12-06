import SwiftUI
import SwiftData
import Charts

/// Main training dashboard showing metrics, progress, and controls
struct TrainingDashboardView: View {
    @Environment(\.modelContext) private var modelContext

    /// Use shared singleton to persist training state across navigation
    @ObservedObject private var trainingManager = TrainingSessionManager.shared

    /// System resource monitor
    @StateObject private var systemMonitor = SystemMonitor.shared

    /// The dataset to train on (optional, if nil trains on all)
    var targetDataset: Dataset?

    // Persistent History
    @Query(sort: \TrainingRun.timestamp, order: .reverse) private var runs: [TrainingRun]

    // Model configuration
    @State private var selectedModelSize: ModelSize = .default
    @State private var batchSize: Int = 8 // Lowered default to prevent OOM
    @State private var epochs: Int = 50
    @State private var learningRate: Float = 1e-4
    @State private var augmentData: Bool = false
    @State private var fallbackValidationSplit: Double = 0.2

    @State private var patience: Int = 10
    @State private var patienceLR: Int = 5
    
    // Model Arch Overrides
    @State private var dropout: Float = 0.1
    @State private var customNeurons: Int = 256
    @State private var bilstmVersion = 2
    @State private var bilstmLayers = 1
    @State private var bilstmWidth = 96
    @State private var bilstmDropout: Float = 0.1
    @State private var customLayers: Int = 4
    
    // UI State
    @State private var showingError = false
    @State private var showingDeleteConfirmation = false
    @State private var showingSplitConfirmation = false
    @State private var splitSummary: StratifiedDatasetSplitter.Summary?
    @State private var errorMessage = ""
    @State private var selectedTab: DashboardTab = .metrics
    @State private var selectedMetric: MetricType = .loss
    
    // Resume Training Selection
    @State private var selectedResumeRun: TrainingRun? = nil
    @State private var additionalResumeEpochs = 10
    @State private var resumeCheckpointEpoch: Int?
    @State private var resumeCheckpointLoss: Float?
    @State private var resumeCheckpointIsFull = false
    @State private var resumeEffectiveLearningRate: Float?
    @State private var resumeCheckpointError: String?
    @State private var overrideResumeLearningRate = false
    @State private var resumeLearningRate: Float = 5e-5
    
    enum MetricType: String, CaseIterable {
        case loss = "Loss"
        case accuracy = "Word accuracy"
        case similarity = "Cosine similarity"
    }
    
    enum DashboardTab: String, CaseIterable {
        case metrics = "Metrics"
        case data = "Data"
        case model = "Model" // Phase 8
        case history = "History"
        case logs = "Logs"
        case config = "Configuration"
        case test = "Test"
    }

    enum ModelSize: String, CaseIterable {
        case small = "Small"
        case `default` = "Default"
        case large = "Large"
        case t5_small = "T5 Small"
        case t5_base = "T5 Base"

        var config: SignLanguageModelConfig {
            switch self {
            case .small: return .small
            case .default: return .default
            case .large: return .large
            case .t5_small: return .t5_small
            case .t5_base: return .t5_base
            }
        }
        
        var description: String {
            switch self {
            case .small: return "2 layers, 128 dims - Fast"
            case .default: return "4 layers, 256 dims - Balanced"
            case .large: return "6 layers, 512 dims - Accurate"
            case .t5_small: return "6 layers, 512 dims, 8 heads - T5 Small Arch"
            case .t5_base: return "12 layers, 768 dims, 12 heads - T5 Base Arch"
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Header with status
                headerView
                ExperimentQueueView()
                    .padding(.horizontal, Spacing.lg)
                
                // Insights Card (Phase 8)
                if let insight = trainingManager.currentInsight {
                    InsightsCardView(insight: insight)
                        .padding(.horizontal)
                }

                // System Monitor (shown during training)
                if trainingManager.state == .training || trainingManager.state == .paused {
                    SystemStatsView(monitor: systemMonitor)
                        .padding(.horizontal)
                }
                if trainingManager.state == .training || trainingManager.state == .paused || trainingManager.state == .completing {
                    Text(trainingManager.activityDescription)
                        .font(Typo.monoCaption)
                        .foregroundStyle(Palette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.xl)
                }
                if trainingManager.isThermallyPaused {
                    Text("Heat protection is active. The current operation finishes before pausing. Cooling preserves this live session in memory; a saved checkpoint is needed after power loss.")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.xl)
                }

                // Tab selector
                Picker("View", selection: $selectedTab) {
                    ForEach(DashboardTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                // Content based on selected tab
                switch selectedTab {
                case .metrics:
                    metricsView
                case .data:
                    if let dataset = targetDataset {
                        DatasetEDAView(dataset: dataset)
                    } else {
                        ContentUnavailableView("No Dataset Selected", systemImage: "folder.badge.questionmark")
                    }
                case .model:
                    modelView
                case .history:
                    historyView
                case .logs:
                    logsView
                case .config:
                    configurationView
                case .test:
                    testingView
                }

                Spacer(minLength: 20)

                // Control buttons
                controlsView
            }
            .padding(.vertical)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Training Dashboard")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            // Report missing metadata without inventing configurations for old weights.
            trainingManager.ensureConfigsAreSaved(modelContext: modelContext)
            
            // A new dashboard defaults to the latest completed child, not a retained parent.
            if !trainingManager.hasLiveWorker, !trainingManager.isPreparingCheckpoint, selectedResumeRun == nil {
                selectedResumeRun = runs.first { $0.id == trainingManager.lastCompletedRun?.id } ?? runs.first { $0.status == "Completed" }
            }
            // Checkpoint continuation prepares its own model only when Resume is pressed.
            if trainingManager.state == .idle, selectedResumeRun == nil {
                await trainingManager.prepare()
            }
        }
        .alert("Error", isPresented: $showingError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorMessage)
        }
        .onChange(of: trainingManager.state) { oldState, newState in
            // Start/stop system monitor based on training state
            if newState == .training {
                systemMonitor.start(interval: 2.0)  // Update every 2 seconds
            } else if newState == .completed || newState == .failed || newState == .idle {
                systemMonitor.stop()
            }
        }
        .onChange(of: trainingManager.lastCompletedRun?.id) { _, _ in
            if let completed = trainingManager.lastCompletedRun { selectedResumeRun = completed }
        }
        .onChange(of: selectedResumeRun) { _, run in applyResumeSelection(run) }
        .onDisappear {
            // Stop monitor when leaving the view
            if trainingManager.state != .training {
                systemMonitor.stop()
            }
        }
    }

    private func applyResumeSelection(_ newRun: TrainingRun?) {
        resumeCheckpointEpoch = nil
        resumeCheckpointLoss = nil
        resumeCheckpointIsFull = false
        resumeEffectiveLearningRate = nil
        resumeCheckpointError = nil
        overrideResumeLearningRate = false
        if let run = newRun, let pastConfig = run.config {
            // Restore UI state
            self.batchSize = pastConfig.batchSize
            self.learningRate = pastConfig.learningRate
            resumeLearningRate = pastConfig.learningRate.isFinite && pastConfig.learningRate > 0 ? max(Float.leastNonzeroMagnitude, pastConfig.learningRate * 0.5) : 5e-5
            trainingManager.config.scheduler = pastConfig.scheduler
            trainingManager.config.plateauRelativeThreshold = pastConfig.plateauRelativeThreshold
            self.augmentData = pastConfig.augmentData
            self.patience = pastConfig.patience
            self.patienceLR = pastConfig.patienceLR
            self.dropout = pastConfig.dropout

            trainingManager.config.family = pastConfig.family
            trainingManager.config.visualSNNArm = pastConfig.visualSNNArm
            trainingManager.config.visualSNNVersion = pastConfig.visualSNNVersion
            self.bilstmVersion = pastConfig.bilstmVersion
            if pastConfig.useLegacyModel && pastConfig.bilstmVersion == 2 {
                self.bilstmWidth = pastConfig.hiddenDim
                self.bilstmLayers = pastConfig.numLayers
                self.bilstmDropout = pastConfig.dropout
            }
            trainingManager.config.lossFunction = pastConfig.lossFunction
            trainingManager.config.contrastiveTemperature = pastConfig.contrastiveTemperature
            trainingManager.config.enableTemporalAugmentation = pastConfig.enableTemporalAugmentation

            // Map model arch back if possible
            if pastConfig.family == .transformer {
                self.customLayers = pastConfig.numLayers
                self.customNeurons = pastConfig.hiddenDim
                // Try to match preset directly to update the UI Segmented Picker
                if pastConfig.numLayers == 12 && pastConfig.hiddenDim == 768 {
                    self.selectedModelSize = .t5_base
                } else if pastConfig.numLayers == 6 && pastConfig.hiddenDim == 512 {
                    if pastConfig.numHeads == 8 {
                        self.selectedModelSize = .t5_small
                    } else {
                        self.selectedModelSize = .large
                    }
                } else if pastConfig.numLayers == 4 && pastConfig.hiddenDim == 256 {
                    self.selectedModelSize = .default
                } else if pastConfig.numLayers == 2 && pastConfig.hiddenDim == 128 {
                    self.selectedModelSize = .small
                }
            }
        }
    }

    // MARK: - Header

    private var headerView: some View {
        VStack(spacing: 12) {
            // Fine-tuning Mode Banner
            if let sourceRun = trainingManager.continuationSourceRun {
                HStack {
                    Image(systemName: "arrow.triangle.pull")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Fine-tuning Mode")
                            .font(.headline)
                        Text("Continuing from: \(sourceRun.name)")
                            .font(.caption)
                    }
                    Spacer()
                    Button("Cancel", role: .cancel) {
                        trainingManager.continuationSourceRun = nil
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
                .background(Color.orange.opacity(0.1))
                .cornerRadius(12)
                .padding(.horizontal)
            }
            
            // Status & Progress
            HStack(spacing: 16) {
                // Status Badge
                HStack(spacing: 6) {
                    StatusIndicator(status: trainingManager.state)
                    Text(trainingManager.state.rawValue.capitalized)
                        .font(.headline)
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Material.regular)
                .clipShape(Capsule())
                
                if trainingManager.state == .training {
                    // Epoch / Batch Info
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Epoch \(trainingManager.currentEpoch)/\(trainingManager.config.epochs)")
                            .font(.caption.bold())
                        Text("Batch \(trainingManager.currentBatch)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                
                Spacer()
                
                // Active Model Badge
                if trainingManager.state == .training {
                     Text(trainingManager.config.modelTitle)
                        .font(.caption2.bold())
                        .padding(6)
                        .background(Color.blue.opacity(0.1))
                        .foregroundStyle(.blue)
                        .cornerRadius(6)
                }
            }
            .padding(.horizontal)
        }
    }

    // MARK: - Metrics View

    private var metricsView: some View {
        VStack(spacing: 16) {
            // Key Metrics Grid
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                MetricCard(
                    title: "Training loss (batch)",
                    value: String(format: "%.4f", trainingManager.lastLoss),
                    icon: "scalemass.fill",
                    color: .blue
                )
                
                // Find latest validation loss
                let valLoss = trainingManager.metrics.last(where: { $0.validationLoss != nil })?.validationLoss
                MetricCard(
                    title: "Validation Loss",
                    value: valLoss != nil ? String(format: "%.4f", valLoss!) : "--",
                    icon: "checkmark.shield.fill",
                    color: .orange
                )
                
                let validation = trainingManager.metrics.last { $0.validationLoss != nil }
                MetricCard(title: "Validation word top-1", value: percentage(validation?.validationAccuracy), icon: "target", color: Palette.accent)
                MetricCard(title: "Validation word top-5", value: percentage(validation?.validationTop5Accuracy), icon: "list.number", color: Palette.accentViolet)
                MetricCard(title: "Validation cosine", value: validation?.validationCosineSimilarity.map { String(format: "%.3f", $0) } ?? "--", icon: "arrow.up.right", color: Palette.accentBlue)
                MetricCard(title: "Epoch / batch", value: "\(trainingManager.currentEpoch) / \(trainingManager.currentBatch)", icon: "arrow.right.circle.fill", color: Palette.accentViolet)
            }
            .padding(.horizontal)

            Text(trainingManager.config.lossFunction == .contrastive ?
                 "Full validation runs at epoch end. Training loss uses its configured smoothing; validation loss is unsmoothed. Cosine similarity is separate from word accuracy." :
                 "Full validation runs at epoch end. Training loss is per batch; validation scores are weighted by sample count. Word accuracy is separate from cosine similarity.")
                .font(Typo.caption)
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, Spacing.md)
            Text("Updates: \(trainingManager.metrics.count.formatted()) · LR: \(trainingManager.currentLearningRate > 0 ? String(format: "%.2e", trainingManager.currentLearningRate) : "—")")
                .font(Typo.monoCaption)
                .foregroundStyle(Palette.textTertiary)
            chartView
        }
    }
    
    // MARK: - Chart View
    
    private var chartView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Metric", selection: $selectedMetric) {
                    ForEach(MetricType.allCases, id: \.self) { type in
                        Text(type.rawValue).tag(type)
                    }
                }
                .pickerStyle(.menu)
                
                Spacer()
                // Legend
                HStack(spacing: 12) {
                    if selectedMetric != .accuracy || trainingManager.config.lossFunction == .crossEntropy {
                        SwiftUI.Label("Train", systemImage: "circle.fill")
                            .foregroundStyle(Palette.accentBlue)
                            .font(Typo.caption)
                    }
                    SwiftUI.Label("Validation", systemImage: "circle.fill")
                        .foregroundStyle(Palette.warning)
                        .font(Typo.caption)
                }
            }
            .padding(.horizontal)

            if !trainingManager.metrics.isEmpty {
                Chart {
                    ForEach(Array(trainingManager.metrics.enumerated()), id: \.offset) { index, metric in
                        if let value = chartValue(metric, validation: false) {
                            LineMark(x: .value("Update", index), y: .value(selectedMetric.rawValue, value), series: .value("Type", "Train"))
                                .foregroundStyle(Palette.accentBlue)
                                .interpolationMethod(.linear)
                        }
                        if let value = chartValue(metric, validation: true) {
                            PointMark(x: .value("Update", index), y: .value(selectedMetric.rawValue, value))
                                .foregroundStyle(Palette.warning)
                            LineMark(x: .value("Update", index), y: .value(selectedMetric.rawValue, value), series: .value("Type", "Validation"))
                                .foregroundStyle(Palette.warning)
                                .interpolationMethod(.linear)
                        }
                    }
                }
                .chartYScale(domain: chartDomain)
                .frame(height: 250)
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .cornerRadius(12)
                .padding(.horizontal)
            } else {
                ContentUnavailableView(
                    "Waiting for Data",
                    systemImage: "chart.xyaxis.line",
                    description: Text("Start training to visualize metrics")
                )
                .frame(height: 250)
                .background(Color(.secondarySystemGroupedBackground))
                .cornerRadius(12)
                .padding(.horizontal)
            }
        }
    }
    
    private func percentage(_ value: Float?) -> String {
        value.map { String(format: "%.1f%%", $0 * 100) } ?? "--"
    }

    private func chartValue(_ metric: TrainingMetrics, validation: Bool) -> Float? {
        let embeddingMode = trainingManager.config.lossFunction != .crossEntropy
        switch selectedMetric {
        case .loss: return validation ? metric.validationLoss : metric.trainingLoss
        case .similarity:
            guard embeddingMode else { return nil }
            if validation { return metric.validationCosineSimilarity ?? (metric.evaluationVersion == nil && metric.validationLoss != nil ? metric.accuracy : nil) }
            return metric.cosineSimilarity ?? (metric.evaluationVersion == nil && metric.validationLoss == nil ? metric.accuracy : nil)
        case .accuracy:
            if validation { return metric.validationAccuracy ?? (!embeddingMode && metric.evaluationVersion == nil && metric.validationLoss != nil ? metric.accuracy : nil) }
            return !embeddingMode && (metric.evaluationVersion != nil || metric.validationLoss == nil) ? metric.accuracy : nil
        }
    }

    private var chartDomain: ClosedRange<Float> {
        if selectedMetric == .similarity { return -1...1 }
        if selectedMetric == .accuracy { return 0...1 }
        let largest = trainingManager.metrics.flatMap { [$0.trainingLoss, $0.validationLoss ?? 0] }.max() ?? 1
        return 0...max(0.5, largest * 1.1)
    }

    // MARK: - Model View (Phase 8)
    
    private var modelView: some View {
        Group {
            if previewConfig.isVisualSNN {
                VisualSNNArchitectureView(arm: previewConfig.visualSNNArm ?? "connectome", training: previewConfig)
            } else if previewConfig.family == .bilstm {
                if previewConfig.bilstmVersion == 2 {
                    BiLSTMConfigurationDiagramView(training: previewConfig,
                        instantiatedConfig: trainingManager.hasLiveWorker ? trainingManager.instantiatedBiLSTMConfig : nil)
                } else { NeuralNetVisualizer(config: previewConfig).frame(height: Metrics.legacyNetworkHeight) }
            } else {
                TransformerConfigurationDiagramView(training: previewConfig,
                    instantiatedConfig: trainingManager.hasLiveWorker ? trainingManager.instantiatedTransformerConfig : nil)
            }
        }
        .padding(.horizontal, Spacing.lg)
    }

    /// Live preview config derived from UI selection (before training starts)
    private var previewConfig: TrainingConfig {
        // If training, show actual config. If idle, show selection.
        if trainingManager.hasLiveWorker {
            return trainingManager.config
        }
        
        let useLegacy = trainingManager.config.useLegacyModel // This is bound to Picker
        let modelConfig = selectedModelSize.config
        
        return TrainingConfig(
            batchSize: batchSize,
            learningRate: learningRate,
            epochs: epochs,
            validationInterval: 0,
            device: "gpu",
            useLegacyModel: useLegacy,
            augmentData: augmentData,
            validationSplitRatio: fallbackValidationSplit,
            patience: patience,
            patienceLR: patienceLR,
            numLayers: useLegacy ? (bilstmVersion == 1 ? 2 : bilstmLayers) : customLayers,
            hiddenDim: useLegacy ? (bilstmVersion == 1 ? 64 : bilstmWidth) : customNeurons,
            numHeads: useLegacy ? nil : modelConfig.numHeads,
            dropout: useLegacy ? (bilstmVersion == 1 ? 0.2 : bilstmDropout) : dropout,
            lossFunction: trainingManager.config.lossFunction,
            contrastiveTemperature: trainingManager.config.contrastiveTemperature,
            enableTemporalAugmentation: trainingManager.config.enableTemporalAugmentation,
            scheduler: trainingManager.config.scheduler,
            bilstmVersion: bilstmVersion,
            modelFamily: trainingManager.config.modelFamily,
            visualSNNArm: trainingManager.config.visualSNNArm,
            visualSNNVersion: trainingManager.config.visualSNNVersion,
            plateauRelativeThreshold: trainingManager.config.plateauRelativeThreshold
        )
    }
    
    // MARK: - Configuration View

    private var configurationView: some View {
        VStack(spacing: 16) {
            // Resume Past Session
            if !runs.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Resume Past Session")
                        .font(.headline)
                    Text("New checkpoints resume the latest completed epoch with optimizer and scheduler state. Older runs restore best weights only. After completion, selection advances to the child; choose an older run to branch. Charts remain per-run.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    Picker("Run to Resume", selection: $selectedResumeRun) {
                        Text("None (Start Fresh)").tag(nil as TrainingRun?)
                        ForEach(runs) { run in
                            Text(run.name).tag(run as TrainingRun?)
                        }
                    }
                    .pickerStyle(.menu)
                    .task(id: selectedResumeRun?.id) {
                        guard let run = selectedResumeRun else { return }
                        let id = run.id
                        do {
                            let checkpoint = try await trainingManager.savedCheckpointSummary(for: run)
                            guard !Task.isCancelled, selectedResumeRun?.id == id else { return }
                            resumeCheckpointEpoch = checkpoint.epoch
                            resumeCheckpointLoss = checkpoint.loss
                            resumeCheckpointIsFull = checkpoint.fullTrainingState
                            resumeEffectiveLearningRate = checkpoint.effectiveLearningRate
                            if !overrideResumeLearningRate, let effective = checkpoint.effectiveLearningRate {
                                resumeLearningRate = max(Float.leastNonzeroMagnitude, effective * 0.5)
                            }
                        } catch {
                            guard !Task.isCancelled, selectedResumeRun?.id == id else { return }
                            resumeCheckpointError = error.localizedDescription
                        }
                    }
                    
                    if selectedResumeRun != nil {
                        SavedRunContinuationControls(additionalEpochs: $additionalResumeEpochs,
                            checkpointEpoch: resumeCheckpointEpoch, error: resumeCheckpointError,
                            overrideLearningRate: $overrideResumeLearningRate, learningRate: $resumeLearningRate,
                            savedLearningRate: selectedResumeRun?.config?.learningRate,
                            plateauRelativeThreshold: $trainingManager.config.plateauRelativeThreshold,
                            showsPlateauOptions: selectedResumeRun?.config?.scheduler == .reduceOnPlateau,
                            sourceRunName: selectedResumeRun?.name, checkpointLoss: resumeCheckpointLoss,
                            fullTrainingState: resumeCheckpointIsFull, savedEffectiveLearningRate: resumeEffectiveLearningRate)
                    }
                }
                .padding()
                .background(Color(.secondarySystemGroupedBackground))
                .cornerRadius(12)
            }
        
            datasetPreparationView
            
            // Model Architecture Selection
            VStack(alignment: .leading, spacing: 12) {
                Text("Model Architecture")
                    .font(.headline)
                
                Picker("Model Type", selection: $trainingManager.config.family) {
                    ForEach(TrainingModelFamily.allCases, id: \.self) { family in Text(family.title).tag(family) }
                }
                .onChange(of: trainingManager.config.family) { _, family in
                    if family == .visualSNN {
                        batchSize = min(batchSize, 8)
                        augmentData = false
                        trainingManager.config.enableTemporalAugmentation = false
                        if trainingManager.config.lossFunction == .crossEntropy { trainingManager.config.lossFunction = .contrastive }
                    }
                }
                .pickerStyle(.segmented)
                
                if trainingManager.config.isVisualSNN {
                    Picker("SNN circuit", selection: Binding(get: { trainingManager.config.visualSNNVersion ?? 1 }, set: { trainingManager.config.visualSNNVersion = $0 })) {
                        Text("v1 · Visual motion patch").tag(1)
                        Text("v2 · Visual → central experiment").tag(2)
                    }.pickerStyle(.menu).disabled(trainingManager.hasLiveWorker || selectedResumeRun != nil)
                    if selectedResumeRun != nil {
                        Text("Circuit version is fixed by the saved run. Choose None (Start Fresh) above to start a v2 experiment.")
                            .font(Typo.caption).foregroundStyle(Palette.warning)
                    }
                    Text("v2 starts a fresh model: 1,024 cells, central readout and calibrated threshold 0.5. Existing v1 runs continue with their original graph and threshold 1. More circuitry is an experiment, not a promised accuracy improvement.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    Picker("SNN topology", selection: Binding(get: { trainingManager.config.visualSNNArm ?? "connectome" }, set: { trainingManager.config.visualSNNArm = $0 })) {
                        Text("Visual patch").tag("connectome")
                        Text("Shuffled control").tag("shuffled")
                        Text("Conventional dense LIF").tag("conventional")
                    }.pickerStyle(.menu)
                    Text("Experimental visual motion patch with a static keypoint branch. Use the same saved split and embedding objective for each control. Augmentation is off for matched inputs in this first version. Batch limit: 8. Model tab shows the exact circuit and limitations.")
                        .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                } else if trainingManager.config.family == .transformer {
                    Picker("Preset", selection: $selectedModelSize) {
                        ForEach(ModelSize.allCases, id: \.self) { size in
                            Text(size.rawValue).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: selectedModelSize) { newValue in
                        // Auto-fill custom values when preset changes
                        let config = newValue.config
                        customLayers = config.numLayers
                        customNeurons = config.modelDim
                        // Reset dropout to default if needed, or keep user setting? Keep user setting.
                        
                        // Auto-reduce batch size for massive models to prevent OOM
                        if newValue == .t5_base {
                            batchSize = min(batchSize, 2)
                        } else if newValue == .t5_small || newValue == .large {
                            batchSize = min(batchSize, 4)
                        }
                    }
                    
                    Text(selectedModelSize.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    Divider()
                    
                    // Custom Overrides
                    Group {
                         LabeledContent("Layers") {
                             Stepper("\(customLayers)", value: $customLayers, in: 1...12)
                         }
                         
                         LabeledContent("Neurons (Dim)") {
                             Stepper("\(customNeurons)", value: $customNeurons, step: 32)
                         }
                         
                         VStack(alignment: .leading) {
                             HStack {
                                 Text("Dropout")
                                 Spacer()
                                 Text(String(format: "%.2f", dropout))
                                     .foregroundStyle(.secondary)
                             }
                             Slider(value: $dropout, in: 0.0...0.5, step: 0.05) {
                                 Text("Dropout")
                             }
                         }
                    }
                    .padding(.top, 4)
                    
                } else {
                    Picker("BiLSTM architecture", selection: $bilstmVersion) {
                        Text("Revised v2").tag(2)
                        Text("Legacy v1").tag(1)
                    }.pickerStyle(.segmented)
                    if bilstmVersion == 2 {
                        LabeledContent("Recurrent layers") { Stepper("\(bilstmLayers)", value: $bilstmLayers, in: 1...2).font(Typo.monoCaption) }
                        LabeledContent("Units per direction") { Stepper("\(bilstmWidth)", value: $bilstmWidth, in: 32...256, step: 32).font(Typo.monoCaption) }
                        LabeledContent("Dropout") { Text(String(format: "%.2f", bilstmDropout)).font(Typo.monoCaption) }
                        Slider(value: $bilstmDropout, in: 0...0.5, step: 0.05).accessibilityLabel("BiLSTM dropout")
                        Text("LayerNorm + temporal attention + direct output head. Start a new run; legacy weights cannot be used for v2. Keep the same split and objective for comparison.")
                            .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    } else {
                        Text("Keras-style BiLSTM: two layers, 64 units. Legacy disk resume remains unsupported.")
                            .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                    }
                }
            }
            .padding()
            .background(Color(.secondarySystemGroupedBackground))
            .cornerRadius(12)
            
            // Hyperparameters
            VStack(alignment: .leading, spacing: 12) {
                Text("Hyperparameters")
                    .font(.headline)

                LabeledContent("Batch Size") {
                    Stepper("\(batchSize)", value: $batchSize, in: 2...(trainingManager.config.isVisualSNN ? 8 : 128), step: 2)
                }

                if selectedResumeRun == nil {
                    LabeledContent("Epochs") {
                        Stepper("\(epochs)", value: $epochs, in: 1...200)
                    }
                }

                LabeledContent("Learning Rate") {
                    Picker("", selection: $learningRate) {
                        Text("1e-3").tag(Float(1e-3))
                        Text("5e-4").tag(Float(5e-4))
                        Text("1e-4").tag(Float(1e-4))
                        Text("5e-5").tag(Float(5e-5))
                        Text("1e-5").tag(Float(1e-5))
                        Text("5e-6").tag(Float(5e-6))
                        Text("1e-6").tag(Float(1e-6))
                    }
                    .pickerStyle(.menu)
                }
                
                Group {
                    LabeledContent("Early Stop Patience") {
                        Stepper("\(patience) epochs", value: $patience, in: 5...50)
                    }
                    
                    LabeledContent("LR Reduce Patience") {
                        Stepper("\(patienceLR) epochs", value: $patienceLR, in: 2...20)
                    }
                }
                
                Toggle("Augment Data", isOn: $augmentData).disabled(trainingManager.config.isVisualSNN)
            }
            .padding()
            .background(Color(.secondarySystemGroupedBackground))
            .cornerRadius(12)
            
            // Phase 9: Advanced Training Config
            VStack(alignment: .leading, spacing: 12) {
                Text("Advanced Training")
                    .font(.headline)
                
                Picker("Loss Function", selection: $trainingManager.config.lossFunction) {
                    ForEach(TrainingConfig.LossType.allCases.filter { !trainingManager.config.isVisualSNN || $0 != .crossEntropy }, id: \.self) { type in
                        Text(type.rawValue).tag(type)
                    }
                }
                
                Picker("LR Scheduler", selection: $trainingManager.config.scheduler) {
                    ForEach(TrainingConfig.SchedulerType.allCases, id: \.self) { type in
                        Text(type.rawValue).tag(type)
                    }
                }
                if selectedResumeRun == nil, trainingManager.config.scheduler == .reduceOnPlateau {
                    PlateauThresholdControl(value: $trainingManager.config.plateauRelativeThreshold)
                }
                
                if trainingManager.config.scheduler == .cosineDecay {
                    LabeledContent("Warmup Epochs") {
                        Stepper("\(trainingManager.config.warmupEpochs)", value: $trainingManager.config.warmupEpochs, in: 0...5)
                    }
                }
                
                if trainingManager.config.lossFunction == .contrastive {
                    LabeledContent("Contrastive Temp") {
                        TextField("0.07", value: $trainingManager.config.contrastiveTemperature, format: .number)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }
                }
                
                Toggle("Temporal Augmentation (Sliding Window)", isOn: $trainingManager.config.enableTemporalAugmentation)
                    .disabled(!augmentData) // Only active if geometric augmentation is also on? Or separate? 
                    // Pipeline logic requires augment=true AND temporalAugmented=true. So disable if augmentData is off.
            }
            .padding()
            .background(Color(.secondarySystemGroupedBackground))
            .cornerRadius(12)
        }
        .padding(.horizontal)
        .disabled(trainingManager.hasLiveWorker || trainingManager.isPreparingCheckpoint)
    }
    
    // MARK: - Testing View
    
    @State private var selectedTestRun: TrainingRun?

    private var testingView: some View {
        VStack(spacing: 12) {
            // Run Selector
            if !runs.isEmpty {
                HStack {
                    Text("Session:")
                        .foregroundStyle(.secondary)
                    Picker("Run", selection: $selectedTestRun) {
                        Text("Current / Auto").tag(nil as TrainingRun?)
                        ForEach(runs) { run in
                            Text(run.name).tag(run as TrainingRun?)
                        }
                    }
                    .pickerStyle(.menu)
                }
                .padding(.horizontal)
            }

            // Directory
            Group {
                if trainingManager.hasLiveWorker || trainingManager.isPreparingCheckpoint {
                    ContentUnavailableView("Stop training to test a checkpoint", systemImage: "pause.circle",
                        description: Text("Checkpoint testing loads a separate model. Finish the current training session first."))
                } else {
                    ModelTestingView(engine: InferenceEngine(), modelsDirectory: resolveTestingDirectory(), datasetName: targetDataset?.name)
                }
            }
                .id("\(resolveTestingDirectory()?.absoluteString ?? "none")|\(targetDataset?.name ?? "all")")
                .frame(height: 500)
                .cornerRadius(12)
                .padding(.horizontal)
                .shadow(color: .black.opacity(0.1), radius: 5)
        }
    }
    
    // Helper to resolve directory safely outside of ViewBuilder
    private func resolveTestingDirectory() -> URL? {
        if let userSelected = selectedTestRun {
            return trainingManager.getRunCheckpointDirectory(runName: userSelected.name)
        }
        return trainingManager.currentRunCheckpointDirectory ?? trainingManager.latestRunCheckpointDirectory
    }
    
    private var datasetPreparationView: some View {
        let percentages = StratifiedSplitPolicy.defaultPercentages
        return VStack(alignment: .leading, spacing: Spacing.md) {
            Text("Dataset Preparation").font(Typo.headline)

            if let datasetName = targetDataset?.name {
                Text("\(percentages.train)% train · \(percentages.validation)% validation · \(percentages.test)% test")
                    .font(Typo.monoCaption)
                Text("Each sign gets a test clip when at least two clips are available. Actual percentages depend on the number of clips per sign.")
                    .font(Typo.caption)
                    .foregroundStyle(.secondary)
                Button {
                    showingSplitConfirmation = true
                } label: {
                    SwiftUI.Label("Apply Stratified Split", systemImage: "shuffle")
                        .font(Typo.controlStrong)
                        .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget)
                }
                .buttonStyle(.bordered)
                .alert("Apply New Split to \(datasetName)?", isPresented: $showingSplitConfirmation, presenting: datasetName) { name in
                    Button("Apply Split", role: .destructive) { performStratifiedSplit(datasetName: name) }
                    Button("Cancel", role: .cancel) { }
                } message: { _ in
                    Text("This replaces this dataset’s saved assignments and clears assignments for clips without a single word label. Start fresh runs with the new split. Evaluate earlier checkpoints on their original split.")
                }

                if let summary = splitSummary, summary.datasetName == datasetName {
                    Text("\(summary.train) train · \(summary.validation) validation · \(summary.test) test")
                        .font(Typo.monoCaption)
                    if summary.skipped > 0 {
                        Text("\(summary.skipped) clips skipped because they lack a single word label.")
                            .font(Typo.monoCaption)
                    }
                    if summary.signsWithoutTest > 0 {
                        Text("\(summary.signsWithoutTest) signs have no test example.")
                            .font(Typo.monoCaption)
                    }
                    if summary.validation == 0 {
                        Text("This dataset has too few clips per sign for a validation split.")
                            .font(Typo.caption)
                    }
                }
            } else {
                Text("Select a dataset to apply a stratified split.")
                    .font(Typo.caption)
                    .foregroundStyle(.secondary)
            }

            Text("Fallback validation · \(Int(fallbackValidationSplit * 100))%")
                .font(Typo.monoCaption)
                .foregroundStyle(.secondary)
            Slider(value: $fallbackValidationSplit, in: 0.1...0.5, step: 0.05) {
                Text("Validation when no saved split is available")
            }

            Button(action: regenerateAllEmbeddings) {
                HStack {
                    Image(systemName: "waveform.path.ecg.rectangle")
                    Text("Regenerate Embeddings")
                }
                .font(.subheadline.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, Spacing.sm)
            }
            .buttonStyle(.bordered)
            .tint(.orange)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(Radius.card)
    }

    private func performStratifiedSplit(datasetName: String) {
        guard targetDataset?.name == datasetName,
              !trainingManager.hasLiveWorker, !trainingManager.isPreparingCheckpoint else { return }
        do {
            splitSummary = try StratifiedDatasetSplitter.performSplit(
                context: modelContext,
                datasetName: datasetName
            )
        } catch {
            errorMessage = "Split failed: \(error.localizedDescription)"
            showingError = true
        }
    }
    
    private func regenerateAllEmbeddings() {
        do {
            // Fetch all labels
            let descriptor = FetchDescriptor<Label>()
            let allLabels = try modelContext.fetch(descriptor)
            
            var regenerated = 0
            for label in allLabels {
                if label.embedding == nil {
                    label.generateEmbedding()
                    regenerated += 1
                }
            }
            
            try modelContext.save()
            
            errorMessage = "✅ Regenerated embeddings for \(regenerated) labels (Total: \(allLabels.count))"
            showingError = true
        } catch {
            errorMessage = "Embedding regeneration failed: \(error.localizedDescription)"
            showingError = true
        }
    }

    // MARK: - Controls

    @State private var showResumeAlert = false

    private var controlsView: some View {
        VStack(spacing: 12) {
            if trainingManager.state == .idle || trainingManager.state == .completed || trainingManager.state == .failed {
                // Check for resumable session
                if selectedResumeRun == nil, let summary = trainingManager.getResumableSummary() {
                    // Show resume previous session option
                    VStack(spacing: 8) {
                        HStack {
                            Image(systemName: "arrow.counterclockwise.circle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Interrupted Session Found")
                                    .font(.subheadline.bold())
                                Text("\(summary.datasetName) - \(summary.progress)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding()
                        .background(Color.orange.opacity(0.1))
                        .cornerRadius(12)

                        HStack(spacing: 12) {
                            Button(action: chooseSavedRun) {
                                HStack {
                                    Image(systemName: "play.circle.fill")
                                    Text("Choose Saved Run")
                                }
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)

                            Button(action: { showResumeAlert = true }) {
                                HStack {
                                    Image(systemName: "plus.circle")
                                    Text("New Session")
                                }
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .alert("Start New Session?", isPresented: $showResumeAlert) {
                        Button("Cancel", role: .cancel) { }
                        Button("Discard & Start New", role: .destructive) {
                            trainingManager.clearPersistedState()
                            startTraining()
                        }
                    } message: {
                        Text("This will discard the previous interrupted session. Are you sure?")
                    }
                } else if let runToResume = selectedResumeRun {
                    Button(action: {
                        let budget = additionalResumeEpochs
                        let rate = overrideResumeLearningRate ? resumeLearningRate : nil
                        let threshold = runToResume.config?.scheduler == .reduceOnPlateau ? trainingManager.config.plateauRelativeThreshold : nil
                        Task {
                            do {
                                try await trainingManager.resumeFromRun(runToResume,
                                    modelContext: modelContext, targetDatasetName: targetDataset?.name,
                                    additionalEpochs: budget, learningRateOverride: rate,
                                    plateauRelativeThresholdOverride: threshold)
                            } catch is CancellationError {
                                // Stop cancelled checkpoint preparation.
                            } catch {
                                errorMessage = "Failed to resume: \(error.localizedDescription)"
                                showingError = true
                            }
                        }
                    }) {
                        SwiftUI.Label("Continue for up to \(additionalResumeEpochs) more epochs", systemImage: "arrow.uturn.forward.circle.fill")
                            .font(Typo.controlStrongLarge)
                            .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget)
                            .padding(Spacing.md)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Palette.accent)
                    .disabled(resumeCheckpointEpoch == nil || resumeCheckpointError != nil)
                } else {
                    // No resumable session - show regular start button
                    Button(action: startTraining) {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("Start Training Session")
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                }
            } else {
                HStack(spacing: 12) {
                    if trainingManager.state == .paused {
                        if trainingManager.isThermallyPaused && !trainingManager.isManuallyPaused {
                            Button(action: trainingManager.pauseTraining) {
                                SwiftUI.Label("Keep paused", systemImage: "pause.fill")
                                    .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget)
                                    .padding(Spacing.md)
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button(action: resumeTraining) {
                                SwiftUI.Label(trainingManager.isThermallyPaused ? "Resume when cool" : "Resume", systemImage: "play.fill")
                                    .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget)
                                    .padding(Spacing.md)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Palette.accent)
                        }
                    } else if trainingManager.state == .training {
                        Button(action: trainingManager.pauseTraining) {
                            SwiftUI.Label("Pause", systemImage: "pause.fill")
                                .frame(maxWidth: .infinity)
                                .padding()
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(role: .destructive, action: trainingManager.stopTraining) {
                        SwiftUI.Label("Stop", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(.horizontal)
    }

    private func chooseSavedRun() {
        selectedTab = .config
    }
    
    // MARK: - History & Logs (Simplified for brevity)
    private var historyView: some View {
         VStack {
             if runs.isEmpty {
                 ContentUnavailableView("No History", systemImage: "clock")
             } else {
                 HStack {
                     Spacer()
                     Button(role: .destructive) {
                         showingDeleteConfirmation = true
                     } label: {
                         SwiftUI.Label("Clear All History", systemImage: "trash")
                     }
                     .padding(.horizontal)
                 }
                 
                 LazyVStack(spacing: 10) {
                     ForEach(runs) { run in
                         NavigationLink(destination: RunDetailView(run: run)) {
                             TrainingRunRow(run: run)
                         }
                         .buttonStyle(.plain) // Keep row styling
                     }
                 }
                 .padding()
             }
         }
         .alert("Clear All History?", isPresented: $showingDeleteConfirmation) {
             Button("Cancel", role: .cancel) {}
             Button("Delete All", role: .destructive) {
                 trainingManager.deleteAllRuns(modelContext: modelContext)
             }
         } message: {
             Text("This will permanently delete all training records and checkpoint files.")
         }
    }
    
    private var logsView: some View {
        ScrollView {
            LazyVStack(alignment: .leading) {
                ForEach(Array(trainingManager.logs.enumerated()), id: \.offset) { _, log in
                    Text(log).font(.caption.monospaced())
                }
            }
            .padding()
        }
        .frame(height: 300)
        .background(Color.black.opacity(0.05))
        .cornerRadius(8)
        .padding()
    }

    // MARK: - Actions

    private func startTraining() {
        guard !trainingManager.hasLiveWorker, !trainingManager.isPreparingCheckpoint else { return }
        // FIX: Respect existing useLegacyModel selection from UI Picker
        let useLegacy = trainingManager.config.useLegacyModel
        
        // Derive config from selection
        let modelConfig = selectedModelSize.config
        
        trainingManager.config = TrainingConfig(
            batchSize: batchSize,
            learningRate: learningRate,
            epochs: epochs,
            validationInterval: 0,
            device: "gpu",
            useLegacyModel: useLegacy,
            augmentData: augmentData,
            validationSplitRatio: fallbackValidationSplit,

            patience: patience,
            patienceLR: patienceLR,
            numLayers: useLegacy ? (bilstmVersion == 1 ? 2 : bilstmLayers) : customLayers,
            hiddenDim: useLegacy ? (bilstmVersion == 1 ? 64 : bilstmWidth) : customNeurons,
            numHeads: useLegacy ? nil : modelConfig.numHeads,
            dropout: useLegacy ? (bilstmVersion == 1 ? 0.2 : bilstmDropout) : dropout,
            lossFunction: trainingManager.config.lossFunction,
            contrastiveTemperature: trainingManager.config.contrastiveTemperature,
            enableTemporalAugmentation: trainingManager.config.enableTemporalAugmentation,
            scheduler: trainingManager.config.scheduler,
            bilstmVersion: bilstmVersion,
            modelFamily: trainingManager.config.modelFamily,
            visualSNNArm: trainingManager.config.visualSNNArm,
            visualSNNVersion: trainingManager.config.visualSNNVersion,
            plateauRelativeThreshold: trainingManager.config.plateauRelativeThreshold
        )
        
        // FIX: Must call prepare() to reinitialize model with new config
        Task {
            await trainingManager.prepare()
            
            // Pass dummy URL, manager handles fetching via ModelContext
            let dummyPath = URL(fileURLWithPath: NSTemporaryDirectory())
            trainingManager.startTraining(
                datasetPath: dummyPath, 
                modelContext: modelContext,
                targetDatasetName: targetDataset?.name
            )
        }
    }

    private func resumeTraining() {
        trainingManager.resumeTraining()
    }
}

// MARK: - Helper Views

struct MetricCard: View {
    let title: String
    let value: String
    let icon: String
    var color: Color = .blue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SwiftUI.Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(value)
                .font(Typo.monoMetric)
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(12)
        .shadow(color: .black.opacity(0.05), radius: 2, y: 2)
    }
}

struct StatusIndicator: View {
    let status: TrainingState
    var color: Color {
        switch status {
        case .training: return .green
        case .failed: return .red
        case .paused: return .orange
        default: return .gray
        }
    }
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
    }
}

struct TrainingRunRow: View {
    let run: TrainingRun
    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(run.name).font(.headline)
                Text(run.timestamp.formatted()).font(.caption)
            }
            Spacer()
            // Improved status badge
            TrainingRunStatusBadge(status: run.status)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(8)
    }
}

struct TrainingRunStatusBadge: View {
    let status: String
    
    var color: Color {
        switch status.lowercased() {
        case "completed": return .green
        case "failed": return .red
        case "stopped": return .gray
        case "running": return .blue
        case "paused": return .orange
        default: return .secondary
        }
    }
    
    var body: some View {
        Text(status)
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}


/// One explicit budget for disk continuation; independent of fresh-run Epochs.
struct SavedRunContinuationControls: View {
    @Binding var additionalEpochs: Int
    let checkpointEpoch: Int?
    var error: String?
    @Binding var overrideLearningRate: Bool
    @Binding var learningRate: Float
    var savedLearningRate: Float?
    @Binding var plateauRelativeThreshold: Float
    var showsPlateauOptions: Bool
    var sourceRunName: String?
    var checkpointLoss: Float?
    var fullTrainingState: Bool
    var savedEffectiveLearningRate: Float?

    init(additionalEpochs: Binding<Int>, checkpointEpoch: Int?, error: String? = nil,
         overrideLearningRate: Binding<Bool> = .constant(false), learningRate: Binding<Float> = .constant(5e-5),
         savedLearningRate: Float? = nil, plateauRelativeThreshold: Binding<Float> = .constant(0.01), showsPlateauOptions: Bool = true,
         sourceRunName: String? = nil, checkpointLoss: Float? = nil,
         fullTrainingState: Bool = false, savedEffectiveLearningRate: Float? = nil) {
        _additionalEpochs = additionalEpochs; self.checkpointEpoch = checkpointEpoch; self.error = error
        _overrideLearningRate = overrideLearningRate; _learningRate = learningRate; self.savedLearningRate = savedLearningRate
        _plateauRelativeThreshold = plateauRelativeThreshold; self.showsPlateauOptions = showsPlateauOptions
        self.sourceRunName = sourceRunName; self.checkpointLoss = checkpointLoss
        self.fullTrainingState = fullTrainingState; self.savedEffectiveLearningRate = savedEffectiveLearningRate
    }

    private var rateChoices: [Float] {
        let presets: [Float] = [1e-3, 5e-4, 3e-4, 1e-4, 5e-5, 3e-5, 1e-5, 5e-6, 1e-6]
        return Array(Set(presets + [learningRate] + [savedLearningRate].compactMap { $0 })
            .filter { $0.isFinite && $0 > 0 }).sorted(by: >)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            HStack(spacing: Spacing.sm) {
                Text("Additional epochs").font(Typo.body)
                Spacer(minLength: Spacing.xs)
                budgetButton("minus", label: "Decrease additional epochs", disabled: additionalEpochs <= TrainingContinuationBudget.additionalEpochRange.lowerBound) { adjust(-1) }
                Text(additionalEpochs.formatted()).font(Typo.monoMetric)
                budgetButton("plus", label: "Increase additional epochs", disabled: additionalEpochs >= TrainingContinuationBudget.additionalEpochRange.upperBound) { adjust(1) }
            }
            .frame(minHeight: Metrics.touchTarget)
            .accessibilityIdentifier("continuation.additionalEpochs")
            if let sourceRunName {
                Text("Source run: \(sourceRunName)").font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error).font(Typo.caption).foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let checkpointEpoch,
                      let budget = try? TrainingContinuationBudget(checkpointEpoch: checkpointEpoch, additionalEpochs: additionalEpochs) {
                Text("\(fullTrainingState ? "Latest complete epoch" : "Saved best checkpoint: epoch") \(checkpointEpoch)")
                    .font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
                Text("Saved validation loss: \(checkpointLoss.map { String(format: "%.4f", $0) } ?? "unavailable")")
                    .font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
                Text("Will train epochs \(budget.firstEpoch)–\(budget.lastEpoch)")
                    .font(Typo.monoMetric).fixedSize(horizontal: false, vertical: true)
                Text(fullTrainingState ? "Restores this epoch's weights, Adam moments and scheduler counters. Partial epochs are not saved. Early stopping still applies." : "Weights-only checkpoint: optimizer and scheduler restart because their old state was never saved. Best weights can precede the final epoch. New completed epochs will save full state.")
                    .font(Typo.caption).foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else { ProgressView("Reading saved checkpoint…").font(Typo.caption) }
            Text("Saved configured LR: \(savedLearningRate.map { String(format: "%.2e", $0) } ?? "unavailable")")
                .font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
            if let savedEffectiveLearningRate {
                Text("Saved effective LR: \(String(format: "%.2e", savedEffectiveLearningRate))")
                    .font(Typo.monoCaption).fixedSize(horizontal: false, vertical: true)
            }
            Button { overrideLearningRate.toggle() } label: {
                SwiftUI.Label("Override learning rate", systemImage: overrideLearningRate ? "checkmark.square.fill" : "square")
                    .font(Typo.control).frame(maxWidth: .infinity, minHeight: Metrics.touchTarget, alignment: .leading)
            }.buttonStyle(.plain).foregroundStyle(Palette.accent)
                .accessibilityValue(overrideLearningRate ? "On" : "Off")
                .accessibilityIdentifier("continuation.overrideLearningRate")
            if overrideLearningRate {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Metrics.architectureTileMinWidth))], spacing: Spacing.sm) {
                    ForEach(rateChoices, id: \.self) { rate in
                        Button { learningRate = rate } label: {
                            Text(String(format: "%.2e", rate)).font(Typo.monoCaption)
                                .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget)
                                .background(learningRate == rate ? Palette.accentFill : Palette.control, in: RoundedRectangle(cornerRadius: Radius.control))
                                .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(learningRate == rate ? Palette.accent : Palette.border, lineWidth: Metrics.borderWidth))
                        }.buttonStyle(.plain)
                            .accessibilityLabel("Learning rate \(String(format: "%.2e", rate))")
                            .accessibilityAddTraits(learningRate == rate ? .isSelected : [])
                    }
                }
            }
            Text("New run LR: \((overrideLearningRate ? learningRate : (savedEffectiveLearningRate ?? savedLearningRate)).map { String(format: "%.2e", $0) } ?? "unavailable")")
                .font(Typo.monoMetric).fixedSize(horizontal: false, vertical: true)
            if showsPlateauOptions { PlateauThresholdControl(value: $plateauRelativeThreshold) }
            Text("Model/data settings and source files stay unchanged. When full state is available, LR overrides keep Adam moments but reset plateau patience/cooldown or start a new cosine segment without warmup. Threshold changes also reset plateau patience. Without overrides, cosine keeps its original horizon and stays at its floor beyond it. Full-state checkpoints also restore early-stopping counters; charts start in a new child. Other settings below apply only to a fresh run.")
                .font(Typo.caption).foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Palette.textPrimary)
    }

    private func adjust(_ delta: Int) {
        let bounds = TrainingContinuationBudget.additionalEpochRange
        let current = min(bounds.upperBound, max(bounds.lowerBound, additionalEpochs))
        additionalEpochs = min(bounds.upperBound, max(bounds.lowerBound, current + delta))
    }

    private func budgetButton(_ symbol: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(Typo.controlStrong)
                .frame(width: Metrics.touchTarget, height: Metrics.touchTarget)
                .background(Palette.control, in: RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain).disabled(disabled)
        .opacity(disabled ? Opacity.disabled : 1)
        .accessibilityLabel(label)
    }
}


struct PlateauThresholdControl: View {
    @Binding var value: Float
    private let choices: [Float] = [0, 0.005, 0.01, 0.02, 0.05]
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text("Plateau: significant improvement").font(Typo.headline).fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Metrics.touchTarget))], spacing: Spacing.sm) {
                ForEach(Array(Set(choices + [value])).filter { $0.isFinite && (0...1).contains($0) }.sorted(), id: \.self) { threshold in
                    Button { value = threshold } label: {
                        Text(String(format: "%.2g%%", threshold * 100)).font(Typo.monoCaption)
                            .frame(maxWidth: .infinity, minHeight: Metrics.touchTarget)
                            .background(value == threshold ? Palette.accentFill : Palette.control, in: RoundedRectangle(cornerRadius: Radius.control))
                            .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(value == threshold ? Palette.accent : Palette.border, lineWidth: Metrics.borderWidth))
                    }.buttonStyle(.plain)
                        .accessibilityLabel("Relative plateau threshold \(String(format: "%.2g percent", threshold * 100))")
                        .accessibilityAddTraits(value == threshold ? .isSelected : [])
                }
            }
            Text("Required improvement > max(0.0001, |best| × \(String(format: "%.2g%%", value * 100)))")
                .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            Text("Small gains accumulate against the retained best. The run's configured patience still applies.")
                .font(Typo.caption).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            Text("Reduction: LR × 0.1 · floor 1e-6")
                .font(Typo.monoCaption).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
        }.foregroundStyle(Palette.textPrimary)
    }
}
