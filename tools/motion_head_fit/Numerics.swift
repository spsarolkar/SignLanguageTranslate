import Foundation

struct HeadFitEvaluation: Codable, Equatable {
    let score: PeriodicScore, gradient: [Double]
    let norm: Double, gradientNorm: Double, gapRaw: Double, numericalGap: Double, minimumTrueProbability: Double
}
struct HeadFitMetric: Codable, Equatable {
    let iteration: Int, ce: Double, correct: Int, perClassCorrect: [Int]
    let norm: Double, gradientNorm: Double, gapRaw: Double, numericalGap: Double, minimumTrueProbability: Double
    init(_ iteration: Int,_ value: HeadFitEvaluation) {
        self.iteration=iteration;ce=value.score.meanCE;correct=value.score.correct;perClassCorrect=value.score.perClassCorrect
        norm=value.norm;gradientNorm=value.gradientNorm;gapRaw=value.gapRaw;numericalGap=value.numericalGap;minimumTrueProbability=value.minimumTrueProbability
    }
}
struct HeadFitRun: Codable {
    let head: MotionReadout, final: HeadFitEvaluation, history: [HeadFitMetric], termination: String, projections: Int
}
struct HeadFitObjective {
    let width: Int, features: [Double], labels: [Int]
    init(rows: PeriodicRows) throws {
        guard let width=rows.features.first?.count else { throw ExperimentQueueError.invalid("Empty feature matrix") }
        try rows.validate(width:width)
        guard rows.features.allSatisfy({ Self.norm($0)<=1+1e-12 }) else { throw ExperimentQueueError.invalid("Features exceed unit norm contract") }
        self.width=width;features=rows.features.flatMap { $0 };labels=rows.labels
    }
    static func norm(_ values: [Double]) -> Double { sqrt(values.reduce(0) { $0+$1*$1 }) }
    static func evaluate(head:MotionReadout,rows:PeriodicRows) throws -> HeadFitEvaluation { try Self(rows:rows).evaluate(head:head) }
    func evaluate(head:MotionReadout) throws -> HeadFitEvaluation {
        try head.validate()
        guard head.width==width else { throw ExperimentQueueError.invalid("Head/matrix width mismatch") }
        var gradient=Array(repeating:0.0,count:head.weights.count),confusion=Array(repeating:0,count:16),loss=0.0,minTrue=1.0
        // Same ascending affine accumulation as the frozen readout. The gradient
        // and log-sum-exp loss share this single forward pass.
        features.withUnsafeBufferPointer { x in
            head.weights.withUnsafeBufferPointer { w in
                for row in 0..<256 {
                    var logits=Array(repeating:0.0,count:4)
                    for c in 0..<4 {
                        let offset=c*(width+1);var value=w[offset+width]
                        for j in 0..<width { value += w[offset+j]*x[row*width+j] }
                        logits[c]=value
                    }
                    let largest=logits.max()!,exponents=logits.map { exp($0-largest) },total=exponents.reduce(0,+)
                    let p=exponents.map { $0/total },label=labels[row]
                    loss += largest+log(total)-logits[label];minTrue=min(minTrue,p[label])
                    let predicted=(0..<4).max { p[$0]<p[$1] }!
                    confusion[label*4+predicted]+=1
                    for c in 0..<4 {
                        let delta=(p[c]-(c==label ? 1:0))/256,offset=c*(width+1)
                        for j in 0..<width { gradient[offset+j] += delta*x[row*width+j] }
                        gradient[offset+width]+=delta
                    }
                }
            }
        }
        let score=PeriodicScore(confusion:confusion,meanCE:loss/256)
        let norm=Self.norm(head.weights),gradientNorm=Self.norm(gradient)
        let dot=zip(head.weights,gradient).reduce(0) { $0+$1.0*$1.1 },gapRaw=dot+8*gradientNorm
        guard score.valid,gradient.allSatisfy(\.isFinite),norm.isFinite,gradientNorm.isFinite,gapRaw.isFinite,minTrue.isFinite,minTrue>0 else { throw ExperimentQueueError.invalid("Nonfinite objective/gradient") }
        return HeadFitEvaluation(score:score,gradient:gradient,norm:norm,gradientNorm:gradientNorm,gapRaw:gapRaw,numericalGap:max(0,gapRaw)+1e-10,minimumTrueProbability:minTrue)
    }
    static func parityError(head:MotionReadout,rows:PeriodicRows,evaluation:HeadFitEvaluation) throws -> Double {
        let production=try PeriodicScore.evaluate(head,rows:rows)
        guard production.confusion==evaluation.score.confusion else { throw ExperimentQueueError.invalid("Scorer differs from frozen head") }
        return abs(production.meanCE-evaluation.score.meanCE)
    }
    static func checkParity(head:MotionReadout,rows:PeriodicRows,evaluation:HeadFitEvaluation) throws {
        guard evaluation.minimumTrueProbability>1e-12,try parityError(head:head,rows:rows,evaluation:evaluation)<=1e-12 else { throw ExperimentQueueError.invalid("Clipped/inconsistent production loss") }
    }
}
enum HeadFitSolver {
    static func project(_ head: MotionReadout) throws -> MotionReadout {
        try head.validate();let norm=HeadFitObjective.norm(head.weights)
        guard norm.isFinite else { throw ExperimentQueueError.invalid("Projection norm overflow") }
        if norm<=8 { return head }
        var value=head;let scale=8*(1-pow(2,-40))/norm;value.weights=value.weights.map { $0*scale }
        guard HeadFitObjective.norm(value.weights)<=8 else { throw ExperimentQueueError.invalid("Projection outside radius") };return value
    }
    static func validateReference(_ value: HeadFitEvaluation) throws {
        guard value.norm<=8,value.gapRaw >= -1e-10,value.minimumTrueProbability>1e-12 else { throw ExperimentQueueError.invalid("Invalid feasible/unclipped reference certificate") }
    }
    static func reference(rows: PeriodicRows,initial:MotionReadout,limit:Int=8192,boundary:() throws -> Void={},
                          onStep:() -> Void={},onEvaluation:() -> Void={},
                          save:(MotionReadout,HeadFitEvaluation,Int,[HeadFitMetric]) throws -> Void={_,_,_,_ in}) throws -> HeadFitRun {
        guard (1...8192).contains(limit) else { throw ExperimentQueueError.invalid("Reference iteration cap invalid") }
        let objective=try HeadFitObjective(rows:rows);var head=initial
        try boundary();var value=try objective.evaluate(head:head);onEvaluation();try validateReference(value)
        try HeadFitObjective.checkParity(head:head,rows:rows,evaluation:value)
        var history=[HeadFitMetric(0,value)],segment=[HeadFitMetric](),projections=0,iteration=0
        try save(head,value,0,history)
        while value.numericalGap>1e-4 && iteration<limit {
            try boundary();var proposed=head
            for j in proposed.weights.indices { proposed.weights[j]-=value.gradient[j] }
            if HeadFitObjective.norm(proposed.weights)>8 { projections+=1 }
            proposed=try project(proposed)
            let next=try objective.evaluate(head:proposed);onEvaluation();try validateReference(next)
            guard next.score.meanCE<=value.score.meanCE+1e-10 else { throw ExperimentQueueError.invalid("Reference CE increased") }
            head=proposed;value=next;iteration+=1;onStep()
            let metric=HeadFitMetric(iteration,value);history.append(metric);segment.append(metric)
            if iteration%128==0 { try save(head,value,iteration,segment);segment=[] }
        }
        if !segment.isEmpty { try save(head,value,iteration,segment) }
        try boundary();try HeadFitObjective.checkParity(head:head,rows:rows,evaluation:value)
        return HeadFitRun(head:head,final:value,history:history,termination:value.numericalGap<=1e-4 ? "gap-tolerance":"iteration-cap",projections:projections)
    }
}
