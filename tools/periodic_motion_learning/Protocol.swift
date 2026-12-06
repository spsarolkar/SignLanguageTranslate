import Foundation
import CryptoKit

enum PeriodicSplit: String, CaseIterable, Codable {
    case train, validation, id, phase, speed, contrast, combined = "speed-and-contrast"
    static var tests: [Self] { [.id, .phase, .speed, .contrast, .combined] }
    func actualSeed(_ nominal: UInt64) -> UInt64 {
        switch self {
        case .train: return nominal
        case .validation: return nominal ^ 0xa5a5a5a5a5a5a5a5
        default: return nominal ^ 0x5a5a5a5a5a5a5a5a
        }
    }
    var panel: MotionAuditPanel {
        switch self {
        case .train, .validation, .id: return .reference
        case .phase: return .phaseOnly
        case .speed: return .speedOnly
        case .contrast: return .contrastOnly
        case .combined: return .speedAndContrast
        }
    }
}
enum PeriodicControl: String, CaseIterable, Codable { case normal, reversed, first, final, sorted, permuted }
enum PeriodicProtocol {
    static let seeds: [UInt64] = [181,199,227]
    static let recipe = "periodic-motion-v3"
    static func hash(_ pixels: [Float]) -> String { MotionAuditHash.digest(MotionAuditHash.bytes(pixels)) }
    static func doublesHash(_ values: [Double]) -> String {
        let words = values.map { $0.bitPattern.littleEndian }
        return words.withUnsafeBytes { MotionAuditHash.digest(Data($0)) }
    }
    static func indicesHash(_ values: [Int]) -> String {
        let words = values.map { UInt64($0).littleEndian }
        return words.withUnsafeBytes { MotionAuditHash.digest(Data($0)) }
    }
    static func order(seed: UInt64, epoch: Int) -> [Int] {
        var rng = MotionRNG(state: seed ^ (UInt64(epoch) &* 0x94d049bb133111eb))
        var result = Array(0..<256)
        for i in stride(from: 255, through: 1, by: -1) { result.swapAt(i, Int(rng.next() % UInt64(i + 1))) }
        return result
    }
    static func permutation(seed: UInt64, split: PeriodicSplit) -> [Int] {
        let digest = SHA256.hash(data: Data("periodic-motion-v3/\(seed)/\(split.rawValue)/permutation".utf8))
        let state = digest.prefix(8).enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << (8 * $1.offset)) }
        var rng = MotionRNG(state: state), indices = Array(1...16)
        for i in stride(from: 15, through: 1, by: -1) { indices.swapAt(i, Int(rng.next() % UInt64(i + 1))) }
        return [0] + indices + [17]
    }
    static func frameData(_ clip: MotionClip) -> [Data] {
        (0..<18).map { MotionAuditHash.bytes(Array(clip.frames[($0 * 1024)..<(($0 + 1) * 1024)])) }
    }
    static func control(_ clip: MotionClip, kind: PeriodicControl, permutation: [Int]) throws -> MotionClip {
        guard clip.frames.count == 18 * 1024 else { throw ExperimentQueueError.invalid("Invalid frame shape") }
        let indices: [Int]
        switch kind {
        case .normal: return clip
        case .reversed: indices = Array((0..<18).reversed())
        case .first: indices = Array(repeating: 0, count: 18)
        case .final: indices = Array(repeating: 17, count: 18)
        case .sorted:
            let bytes = frameData(clip), hashes = bytes.map(MotionAuditHash.digest)
            indices = (0..<18).sorted {
                if hashes[$0] != hashes[$1] { return hashes[$0] < hashes[$1] }
                if bytes[$0] != bytes[$1] { return bytes[$0].lexicographicallyPrecedes(bytes[$1]) }
                return $0 < $1 // Equal-frame tie order does not alter actual bytes.
            }
        case .permuted:
            guard permutation.count == 18, permutation.first == 0, permutation.last == 17, Set(permutation) == Set(0..<18) else { throw ExperimentQueueError.invalid("Invalid interior permutation") }
            indices = permutation
        }
        let frames = indices.flatMap { Array(clip.frames[($0 * 1024)..<(($0 + 1) * 1024)]) }
        return MotionClip(id: clip.id + "/" + kind.rawValue, label: clip.label, speed: clip.speed, contrast: clip.contrast, frames: frames)
    }
}
