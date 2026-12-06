import Foundation
import SwiftData
import Combine

@MainActor
class ModelTestingViewModel: ObservableObject {
    @Published var isTesting = false
    @Published var isLoadingCheckpoint = false
    @Published var progress: Double = 0
    @Published var totalTestSamples = 0
    @Published var processedSamples = 0
    @Published var correctPredictions = 0
    @Published var accuracy: Double = 0
    @Published var testResults: [TestResult] = []
    @Published var showingError = false
    @Published var errorMessage = ""
    @Published var currentTestSample: VideoSample?
    @Published var singlePrediction: InferenceEngine.Prediction?
    @Published var isPredictingSingle = false
    @Published var availableCheckpoints: [ModelPersistence.CheckpointInfo] = []
    @Published var selectedCheckpoint: ModelPersistence.CheckpointInfo?
    @Published private(set) var loadedCheckpoint: ModelPersistence.CheckpointInfo?

    private let inferenceEngine: InferenceEngine
    private let modelsDirectory: URL?
    private let datasetName: String?
    private var evaluationCancelled = false
    @Published private(set) var testReport: ModelTestReport?
    @Published private(set) var testReportPath: String?
    @Published private(set) var matchedReports: [ModelTestReport] = []
    var loadedModelDescription: String { inferenceEngine.modelInfo }
    var activeTraining: Bool { TrainingSessionManager.shared.hasLiveWorker || TrainingSessionManager.shared.isPreparingCheckpoint || FlyExperimentGate.isRunning }
    var isReady: Bool { loadedCheckpoint != nil && inferenceEngine.isModelLoaded && !isLoadingCheckpoint }
    var isBusy: Bool { isTesting || isPredictingSingle || isLoadingCheckpoint }
    var skippedSamples: Int { processedSamples - testResults.count }
    var evaluatedSamples: Int { testResults.count }
    var scoreDescription: String { inferenceEngine.scoreDescription }

    struct TestResult: Identifiable {
        let id = UUID()
        let sampleId: UUID
        let expectedLabel: String
        let predictedLabel: String
        let confidence: Float // 0...100 score, not calibrated confidence
        let isCorrect: Bool
        var top5: [String] = []
    }

    init(inferenceEngine: InferenceEngine, modelsDirectory: URL? = nil, datasetName: String? = nil) {
        self.inferenceEngine = inferenceEngine
        self.modelsDirectory = modelsDirectory
        self.datasetName = datasetName
    }
    nonisolated deinit {}

    func fetchCheckpoints() async {
        guard !isBusy, !activeTraining, let modelsDirectory else { return }
        let checkpoints = await ModelPersistence(modelsDirectory: modelsDirectory).listCheckpoints()
        availableCheckpoints = checkpoints
        if let selectedCheckpoint, checkpoints.contains(where: { $0.url == selectedCheckpoint.url }) {
            if loadedCheckpoint?.url != selectedCheckpoint.url { await loadCheckpoint(selectedCheckpoint) }
        } else if let preferred = checkpoints.first(where: { $0.url.lastPathComponent == "best_metadata.json" || $0.url.lastPathComponent == "best" }) ?? checkpoints.first {
            await loadCheckpoint(preferred)
        }
        else {
            inferenceEngine.unload()
            loadedCheckpoint = nil
            selectedCheckpoint = nil
        }
    }

    func loadCheckpoint(_ checkpoint: ModelPersistence.CheckpointInfo) async {
        guard !isBusy, !activeTraining else { return }
        isLoadingCheckpoint = true
        defer { isLoadingCheckpoint = false }
        loadedCheckpoint = nil
        singlePrediction = nil
        resetResults()
        showingError = false
        do {
            try await inferenceEngine.loadModel(from: checkpoint.url)
            loadedCheckpoint = checkpoint
            selectedCheckpoint = checkpoint
        } catch {
            inferenceEngine.unload()
            report("Failed to load checkpoint: \(error.localizedDescription)")
        }
    }

    static func heldOutSamples(_ samples: [VideoSample], datasetName: String?) -> [VideoSample] {
        samples.filter { $0.split == "test" && (datasetName == nil || $0.datasetName == datasetName) }
    }

    private func datasetSamples(_ context: ModelContext) throws -> [VideoSample] {
        try context.fetch(FetchDescriptor<VideoSample>()).filter { datasetName == nil || $0.datasetName == datasetName }
    }

    private func prepareVocabulary(_ samples: [VideoSample]) throws {
        let targets = samples.compactMap { try? TrainingWordTarget.resolve($0, requiresEmbedding: inferenceEngine.requiresStoredEmbeddings) }
        try inferenceEngine.configureStoredVocabulary(targets)
    }

    func startEvaluation(modelContext: ModelContext) async {
        guard !isBusy, !activeTraining else { return }
        guard isReady else { report("Load a valid checkpoint before evaluating."); return }
        isTesting = true
        evaluationCancelled = false
        resetResults()
        defer { isTesting = false }
        do {
            let all = try datasetSamples(modelContext)
            let samples = Self.heldOutSamples(all, datasetName: datasetName)
            guard !samples.isEmpty else {
                throw TrainingEvaluationError.invalid("No saved test split exists for this dataset. Random training or validation samples will not be used as a test set.")
            }
            try prepareVocabulary(all)
            totalTestSamples = samples.count
            var reportRows: [ModelTestReport.Row] = [], forwardTimes: [Double] = [], preprocessingTimes: [Double] = []
            for sample in samples {
                guard !evaluationCancelled, !Task.isCancelled else { break }
                do {
                    let target = try TrainingWordTarget.resolve(sample, requiresEmbedding: inferenceEngine.requiresStoredEmbeddings)
                    guard inferenceEngine.vocabulary.contains(target.name) else {
                        throw TrainingEvaluationError.invalid("The clip's word is outside this checkpoint's vocabulary.")
                    }
                    let frames = try loadFrames(sample)
                    let prediction = try await inferenceEngine.predict(frames: frames, topK: 5)
                    let correct = prediction.label == target.name
                    testResults.append(TestResult(sampleId: sample.id, expectedLabel: target.name,
                        predictedLabel: prediction.label, confidence: prediction.confidence, isCorrect: correct, top5: prediction.topK.map(\.label)))
                    reportRows.append(.init(sampleID: sample.id.uuidString, expected: target.name,
                        predicted: prediction.label, top5: prediction.topK.map(\.label), inputSHA256: inferenceEngine.lastInputSHA256))
                    forwardTimes.append(inferenceEngine.lastForwardSeconds); preprocessingTimes.append(inferenceEngine.lastPreprocessingSeconds)
                    if correct { correctPredictions += 1 }
                } catch {
                    // A skipped clip never enters the accuracy denominator.
                    print("[ModelTesting] Skipped \(sample.id): \(error.localizedDescription)")
                }
                processedSamples += 1
                progress = Double(processedSamples) / Double(totalTestSamples)
                if evaluatedSamples > 0 { accuracy = Double(correctPredictions) / Double(evaluatedSamples) * 100 }
                await Task.yield()
            }
            if !evaluationCancelled, !Task.isCancelled, !reportRows.isEmpty, let checkpoint = loadedCheckpoint {
                let folder = checkpoint.url.hasDirectoryPath ? checkpoint.url : checkpoint.url.deletingLastPathComponent()
                let evidenceURL = folder.appendingPathComponent("comparison-provenance.json")
                let evidence = try? JSONDecoder().decode(TrainingComparisonProvenance.self, from: Data(contentsOf: evidenceURL))
                let metadataURL = checkpoint.url.hasDirectoryPath ? checkpoint.url.appendingPathComponent("checkpoint.json") : checkpoint.url
                let warmed = forwardTimes.dropFirst()
                let report = ModelTestReport(version: 1, family: inferenceEngine.specification?.family ?? "unknown",
                    modelDescription: inferenceEngine.modelInfo, arm: inferenceEngine.specification?.visualSNNConfig?.arm.rawValue,
                    checkpointSHA256: try CheckpointCompatibility.fingerprint(metadataURL), comparisonIdentity: try evidence?.fingerprint,
                    vocabulary: inferenceEngine.vocabulary, vocabularySHA256: inferenceEngine.currentVocabularySHA256,
                    rows: reportRows, total: totalTestSamples, skipped: skippedSamples, epoch: checkpoint.epoch,
                    meanPreprocessingSeconds: preprocessingTimes.reduce(0,+)/Double(preprocessingTimes.count),
                    warmedMeanForwardSeconds: warmed.isEmpty ? nil : warmed.reduce(0,+)/Double(warmed.count),
                    thermal: SNNDeviceContext.thermal, createdAt: Date())
                self.testReport = report
                let output = folder.appendingPathComponent("test-report-\(UUID().uuidString).json")
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
                try encoder.encode(report).write(to: output, options: .atomic)
                self.testReportPath = output.path
                self.matchedReports = Self.comparableReports(to: report, under: folder.deletingLastPathComponent())
            }
            if evaluatedSamples == 0, !evaluationCancelled {
                throw TrainingEvaluationError.invalid("No test clips had usable word targets and readable feature frames; no accuracy was recorded.")
            }
        } catch { report(error.localizedDescription) }
    }

    func cancelEvaluation() { evaluationCancelled = true }

    func pickRandomOneOffSample(modelContext: ModelContext) {
        guard !isBusy else { return }
        currentTestSample = nil
        singlePrediction = nil
        do {
            let samples = Self.heldOutSamples(try datasetSamples(modelContext), datasetName: datasetName)
            guard let sample = samples.randomElement() else {
                throw TrainingEvaluationError.invalid("No saved test samples exist for this dataset.")
            }
            currentTestSample = sample
        } catch { report(error.localizedDescription) }
    }

    func testSingleSample(modelContext: ModelContext) async {
        guard !isBusy, let sample = currentTestSample else { return }
        guard isReady else { report("Load a valid checkpoint first."); return }
        isPredictingSingle = true
        singlePrediction = nil
        defer { isPredictingSingle = false }
        do {
            try prepareVocabulary(datasetSamples(modelContext))
            let target = try TrainingWordTarget.resolve(sample, requiresEmbedding: inferenceEngine.requiresStoredEmbeddings)
            guard inferenceEngine.vocabulary.contains(target.name) else {
                throw TrainingEvaluationError.invalid("The clip's word is outside this checkpoint's vocabulary.")
            }
            singlePrediction = try await inferenceEngine.predict(frames: loadFrames(sample), topK: 5)
        } catch { report("Prediction failed: \(error.localizedDescription)") }
    }

    private func loadFrames(_ sample: VideoSample) throws -> [FrameFeatures] {
        guard let features = sample.featureSets.first(where: {
            $0.modelName.localizedCaseInsensitiveContains("vision") || $0.modelName.localizedCaseInsensitiveContains("mediapipe")
        }) else { throw TrainingEvaluationError.invalid("No pose feature set exists for this clip.") }
        return try FeatureFileManager.shared.loadFeatures(at: features.filePath)
    }

    static func comparableReports(to current: ModelTestReport, under root: URL) -> [ModelTestReport] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return [] }
        var reports: [ModelTestReport] = []
        for case let url as URL in enumerator where url.lastPathComponent.hasPrefix("test-report-") && url.pathExtension == "json" {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 5 * 1024 * 1024,
                  let data = try? Data(contentsOf: url), let report = try? JSONDecoder().decode(ModelTestReport.self, from: data),
                  current.permitsRanking(with: report) else { continue }
            reports.append(report)
        }
        // One latest completed evaluation per checkpoint, then order by top-1.
        let latest = Dictionary(grouping: reports, by: \.checkpointSHA256).values.compactMap { $0.max { $0.createdAt < $1.createdAt } }
        return latest.sorted { $0.top1 == $1.top1 ? $0.createdAt > $1.createdAt : $0.top1 > $1.top1 }
    }

    private func resetResults() {
        totalTestSamples = 0
        processedSamples = 0
        correctPredictions = 0
        accuracy = 0
        progress = 0
        testResults = []
        testReport = nil
        testReportPath = nil
        matchedReports = []
    }

    private func report(_ message: String) {
        errorMessage = message
        showingError = true
    }
}
