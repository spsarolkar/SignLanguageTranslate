import Foundation

nonisolated enum ExperimentResultCSV {
    static func encode(snapshot: ExperimentQueueSnapshot, results: [ExperimentResult]) -> String {
        var rows = ["job,arm,seed,status,epoch,updates,active_seconds,elapsed_seconds,protocol,gain,cohort,metric,value,error"]
        func cell(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        for job in snapshot.jobs {
            let result = results.first { $0.jobID == job.id }
            var values = result?.metrics.mapValues(String.init(describing:)) ?? [:]
            func flatten(_ value: Any, path: String) {
                if let dictionary = value as? [String:Any] {
                    for key in dictionary.keys.sorted() { flatten(dictionary[key]!, path: path.isEmpty ? key : path + "." + key) }
                } else if let array = value as? [Any] {
                    for (index, item) in array.enumerated() { flatten(item, path: path + "." + String(index)) }
                } else if !(value is NSNull) { values[path] = String(describing: value) }
            }
            func score(_ score: MotionLearningScore, path: String) {
                values[path + ".samples"] = String(score.samples); values[path + ".correct"] = String(score.correct)
                values[path + ".accuracy"] = String(score.accuracy); values[path + ".loss"] = String(score.loss)
                for c in 0..<4 {
                    values[path + ".recall.\(c)"] = String(score.recalls[c])
                    for predicted in 0..<4 { values[path + ".confusion.\(c).\(predicted)"] = String(score.confusion[c * 4 + predicted]) }
                }
            }
            if let payload = result?.motionLearning {
                score(payload.initialTrain, path: "train.epochZero"); score(payload.finalTrain, path: "train.final")
                for (name, split) in [("idTest", payload.idTest), ("shiftTest", payload.shiftTest)] {
                    for (control, value) in [("epochZero", split.epochZero), ("normal", split.normal), ("reversedOriginal", split.reversedOriginal), ("reversedOpposite", split.reversedOpposite), ("finalRepeated", split.finalRepeated), ("permuted", split.permuted), ("zero", split.zero)] { score(value, path: name + "." + control) }
                }
                if let bytes = try? ExperimentQueueCoding.encode(payload.activity), let object = try? JSONSerialization.jsonObject(with: bytes) { flatten(object, path: "activity") }
                if let bytes = try? ExperimentQueueCoding.encode(payload.identity), let object = try? JSONSerialization.jsonObject(with: bytes) { flatten(object, path: "identity") }
                values["featureWidth"] = String(payload.featureWidth); values["trainableParameters"] = String(payload.trainableParameters)
            }
            for (key, value) in result?.context ?? [:] { values["context." + key] = value }
            let cohort = snapshot.selectedCohort.flatMap { $0.memberIDs.contains(job.id) ? $0.id.uuidString : nil } ?? ""
            for key in values.isEmpty ? [""] : values.keys.sorted() {
                rows.append([job.id.uuidString, job.settings.arm.rawValue, String(job.settings.seed), job.status.rawValue,
                    String(job.completedEpochs), String(job.updates), String(job.activeSeconds), String(job.wallSeconds),
                    job.settings.executor, (try? job.settings.recurrenceGain).map(String.init(describing:)) ?? "", cohort, key, values[key] ?? "", job.failure ?? ""].map(cell).joined(separator: ","))
            }
        }
        return rows.joined(separator: "\n") + "\n"
    }
}
