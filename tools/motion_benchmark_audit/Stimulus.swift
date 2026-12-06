import Foundation

enum MotionAuditPanel: String, CaseIterable, Codable {
    case reference, phaseOnly = "phase-only", speedOnly = "speed-only", contrastOnly = "contrast-only", speedAndContrast = "speed-and-contrast"
}
struct MotionAuditRaster {
    let seed: UInt64, panel: MotionAuditPanel
    let deltaX: Double, deltaY: Double, contrast: Double
    let speed: Int
    private let cache: [[Float]]
    static func modulo(_ value: Int, _ period: Int) -> Int { (value % period + period) % period }
    init(seed: UInt64, panel: MotionAuditPanel) throws {
        self.seed = seed; self.panel = panel
        var rng = MotionRNG(state: seed ^ 0x243f6a8885a308d3)
        let x = rng.unit(), y = rng.unit(), high = 0.7 + 0.2 * rng.unit(), low = 0.45 + 0.15 * rng.unit()
        deltaX = panel == .phaseOnly ? (x + 0.5).truncatingRemainder(dividingBy: 1) : x
        deltaY = panel == .phaseOnly ? (y + 0.5).truncatingRemainder(dividingBy: 1) : y
        contrast = panel == .contrastOnly || panel == .speedAndContrast ? low : high
        speed = panel == .speedOnly || panel == .speedAndContrast ? 2 : 1
        var frames = [[Float]]()
        for qy in 0..<8 { for qx in 0..<8 { frames.append(try Self.render(qx: qx, qy: qy, deltaX: deltaX, deltaY: deltaY, contrast: contrast)) } }
        cache = frames
    }
    static func render(qx: Int, qy: Int, deltaX: Double, deltaY: Double, contrast: Double) throws -> [Float] {
        guard deltaX.isFinite, deltaY.isFinite, (0..<1).contains(deltaX), (0..<1).contains(deltaY), contrast.isFinite, (0...0.9).contains(contrast) else { throw AuditFixtureError.failed("Invalid raster nuisance values") }
        let a = Double(modulo(qx, 8)) + deltaX, b = Double(modulo(qy, 8)) + deltaY
        func distance(_ p: Double) -> Double { let q = p - floor(p / 8) * 8; return q > 4 ? q - 8 : q }
        return (0..<1024).map { index in
            let dx = distance(Double(index % 32) - a), dy = distance(Double(index / 32) - b)
            return Float(0.02 + contrast * exp(-(dx * dx + dy * dy) / (2 * 1.8 * 1.8)))
        }
    }
    func frame(qx: Int, qy: Int) -> [Float] { cache[Self.modulo(qy, 8) * 8 + Self.modulo(qx, 8)] }
    func clip(qx: Int, qy: Int, label: Int) throws -> MotionClip {
        guard (0..<8).contains(qx), (0..<8).contains(qy), (0..<4).contains(label) else { throw AuditFixtureError.failed("Invalid phase/direction") }
        let dx = label == 0 ? 1 : (label == 1 ? -1 : 0), dy = label == 2 ? 1 : (label == 3 ? -1 : 0)
        var frames = [Float](); frames.reserveCapacity(18 * 1024)
        for t in 0..<18 { frames += frame(qx: qx + dx * speed * t, qy: qy + dy * speed * t) }
        return MotionClip(id: "motion-benchmark-audit-v1/\(seed)/\(panel.rawValue)/\(qx)-\(qy)/\(label)", label: label, speed: Double(speed), contrast: contrast, frames: frames)
    }
}
