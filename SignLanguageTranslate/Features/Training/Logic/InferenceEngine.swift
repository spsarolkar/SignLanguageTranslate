import Foundation
import Combine
import MLX
import MLXNN
import NaturalLanguage

/// Inference engine for sign language recognition
///
/// Handles real-time prediction from pose sequences to text labels.
/// Uses the trained SignLanguageModel to generate embeddings and matches
/// them against a vocabulary of known signs.
///
/// ## Usage
/// ```swift
/// let engine = InferenceEngine()
/// try await engine.loadModel()
///
/// let prediction = try await engine.predict(frames: poseFrames)
/// print("Predicted sign: \(prediction.label) (\(prediction.confidence)%)")
/// ```
public class InferenceEngine: ObservableObject {

    // MARK: - Types

    public struct Prediction: Sendable {
        public let label: String
        public let confidence: Float
        public let embedding: [Float]
        public let topK: [(label: String, confidence: Float)]
    }

    public enum InferenceError: LocalizedError {
        case modelNotLoaded
        case invalidInput(String)
        case vocabularyEmpty
        case predictionFailed(String)

        public var errorDescription: String? {
            switch self {
            case .modelNotLoaded:
                return "Model not loaded. Call loadModel() first."
            case .invalidInput(let msg):
                return "Invalid input: \(msg)"
            case .vocabularyEmpty:
                return "Vocabulary is empty. Add labels before prediction."
            case .predictionFailed(let msg):
                return "Prediction failed: \(msg)"
            }
        }
    }

    // MARK: - Published State

    @Published public private(set) var isModelLoaded = false
    @Published public private(set) var isProcessing = false
    @Published public private(set) var lastPrediction: Prediction?
    @Published public private(set) var vocabulary: [String] = []

    // MARK: - Properties

    private(set) var lastForwardSeconds: Double = 0
    private(set) var lastPreprocessingSeconds: Double = 0
    private(set) var lastInputSHA256 = ""
    var currentVocabularySHA256: String {
        let ordered = vocabulary.map { labelEmbeddings[$0] ?? [] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return TrainingComparisonProvenance.digest((try? encoder.encode(ordered)) ?? Data())
    }
    private var wrapper: SignLanguageModuleWrapper?
    private(set) var specification: CheckpointModelSpecification?
    public private(set) var loadedCheckpointURL: URL?
    var isClassifier: Bool { specification?.outputMode == .classification }
    var scoreDescription: String { isClassifier ? "Class score (softmax; uncalibrated)" : "Similarity score (not a probability)" }
    var requiresStoredEmbeddings: Bool { !isClassifier }
    var usesEvaluationMode: Bool { wrapper?.namedModules().allSatisfy { !$0.1.training } == true }
    private var loadID = UUID()
    private var config: SignLanguageModelConfig?
    private var labelEmbeddings: [String: [Float]] = [:]
    private let persistence = ModelPersistence()

    // MARK: - Initialization

    public init() {}
    nonisolated deinit {}

    // MARK: - Model Loading

    /// Load the preferred checkpoint without guessing a model family.
    public func loadModel() async throws {
        guard let url = await persistence.preferredCheckpointURL() else {
            unload()
            throw InferenceError.modelNotLoaded
        }
        try await loadModel(from: url)
    }

    func unload() {
        loadID = UUID()
        wrapper = nil
        config = nil
        specification = nil
        loadedCheckpointURL = nil
        isModelLoaded = false
        lastPrediction = nil
        clearVocabulary()
    }

    /// A failed selection must never leave a previous checkpoint usable.
    public func loadModel(from url: URL) async throws {
        let claim = UUID()
        guard DeviceComputeLease.shared.acquire(claim) else { throw DeviceComputeError.busy }
        defer { DeviceComputeLease.shared.release(claim) }
        unload()
        let request = loadID
        let loadedModel: any SignLanguageModelProtocol
        let recorded: CheckpointModelSpecification
        switch try InferenceCheckpointFamily.read(at: url) {
        case .visualSNN, .visualSNNV2:
            let (model, metadata) = try VisualSNNCheckpointStore.load(metadataURL: url)
            loadedModel = model
            recorded = metadata.specification
        case .bilstmV2:
            let (model, metadata) = try BiLSTMCheckpointStore.load(metadataURL: url)
            loadedModel = model
            recorded = metadata.specification
        case .transformer:
            let (model, _, checkpoint) = try await persistence.loadModel(from: url)
            guard let saved = checkpoint.specification else {
                throw InferenceError.predictionFailed("Checkpoint has no verified model specification.")
            }
            loadedModel = model
            recorded = saved
        }
        guard request == loadID, !Task.isCancelled else { throw CancellationError() }
        let loadedWrapper = SignLanguageModuleWrapper(model: loadedModel)
        loadedWrapper.train(false)
        wrapper = loadedWrapper
        specification = recorded
        config = recorded.config
        loadedCheckpointURL = url
        if isClassifier { vocabulary = recorded.classNames }
        isModelLoaded = true
    }

    /// Test uses the same persisted word targets as training, never regenerated
    /// NaturalLanguage vectors or a vocabulary containing only the answer.
    func configureStoredVocabulary(_ targets: [TrainingWordTarget]) throws {
        guard isModelLoaded else { throw InferenceError.modelNotLoaded }
        if isClassifier {
            vocabulary = specification?.classNames ?? []
            guard !vocabulary.isEmpty else { throw InferenceError.vocabularyEmpty }
            return
        }
        clearVocabulary()
        let all = try TrainingVocabulary(targets: targets)
        let byWord = Dictionary(uniqueKeysWithValues: zip(all.words, all.embeddings))
        let candidates = specification?.classNames.isEmpty == false ? specification!.classNames : all.words
        guard !candidates.isEmpty, Set(candidates).count == candidates.count, candidates.allSatisfy({ name in
            guard let vector = byWord[name] else { return false }
            return vector.count == 384 && vector.allSatisfy(\.isFinite) && vector.contains { $0 != 0 }
        }) else {
            throw InferenceError.invalidInput("The dataset lacks stored embeddings for the checkpoint's full word vocabulary.")
        }
        labelEmbeddings = Dictionary(uniqueKeysWithValues: candidates.map { ($0, byWord[$0]!) })
        vocabulary = candidates
    }

    // MARK: - Vocabulary Management

    /// Add a label to the vocabulary with its text embedding
    public func addLabel(_ label: String) async {
        guard !isClassifier, labelEmbeddings[label] == nil else { return }

        // Generate text embedding using NaturalLanguage
        if let embedding = generateTextEmbedding(for: label) {
            labelEmbeddings[label] = embedding
            vocabulary = Array(labelEmbeddings.keys).sorted()
            print("[InferenceEngine] Added label: \(label)")
        }
    }

    /// Add multiple labels
    public func addLabels(_ labels: [String]) async {
        for label in labels {
            await addLabel(label)
        }
    }

    /// Load labels from a dataset
    public func loadLabelsFromDataset(_ samples: [VideoSample]) async {
        let uniqueLabels = Set(samples.compactMap { $0.wordName })
        await addLabels(Array(uniqueLabels))
    }

    /// Clear all labels
    public func clearVocabulary() {
        labelEmbeddings.removeAll()
        vocabulary.removeAll()
    }

    // MARK: - Prediction

    /// Predict from exactly the non-augmented training representation.
    public func predict(frames: [FrameFeatures], topK: Int = 5) async throws -> Prediction {
        let claim = UUID()
        guard DeviceComputeLease.shared.acquire(claim) else { throw DeviceComputeError.busy }
        defer { DeviceComputeLease.shared.release(claim) }
        guard isModelLoaded else { throw InferenceError.modelNotLoaded }
        guard !frames.isEmpty else { throw InferenceError.invalidInput("No frames provided") }
        let preprocessingStarted = Date()
        let values = PoseSequencePreprocessor.process(frames, augment: false, temporalAugment: false)
        guard values.allSatisfy(\.isFinite) else { throw InferenceError.invalidInput("Non-finite pose values") }
        let input = MLXArray(values, [1, 60, 180])
        lastPreprocessingSeconds = Date().timeIntervalSince(preprocessingStarted)
        lastInputSHA256 = values.withUnsafeBytes { TrainingComparisonProvenance.digest(Data($0)) }
        return try infer(inputs: input, topK: topK)[0]
    }

    public func predictBatch(inputs: MLXArray) async throws -> [Prediction] {
        let claim = UUID()
        guard DeviceComputeLease.shared.acquire(claim) else { throw DeviceComputeError.busy }
        defer { DeviceComputeLease.shared.release(claim) }
        return try infer(inputs: inputs, topK: 5)
    }

    private func infer(inputs: MLXArray, topK: Int) throws -> [Prediction] {
        guard isModelLoaded, let wrapper else { throw InferenceError.modelNotLoaded }
        guard !vocabulary.isEmpty else { throw InferenceError.vocabularyEmpty }
        guard inputs.ndim == 3, inputs.dim(0) > 0, inputs.dim(1) == 60, inputs.dim(2) == 180 else {
            throw InferenceError.invalidInput("Expected [batch, 60, 180] pose values.")
        }
        isProcessing = true
        defer { isProcessing = false }
        wrapper.train(false)
        let forwardStarted = Date()
        let output = wrapper(inputs)
        eval(output)
        lastForwardSeconds = Date().timeIntervalSince(forwardStarted)
        let width = isClassifier ? vocabulary.count : 384
        guard output.shape == [inputs.dim(0), width] else {
            throw InferenceError.predictionFailed("Output shape differs from the recorded model.")
        }
        let values = output.asArray(Float.self)
        guard values.allSatisfy(\.isFinite) else { throw InferenceError.predictionFailed("Non-finite model output") }
        let classScores = isClassifier ? softmax(output, axis: -1).asArray(Float.self) : []
        var predictions: [Prediction] = []
        for row in 0..<inputs.dim(0) {
            let vector = Array(values[(row * width)..<((row + 1) * width)])
            let matches: [(String, Float)]
            if isClassifier {
                let offset = row * width
                let ranked = vocabulary.indices.sorted {
                    classScores[offset + $0] == classScores[offset + $1] ? $0 < $1 : classScores[offset + $0] > classScores[offset + $1]
                }
                matches = ranked.prefix(max(1, topK)).map { (vocabulary[$0], classScores[offset + $0] * 100) }
            } else { matches = findClosestLabels(embedding: vector, topK: max(1, topK)) }
            guard let best = matches.first else { throw InferenceError.predictionFailed("No matches found") }
            predictions.append(Prediction(label: best.0, confidence: best.1,
                embedding: isClassifier ? [] : vector, topK: matches))
        }
        lastPrediction = predictions.last
        return predictions
    }

    // MARK: - Private Helpers

    /// Standard embedding dimension (must match Label.embeddingDimension and model outputDim)
    private static let embeddingDimension = 384

    private func generateTextEmbedding(for text: String) -> [Float]? {
        guard let embedding = NLEmbedding.wordEmbedding(for: .english) else {
            return nil
        }

        let targetDim = Self.embeddingDimension

        // Try to get embedding for the text
        if let vector = embedding.vector(for: text.lowercased()) {
            return normalizeEmbedding(vector.map { Float($0) }, toDimension: targetDim)
        }

        // Fallback: average of individual words for phrases
        let words = text.lowercased().split(separator: " ")
        var combined: [Double] = []
        var count = 0

        for word in words {
            if let vector = embedding.vector(for: String(word)) {
                if combined.isEmpty {
                    combined = vector
                } else {
                    for (i, v) in vector.enumerated() where i < combined.count {
                        combined[i] += v
                    }
                }
                count += 1
            }
        }

        if count > 0 {
            let averaged = combined.map { Float($0 / Double(count)) }
            return normalizeEmbedding(averaged, toDimension: targetDim)
        }

        return nil
    }

    /// Normalizes an embedding to a target dimension and L2-normalizes it
    private func normalizeEmbedding(_ embedding: [Float], toDimension targetDim: Int) -> [Float] {
        var result: [Float]

        if embedding.count < targetDim {
            // Pad with zeros
            result = embedding + Array(repeating: 0.0, count: targetDim - embedding.count)
        } else if embedding.count > targetDim {
            // Truncate
            result = Array(embedding.prefix(targetDim))
        } else {
            result = embedding
        }

        // L2 normalize
        let norm = sqrt(result.reduce(0) { $0 + $1 * $1 })
        if norm > 0 {
            result = result.map { $0 / norm }
        }

        return result
    }

    private func findClosestLabels(embedding: [Float], topK: Int) -> [(String, Float)] {
        var similarities: [(String, Float)] = []

        for (label, labelEmb) in labelEmbeddings {
            let similarity = cosineSimilarity(embedding, labelEmb)
            similarities.append((label, similarity))
        }

        // Sort by similarity descending
        similarities.sort { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }

        // Convert to confidence percentage (0-100)
        return similarities.prefix(topK).map { ($0.0, max(0, $0.1) * 100) }
    }

    private func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }

        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0

        for i in 0..<a.count {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }

        let denom = sqrt(normA) * sqrt(normB)
        return denom > 0 ? dot / denom : 0
    }
}

// MARK: - Real-Time Inference

extension InferenceEngine {

    /// Stream predictions from a sequence of frames (for real-time use)
    public func streamPredictions(
        frameStream: AsyncStream<FrameFeatures>,
        windowSize: Int = 30,
        stride: Int = 10
    ) -> AsyncStream<Prediction> {
        AsyncStream { continuation in
            Task {
                var buffer: [FrameFeatures] = []

                for await frame in frameStream {
                    buffer.append(frame)

                    // Process when we have enough frames
                    if buffer.count >= windowSize {
                        do {
                            let prediction = try await predict(frames: buffer, topK: 3)
                            continuation.yield(prediction)
                        } catch {
                            print("[InferenceEngine] Prediction error: \(error)")
                        }

                        // Slide window
                        buffer = Array(buffer.suffix(windowSize - stride))
                    }
                }

                // Process remaining frames
                if !buffer.isEmpty {
                    do {
                        let prediction = try await predict(frames: buffer, topK: 3)
                        continuation.yield(prediction)
                    } catch {
                        print("[InferenceEngine] Final prediction error: \(error)")
                    }
                }

                continuation.finish()
            }
        }
    }
}

// MARK: - Model Info

extension InferenceEngine {

    /// Get information about the loaded model
    public var modelInfo: String {
        if let visual = specification?.visualSNNConfig {
            return "Visual SNN v\(visual.version) · \(visual.arm.rawValue) · spatial heatmaps + \(visual.version == 1 ? "T4/T5" : "central readout") + static pose · 384 embedding values · \(vocabulary.count) words"
        }
        if let recurrent = specification?.bilstmConfig {
            return "BiLSTM v2 · \(recurrent.numLayers) layer(s) · \(recurrent.hiddenDim) units/direction · \(recurrent.outputMode.rawValue) · \(vocabulary.count) words"
        }
        guard let config else { return "No model loaded" }

        return """
        Model Configuration:
        - Input Dim: \(config.inputDim)
        - Model Dim: \(config.modelDim)
        - Output Dim: \(config.outputDim)
        - Layers: \(config.numLayers)
        - Heads: \(config.numHeads)
        - Pooling: \(config.poolingType.rawValue)
        - Vocabulary Size: \(vocabulary.count)
        """
    }
}
