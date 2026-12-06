import Foundation

enum AuditFixtureError: Error { case failed(String) }
enum SelfTests {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw AuditFixtureError.failed(message) }
    }
    static func rejects(_ body: () throws -> Void) throws {
        var rejected = false; do { try body() } catch { rejected = true }
        try require(rejected, "Expected rejection")
    }
    static func run() throws -> Int {
        let raster = try MotionAuditRaster.render(qx: 0, qy: 0, deltaX: 0, deltaY: 0, contrast: 0.8)
        try require(abs(Double(raster[0]) - 0.82) < 1e-6, "Gaussian peak")
        let edge = 0.02 + 0.8 * exp(-16 / (2 * 1.8 * 1.8))
        try require(abs(Double(raster[4]) - edge) < 1e-6, "Periodic distance at half period")
        try require(raster[0] == raster[8] && raster[0] == raster[8 * 32], "Period8 tiles")
        let negative = try MotionAuditRaster.render(qx: -1, qy: 9, deltaX: 0.25, deltaY: 0.5, contrast: 0.8)
        let canonical = try MotionAuditRaster.render(qx: 7, qy: 1, deltaX: 0.25, deltaY: 0.5, contrast: 0.8)
        try require(negative == canonical, "Canonical integer modulo")
        try rejects { _ = try MotionAuditRaster.render(qx: 0, qy: 0, deltaX: .nan, deltaY: 0, contrast: 0.8) }
        let reference = try MotionAuditRaster(seed: 131, panel: .reference)
        let shifted = try MotionAuditRaster(seed: 131, panel: .phaseOnly)
        let fast = try MotionAuditRaster(seed: 131, panel: .speedOnly)
        let dim = try MotionAuditRaster(seed: 131, panel: .contrastOnly)
        try require(fast.speed == 2 && fast.contrast == reference.contrast, "Speed panel")
        try require(dim.speed == 1 && dim.contrast < reference.contrast, "Contrast panel")
        try require(shifted.deltaX == (reference.deltaX + 0.5).truncatingRemainder(dividingBy: 1), "Shared phase perturbation")
        let clip = try reference.clip(qx: 0, qy: 0, label: 0)
        try require(clip.id == "motion-benchmark-audit-v1/131/reference/0-0/0" && clip.frames.count == 18 * 1024, "Truthful identity/shape")
        try require(Array(clip.frames[1024..<2048]) == reference.frame(qx: 1, qy: 0), "Rightward phase progression")
        try rejects { _ = try reference.clip(qx: 0, qy: 0, label: 4) }
        // Independent impulse images, without the proposed Gaussian renderer.
        for (dx,dy,label,speed) in [(1,0,0,1),(-1,0,1,1),(0,1,2,1),(0,-1,3,1),(2,0,0,2),(-2,0,1,2),(0,2,2,2),(0,-2,3,2)] {
            var pixels = Array(repeating: Float(0), count: 7 * 7 * 4)
            for t in 0..<4 { let x = ((1 + dx * t) % 7 + 7) % 7, y = ((2 + dy * t) % 7 + 7) % 7; pixels[t * 49 + y * 7 + x] = 1 }
            let prediction = try PixelMotionOracle.predict(frames: pixels, width: 7, frameCount: 4)
            try require(prediction.direction == label && prediction.speed == speed && prediction.unambiguous, "Impulse displacement \(dx),\(dy)")
            try require(prediction.bestMSE == 0 && abs(prediction.gap - 2.0/49) < 1e-12, "Independent literal MSE margin")
        }
        let tie = try PixelMotionOracle.predict(frames: Array(repeating: 0, count: 98), width: 7, frameCount: 2)
        try require(!tie.unambiguous && tie.gap == 0, "No true-label tie breaking")
        try rejects { _ = try PixelMotionOracle.predict(frames: [0], width: 7, frameCount: 2) }
        try rejects { _ = try PixelMotionOracle.predict(frames: [], width: 0, frameCount: 2) }
        var bad = Array(repeating: Float(0), count: 98); bad[3] = .nan
        try rejects { _ = try PixelMotionOracle.predict(frames: bad, width: 7, frameCount: 2) }
        try collectorFixtures()
        return 8
    }
    static func collectorFixtures() throws {
        try require(MotionAuditHash.multisetDigest(["b", "a", "a"]) == "82fc121e516876d99b5667deecf01602f9cbeb62ea0797b1efa782e5c9826a6d", "Literal sorted multiset digest")
        let a = String(repeating: "a", count: 64)
        var balance = MotionFrameBalance()
        for label in 0..<4 { try balance.add(label: label, hashes: Array(repeating: a, count: 18)) }
        try require(balance.evidence(expectedPerClass: 1).balanced, "Complete literal histogram")
        try require(!balance.evidence(expectedPerClass: 2).balanced, "Missing class observations cannot pass")
        try balance.add(label: 0, hashes: Array(repeating: a, count: 18))
        try require(!balance.evidence(expectedPerClass: 1).balanced, "Excess observations cannot pass")
        try rejects { try balance.add(label: 4, hashes: Array(repeating: a, count: 18)) }
        var unequal = MotionFrameBalance()
        for label in 0..<4 { try unequal.add(label: label, hashes: Array(repeating: label == 3 ? String(repeating: "b", count: 64) : a, count: 18)) }
        try require(!unequal.evidence(expectedPerClass: 1).balanced, "Equal counts do not excuse unequal images")
        var duplicate = MotionFrameBalance()
        for label in 0..<4 { for _ in 0..<2 { try duplicate.add(label: label, hashes: Array(repeating: a, count: 18)) } }
        try require(!duplicate.evidence(expectedPerClass: 2).balanced, "Repeated phases cannot substitute for unique phase coverage")
        var calls = 0
        let partial = MotionAudit.run(provenance: ["fixture": "memory failure"], clock: { 0 }, memory: {
            calls += 1; return calls > 2 ? 513 * 1024 * 1024 : 100
        })
        try require(!partial.complete && !partial.accepted && partial.completedClips == 1, "Memory failure retains partial progress")
        try require(partial.panels.count == 1 && partial.panels[0].clips.count == 1 && partial.reason?.contains("memory") == true, "Partial panel/evidence retained")
        let bytes = try JSONEncoder().encode(partial)
        let decoded = try JSONDecoder().decode(MotionAuditReport.self, from: bytes)
        try require(decoded.completedClips == 1 && decoded.elapsedSeconds.isFinite, "Finite partial JSON")
        var ticks = 0
        let expired = MotionAudit.run(provenance: [:], clock: { ticks += 1; return ticks > 3 ? 2 : 0 }, memory: { 100 }, limit: MotionAuditLimits(seconds: 1))
        try require(!expired.complete && !expired.accepted && expired.reason?.contains("time") == true && expired.completedClips == 1, "Deadline after progress")
        let unavailable = MotionAudit.run(provenance: [:], clock: { 0 }, memory: { nil })
        try require(!unavailable.accepted && unavailable.completedClips == 0, "Unknown RSS refuses admission")
    }

}
