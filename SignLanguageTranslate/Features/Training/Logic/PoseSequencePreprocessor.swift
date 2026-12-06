import Foundation

/// The existing training transform, shared verbatim with evaluation.
nonisolated enum PoseSequencePreprocessor {
    static let maxFrames = 60
    static let featureDim = 180

    /// Converts raw [FrameFeatures] into a flat array of floats with Temporally Resampling and Augmentation
    /// Format: [TotalFrames * FeatureDim] (Row-major compatible)
    static func process(_ frames: [FrameFeatures], augment: Bool, temporalAugment: Bool) -> [Float] {
        // 1. Temporal Augmentation (Random Window / Sliding Window)
        var sourceFrames = frames
        
        // Temporal sliding window is allowed if GLOBAL augment is on OR specific temporal augment logic is preferred.
        // But usually temporal augmentation is a subset of general augmentation.
        // Here we require BOTH (augment=true AND temporalAugmented=true) to apply it,
        // OR we treat temporalAugment as an override?
        // Let's assume 'augment' controls geometric, and 'temporalAugment' controls temporal.
        // Users often want both. Use 'augment' as master switch? Or separate?
        // User asked to make it configurable. If 'augmentData' is ON, we usually want both.
        // But if user disables 'temporalAugmentation' config, we should skip this block even if augmentData is ON.
        if augment && temporalAugment {
            // Randomly crop 85% - 100% of the video duration
            // This acts like a sliding window trained on different partial segments
            let minDuration = 0.85
            let cropFactor = Double.random(in: minDuration...1.0)
            
            if cropFactor < 1.0 {
                let cropCount = Int(Double(frames.count) * cropFactor)
                let maxStartIndex = frames.count - cropCount
                
                if maxStartIndex > 0 {
                    let startIndex = Int.random(in: 0...maxStartIndex)
                    sourceFrames = Array(frames[startIndex..<(startIndex + cropCount)])
                }
            }
        }
        
        // 2. Temporal Normalization (Framerate Independence)
        // Instead of truncating/padding, we resample to exactly maxFrames.
        var processedFrames = TimeResampler.resample(sourceFrames, targetCount: Self.maxFrames)
        
        // 2. Augmentation (Geometric Robustness)
        if augment {
            // PoseAugmenter is thread-safe (static structs)
            processedFrames = PoseAugmenter.augment(frames: processedFrames)
        }
        
        // 3. Flatten (Serialize)
        var flatData = [Float]()
        flatData.reserveCapacity(Self.maxFrames * Self.featureDim)
        
        for frame in processedFrames {
            flatData.append(contentsOf: serializeFrame(frame))
        }
        
        // Note: Resampler guarantees count == maxFrames, so no padding needed usually.
        // But safeguard just in case:
        let currentCount = flatData.count
        let expectedCount = Self.maxFrames * Self.featureDim
        
        if currentCount < expectedCount {
             flatData.append(contentsOf: Array(repeating: 0.0, count: expectedCount - currentCount))
        }
        
        return flatData
    }
    
    /// Serializes a single frame into [Float] (180 values) with normalization (centering)
    private static func serializeFrame(_ frame: FrameFeatures) -> [Float] {
        var params = [Float]()
        params.reserveCapacity(Self.featureDim) // 180
        
        // 1. Find Center (Neck) to normalize position
        // This makes the model invariant to where the person is standing in the frame
        var offsetX: Float = 0
        var offsetY: Float = 0
        
        if let neck = frame.body.first(where: { $0.id == "neck" }) ?? frame.body.first(where: { $0.id == "nose" }) {
            offsetX = neck.x
            offsetY = neck.y
        }
        
        // Helper to append points, applying offset
        func appendPoints(_ points: [UnifiedKeypoint]?, expected: Int) {
            if let pts = points {
                for p in pts {
                    // Normalize: Center around 0.5 (relative to neck)
                    // If p.x is 0.6 and neck is 0.5 -> new x is 0.6 - 0.5 = 0.1.
                    // We might want to keep it in 0...1 range or just centered around 0.
                    // Let's center around 0.
                    let nx = p.x - offsetX
                    let ny = p.y - offsetY
                    
                    params.append(nx)
                    params.append(ny)
                    params.append(p.confidence)
                }
                // If detected points < expected (e.g. occlusion?), pad remaining
                let extractedCount = pts.count
                if extractedCount < expected {
                    let missing = expected - extractedCount
                    params.append(contentsOf: Array(repeating: 0.0, count: missing * 3))
                }
            } else {
                // Entire group missing
                params.append(contentsOf: Array(repeating: 0.0, count: expected * 3))
            }
        }
        
        // Body (18 points)
        appendPoints(frame.body, expected: 18)
        
        // Left Hand (21 points)
        appendPoints(frame.leftHand, expected: 21)
        
        // Right Hand (21 points)
        appendPoints(frame.rightHand, expected: 21)
        
        // Total should be exactly 180. If model has different counts, this needs adjustment.
        // Vision Pose has specific counts. We assume UnifiedKeypoint input is normalized.
        
        // Ensure strictly featureDim size (truncate or pad if logic logic was off)
        if params.count > Self.featureDim {
            return Array(params.prefix(Self.featureDim))
        } else if params.count < Self.featureDim {
            return params + Array(repeating: 0.0, count: Self.featureDim - params.count)
        }
        
        return params
    }
    
}
