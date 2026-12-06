import Foundation

struct HeadFitRepresentationSummary: Codable {
    let constantColumns:Int,zeroColumns:Int,distinctRows:Int,collisionCeilingCorrect:Int
    let classMeans:[[Double]],withinClassMeanVariance:[Double],centroidDistances:[[Double]]
    let collidedGroups:[[Int]]
}
enum HeadFitRepresentation {
    static func bytes(_ values:[Double]) -> Data {
        let words=values.map { $0.bitPattern.littleEndian };return words.withUnsafeBytes { Data($0) }
    }
    static func summarize(rows:PeriodicRows) throws -> HeadFitRepresentationSummary {
        _=try HeadFitObjective(rows:rows);let width=rows.features[0].count
        var means=Array(repeating:Array(repeating:0.0,count:width),count:4),groups=[Data:[Int]]()
        for i in 0..<256 {
            for j in 0..<width { means[rows.labels[i]][j]+=rows.features[i][j]/64 }
            let key=bytes(rows.features[i]);var counts=groups[key,default:Array(repeating:0,count:4)];counts[rows.labels[i]]+=1;groups[key]=counts
        }
        var variances=Array(repeating:0.0,count:4)
        for i in 0..<256 { for j in 0..<width { let delta=rows.features[i][j]-means[rows.labels[i]][j];variances[rows.labels[i]]+=delta*delta/Double(64*width) } }
        let distances=(0..<4).map { a in (0..<4).map { b in sqrt(zip(means[a],means[b]).reduce(0) { $0+pow($1.0-$1.1,2) }) } }
        let constant=(0..<width).filter { j in rows.features.allSatisfy { $0[j]==rows.features[0][j] } }.count
        let zero=(0..<width).filter { j in rows.features.allSatisfy { $0[j]==0 } }.count
        let ordered=groups.keys.sorted { $0.lexicographicallyPrecedes($1) }
        let collided=ordered.compactMap { key -> [Int]? in let counts=groups[key]!;return counts.filter { $0>0 }.count>1 ? counts:nil }
        return HeadFitRepresentationSummary(constantColumns:constant,zeroColumns:zero,distinctRows:groups.count,collisionCeilingCorrect:groups.values.reduce(0) { $0+$1.max()! },classMeans:means,withinClassMeanVariance:variances,centroidDistances:distances,collidedGroups:collided)
    }
}
