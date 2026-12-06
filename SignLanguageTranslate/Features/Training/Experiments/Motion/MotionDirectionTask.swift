import Foundation

nonisolated enum MotionSplit: String, CaseIterable, Sendable {
    case train, validation, test
    var count: Int { self == .train ? 128 : 64 }
    var salt: UInt64 { switch self { case .train: return 101; case .validation: return 202; case .test: return 303 } }
}

nonisolated struct MotionRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / 9007199254740992 }
}

nonisolated struct MotionClip: Sendable {
    let id: String
    let label: Int // right, left, down, up in image coordinates
    let speed: Double
    let contrast: Double
    let frames: [Float]
    func reversingFrames() -> Self {
        let values = (0..<18).reversed().flatMap { Array(frames[($0 * 1024)..<(($0 + 1) * 1024)]) }
        return Self(id: id + "/reversed-original-label", label: label, speed: speed, contrast: contrast, frames: values)
    }
}

nonisolated enum MotionDirectionTask {
    static let description = "32x32 gray Gaussian dot, sigma1.8, background0.02;18 frames. Train centers +/-2px, speed0.65...0.80px/frame, contrast0.70...0.90; validation center offsets +/-2.5...3.5, speed0.85...0.95, contrast0.60...0.70; test center offsets +/-4...5, speed1.00...1.10, contrast0.45...0.60. Balanced right/left/down/up. Reversal retains original labels. Frozen unsigned normalized wiring, drive2, decay0.8, recurrence0.3, threshold1, unit-norm readout features. Artificial L1-intensity/L2-ON/L3-OFF sampling bypasses photoreceptors."

    static func clip(seed: UInt64, split: MotionSplit, index: Int) -> MotionClip {
        precondition((0..<split.count).contains(index))
        var rng = MotionRNG(state: seed ^ (split.salt &* 0x9e3779b97f4a7c15) ^ (UInt64(index) &* 0xbf58476d1ce4e5b9))
        func offset(_ rng: inout MotionRNG) -> Double {
            if split == .train { return (rng.unit() * 2 - 1) * 2 }
            return (rng.unit() < 0.5 ? -1 : 1) * ((split == .validation ? 2.5 : 4) + rng.unit())
        }
        let cx = 15.5 + offset(&rng), cy = 15.5 + offset(&rng)
        let speed = split == .train ? 0.65 + 0.15 * rng.unit() : (split == .validation ? 0.85 : 1.0) + 0.1 * rng.unit()
        let contrast = split == .train ? 0.7 + 0.2 * rng.unit() : (split == .validation ? 0.6 + 0.1 * rng.unit() : 0.45 + 0.15 * rng.unit())
        let label = index % 4
        let dx = label == 0 ? 1.0 : (label == 1 ? -1.0 : 0)
        let dy = label == 2 ? 1.0 : (label == 3 ? -1.0 : 0)
        var frames = [Float](); frames.reserveCapacity(18 * 1024)
        for time in 0..<18 {
            let position = (Double(time) - 8.5) * speed
            for y in 0..<32 { for x in 0..<32 {
                let px = Double(x) - cx - dx * position, py = Double(y) - cy - dy * position
                frames.append(Float(0.02 + contrast * exp(-(px * px + py * py) / (2 * 1.8 * 1.8))))
            } }
        }
        return MotionClip(id: "motion-direction-v1/\(seed)/\(split.rawValue)/\(index)", label: label, speed: speed, contrast: contrast, frames: frames)
    }

    static func trainingOrder(seed: UInt64, epoch: Int) -> [Int] {
        var rng = MotionRNG(state: seed ^ (UInt64(epoch) &* 0x94d049bb133111eb))
        var indices = Array(0..<128)
        for i in stride(from: 127, through: 1, by: -1) { indices.swapAt(i, Int(rng.next() % UInt64(i + 1))) }
        return indices
    }
}
