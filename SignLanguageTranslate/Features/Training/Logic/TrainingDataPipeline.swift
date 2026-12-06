import Foundation
import SwiftData
import MLX

/// A specialized loader that converts extracted FeatureSets into MLX tensors for training.
/// Handles normalization, padding, and batching.
actor TrainingDataPipeline {
    
    // MARK: - Constants
    
    /// Maximum number of frames to preserve per sample (temporal dim)
    static let maxFrames = 60
    
    /// Total features per frame: Body (18) + LeftHand (21) + RightHand (21) = 60 points * 3 dims (x,y,z) = 180
    static let featureDim = 180
    
    // MARK: - Types
    
    struct TrainingBatch {
        /// Shape: [Batch, Time, Features] type: float32
        let inputs: MLXArray
        
        /// Shape: [Batch, EmbeddingDim] type: float32
        let targets: MLXArray
        
        /// Original Video IDs in this batch (for debugging)
        let videoIds: [UUID]
        
        /// Shape: [Batch] type: int32 (Optional, for classification)
        let labels: MLXArray?
    }
    
    /// Sendable representation of a sample for safe cross-actor passing
    struct SampleInfo: Sendable {
        let id: UUID
        let featurePath: URL
        let embedding: [Float]
        let labelIndex: Int? // Optional class index for classification
        let split: String? // "train", "validation", or "test"
    }
    
    /// Stable batch membership for paired visual/control runs, independent of
    /// SwiftData fetch order. Existing callers retain their historical shuffle.
    nonisolated static func seededOrder(_ samples: [SampleInfo], seed: UInt64) -> [SampleInfo] {
        var result = samples.sorted { $0.id.uuidString < $1.id.uuidString }
        guard result.count > 1 else { return result }
        var random = FlyRandom(state: seed)
        for index in stride(from: result.count - 1, through: 1, by: -1) {
            result.swapAt(index, Int(random.next() % UInt64(index + 1)))
        }
        return result
    }

    // MARK: - Properties
    
    private let context: ModelContext
    
    // MARK: - Initialization
    
    init(modelContext: ModelContext) {
        self.context = modelContext
    }
    
    // MARK: - Public API
    
    /// Loads training data, processes it, and yields batches asynchronously.
    /// - Parameters:
    ///   - samples: The list of SampleInfo to train on
    ///   - batchSize: Number of samples per batch
    ///   - shuffle: Whether to shuffle the data before batching
    /// - Returns: An async stream of TrainingBatch
    func batchStream(samples: [SampleInfo], batchSize: Int, shuffle: Bool = true, augment: Bool = false, temporalAugment: Bool = true, shuffleSeed: UInt64? = nil,
                     waitForWork: (@Sendable () async -> Bool)? = nil) -> AsyncStream<TrainingBatch> {
        AsyncStream { continuation in
            let producer = Task {
                var processingSamples = samples
                if shuffle {
                    if let shuffleSeed { processingSamples = Self.seededOrder(processingSamples, seed: shuffleSeed) }
                    else { processingSamples.shuffle() }
                }
                
                // Process in chunks (Manual stride)
                var startIndex = 0
                while startIndex < processingSamples.count {
                    guard !Task.isCancelled else { break }
                    if let waitForWork, !(await waitForWork()) { break }
                    let endIndex = min(startIndex + batchSize, processingSamples.count)
                    let batchSamples = processingSamples[startIndex..<endIndex]
                    startIndex = endIndex
                    
                    // Parallel Load & Process
                    // Use TaskGroup to load files and process CPU tasks concurrently
                    let batchData: [(inputs: [Float], targets: [Float], label: Int?, id: UUID)] = await withTaskGroup(of: (inputs: [Float], targets: [Float], label: Int?, id: UUID)?.self) { group in
                        for sample in batchSamples {
                            group.addTask {
                                guard let features = await self.loadFeatures(at: sample.featurePath), !features.isEmpty else {
                                    return nil
                                }
                                
                                // Process (CPU)
                                let processedInput = self.processFeatures(features, augment: augment, temporalAugment: temporalAugment)
                                

                                
                                return (processedInput, sample.embedding, sample.labelIndex, sample.id)
                            }
                        }
                        
                        var results: [(inputs: [Float], targets: [Float], label: Int?, id: UUID)] = []
                        for await result in group {
                            if let val = result {
                                results.append(val)
                            }
                        }
                        return results
                    }
                    
                    if batchData.isEmpty { continue }
                    guard !Task.isCancelled else { break }
                    if let waitForWork, !(await waitForWork()) { break }
                    
                    // Separate into columns
                    let inputs = batchData.map { $0.inputs }
                    let targets = batchData.map { $0.targets }
                    let labelIndices = batchData.map { $0.label }
                    let ids = batchData.map { $0.id }
                    
                    let batch = createBatch(inputs: inputs, targets: targets, labels: labelIndices, ids: ids)
                    continuation.yield(batch)
                }
                
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }
    
    // MARK: - Private Processing
    
    private func loadFeatures(at url: URL) async -> [FrameFeatures]? {
        do {
            // FIX: Load directly from absolute URL. 
            // FeatureFileManager.loadFeatures(at:) expects a relative path and prepends the directory, causing double pathing.
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            return try decoder.decode([FrameFeatures].self, from: data)
        } catch {
            print("[Pipeline] Failed to load features from \(url): \(error)")
            return nil
        }
    }
    
    nonisolated private func processFeatures(_ frames: [FrameFeatures], augment: Bool, temporalAugment: Bool) -> [Float] {
        PoseSequencePreprocessor.process(frames, augment: augment, temporalAugment: temporalAugment)
    }

    /// Target embedding dimension - must match model outputDim (384 for InferenceEngine compatibility)
    static let targetEmbeddingDim = 384

    private func createBatch(inputs: [[Float]], targets: [[Float]], labels: [Int?], ids: [UUID]) -> TrainingBatch {
        // Inputs: [Batch, Time * Features] -> Reshape [Batch, Time, Features]
        let flatInputs = inputs.flatMap { $0 }
        let batchSize = inputs.count

        // MLXArray init(array, shape) -- no labels
        let inputTensor = MLXArray(flatInputs, [batchSize, Self.maxFrames, Self.featureDim])

        // Targets: [Batch, EmbeddingDim]
        // Pad or truncate embeddings to match model output dimension (384)
        let paddedTargets: [[Float]] = targets.map { embedding in
            if embedding.count < Self.targetEmbeddingDim {
                // Pad with zeros
                return embedding + Array(repeating: 0.0, count: Self.targetEmbeddingDim - embedding.count)
            } else if embedding.count > Self.targetEmbeddingDim {
                // Truncate
                return Array(embedding.prefix(Self.targetEmbeddingDim))
            }
            return embedding
        }

        let flatTargets = paddedTargets.flatMap { $0 }
        let targetTensor = MLXArray(flatTargets, [batchSize, Self.targetEmbeddingDim])

        // Labels: [Batch]
        var labelTensor: MLXArray? = nil
        // If ANY label is missing, we might assume embedding mode, but good to handle mixed safely.
        // For now, assume if one has label, all should.
        let validLabels = labels.compactMap { $0 }
        if validLabels.count == batchSize {
            labelTensor = MLXArray(validLabels.map { Int32($0) })
        }

        return TrainingBatch(inputs: inputTensor, targets: targetTensor, videoIds: ids, labels: labelTensor)
    }
}
