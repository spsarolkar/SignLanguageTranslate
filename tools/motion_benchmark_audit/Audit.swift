import Foundation
import CryptoKit
import Darwin

enum MotionAuditHash {
    static func bytes(_ pixels: [Float]) -> Data {
        let words = pixels.map { $0.bitPattern.littleEndian }
        return words.withUnsafeBytes { Data($0) }
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func multisetDigest(_ values: [String]) -> String { digest(Data((values.sorted().joined(separator: "\n") + "\n").utf8)) }
    static func finish(_ hash: SHA256) -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
}
struct MotionBalanceEvidence: Codable {
    let balanced: Bool
    let counts: [[Int]], uniqueCounts: [[Int]], digests: [[String]]
}
struct MotionFrameBalance {
    private var histograms = Array(repeating: Array(repeating: [String:Int](), count: 4), count: 18)
    mutating func add(label: Int, hashes: [String]) throws {
        guard (0..<4).contains(label), hashes.count == 18, hashes.allSatisfy({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) else { throw AuditFixtureError.failed("Invalid frame histogram input") }
        for t in 0..<18 { histograms[t][label][hashes[t], default: 0] += 1 }
    }
    func evidence(expectedPerClass: Int = 64) -> MotionBalanceEvidence {
        let values = histograms.map { $0.map { histogram in histogram.flatMap { Array(repeating: $0.key, count: $0.value) } } }
        let counts = values.map { $0.map(\.count) }, unique = histograms.map { $0.map(\.count) }
        let digests = values.map { $0.map(MotionAuditHash.multisetDigest) }
        let balanced = expectedPerClass > 0 && counts.allSatisfy({ $0.allSatisfy { $0 == expectedPerClass } }) && unique.allSatisfy({ $0.allSatisfy { $0 == expectedPerClass } }) && digests.allSatisfy({ Set($0).count == 1 })
        return MotionBalanceEvidence(balanced: balanced, counts: counts, uniqueCounts: unique, digests: digests)
    }
}
struct MotionAuditLimits { var seconds = 175.0; let memoryBytes = 512 * 1024 * 1024 }
struct MotionAuditClipEvidence: Codable {
    let id: String, inputSHA256: String
    let label: Int, expectedSpeed: Int
    let prediction: PixelMotionPrediction
}
struct MotionAuditPanelReport: Codable {
    let seed: String, panel: String
    let deltaX: Double, deltaY: Double, contrast: Double
    let speed: Int
    var clips: [MotionAuditClipEvidence] = []
    var frameBalance = MotionFrameBalance().evidence()
    var directionConfusion = Array(repeating: 0, count: 16), speedConfusion = Array(repeating: 0, count: 4)
    var correctDirection = 0, correctDisplacement = 0, ambiguous = 0, temporallyChangingClips = 0, nonconstantFrameClips = 0
    var bestMSEMaximum = 0.0, gapMinimum: Double?
    var inputSHA256 = "", orderSHA256 = ""
    var complete = false, accepted = false
}
struct MotionAuditReport: Codable {
    var schema = 1
    var recipe = "motion-benchmark-audit-v1"
    var plannedClips = 3840
    var complete = false, accepted = false
    var reason: String?
    var completedClips = 0
    var elapsedSeconds = 0.0, peakResidentBytes = 0
    var staticFixedFrameAccuracyBound = 0.25 // Structural statement, not a neural score.
    var panels: [MotionAuditPanelReport] = []
    let provenance: [String:String]
}
private struct MotionAuditPanelAccumulator {
    var report: MotionAuditPanelReport
    private var balance = MotionFrameBalance(), input = SHA256(), order = SHA256(), ids = Set<String>()
    init(_ raster: MotionAuditRaster) {
        report = MotionAuditPanelReport(seed: String(raster.seed), panel: raster.panel.rawValue, deltaX: raster.deltaX, deltaY: raster.deltaY, contrast: raster.contrast, speed: raster.speed)
        input.update(data: Data("motion-benchmark-audit-v1/pixels".utf8)); order.update(data: Data("motion-benchmark-audit-v1/order".utf8))
    }
    mutating func add(_ clip: MotionClip) throws -> Bool {
        guard clip.frames.count == 18 * 1024, (0..<4).contains(clip.label), ids.insert(clip.id).inserted,
              clip.frames.allSatisfy({ $0.isFinite && Double($0) >= 0.02 - 1e-7 && Double($0) <= 0.02 + report.contrast + 1e-7 }) else { throw AuditFixtureError.failed("Invalid/duplicate/nonfinite clip") }
        // Oracle gets only the actual pixels; comparison to truth happens afterwards.
        let prediction = try PixelMotionOracle.predict(frames: clip.frames)
        let pixels = MotionAuditHash.bytes(clip.frames), clipHash = MotionAuditHash.digest(pixels)
        input.update(data: Data(clip.id.utf8)); input.update(data: pixels); order.update(data: Data((clip.id + "\n").utf8))
        var hashes = [String](), nonconstant = true
        for t in 0..<18 {
            let frame = Array(clip.frames[(t * 1024)..<((t + 1) * 1024)])
            hashes.append(MotionAuditHash.digest(MotionAuditHash.bytes(frame)))
            if frame.min() == frame.max() { nonconstant = false }
        }
        try balance.add(label: clip.label, hashes: hashes)
        report.clips.append(MotionAuditClipEvidence(id: clip.id, inputSHA256: clipHash, label: clip.label, expectedSpeed: report.speed, prediction: prediction))
        report.directionConfusion[clip.label * 4 + prediction.direction] += 1
        report.speedConfusion[(report.speed - 1) * 2 + prediction.speed - 1] += 1
        let direction = prediction.direction == clip.label, displacement = direction && prediction.speed == report.speed
        if direction { report.correctDirection += 1 }; if displacement { report.correctDisplacement += 1 }
        if !prediction.unambiguous { report.ambiguous += 1 }
        if Set(hashes).count > 1 { report.temporallyChangingClips += 1 }
        if nonconstant { report.nonconstantFrameClips += 1 }
        report.bestMSEMaximum = max(report.bestMSEMaximum, prediction.bestMSE)
        report.gapMinimum = min(report.gapMinimum ?? prediction.gap, prediction.gap)
        return displacement && prediction.unambiguous && nonconstant && Set(hashes).count > 1
    }
    func finalized() -> MotionAuditPanelReport {
        var value = report; value.frameBalance = balance.evidence()
        value.inputSHA256 = MotionAuditHash.finish(input); value.orderSHA256 = MotionAuditHash.finish(order)
        value.complete = value.clips.count == 256
        value.accepted = value.complete && value.frameBalance.balanced && value.correctDisplacement == 256 && value.ambiguous == 0 && value.nonconstantFrameClips == 256 && value.temporallyChangingClips == 256
        return value
    }
}
enum MotionAudit {
    static func residentBytes() -> Int? {
        var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        return result == KERN_SUCCESS ? Int(info.resident_size) : nil
    }
    static func run(provenance: [String:String], clock: () -> Double = { ProcessInfo.processInfo.systemUptime }, memory: () -> Int? = residentBytes, limit: MotionAuditLimits = MotionAuditLimits()) -> MotionAuditReport {
        var report = MotionAuditReport(provenance: provenance), active: MotionAuditPanelAccumulator?
        let start = clock()
        func check() throws {
            let now = clock()
            guard start.isFinite, now.isFinite, now >= start, limit.seconds.isFinite, limit.seconds > 0, limit.seconds <= 175 else { throw AuditFixtureError.failed("Invalid audit clock/limits") }
            guard now - start < limit.seconds else { throw AuditFixtureError.failed("Audit time limit exceeded") }
            guard let bytes = memory(), bytes >= 0 else { throw AuditFixtureError.failed("Audit process memory probe unavailable") }
            report.peakResidentBytes = max(report.peakResidentBytes, bytes)
            guard bytes <= limit.memoryBytes else { throw AuditFixtureError.failed("Audit process memory limit exceeded") }
        }
        do {
            for seed: UInt64 in [131,149,167] { for panel in MotionAuditPanel.allCases {
                try check(); let raster = try MotionAuditRaster(seed: seed, panel: panel)
                active = MotionAuditPanelAccumulator(raster)
                for qy in 0..<8 { for qx in 0..<8 { for label in 0..<4 {
                    try check()
                    let passed = try active!.add(raster.clip(qx: qx, qy: qy, label: label)); report.completedClips += 1
                    guard passed else { throw AuditFixtureError.failed("Pixel/oracle validation failed after clip \(report.completedClips)") }
                } } }
                let final = active!.finalized()
                guard final.accepted else { throw AuditFixtureError.failed("Fixed-frame balance/panel validation failed") }
                report.panels.append(final); active = nil
            } }
            try check(); report.complete = true; report.accepted = report.completedClips == 3840 && report.panels.count == 15
        } catch { report.reason = String(String(describing: error).prefix(1024)); if let active { report.panels.append(active.finalized()) } }
        let end = clock(); report.elapsedSeconds = start.isFinite && end.isFinite ? max(0, end - start) : 0
        return report
    }
}
