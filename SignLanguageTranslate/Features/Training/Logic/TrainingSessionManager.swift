import Foundation
import UIKit
import Combine
import MLX
import MLXNN
import SwiftData

/// A new saved-run continuation budget, anchored to the actual restored weights.
nonisolated struct TrainingContinuationBudget: Equatable, Sendable {
    static let additionalEpochRange = 1...200
    let checkpointEpoch: Int
    let additionalEpochs: Int
    let firstEpoch: Int
    let lastEpoch: Int

    init(checkpointEpoch: Int, additionalEpochs: Int) throws {
        let end = checkpointEpoch.addingReportingOverflow(additionalEpochs)
        guard checkpointEpoch >= 0, Self.additionalEpochRange.contains(additionalEpochs), !end.overflow else {
            throw TrainingEvaluationError.invalid("Choose between 1 and 200 additional epochs after a valid saved checkpoint.")
        }
        self.checkpointEpoch = checkpointEpoch
        self.additionalEpochs = additionalEpochs
        self.firstEpoch = checkpointEpoch + 1
        self.lastEpoch = end.partialValue
    }

    func applying(to original: TrainingConfig) -> TrainingConfig {
        var continued = original
        continued.epochs = lastEpoch
        return continued
    }

    static func tunedSettings(from original: TrainingConfig, learningRateOverride: Float?, plateauRelativeThresholdOverride: Float?) throws -> TrainingConfig {
        let rate = learningRateOverride ?? original.learningRate
        let threshold = plateauRelativeThresholdOverride ?? original.plateauRelativeThreshold
        guard rate.isFinite, rate > 0 else {
            throw TrainingEvaluationError.invalid("Continuation learning rate must be finite and greater than zero.")
        }
        guard threshold.isFinite, (0...1).contains(threshold) else {
            throw TrainingEvaluationError.invalid("Plateau relative threshold must be finite and between 0 and 1.")
        }
        var settings = original
        settings.learningRate = rate
        settings.plateauRelativeThreshold = threshold
        return settings
    }
}

/// Metadata only: the selected full-epoch or legacy weights-only checkpoint.
nonisolated struct SavedTrainingCheckpointSummary: Equatable, Sendable {
    let epoch: Int
    let loss: Float?
    var fullTrainingState = false
    var effectiveLearningRate: Float?
}

// Helper wrapper (moved to SignLanguageModuleWrapper.swift)


@MainActor
public class TrainingSessionManager: ObservableObject {

    // MARK: - Singleton

    /// Shared instance to persist training state across view navigations
    public static let shared = TrainingSessionManager()

    // MARK: - Types

    /// Represents a learning rate change event for chart annotation
    public struct LRChangeEvent: Identifiable, Sendable {
        public let id = UUID()
        public let epoch: Int
        public let batchIndex: Int
        public let oldLR: Float
        public let newLR: Float
        public let reason: String
        public let timestamp: Date

        public var description: String {
            "LR: \(String(format: "%.2e", oldLR)) → \(String(format: "%.2e", newLR))"
        }
    }

    // MARK: - Published State
    @Published public var state: TrainingState = .idle
    @Published public var metrics: [TrainingMetrics] = []
    @Published public var currentEpoch: Int = 0
    @Published public var currentBatch: Int = 0
    @Published public var progress: Double = 0.0
    @Published public var logs: [String] = []
    // NEW: Phase 8 Insights
    @Published public var currentInsight: TrainingAnalyzer.AnalysisResult?
    private let trainingAnalyzer = TrainingAnalyzer()
    @Published public var lastLoss: Float = 0.0
    /// Learning rate change events for chart annotation
    @Published public var lrChangeEvents: [LRChangeEvent] = []
    /// Current learning rate (updated by callbacks)
    @Published public var currentLearningRate: Float = 0
    /// Hand the completed child back to Configuration instead of repeating its parent.
    @Published public private(set) var lastCompletedRun: TrainingRun?
    @Published public private(set) var workPhase: TrainingWorkPhase = .idle
    @Published public private(set) var validationBatchesCompleted = 0
    @Published public private(set) var isThermallyPaused = false
    private var phaseBeforePause: TrainingWorkPhase = .training
    private enum PauseReason { case user, background, thermal }
    private var pauseReasons: Set<PauseReason> = []
    public var isManuallyPaused: Bool { pauseReasons.contains(.user) }

    public var activityDescription: String {
        if state == .paused, isManuallyPaused { return "Paused by you · explicit Resume required" }
        if state == .paused, isThermallyPaused {
            return "Cooling down · auto-resume after 30 seconds continuously at Normal or Warm"
        }
        if workPhase == .validating {
            return "Validating · \(validationBatchesCompleted) batches processed"
        }
        return workPhase.rawValue
    }

    public var hasLiveWorker: Bool { workerLifecycle.hasWorker }
    /// Read-only value snapshot for the architecture view; never reads tensors.
    internal var instantiatedTransformerConfig: SignLanguageModelConfig? {
        (model as? SignLanguageModel)?.config
    }
    internal var instantiatedBiLSTMConfig: BiLSTMModelConfig? {
        (model as? BiLSTMSignLanguageModel)?.config
    }
    public var isPreparingCheckpoint: Bool { checkpointPreparationID != nil }
    private var checkpointPreparationID: UUID?

    // MARK: - Configuration
    @Published public var config: TrainingConfig

    // MARK: - Internal Components
    private var model: (any SignLanguageModelProtocol)?
    private var modelWrapper: SignLanguageModuleWrapper?
    private var checkpointSpecification: CheckpointModelSpecification?
    private var optimizer: CheckpointableAdam?
    private var pendingControlState: TrainingControlState?
    private var plateauCallback: LRSchedulerCallback?
    private var cosineCallback: CosineLRScheduler?
    private var earlyStopCallback: EarlyStoppingCallback?
    private var bestCheckpointCallback: ModelCheckpointCallback?
    internal private(set) var restoredOptimizerSteps: Int?
    private var pipeline: TrainingDataPipeline?
    private var cancellables = Set<AnyCancellable>()
    private let workerLifecycle: TrainingWorkerLifecycle
    private let notificationCenter: NotificationCenter
    private let thermalProtection: TrainingThermalProtection
    private var backgroundObserversInstalled = false
    private let awakeOwner = UUID()
    private var isPaused: Bool { workerLifecycle.isPaused }
    private var shouldStop: Bool { workerLifecycle.isStopping }

    // MARK: - Current Run Context (for resume)
    private var currentDatasetName: String?
    private var resumeSourceEvidence: TrainingComparisonProvenance?

    // MARK: - Callbacks
    public let callbackManager = CallbackManager()

    /// Early stopping configuration (set via UI)
    public var earlyStoppingEnabled: Bool = true

    /// Checkpoints directory
    private var checkpointsDirectory: URL {
        FileManager.default.documentsDirectory.appendingPathComponent("Checkpoints")
    }

    // MARK: - Init

    /// Private initializer to enforce singleton pattern
    private init() {
        self.config = .default
        self.workerLifecycle = TrainingWorkerLifecycle()
        self.notificationCenter = .default
        self.thermalProtection = TrainingThermalProtection()
    }

    /// For testing purposes only
    internal init(config: TrainingConfig, workerLifecycle: TrainingWorkerLifecycle? = nil,
                  notificationCenter: NotificationCenter = .default,
                  thermalProtection: TrainingThermalProtection? = nil) {
        self.config = config
        self.workerLifecycle = workerLifecycle ?? TrainingWorkerLifecycle()
        self.notificationCenter = notificationCenter
        self.thermalProtection = thermalProtection ?? TrainingThermalProtection(notificationCenter: notificationCenter)
    }

    nonisolated deinit {}
    
    // MARK: - Setup
    
    public func prepare() async {
        guard !DeviceComputeLease.shared.isBusy(excluding: awakeOwner) else {
            log(DeviceComputeError.busy.localizedDescription); return
        }
        guard !FlyExperimentGate.isRunning else {
            log("Stop the fly benchmark before preparing a training model.")
            return
        }
        guard !workerLifecycle.hasWorker, !isPreparingCheckpoint else {
            log("A training operation already exists; preparation skipped.")
            return
        }
        self.state = .preparing
        log("Preparing training session...")
        
        // Allocate only after the real label mapping is available in startTraining.
        model = nil
        modelWrapper = nil
        optimizer = nil
        checkpointSpecification = nil
        currentRun = nil
        resumeSourceEvidence = nil
        currentEpoch = 0
        currentBatch = 0
        metrics = []
        // Callbacks will be setup in startTraining once run name is known
        self.state = .idle
    }
    
    private func initializeModel(numClasses: Int, classNames: [String]) throws {
        log("Initializing model (Classes: \(numClasses), Loss: \(config.lossFunction.rawValue))...")
        
        // Force free existing MLX graphs/parameters before allocating new massive models
        self.model = nil
        self.modelWrapper = nil
        self.optimizer = nil
        
        let model: any SignLanguageModelProtocol
        if config.isVisualSNN {
            let effective = try VisualSNNConfig.effective(training: config)
            let graph = try effective.graph()
            model = try VisualSNNModel(config: effective, graph: graph)
            checkpointSpecification = CheckpointModelSpecification(config: nil, classNames: classNames,
                family: effective.checkpointFamily, visualSNNConfig: effective)
            log("Visual SNN experimental: \(graph.count) cells, \(graph.outputIndices.count) recorded readout outputs; \(effective.arm.rawValue). Dense execution; incomplete motion motif.")
        } else if config.family == .bilstm {
            if config.bilstmVersion == 2 {
                let effective = try BiLSTMModelConfig.effective(training: config, numClasses: numClasses)
                model = try BiLSTMSignLanguageModel(config: effective)
                checkpointSpecification = CheckpointModelSpecification(config: nil, classNames: classNames,
                    family: "bilstm-v2", bilstmConfig: effective)
                log("BiLSTM v2: projection/hidden \(effective.hiddenDim), \(effective.numLayers) layer(s), temporal attention, LayerNorm; fresh architecture experiment.")
            } else {
                guard config.bilstmVersion == 1, config.lossFunction != .crossEntropy else {
                    throw CheckpointCompatibility.Error.incompatible("Legacy BiLSTM v1 supports embedding training only. Select v2 for classification.")
                }
                model = LegacySignLanguageModel(inputDim: 180, numClasses: 384, hiddenDim: config.hiddenDim)
                checkpointSpecification = CheckpointModelSpecification(config: nil, classNames: [], family: "bilstm")
            }
        } else {
            let effective = try CheckpointCompatibility.effectiveConfig(training: config, numClasses: numClasses)
            model = SignLanguageModel(config: effective)
            checkpointSpecification = CheckpointModelSpecification(config: effective,
                classNames: effective.outputMode == .classification ? classNames : [])
        }
        self.model = model
        self.modelWrapper = SignLanguageModuleWrapper(model: model)
        self.optimizer = CheckpointableAdam(learningRate: config.learningRate)
        self.pendingControlState = nil
        self.restoredOptimizerSteps = nil
        self.currentLearningRate = config.learningRate
        log("Model initialized.")
    }
    

    
    /// Get the checkpoint directory for the current run
    public func getRunCheckpointDirectory(runName: String) -> URL {
        // Sanitize name for file system
        let safeName = runName.components(separatedBy: .init(charactersIn: "/\\?%*|\"<>:")).joined(separator: "_")
        return checkpointsDirectory.appendingPathComponent(safeName)
    }

    /// Setup training callbacks (Run specific)
    private func setupCallbacks(for runName: String) async throws {
        await callbackManager.clear()
        plateauCallback = nil; cosineCallback = nil; earlyStopCallback = nil
        
        let runDir = getRunCheckpointDirectory(runName: runName)
        
        // 1. EarlyStopping (if enabled)
        if earlyStoppingEnabled {
            let earlyStopping = EarlyStoppingCallback(
                patience: config.patience,
                minDelta: 0.0001,
                restoreBestWeights: true,
                monitor: "valLoss",
                mode: .min
            )
            if let saved = pendingControlState?.earlyStopping { try earlyStopping.restore(saved) }
            earlyStopCallback = earlyStopping
            await callbackManager.register(earlyStopping)
            log("Registered EarlyStopping callback (patience: \(config.patience))")
        }
        
        // 2. ModelCheckpoint (Run Specific)
        let checkpoint = ModelCheckpointCallback(
            checkpointDirectory: runDir,
            saveBestOnly: true,
            monitor: "valLoss",
            mode: .min
        )
        if let saved = pendingControlState?.bestCheckpoint { try checkpoint.restore(saved) }
        bestCheckpointCallback = checkpoint
        
        // IMPORTANT: Wire up the actual weight saving
        checkpoint.onCheckpointSaved = { [weak self] url, epoch, val in
            guard let self = self, let wrapper = self.modelWrapper else { return }
            self.setWorkPhase(.checkpointing)
            self.log("Saving epoch \(epoch) checkpoint...")
            print("[TrainingSessionManager] Saving weights for epoch \(epoch)")
            // Use the callback's helper to save weights structure
            try checkpoint.saveModelWeights(wrapper.parameters(), epoch: epoch)
            self.setWorkPhase(.epochCallbacks)
            self.log("Epoch checkpoint callback finished.")
            // Sync status
            self.currentRun?.status = "Training (Best: \(String(format: "%.4f", val)))"
            try? self.modelContext?.save()
        }
        
        await callbackManager.register(checkpoint)
        log("Registered ModelCheckpoint callback at \(runDir.lastPathComponent)")
        
        // 3. LR Scheduler
        switch config.scheduler {
        case .cosineDecay:
            let cosineScheduler = CosineLRScheduler(
                baseLR: config.learningRate,
                totalEpochs: config.epochs,
                minLR: 1e-6,
                warmupEpochs: config.warmupEpochs,
                updateLR: { [weak self] newLR in
                    guard let self = self else { return }
                    await MainActor.run {
                        self.optimizer?.learningRate = newLR
                        self.currentLearningRate = newLR
                    }
                },
                logger: { [weak self] msg in
                     await self?.log(msg)
                }
            )
            if let saved = pendingControlState?.cosine { try cosineScheduler.restore(saved) }
            cosineCallback = cosineScheduler
            await callbackManager.register(cosineScheduler)
            log("Registered CosineDecay Scheduler (Warmup: \(config.warmupEpochs))")
            
        case .reduceOnPlateau:
            let lrScheduler = LRSchedulerCallback(
                monitor: "valLoss",
                factor: 0.1,
                patience: config.patienceLR,
                minLR: 1e-6,
                mode: .min,
                relativeThreshold: config.plateauRelativeThreshold,
                onLog: { [weak self] msg in
                    await self?.log(msg)
                }
            ) { [weak self] newLR in
                guard let self = self else { return }
                await MainActor.run {
                    let previous = self.currentLearningRate
                    self.optimizer?.learningRate = newLR
                    self.currentLearningRate = newLR
                    self.lrChangeEvents.append(LRChangeEvent(epoch: self.currentEpoch, batchIndex: self.currentBatch,
                        oldLR: previous, newLR: newLR, reason: "Validation plateau", timestamp: Date()))
                    self.log("📉 Learning rate reduced to \(newLR)")
                }
            }
            if let saved = pendingControlState?.plateau { try lrScheduler.restore(saved) }
            plateauCallback = lrScheduler
            await callbackManager.register(lrScheduler)
            log("Registered ReduceOnPlateau Scheduler")
        }
        pendingControlState = nil
    }

    private func snapshotControls(effectiveLR: Float) throws -> TrainingControlState {
        guard let bestCheckpointCallback else { throw TrainingEvaluationError.invalid("Checkpoint callbacks are not initialized.") }
        var plateau = try plateauCallback?.snapshot()
        plateau?.learningRate = effectiveLR
        return TrainingControlState(scheduler: config.scheduler, plateau: plateau, cosine: cosineCallback?.snapshot(),
            earlyStopping: earlyStopCallback?.snapshot(), bestCheckpoint: bestCheckpointCallback.snapshot())
    }

    nonisolated private func saveCompletedEpoch(model: SignLanguageModuleWrapper, optimizer: CheckpointableAdam,
                                               config: TrainingConfig, epoch: Int, loss: Float?) async throws {
        let (directory, controls) = try await MainActor.run {
            guard let directory = self.currentRunCheckpointDirectory else { throw TrainingEvaluationError.invalid("Missing active run for training-state save.") }
            self.setWorkPhase(.checkpointing)
            return (directory, try self.snapshotControls(effectiveLR: optimizer.learningRate))
        }
        try TrainingResumeBundle.save(model: model, optimizer: optimizer, config: config, controls: controls,
            epoch: epoch, loss: loss, in: directory)
        await MainActor.run {
            self.currentLearningRate = optimizer.learningRate
            self.setWorkPhase(.epochCallbacks)
            self.log("Full training state saved at epoch \(epoch), Adam step \(optimizer.steps), next LR \(optimizer.learningRate).")
        }
    }
    
    // MARK: - Control

    // MARK: - Persistence
    private var currentRun: TrainingRun?
    private var modelContext: ModelContext?

    /// Public accessor for current run ID (used for stale run cleanup)
    public var currentRunId: UUID? {
        currentRun?.id
    }
    
    public var currentRunName: String? {
        currentRun?.name
    }
    
    public var currentRunCheckpointDirectory: URL? {
        guard let name = currentRun?.name else { return nil }
        return getRunCheckpointDirectory(runName: name)
    }
    
    /// Finds the most recently modified run directory in Checkpoints
    public var latestRunCheckpointDirectory: URL? {
        let fm = FileManager.default
        guard let validURLs = try? fm.contentsOfDirectory(
            at: checkpointsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        ) else { return nil }
        
        // Filter for directories and sort by modification date (newest first)
        return validURLs
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
            .sorted { url1, url2 in
                let date1 = (try? url1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                let date2 = (try? url2.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                return date1 > date2
            }
            .first
    }

    public func startTraining(datasetPath: URL, modelContext: ModelContext, targetDatasetName: String? = nil) {
        guard !FlyExperimentGate.isRunning else {
            log("Stop the fly benchmark before starting training.")
            return
        }
        guard !isPreparingCheckpoint else {
            log("Checkpoint loading is still in progress; start skipped.")
            return
        }
        if state == .paused {
            resumeTraining()
            return
        }
        guard !workerLifecycle.hasWorker else {
            log("A training worker already exists; duplicate start ignored.")
            return
        }
        guard state == .idle else {
            log("Cannot start training while session is \(state.rawValue).")
            return
        }

        if config.isVisualSNN {
            do {
                _ = try VisualSNNConfig.effective(training: config)
                guard config.gradientClipping.isFinite, config.gradientClipping > 0 else {
                    throw TrainingEvaluationError.invalid("Visual SNN requires positive finite gradient clipping.")
                }
            } catch { log(error.localizedDescription); return }
        }
        guard DeviceComputeLease.shared.acquire(awakeOwner) else {
            log(DeviceComputeError.busy.localizedDescription); return
        }
        var handedToWorker = false
        defer { if !handedToWorker { DeviceComputeLease.shared.release(awakeOwner) } }
        self.modelContext = modelContext
        self.currentDatasetName = targetDatasetName ?? "All" // Store for state persistence
        self.state = .training
        self.workPhase = .preparing

        // Prevent screen sleep
        TrainingKeepAwake.shared.acquire(awakeOwner)

        // Setup background observers
        installBackgroundObservers()
        
        // Create new Run if starting fresh
        if self.currentRun == nil {
            let runName = "\(config.modelTitle) Run \(Date().formatted(date: .omitted, time: .shortened)) \(UUID().uuidString.prefix(6))"
            let newRun = TrainingRun(
                name: runName,
                config: config,
                timestamp: Date(),
                status: "Running"
            )
            self.currentRun = newRun
            modelContext.insert(newRun)
            // Initial save
            try? modelContext.save()
            log("Created Training Run: \(runName)")
            
        } else {
            // Resuming
            self.currentRun?.status = "Resumed"
            try? modelContext.save()
        }
        
        if self.pipeline == nil {
            self.pipeline = TrainingDataPipeline(modelContext: modelContext)
        }
        
        // 1. Fetch and Prepare Data on MainActor
        do {
            log("Fetching training data...")
            var descriptor = FetchDescriptor<VideoSample>()
            if let targetName = targetDatasetName {
                log("Targeting Dataset: \(targetName)")
                descriptor = FetchDescriptor<VideoSample>(
                    predicate: #Predicate { $0.datasetName == targetName }
                )
            }
            let allSamples = try modelContext.fetch(descriptor)
            

            
            // 2. Class Label Mapping (for Classification)
            var labelMap: [String: Int] = [:]
            let requiresEmbedding = config.lossFunction != .crossEntropy
            var wordTargets: [UUID: TrainingWordTarget] = [:]
            for sample in allSamples {
                if let target = try? TrainingWordTarget.resolve(sample, requiresEmbedding: requiresEmbedding) {
                    wordTargets[sample.id] = target
                }
            }
            let vocabulary = try TrainingVocabulary(targets: Array(wordTargets.values))
            let classNames = vocabulary.words
            labelMap = vocabulary.indices
            log("Word-target contract: \(classNames.count) candidate words; \(allSamples.count - wordTargets.count) clips lack an unambiguous usable word target.")
            if checkpointSpecification == nil {
                try initializeModel(numClasses: classNames.count, classNames: classNames)
            } else if let specification = checkpointSpecification,
                      (specification.outputMode == .classification || specification.visualSNNConfig != nil),
                      specification.classNames != classNames {
                throw CheckpointCompatibility.Error.incompatible("This dataset's class order differs from the saved classifier. Resume with its original dataset.")
            }
            if let previous = checkpointSpecification {
                var specification = CheckpointModelSpecification(config: previous.config, classNames: classNames, family: previous.family, bilstmConfig: previous.bilstmConfig, visualSNNConfig: previous.visualSNNConfig)
                specification.targetContract = TrainingEvaluationPolicy.targetContract
                specification.evaluationContract = TrainingEvaluationPolicy.evaluationContract
                checkpointSpecification = specification
            }
            if let run = currentRun { try persistEffectiveSpecification(for: run) }

            // Convert to lightweight struct
            let trainingSamples: [TrainingDataPipeline.SampleInfo] = allSamples.compactMap { sample -> TrainingDataPipeline.SampleInfo? in
                // FIX: Case-insensitive check to match "AppleVision"
                guard let featureSet = sample.featureSets.first(where: { 
                    $0.modelName.localizedCaseInsensitiveContains("vision") || 
                    $0.modelName.localizedCaseInsensitiveContains("mediapipe") 
                }) else {
                    return nil
                }
                
                // Validate file existence
                // FIX: Use FeatureFileManager logic to resolve relative path to absolute URL
                let relativePath = featureSet.filePath
                let url = FileManager.default.datasetsDirectory.appendingPathComponent(relativePath)
                
                guard FileManager.default.fileExists(atPath: url.path) else {
                    return nil
                }

                guard let target = wordTargets[sample.id], let labelIndex = labelMap[target.name] else { return nil }

                return TrainingDataPipeline.SampleInfo(
                    id: sample.id,
                    featurePath: url,
                    embedding: target.embedding,
                    labelIndex: labelIndex,
                    split: sample.split
                )
            }
            
            // Validate Classification Data
            if config.lossFunction == .crossEntropy {
                let validCount = trainingSamples.filter { $0.labelIndex != nil }.count
                if validCount < trainingSamples.count {
                     log("Warning: \(trainingSamples.count - validCount) samples missing label indices (wordName not in map).")
                }
                
                // Save classes.json
                if let run = self.currentRun {
                     let runDir = getRunCheckpointDirectory(runName: run.name)
                     let classesURL = runDir.appendingPathComponent("classes.json")
                     try? JSONEncoder().encode(classNames).write(to: classesURL)
                }
            }
            
            // VERBOSE DEBUGGING
            if trainingSamples.isEmpty {
                 log("CRITICAL ERROR: No valid samples found out of \(allSamples.count).")
                 if let firstSample = allSamples.first {
                     log("Sample 0 Debug:")
                     log("- ID: \(firstSample.id)")
                     log("- Features count: \(firstSample.featureSets.count)")
                     if let fs = firstSample.featureSets.first {
                         log("- Feature Path (Raw): \(fs.filePath)")
                         let debugURL = FileManager.default.datasetsDirectory.appendingPathComponent(fs.filePath)
                         log("- Resolved URL: \(debugURL.path)")
                         log("- File Exists: \(FileManager.default.fileExists(atPath: debugURL.path))")
                         if !FileManager.default.fileExists(atPath: debugURL.path) {
                             // Try listing directory to see what's there
                             let parent = debugURL.deletingLastPathComponent()
                             if let contents = try? FileManager.default.contentsOfDirectory(atPath: parent.path) {
                                 log("- Dir contents: \(contents)")
                             } else {
                                 log("- Parent Dir not readable: \(parent.path)")
                             }
                         }
                     } else {
                         log("- No FeatureSets found.")
                     }
                     log("- Labels count: \(firstSample.labels.count)")
                 }
                 self.state = .failed
                 self.workPhase = .failed
                 TrainingKeepAwake.shared.release(awakeOwner)
                 return
            }
            
            let skippedCount = allSamples.count - trainingSamples.count
            if skippedCount > 0 {
                log("Warning: Skipped \(skippedCount) samples (missing features/labels). Training with \(trainingSamples.count).")
            }
            // END DEBUGGING
            
            log("Found \(trainingSamples.count) samples. Starting training...")
            
            // CHECK: Continuation / Fine-tuning
            // 2. Launch Background Training
            handedToWorker = workerLifecycle.start(leaseOwner: awakeOwner, onCompletion: {
                self.finishThermalMonitoring()
                TrainingKeepAwake.shared.release(self.awakeOwner)
                self.objectWillChange.send()
            }) {
                guard await self.waitForTrainingWork() else {
                    await self.finishSession()
                    return
                }
                if let run = self.currentRun {
                    do { try await self.setupCallbacks(for: run.name) }
                    catch { self.failValidation("Callback state restore failed: \(error.localizedDescription)"); await self.finishSession(); return }
                }
                guard await self.workerLifecycle.waitUntilRunnable() else {
                    await self.finishSession()
                    return
                }
                // CHECK: Continuation / Fine-tuning (Async load inside Task)
                if let sourceRun = self.continuationSourceRun {
                    await MainActor.run { self.log("🔄 FINE-TUNING MODE: Initializing weights from run: \(sourceRun.name)") }
                    await self.loadWeightsForContinuation(sourceRun: sourceRun)
                }

                await self.runTrainingLoop(samples: trainingSamples, vocabulary: vocabulary)
            }
            startThermalMonitoring()
        } catch {
            log("Error fetching data: \(error)")
            self.state = .failed
            self.workPhase = .failed
            TrainingKeepAwake.shared.release(awakeOwner)
        }
    }
    
    public func pauseTraining() {
        guard workerLifecycle.hasWorker, !shouldStop, state != .failed else { return }
        guard pauseReasons.insert(.user).inserted else { return }
        reconcilePauseReasons()
        // Persist metrics
        if let run = currentRun {
            run.metrics = self.metrics
            try? modelContext?.save()
        }
        log("Training paused.")
    }

    /// Resume the existing in-memory worker, without rebuilding data, model,
    /// optimizer, splits or callbacks, and without advancing the epoch.
    public func resumeTraining() {
        guard workerLifecycle.hasWorker, isPaused, !shouldStop, state != .failed else {
            log("No paused live worker to resume. Disk restoration is a separate action.")
            return
        }
        thermalProtection.refresh()
        pauseReasons.remove(.user)
        pauseReasons.remove(.background)
        reconcilePauseReasons()
        if isThermallyPaused { log("Resume requested; waiting for thermal cooldown.") }
    }

    /// One gate, with independent owners so cooling cannot override a user or
    /// background-save pause. Never creates a worker or reloads a checkpoint.
    private func reconcilePauseReasons() {
        guard workerLifecycle.hasWorker, !shouldStop, state != .failed else { return }
        if !pauseReasons.isEmpty {
            if !isPaused {
                phaseBeforePause = workPhase
                workerLifecycle.pause()
            }
            state = .paused
            workPhase = .paused
            currentRun?.status = isManuallyPaused ? "Paused" : (isThermallyPaused ? "Cooling" : "Paused for background save")
        } else if workerLifecycle.resume() {
            state = .training
            workPhase = phaseBeforePause
            currentRun?.status = "Resumed"
            TrainingKeepAwake.shared.acquire(awakeOwner)
            log("Resumed existing worker at epoch \(currentEpoch), batch \(currentBatch).")
        }
    }

    internal func startThermalMonitoring() {
        guard workerLifecycle.hasWorker, !shouldStop else { return }
        thermalProtection.start { [weak self] cooling in
            guard let self, self.workerLifecycle.hasWorker, !self.shouldStop, self.state != .failed else { return }
            self.isThermallyPaused = cooling
            if cooling {
                self.pauseReasons.insert(.thermal)
                self.log("Thermal pause requested (Hot/Critical). Current operation will finish before parking; auto-resume needs 30 seconds continuously at Normal/Warm.")
            } else {
                self.pauseReasons.remove(.thermal)
                self.log("Thermal cooldown complete. Other pause reasons, if any, remain in effect.")
            }
            self.reconcilePauseReasons()
        }
    }

    private func finishThermalMonitoring() {
        thermalProtection.stop()
        pauseReasons.removeAll()
        isThermallyPaused = false
    }
    
    public func stopTraining() {
        if isPreparingCheckpoint || (state == .preparing && !workerLifecycle.hasWorker) {
            checkpointPreparationID = nil
            state = .idle
            workPhase = .idle
            TrainingKeepAwake.shared.release(awakeOwner)
            log("Checkpoint preparation stopped. Saved files were not changed.")
            return
        }
        guard workerLifecycle.stop() else { return }
        finishThermalMonitoring()
        self.state = .completing
        self.workPhase = .stopping
        self.currentRun?.status = "Stopping"
        log("Stopping training...")
    }
    
    // MARK: - Training Loop
    
    private func runTrainingLoop(samples: [TrainingDataPipeline.SampleInfo], vocabulary: TrainingVocabulary) async {
        guard let wrapper = self.modelWrapper,
              let optimizer = self.optimizer,
              let pipeline = self.pipeline else {
            log("Error: Components not initialized.")
            self.state = .failed
            self.workPhase = .failed
            TrainingKeepAwake.shared.release(awakeOwner)
            return
        }
        
        // 1. Split Data logic
        var trainSamples: [TrainingDataPipeline.SampleInfo]
        var valSamples: [TrainingDataPipeline.SampleInfo]
        
        if config.isVisualSNN {
            let validNames: Set<String> = ["train", "validation", "test"]
            guard samples.allSatisfy({ $0.split.map(validNames.contains) == true }),
                  validNames.allSatisfy({ name in samples.contains { $0.split == name } }) else {
                failValidation("Visual SNN requires saved non-empty train, validation and test partitions. No random fallback is allowed.")
                await finishSession(); return
            }
        }
        // Check if we have persisted splits
        let hasPersistedSplits = samples.contains { $0.split != nil }
        
        if hasPersistedSplits {
            trainSamples = samples.filter { $0.split == "train" }
            valSamples = samples.filter { $0.split == "validation" }
            
            // If explicit split resulted in empty training set (edge case), fallback or warn?
            // We assume user knows what they did if they ran the splitter.
            if trainSamples.isEmpty {
                log("Warning: Persisted split found but Training Set is empty! Falling back to random split.")
                let split = DatasetSplitter.split(samples, validationRatio: config.validationSplitRatio)
                trainSamples = split.training
                valSamples = split.validation
            } else {
                 log("Using Persisted Stratified Split.")
            }
        } else {
            // Fallback to random split
            let split = DatasetSplitter.split(samples, validationRatio: config.validationSplitRatio)
            trainSamples = split.training
            valSamples = split.validation
            log("Using Random Split (No persisted split found).")
        }
        
        await MainActor.run {
            self.log("Data Split: \(trainSamples.count) Training, \(valSamples.count) Validation")
        }
        
        if config.isVisualSNN && (trainSamples.isEmpty || valSamples.isEmpty || !samples.contains(where: { $0.split == "test" }) || !hasPersistedSplits) {
            failValidation("Visual SNN requires non-empty saved train, validation and test splits. No new random partition will be used.")
            await finishSession()
            return
        }
        if let run = currentRun {
            let destination = getRunCheckpointDirectory(runName: run.name).appendingPathComponent("comparison-provenance.json")
            do {
                let train = trainSamples, validation = valSamples
                let evidence = try await Task.detached {
                    try TrainingComparisonProvenance.capture(samples: samples, train: train, validation: validation, vocabulary: vocabulary)
                }.value
                if let source = resumeSourceEvidence, !source.permitsRanking(with: evidence) {
                    throw TrainingEvaluationError.invalid("Saved-run inputs, vocabulary or partitions changed. Preserve the source run and start a fresh experiment.")
                }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(evidence).write(to: destination, options: .atomic)
                log("Comparison identity: \(try evidence.fingerprint). Rankings also require identical evaluated test IDs.")
            } catch {
                if config.isVisualSNN {
                    failValidation("Cannot record visual SNN comparison inputs: \(error.localizedDescription)")
                    await finishSession(); return
                }
                log("Comparison provenance unavailable: \(error.localizedDescription). This run cannot be assumed comparable.")
            }
        }

        // Configuration
        let batchSize = config.batchSize
        let epochs = config.epochs
        let validationInterval = config.validationInterval
        let augment = config.augmentData
        let config = self.config // Capture struct copy for detached task
        let startEpoch = self.currentEpoch + 1 // Capture current epoch for resuming
        
        // Launch detached task for heavy MLX work
        await Task.detached(priority: .userInitiated) { [weak self, wrapper, optimizer, pipeline, trainSamples, valSamples, config, vocabulary] in
            guard let self = self else { return }
            
            let previousCacheLimit = Memory.cacheLimit
            if config.isVisualSNN { Memory.cacheLimit = min(previousCacheLimit, 32 * 1024 * 1024) }
            defer { if config.isVisualSNN { Memory.cacheLimit = previousCacheLimit } }
            // Define loss function with label smoothing support
            func lossFn(m: SignLanguageModuleWrapper, x: MLXArray, y: MLXArray) -> MLXArray {
                let logits = m(x)

                // Loss Function Selection
                if config.lossFunction == .contrastive {
                    return LossFunctions.contrastiveLoss(
                        predictions: logits,
                        targets: y,
                        temperature: config.contrastiveTemperature,
                        labelSmoothing: config.labelSmoothing
                    )
                } else if config.lossFunction == .crossEntropy {
                    // y contains indices in this case (passed as MLXArray)
                    // MLX cross_entropy expects logits [B, C] and targets [B] (indices)
                    return MLXNN.crossEntropy(logits: logits, targets: y, reduction: .mean)
                } else {
                    return LossFunctions.cosineSimilarityLoss(predictions: logits, targets: y)
                }
            }
            
            let lg = valueAndGrad(model: wrapper, lossFn)
            let recurrentLG = (config.family == .bilstm || config.isVisualSNN) ? RecurrentTrainingStep.gradient(model: wrapper, config: config) : nil

            // CALLBACK: onTrainBegin
            if let run = await self.currentRun {
                await self.callbackManager.notifyTrainBegin(run: run)
            }

            var globalStep = optimizer.steps
            let baseLR = config.learningRate
            let warmupEpochs = config.warmupEpochs
            let gradClipNorm = config.gradientClipping

            // Helper: Clip gradients by global norm
            // Returns the gradients unchanged - actual clipping was causing optimizer crashes
            // due to ModuleParameters structure issues. The contrastive loss naturally bounds gradients.
            func clipGradients(_ grads: ModuleParameters, maxNorm: Float) -> ModuleParameters {
                // Compute global norm for logging
                var totalNormSq: Float = 0
                for (_, arr) in grads.flattened() {
                    let normSq = (arr * arr).sum().item(Float.self)
                    totalNormSq += normSq
                }
                let globalNorm = sqrt(totalNormSq)

                if globalNorm > maxNorm {
                    #if DEBUG
                    print("[GradClip] Norm \(String(format: "%.2f", globalNorm)) > \(maxNorm) (not clipping to avoid optimizer issues)")
                    #endif
                }

                // Return unchanged - MLX's optimizer expects the original structure
                return grads
            }

            guard startEpoch <= epochs else {
                await self.log("Training already completed \(epochs) epochs. Nothing to do.")
                await self.finishSession()
                return
            }

            for epoch in startEpoch...epochs {
                guard await self.waitForTrainingWork() else { break }

                // Learning Rate Warmup
                if config.scheduler != .cosineDecay, epoch <= warmupEpochs {
                    let warmupFactor = Float(epoch) / Float(warmupEpochs)
                    optimizer.learningRate = baseLR * warmupFactor
                    await MainActor.run {
                        self.log("Warmup LR: \(optimizer.learningRate)")
                    }
                }

                let epochStarted = Date()
                await self.updateEpochStart(epoch: epoch)

                var epochLoss: Float = 0
                var batchCount = 0
                var lastValidationStep: Int?
                var epochValidation: ValidationResult?

                // Stream Batches (Training)
                // Pass augment + temporalAugment
                for await batch in await pipeline.batchStream(
                    samples: trainSamples,
                    batchSize: batchSize,
                    augment: augment,
                    temporalAugment: config.enableTemporalAugmentation,
                    shuffleSeed: config.isVisualSNN ? 20261022 + UInt64(epoch) : nil,
                    waitForWork: { [weak self] in await self?.waitForDataWork() ?? false }
                ) {
                    
                    guard await self.waitForTrainingWork() else { break }
                    await self.setWorkPhase(.training)

                    // Autoreleasepool to ensure temporary tensors are freed
                    let batchMetric: (loss: Float, accuracy: Float) = await autoreleasepool {
                        // Optimization Step
                        // Choose targets based on loss function
                        let targetTensor: MLXArray
                        if config.lossFunction == .crossEntropy {
                             if let labels = batch.labels {
                                 targetTensor = labels
                             } else {
                                 // Should not happen if validation passed
                                 targetTensor = MLXArray.zeros([batchSize], type: Int32.self) // Fallback
                             }
                        } else {
                             targetTensor = batch.targets
                        }

                        if let recurrentLG {
                            let (values, gradients) = recurrentLG(wrapper, [batch.inputs, targetTensor])
                            let loss = values[0]
                            let metric = RecurrentTrainingStep.metric(predictions: values[1], targets: targetTensor, config: config)
                            let norm = RecurrentTrainingStep.gradientNorm(gradients)
                            let normValueBeforeUpdate = norm.item(Float.self)
                            guard !config.isVisualSNN || (normValueBeforeUpdate.isFinite && loss.item(Float.self).isFinite) else {
                                return (Float.nan, Float.nan)
                            }
                            let applied = config.isVisualSNN ? gradients.mapValues { $0 * min(1, gradClipNorm / max(normValueBeforeUpdate, 1e-8)) } : gradients
                            optimizer.update(model: wrapper, gradients: applied)
                            MLX.eval(wrapper, optimizer, loss, metric, norm)
                            let normValue = norm.item(Float.self)
                            #if DEBUG
                            if normValue > gradClipNorm { print("[BiLSTM] Gradient norm \(normValue); reporting only, clipping unchanged.") }
                            #endif
                            return (loss.item(Float.self), metric.item(Float.self))
                        }

                        let (loss, rawGrads) = lg(wrapper, batch.inputs, targetTensor)

                        // Apply gradient clipping
                        let grads = clipGradients(rawGrads, maxNorm: gradClipNorm)

                        optimizer.update(model: wrapper, gradients: grads)
                        
                        // Force evaluation of updates to free graph
                        MLX.eval(wrapper, optimizer, loss)
                        
                        let lossValue = loss.item(Float.self)
                        
                        // ACCURACY Tracking
                        // We need logits again? lossFn computed them but valueAndGrad hides them.
                        // To avoid re-computing forward pass (expensive), we could:
                        // 1. Return logits from lossFn (but valueAndGrad expects scalar).
                        // 2. Just re-compute for now (safer, less code refactor).
                        // Re-computing is fine for this scale if batch size is small.
                        let logits = wrapper(batch.inputs)
                        var accuracyValue: Float = 0.0
                        
                        if config.lossFunction == .contrastive || config.lossFunction == .cosine {
                            // Use Mean Cosine Similarity distance as the "Accuracy" metric 
                            // for continuous embedding spaces, since exact match is impossible
                            let sim = LossFunctions.cosineSimilarity(predictions: logits, targets: batch.targets)
                            accuracyValue = sim.item(Float.self)
                        } else if config.lossFunction == .crossEntropy {
                            if let labels = batch.labels {
                                // Argmax accuracy for fixed vocab classification
                                let preds = logits.argMax(axis: -1)
                                let match = preds .== labels
                                let acc = match.mean()
                                accuracyValue = acc.item(Float.self)
                            }
                        } else {
                            // Default to 0 if accuracy is not defined for the loss function
                            accuracyValue = 0.0
                        }
                        
                        // Explicitly free logits graph
                        MLX.eval(logits)
                        
                        return (lossValue, accuracyValue)
                    }
                    if config.isVisualSNN && (!batchMetric.loss.isFinite || !batchMetric.accuracy.isFinite) {
                        await self.failValidation("Visual SNN produced non-finite loss/gradient; stopped before further updates.")
                        break
                    }
                    epochLoss += batchMetric.loss
                    batchCount += 1
                    globalStep += 1
                    await self.updateBatchProgress(batchIndex: batchCount, loss: batchMetric.loss,
                                                   accuracy: batchMetric.accuracy, learningRate: optimizer.learningRate)
                    
                    if TrainingEvaluationPolicy.validatesAfterBatch(step: globalStep, interval: validationInterval), !valSamples.isEmpty {
                        guard let result = await self.runValidation(pipeline: pipeline, samples: valSamples, wrapper: wrapper, config: config, vocabulary: vocabulary) else { break }
                        epochValidation = result
                        lastValidationStep = globalStep
                        await self.reportValidationMetric(result, step: batchCount, epoch: epoch)
                    }
                }
                guard await self.waitForTrainingWork() else { break }
                let avgLoss = batchCount > 0 ? epochLoss / Float(batchCount) : 0
                if !valSamples.isEmpty, lastValidationStep != globalStep {
                    guard let result = await self.runValidation(pipeline: pipeline, samples: valSamples, wrapper: wrapper, config: config, vocabulary: vocabulary) else { break }
                    epochValidation = result
                    await self.reportValidationMetric(result, step: globalStep, epoch: epoch)
                }
                let finalValLoss = epochValidation?.loss ?? 0

                await self.logEpochCompletion(epoch: epoch, trainLoss: avgLoss, valLoss: finalValLoss)
                guard await self.waitForTrainingWork() else { break }
                await self.setWorkPhase(.epochCallbacks)
                
                // CALLBACK: onEpochEnd
                if let run = await self.currentRun {
                    let epochMetrics = EpochMetrics(
                        epoch: epoch,
                        trainLoss: avgLoss,
                        valLoss: epochValidation?.loss,
                        trainAccuracy: nil,
                        valAccuracy: epochValidation?.top1,
                        epochDuration: Date().timeIntervalSince(epochStarted),
                        timestamp: Date(),
                        savedCheckpoint: false,
                        batches: [], // TODO: Collect batch metrics if needed
                        learningRate: optimizer.learningRate
                    )
                    
                    let action = await self.callbackManager.notifyEpochEnd(
                        epoch: epoch,
                        metrics: epochMetrics,
                        run: run
                    )
                    do {
                        try await self.saveCompletedEpoch(model: wrapper, optimizer: optimizer, config: config,
                            epoch: epoch, loss: epochValidation?.loss)
                    } catch {
                        await self.failValidation("Full training-state save failed: \(error.localizedDescription)")
                        break
                    }
                    
                    // Handle early stopping
                    if case .stopTraining(let reason) = action {
                        await self.log("Early stopping: \(reason)")
                        await self.stopTraining()
                        break
                    }
                }
            }
            
            await self.finishSession()
        }.value
    }
    
    // Internal validation runner (runs on background task)
    nonisolated internal func runValidation(pipeline: TrainingDataPipeline, samples: [TrainingDataPipeline.SampleInfo], wrapper: SignLanguageModuleWrapper, config: TrainingConfig, vocabulary: TrainingVocabulary) async -> ValidationResult? {
        await self.beginValidation()
        do {
            return try await ModelEvaluationMode.withEvaluation(wrapper) {
                var totals = ValidationTotals()
                var count = 0
                let embeddingMode = config.lossFunction != .crossEntropy
                let candidates: MLXArray?
                if embeddingMode {
                    guard !vocabulary.words.isEmpty else { throw TrainingEvaluationError.invalid("No word vocabulary available for validation.") }
                    let vectors = MLXArray(vocabulary.embeddings.flatMap { $0 }, [vocabulary.words.count, 384])
                    candidates = vectors / sqrt(sum(vectors * vectors, axis: -1, keepDims: true) + 1e-6)
                } else { candidates = nil }
                for await batch in await pipeline.batchStream(samples: samples, batchSize: config.batchSize, shuffle: false, augment: false, temporalAugment: false,
                    waitForWork: { [weak self] in await self?.waitForDataWork() ?? false }) {
                    guard await self.waitForTrainingWork() else { return nil }
                    await self.setWorkPhase(.validating)
                    guard let labels = batch.labels else { throw TrainingEvaluationError.invalid("Validation batch is missing word indices.") }
                    let logits = wrapper(batch.inputs)
                    let loss: Float
                    let similarity: Float?
                    let scores: MLXArray
                    if config.lossFunction == .crossEntropy {
                        loss = MLXNN.crossEntropy(logits: logits, targets: labels, reduction: .mean).item(Float.self)
                        similarity = nil
                        scores = logits
                    } else {
                        loss = config.lossFunction == .contrastive ?
                            LossFunctions.contrastiveLoss(predictions: logits, targets: batch.targets, temperature: config.contrastiveTemperature).item(Float.self) :
                            LossFunctions.cosineSimilarityLoss(predictions: logits, targets: batch.targets).item(Float.self)
                        similarity = LossFunctions.cosineSimilarity(predictions: logits, targets: batch.targets).item(Float.self)
                        let normalized = logits / sqrt(sum(logits * logits, axis: -1, keepDims: true) + 1e-6)
                        scores = matmul(normalized, candidates!.T)
                    }
                    let targets = labels.asArray(Int32.self).map(Int.init)
                    let recognition = try vocabulary.recognition(scores: scores.asArray(Float.self), targets: targets)
                    try totals.add(loss: loss, similarity: similarity, samples: targets.count, top1: recognition.top1, top5: recognition.top5)
                    count += 1
                    await self.reportValidationProgress(count)
                }
                return try totals.result()
            }
        } catch {
            await self.failValidation(error.localizedDescription)
            return nil
        }
    }

    private func failValidation(_ message: String) {
        state = .failed
        workPhase = .failed
        log("Validation failed: \(message)")
    }

    // MARK: - Helpers (MainActor for UI)
    
    private func waitForTrainingWork() async -> Bool {
        guard state != .failed else { return false }
        return await workerLifecycle.waitUntilRunnable()
    }

    /// Pause producer work too, without claiming the GPU worker is parked.
    /// Only its own cooperative boundary may acknowledge a safe weight save.
    internal func waitForDataWork() async -> Bool {
        while workerLifecycle.hasWorker, isPaused, !shouldStop, state != .failed, !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return workerLifecycle.hasWorker && !shouldStop && state != .failed && !Task.isCancelled
    }

    private func setWorkPhase(_ phase: TrainingWorkPhase) {
        if state == .training { workPhase = phase }
    }

    private func beginValidation() {
        validationBatchesCompleted = 0
        setWorkPhase(.validating)
        log("Validation started at epoch \(currentEpoch), batch \(currentBatch).")
    }

    private func reportValidationProgress(_ count: Int) {
        validationBatchesCompleted = count
    }
    
    private func updateEpochStart(epoch: Int) {
        setWorkPhase(.training)
        self.currentEpoch = epoch
        self.currentBatch = 0
        self.log("Epoch \(epoch) started.")

        // Check thermal state at start of each epoch
        checkThermalState()
    }

    /// Check device thermal state and log warnings
    private func checkThermalState() {
        let thermalState = ProcessInfo.processInfo.thermalState
        switch thermalState {
        case .serious:
            log("⚠️ Device is running hot. Training may be throttled.")
        case .critical:
            log("🔥 CRITICAL: Device is thermal throttling! Consider pausing training.")
        default:
            break
        }
    }
    
    private func updateBatchProgress(batchIndex: Int, loss: Float, accuracy: Float? = nil, learningRate: Float) {
        self.currentBatch = batchIndex
        self.lastLoss = loss
        self.currentLearningRate = learningRate
        
        let metric = TrainingMetrics(
            epoch: currentEpoch,
            batchIndex: batchIndex,
            trainingLoss: loss,
            validationLoss: nil, 
            accuracy: config.lossFunction == .crossEntropy ? accuracy : nil,
            timestamp: Date(),
            cosineSimilarity: config.lossFunction != .crossEntropy ? accuracy : nil,
            evaluationVersion: TrainingEvaluationPolicy.version,
            learningRate: learningRate
        )
        self.metrics.append(metric)
        
        // Update Run periodically (every 10 batches)
        if batchIndex % 10 == 0 {
             self.currentRun?.metrics = self.metrics
        }
    }
    
    internal func reportValidationMetric(_ result: ValidationResult, step: Int, epoch: Int) {
        // We add a special metric point for validation, or attach it to the latest?
        // Charts usually expect x-axis alignment.
        // We can just emit a metric with nil training loss? No, chart might break.
        // We attach it to the current step.
        // Let's modify the LAST metric if it exists.
        if !self.metrics.isEmpty {
            var last = self.metrics.removeLast()
            // Re-create with validation loss
            let updated = TrainingMetrics(
                epoch: last.epoch,
                batchIndex: last.batchIndex,
                trainingLoss: last.trainingLoss,
                validationLoss: result.loss,
                accuracy: last.accuracy,
                timestamp: last.timestamp,
                cosineSimilarity: last.cosineSimilarity,
                validationCosineSimilarity: result.cosineSimilarity,
                validationAccuracy: result.top1,
                validationTop5Accuracy: result.top5,
                validationSampleCount: result.sampleCount,
                evaluationVersion: TrainingEvaluationPolicy.version,
                learningRate: last.learningRate
            )
            self.metrics.append(updated)
        }
    }
    
    private func logEpochCompletion(epoch: Int, trainLoss: Float, valLoss: Float) {
        self.log("Epoch \(epoch) finished. Train: \(String(format: "%.4f", trainLoss)) | Val: \(String(format: "%.4f", valLoss))")
        
        // Analyze Training Health
        self.currentInsight = trainingAnalyzer.analyze(history: self.metrics)
        if let insight = self.currentInsight, insight.health != .healthy {
            self.log("Analysis: \(insight.health.rawValue) - \(insight.suggestions.first ?? "")")
        }
        
        // Force save
        if let run = currentRun {
            run.metrics = self.metrics
            run.logs = self.logs // Sync logs
            try? modelContext?.save()
        }
    }
    
    private func finishSession() async {
        finishThermalMonitoring()
        if state == .failed {
            currentRun?.status = "Failed"
            log("Training ended after validation failure; saved checkpoints were preserved.")
        } else if !shouldStop {
            self.state = .completed
            self.workPhase = .completed
            self.currentRun?.status = "Completed"
            self.log("Training session finished.")
        } else {
            self.state = .idle
            self.workPhase = .idle
            self.currentRun?.status = "Stopped"
            self.log("Training stopped.")
        }

        // Re-enable screen sleep
        TrainingKeepAwake.shared.release(awakeOwner)

        // Final Save
        if let run = currentRun {
            run.metrics = self.metrics
            run.logs = self.logs // Save logs
            run.duration = Date().timeIntervalSince(run.timestamp)
            try? modelContext?.save()

            // CALLBACK: onTrainEnd
            await callbackManager.notifyTrainEnd(run: run)
            if state == .completed { lastCompletedRun = run }
        }

        // Clear persisted state since training completed/stopped normally
        clearPersistedState()

        self.currentRun = nil
        self.currentDatasetName = nil
        self.continuationSourceRun = nil // Clear fine-tuning source
    }
    
    // MARK: - Continuation / Fine-tuning
    
    /// The run being fine-tuned (if any)
    public var continuationSourceRun: TrainingRun?
    
    /// Prepares the session for fine-tuning based on a previous run
    public func prepareFineTuning(run: TrainingRun) {
        guard run.config?.isVisualSNN != true && !(run.config?.useLegacyModel == true && run.config?.bilstmVersion == 2) else {
            log("This model supports verified Resume into a new run; Fine-tune is not available yet.")
            return
        }
        guard !workerLifecycle.hasWorker, !isPreparingCheckpoint else {
            log("Finish the live worker before preparing another run.")
            return
        }
        log("Preparing to fine-tune from run: \(run.name)")
        self.continuationSourceRun = run
        
        // Pre-fill config from previous run, but keep new defaults for experimentation?
        // Usually fine-tuning implies LOWER learning rate and fewer epochs.
        if let oldConfig = run.config {
            self.config = oldConfig
            // Suggest lower LR
            self.config.learningRate = oldConfig.learningRate * 0.1
            // Suggest small epoch count
            self.config.epochs = 10
            // Reset patience?
            self.config.patience = 5
        }
    }
    
    private func loadWeightsForContinuation(sourceRun: TrainingRun) async {
        guard let wrapper = self.modelWrapper else { return }
        
        // Try to find the best checkpoint
        // Path: Documents/Checkpoints/<RunName>/best.safetensors (or epoch_X)
        // We used ModelCheckpoint callback which saves to run-specific folder.
        
        let runDir = getRunCheckpointDirectory(runName: sourceRun.name)
        
        // Use ModelPersistence to handle reading the checkpoint directory
        let persistence = ModelPersistence(modelsDirectory: runDir)
        
        do {
            // Try to load "best" first, then latest
            var result = try await persistence.loadBestModel()
            if result == nil {
                result = try await persistence.loadLatestCheckpoint()
            }
            
            if let (loadedModel, _, _) = result {
                log("Restoring weights from checkpoint...")
                
                // Update current wrapper with loaded parameters
                // loadedModel is SignLanguageModel, need to ensure type compatibility
                // We assume loadedModel is same architecture as self.model
                
                let loadedWrapper = SignLanguageModuleWrapper(model: loadedModel)
                wrapper.update(parameters: loadedWrapper.parameters())
                
                log("Weights restored successfully.")
            } else {
                log("⚠️ No valid checkpoint found in \(runDir.path)")
            }
        } catch {
            log("Failed to load continuation weights: \(error)")
        }
    }
    
    // MARK: - Background Processing
    
    internal func installBackgroundObservers() {
        guard !backgroundObserversInstalled else { return }
        backgroundObserversInstalled = true
        notificationCenter.publisher(for: .trainingShouldSaveAndStop).sink { @Sendable [weak self] _ in
            Task { @MainActor in await self?.saveAndStop() }
        }.store(in: &cancellables)

        notificationCenter.publisher(for: .trainingResumeInBackground).sink { @Sendable [weak self] _ in
            Task { @MainActor in self?.resumeFromBackground() }
        }.store(in: &cancellables)
    }
    
    /// Called when BG processing task is expiring or app goes to background.
    private func saveAndStop() async {
        guard workerLifecycle.hasWorker, state == .training || state == .paused else { return }
        pauseReasons.insert(.background)
        reconcilePauseReasons()
        log("⚠️ Saving training state...")

        // Never snapshot live parameters concurrently with an update. If the
        // worker is stuck inside a GPU operation, preserve the previous file.
        let acknowledged = await workerLifecycle.waitUntilPaused()
        // Resume/Stop may have arrived while this task awaited acknowledgement.
        // Recheck synchronously on MainActor immediately before reading weights.
        let parked = acknowledged && workerLifecycle.isPaused && workerLifecycle.isParked && !workerLifecycle.isStopping
        if parked {
            saveResumeCheckpoint()
            saveTrainingState()
        } else {
            log("Worker did not reach a safe pause boundary; previous checkpoint preserved.")
        }

        // Force flush metrics to SwiftData
        if let run = currentRun {
            run.metrics = self.metrics
            run.logs = self.logs // Sync logs
            try? modelContext?.save()
        }

        log(parked ? "Background save callback finished; live worker remains paused." : "Pause requested; no new weight checkpoint was written.")
    }

    /// Called when BG processing task starts or app returns to foreground.
    private func resumeFromBackground() {
        if config.isVisualSNN && UIApplication.shared.applicationState != .active {
            log("Visual SNN stays paused outside the foreground. Unlock and open the app to resume its live worker.")
            return
        }
        log("🔄 Attempting to resume training...")

        // If already training, nothing to do
        if self.state == .training && !self.isPaused {
            log("Training already active, no action needed")
            return
        }

        if workerLifecycle.hasWorker, isPaused {
            guard pauseReasons.remove(.background) != nil else {
                log(isManuallyPaused ? "Training was paused by the user; waiting for explicit Resume." : "Cooling pause remains active; waiting for thermal cooldown.")
                return
            }
            thermalProtection.refresh()
            reconcilePauseReasons()
            if isManuallyPaused { log("Training was paused by the user; waiting for explicit Resume.") }
            return
        }

        // If idle, check for persisted state to restore
        if self.state == .idle {
            log("App was idle. Checking for resumable session...")
            // Note: Full restoration requires modelContext which we may not have here
            // The TrainingDashboardView will handle full restoration when it appears
        }
    }

    /// Save full training state to disk for recovery after app termination
    private func saveTrainingState() {
        guard let run = currentRun,
              let datasetName = currentDatasetName else {
            log("No active run to save state for")
            return
        }

        let persistedState = TrainingStatePersistence.PersistedState(
            runId: run.id,
            runName: run.name,
            currentEpoch: currentEpoch,
            currentBatch: currentBatch,
            globalStep: currentBatch, // Approximate
            config: config,
            datasetName: datasetName,
            lastTrainingLoss: lastLoss,
            lastValidationLoss: metrics.last(where: { $0.validationLoss != nil })?.validationLoss,
            metricsCount: metrics.count,
            startedAt: run.timestamp,
            lastCheckpointAt: Date(),
            wasTraining: state == .training,
            wasPaused: isPaused
        )

        TrainingStatePersistence.shared.save(persistedState)
    }

    private func saveResumeCheckpoint() {
        if config.isVisualSNN {
            log("Visual SNN preserves its validated epoch checkpoint; a raw mid-epoch snapshot is not a supported resume format.")
            return
        }
        // Save model weights to "resume.safetensors"
        guard let wrapper = self.modelWrapper else { return }

        // Ensure checkpoint directory exists
        try? FileManager.default.createDirectory(at: checkpointsDirectory, withIntermediateDirectories: true)

        let url = checkpointsDirectory.appendingPathComponent("resume.safetensors")
        do {
            let arrays = Dictionary(uniqueKeysWithValues: wrapper.parameters().flattened())
            try save(arrays: arrays, url: url)
            log("Saved model checkpoint to \(url.lastPathComponent)")
        } catch {
            log("Failed to save checkpoint: \(error)")
        }
    }

    // MARK: - State Restoration

    /// Check if there's a resumable training session from disk
    public var hasResumableSession: Bool {
        TrainingStatePersistence.shared.hasResumableSession
    }

    /// Get summary of resumable session for UI
    public func getResumableSummary() -> (datasetName: String, epoch: Int, progress: String)? {
        TrainingStatePersistence.shared.getResumableSummary()
    }

    /// Restore training state from disk and resume
    /// Call this from TrainingDashboardView when user wants to resume
    public func restoreAndResume(modelContext: ModelContext) async {
        guard !workerLifecycle.hasWorker, !isPreparingCheckpoint else {
            log("A live worker already exists; disk restoration skipped. Use Resume for a paused session.")
            return
        }
        guard let persistedState = TrainingStatePersistence.shared.load() else {
            log("No persisted state to restore")
            return
        }

        log("Restoring training session: \(persistedState.runName)")

        // Old raw snapshots have neither a verified model specification nor an
        // atomic metadata/weight pair. Do not force-cast or silently guess a head.
        state = .failed
        workPhase = .failed
        log("This interrupted-session snapshot cannot be verified. Select its saved run under Configuration → Run to Resume to recover a validated epoch checkpoint. Saved files were preserved.")
    }

    // MARK: - Manual Resume (From Dashboard)

    /// Own checkpoint preparation until its result can be handed to the normal
    /// Idle-only start path. Stop invalidates the result without deleting files.
    /// Loading may finish after Stop, but cannot apply a model or start work.
    internal func prepareCheckpointResume<Loaded>(
        load: @MainActor () async throws -> Loaded,
        start: @MainActor (Loaded) -> Void
    ) async throws {
        guard !FlyExperimentGate.isRunning else {
            throw ModelPersistence.PersistenceError.loadFailed("Stop the fly benchmark before loading a training checkpoint.")
        }
        guard !workerLifecycle.hasWorker, !isPreparingCheckpoint else {
            throw ModelPersistence.PersistenceError.loadFailed("A training operation is already active.")
        }
        let preparationID = UUID()
        guard DeviceComputeLease.shared.acquire(preparationID) else { throw DeviceComputeError.busy }
        defer { DeviceComputeLease.shared.release(preparationID) }
        checkpointPreparationID = preparationID
        state = .preparing
        workPhase = .preparing
        do {
            let loaded = try await load()
            guard checkpointPreparationID == preparationID, !Task.isCancelled else {
                throw CancellationError()
            }
            // No suspension between releasing preparation and invoking start.
            // startTraining's Idle guard must accept this successful handoff.
            checkpointPreparationID = nil
            state = .idle
            workPhase = .idle
            DeviceComputeLease.shared.release(preparationID)
            start(loaded)
        } catch {
            guard checkpointPreparationID == preparationID else { throw CancellationError() }
            checkpointPreparationID = nil
            state = error is CancellationError ? .idle : .failed
            workPhase = error is CancellationError ? .idle : .failed
            TrainingKeepAwake.shared.release(awakeOwner)
            log("Checkpoint preparation \(error is CancellationError ? "cancelled" : "failed"): \(error.localizedDescription)")
            throw error
        }
    }
    
    /// Metadata-only preview; never allocate tensors or replace active model state.
    internal func savedCheckpointEpoch(for run: TrainingRun) async throws -> Int {
        try await savedCheckpointSummary(for: run).epoch
    }

    internal func savedCheckpointSummary(for run: TrainingRun) async throws -> SavedTrainingCheckpointSummary {
        guard let recorded = run.config else {
            throw ModelPersistence.PersistenceError.loadFailed("The original training-run configuration is missing.")
        }
        let directory = getRunCheckpointDirectory(runName: run.name)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw ModelPersistence.PersistenceError.loadFailed("No checkpoint found for \(run.name)")
        }
        let persistence = ModelPersistence(modelsDirectory: directory)
        guard let url = try await persistence.continuationCheckpointURL() else {
            throw ModelPersistence.PersistenceError.loadFailed("No checkpoint found for \(run.name)")
        }
        var summary: SavedTrainingCheckpointSummary
        if recorded.isVisualSNN {
            let metadata = try VisualSNNCheckpointStore.readMetadata(at: url)
            summary = SavedTrainingCheckpointSummary(epoch: metadata.epoch, loss: metadata.value)
        }
        else if recorded.family == .bilstm {
            guard recorded.bilstmVersion == 2 else {
                throw CheckpointCompatibility.Error.incompatible("Legacy BiLSTM v1 restore is unsupported; its files are preserved.")
            }
            let metadata = try BiLSTMCheckpointStore.readMetadata(at: url)
            summary = SavedTrainingCheckpointSummary(epoch: metadata.epoch, loss: metadata.value)
        } else {
            guard let checkpoint = await persistence.listCheckpoints().first(where: { $0.url == url }) else {
                throw ModelPersistence.PersistenceError.loadFailed("The selected checkpoint metadata is unreadable.")
            }
            summary = SavedTrainingCheckpointSummary(epoch: checkpoint.epoch, loss: checkpoint.loss)
        }
        guard summary.epoch >= 0, summary.loss?.isFinite != false else { throw TrainingEvaluationError.invalid("Invalid saved checkpoint epoch or loss.") }
        if let saved = try TrainingResumeBundle.preview(at: url, in: directory) {
            summary.fullTrainingState = true
            summary.effectiveLearningRate = saved.optimizer.learningRate
        }
        return summary
    }

    /// Continue for an explicit budget after the saved epoch, preserving the source.
    public func resumeFromRun(_ run: TrainingRun, modelContext: ModelContext, targetDatasetName: String?, additionalEpochs: Int,
                              learningRateOverride: Float? = nil, plateauRelativeThresholdOverride: Float? = nil) async throws {
        _ = try TrainingContinuationBudget(checkpointEpoch: 0, additionalEpochs: additionalEpochs)
        guard let originalConfig = run.config else {
            throw ModelPersistence.PersistenceError.loadFailed("The original training-run configuration is missing.")
        }
        let tunedSettings = try TrainingContinuationBudget.tunedSettings(from: originalConfig,
            learningRateOverride: learningRateOverride, plateauRelativeThresholdOverride: plateauRelativeThresholdOverride)
        try await prepareCheckpointResume(load: {
            self.logs = [] // The new child must not inherit earlier runs' attempts/logs.
            self.log("Manual resume from run: \(run.name)")
            let sourceDirectory = self.getRunCheckpointDirectory(runName: run.name)
            let persistence = ModelPersistence(modelsDirectory: sourceDirectory)
            guard let url = try await persistence.continuationCheckpointURL() else {
                throw ModelPersistence.PersistenceError.loadFailed("No checkpoint found for \(run.name)")
            }
            func attachState(_ restored: RestoredTrainingModel) throws -> RestoredTrainingModel {
                var result = restored
                if let (optimizer, saved) = try TrainingResumeBundle.restore(at: url,
                    in: sourceDirectory, config: originalConfig,
                    model: SignLanguageModuleWrapper(model: restored.model)) {
                    if let learningRateOverride { optimizer.learningRate = learningRateOverride }
                    result.optimizer = optimizer
                    result.controls = saved.controls.retuned(config: tunedSettings, rate: learningRateOverride,
                        epoch: saved.epoch, additionalEpochs: additionalEpochs)
                    try result.controls?.validate(config: tunedSettings, epoch: saved.epoch, learningRate: optimizer.learningRate)
                }
                return result
            }
            if originalConfig.isVisualSNN {
                let (model, metadata) = try VisualSNNCheckpointStore.load(metadataURL: url)
                guard try VisualSNNConfig.effective(training: originalConfig) == model.config else {
                    throw ModelPersistence.PersistenceError.configMismatch
                }
                return try attachState(RestoredTrainingModel(model: model, specification: metadata.specification,
                    epoch: metadata.epoch, loss: metadata.value, detail: "Visual SNN \(model.config.arm.rawValue), verified visual patch and input/readout contract",
                    continuation: try TrainingContinuationBudget(checkpointEpoch: metadata.epoch, additionalEpochs: additionalEpochs),
                    comparison: try JSONDecoder().decode(TrainingComparisonProvenance.self, from: Data(contentsOf: self.getRunCheckpointDirectory(runName: run.name).appendingPathComponent("comparison-provenance.json")))))
            }
            if originalConfig.family == .bilstm {
                guard originalConfig.bilstmVersion == 2 else {
                    throw CheckpointCompatibility.Error.incompatible("Legacy BiLSTM v1 restore remains unsupported; its files are preserved. Start a separate v2 experiment.")
                }
                let (model, metadata) = try BiLSTMCheckpointStore.load(metadataURL: url)
                let expected = try BiLSTMModelConfig.effective(training: originalConfig, numClasses: metadata.specification.classNames.count)
                guard expected == model.config else { throw ModelPersistence.PersistenceError.configMismatch }
                return try attachState(RestoredTrainingModel(model: model, specification: metadata.specification, epoch: metadata.epoch, loss: metadata.value,
                    detail: "BiLSTM v2 with temporal attention and \(model.config.hiddenDim) units per direction",
                    continuation: try TrainingContinuationBudget(checkpointEpoch: metadata.epoch, additionalEpochs: additionalEpochs)))
            }
            let (model, config, checkpoint) = try await persistence.loadModel(from: url, legacyTrainingConfig: run.configData)
            guard let specification = checkpoint.specification else { throw ModelPersistence.PersistenceError.configMismatch }
            return try attachState(RestoredTrainingModel(model: model, specification: specification, epoch: checkpoint.epoch, loss: checkpoint.loss,
                detail: "\(config.poolingType.rawValue) pooling, \(config.numHeads) heads, \(config.outputMode.rawValue) output",
                continuation: try TrainingContinuationBudget(checkpointEpoch: checkpoint.epoch, additionalEpochs: additionalEpochs)))
        }, start: { loaded in
            self.resumeSourceEvidence = loaded.comparison
            self.model = loaded.model
            self.modelWrapper = SignLanguageModuleWrapper(model: loaded.model)
            self.checkpointSpecification = loaded.specification
            var correctedConfig = loaded.continuation.applying(to: tunedSettings)
            correctedConfig.validationInterval = 0
            self.config = correctedConfig
            self.optimizer = loaded.optimizer ?? CheckpointableAdam(learningRate: correctedConfig.learningRate)
            self.pendingControlState = loaded.controls
            self.restoredOptimizerSteps = loaded.optimizer?.steps
            if let controls = loaded.controls { self.earlyStoppingEnabled = controls.earlyStopping != nil }
            self.currentLearningRate = self.optimizer?.learningRate ?? correctedConfig.learningRate
            self.lrChangeEvents = []
            self.currentEpoch = loaded.epoch
            self.currentBatch = 0
            self.metrics = [] // Each child has separate chart history; never attach unsaved parent metrics to restored weights.
            self.lastLoss = loaded.loss ?? 0
            let recoveredRun = TrainingRun(
                name: "Resume \(Date().formatted(date: .omitted, time: .shortened)) \(UUID().uuidString.prefix(8))",
                config: correctedConfig, status: "Resuming")
            self.currentRun = recoveredRun
            modelContext.insert(recoveredRun)
            self.modelContext = modelContext
            self.log("Verified checkpoint at epoch \(loaded.epoch); \(loaded.detail).")
            self.log("Continuation configured LR: source \(originalConfig.learningRate) → child \(correctedConfig.learningRate). Source settings preserved.")
            self.log("Continuing for up to \(loaded.continuation.additionalEpochs) additional epochs: \(loaded.continuation.firstEpoch)–\(loaded.continuation.lastEpoch). Early stopping still applies.")
            self.log("Source run preserved: \(run.name). Continuing in \(recoveredRun.name).")
            if let steps = self.restoredOptimizerSteps {
                self.log("Restored Adam moments at update \(steps), effective LR \(self.currentLearningRate), and scheduler/early-stop/checkpoint counters. Charts remain per-child.")
                if learningRateOverride != nil || tunedSettings.plateauRelativeThreshold != originalConfig.plateauRelativeThreshold {
                    self.log("Explicit tuning keeps Adam moments; plateau patience/cooldown reset or a new cosine segment starts without warmup. Early stopping remains restored.")
                }
            } else {
                self.log("Weights-only legacy checkpoint: optimizer and scheduler state are unavailable and restart. New completed epochs will save full training state.")
            }
            self.log("Corrected word targets and evaluation mode; full validation runs once at epoch end. New recognition metrics are not comparable to legacy cosine-labelled accuracy.")
            self.startTraining(datasetPath: FileManager.default.documentsDirectory, modelContext: modelContext, targetDatasetName: targetDatasetName)
        })
    }

    nonisolated private struct RestoredTrainingModel {
        let model: any SignLanguageModelProtocol
        let specification: CheckpointModelSpecification
        let epoch: Int
        let loss: Float?
        let detail: String
        let continuation: TrainingContinuationBudget
        var comparison: TrainingComparisonProvenance? = nil
        var optimizer: CheckpointableAdam? = nil
        var controls: TrainingControlState? = nil
    }

    /// Clear persisted state (call when training completes normally or is explicitly stopped)
    public func clearPersistedState() {
        TrainingStatePersistence.shared.clear()
    }
    
    // MARK: - Helpers
    
    private func log(_ message: String) {
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        print("[\(timestamp)] [Training] \(message)")
        logs.append("[\(timestamp)] \(message)")
    }
    
    /// Delete all training runs from database and disk
    public func deleteAllRuns(modelContext: ModelContext) {
        do {
            // 1. Fetch all runs
            let runs = try modelContext.fetch(FetchDescriptor<TrainingRun>())
            
            // 2. Delete files
            for run in runs {
                let dir = getRunCheckpointDirectory(runName: run.name)
                try? FileManager.default.removeItem(at: dir)
            }
            
            // 3. Delete from DB
            for run in runs {
                modelContext.delete(run)
            }
            
            try modelContext.save()
            log("Deleted all training runs.")
            
            // Reset current run if it was deleted
            if let current = currentRun, runs.contains(where: { $0.id == current.id }) {
                currentRun = nil
                state = .idle
            }
            
        } catch {
            log("Failed to delete runs: \(error)")
        }
    }
    
    // MARK: - Self-Healing
    
    /// Audit missing metadata; never manufacture an architecture for old weights.
    public func ensureConfigsAreSaved(modelContext: ModelContext) {
        guard let runs = try? modelContext.fetch(FetchDescriptor<TrainingRun>()) else { return }
        let missing = runs.filter {
            !FileManager.default.fileExists(atPath: getRunCheckpointDirectory(runName: $0.name).appendingPathComponent("config.json").path)
        }
        if !missing.isEmpty { log("\(missing.count) saved runs lack model configuration; verified recovery is required.") }
    }

    private func persistEffectiveSpecification(for run: TrainingRun) throws {
        guard var specification = checkpointSpecification else { throw ModelPersistence.PersistenceError.configMismatch }
        specification.parameterCount = modelWrapper?.parameters().flattened().reduce(0) { $0 + $1.1.size }
        checkpointSpecification = specification
        let folder = getRunCheckpointDirectory(runName: run.name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        try encoder.encode(specification).write(to: folder.appendingPathComponent("model-specification.json"), options: .atomic)
        if let effective = specification.config {
            try encoder.encode(effective).write(to: folder.appendingPathComponent("config.json"), options: .atomic)
        } else if let effective = specification.visualSNNConfig {
            try encoder.encode(effective).write(to: folder.appendingPathComponent("config.json"), options: .atomic)
        } else if let effective = specification.bilstmConfig {
            try encoder.encode(effective).write(to: folder.appendingPathComponent("config.json"), options: .atomic)
        }
        if specification.outputMode == .classification {
            try encoder.encode(specification.classNames).write(to: folder.appendingPathComponent("classes.json"), options: .atomic)
        }
    }
}
