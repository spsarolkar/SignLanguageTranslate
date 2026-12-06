import Foundation

struct PixelMotionPrediction: Codable {
    let direction: Int, speed: Int
    let errors: [Double]
    let bestMSE: Double, gap: Double
    var unambiguous: Bool { bestMSE <= 1e-12 && gap >= 1e-8 }
}
enum PixelMotionOracle {
    // Pixels and shape are the complete oracle interface. No label or nuisance metadata.
    static func predict(frames: [Float], width: Int = 32, frameCount: Int = 18) throws -> PixelMotionPrediction {
        guard (3...32).contains(width), (2...18).contains(frameCount), frames.count == width * width * frameCount, frames.allSatisfy(\.isFinite) else { throw AuditFixtureError.failed("Invalid oracle pixels/shape") }
        let candidates = [(1,0),(-1,0),(0,1),(0,-1),(2,0),(-2,0),(0,2),(0,-2)]
        let pixels = width * width
        var errors = [Double]()
        for (dx,dy) in candidates {
            let map = (0..<pixels).map { p in MotionAuditRaster.modulo(p / width - dy, width) * width + MotionAuditRaster.modulo(p % width - dx, width) }
            var error = 0.0
            for time in 0..<(frameCount - 1) {
                let before = time * pixels, after = before + pixels
                for p in 0..<pixels { let delta = Double(frames[after + p]) - Double(frames[before + map[p]]); error += delta * delta }
            }
            errors.append(error / Double((frameCount - 1) * pixels))
        }
        let sorted = errors.indices.sorted { errors[$0] == errors[$1] ? $0 < $1 : errors[$0] < errors[$1] }
        let best = sorted[0]
        return PixelMotionPrediction(direction: best % 4, speed: best < 4 ? 1 : 2, errors: errors, bestMSE: errors[best], gap: errors[sorted[1]] - errors[best])
    }
}
