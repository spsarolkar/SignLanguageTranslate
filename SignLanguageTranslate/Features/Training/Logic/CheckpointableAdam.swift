import Foundation
import MLX
import MLXNN
import MLXOptimizers

/// MLX Swift 0.30.6 Adam equations, with moments keyed by parameter name.
/// The pinned Adam omits bias correction; do not add it here. Its internal
/// stateStorage/TupleState constructors are not public import APIs. One training
/// worker owns updates; snapshots serialize only at its completed-epoch boundary.
nonisolated final class CheckpointableAdam: Optimizer {
    nonisolated struct Settings: Codable, Equatable, Sendable {
        var learningRate: Float
        var beta1: Float = 0.9
        var beta2: Float = 0.999
        var epsilon: Float = 1e-8
        var steps: Int = 0

        func validate() throws {
            guard learningRate.isFinite, learningRate > 0, epsilon.isFinite, epsilon > 0,
                  beta1.isFinite, (0..<1).contains(beta1), beta2.isFinite, (0..<1).contains(beta2), steps >= 0, steps < Int.max else {
                throw TrainingEvaluationError.invalid("Invalid saved Adam settings.")
            }
        }
    }
    private(set) var settings: Settings
    private var first: [String: MLXArray] = [:]
    private var second: [String: MLXArray] = [:]
    var learningRate: Float {
        get { settings.learningRate }
        set { settings.learningRate = newValue }
    }
    var steps: Int { settings.steps }

    init(learningRate: Float) { settings = Settings(learningRate: learningRate) }

    func update(model: Module, gradients: ModuleParameters) {
        let parameters = Dictionary(uniqueKeysWithValues: model.parameters().flattened())
        for (name, value) in model.trainableParameters().flattened() where first[name] == nil {
            first[name] = .zeros(like: value); second[name] = .zeros(like: value)
        }
        let updates = gradients.mapValues { (name: String, gradient: MLXArray) -> MLXArray in
            let parameter = parameters[name]!
            let m = settings.beta1 * (first[name] ?? .zeros(like: parameter)) + (1 - settings.beta1) * gradient
            let v = settings.beta2 * (second[name] ?? .zeros(like: parameter)) + (1 - settings.beta2) * square(gradient)
            first[name] = m; second[name] = v
            return parameter - learningRate * m / (sqrt(v) + settings.epsilon)
        }
        model.update(parameters: updates)
        settings.steps += 1
    }

    func innerState() -> [MLXArray] {
        first.keys.sorted().flatMap { [first[$0]!, second[$0]!] }
    }

    func tensors() -> [String: MLXArray] {
        var arrays: [String: MLXArray] = [:]
        for key in first.keys { arrays["first." + key] = first[key]; arrays["second." + key] = second[key] }
        return arrays
    }

    static func restore(settings: Settings, tensors: [String: MLXArray], model: Module) throws -> CheckpointableAdam {
        try settings.validate()
        let parameters = Dictionary(uniqueKeysWithValues: model.trainableParameters().flattened())
        let expected = Set(parameters.keys.flatMap { ["first." + $0, "second." + $0] })
        guard settings.steps > 0, Set(tensors.keys) == expected else {
            throw TrainingEvaluationError.invalid("Saved Adam moment keys or update count do not match the model.")
        }
        let optimizer = CheckpointableAdam(learningRate: settings.learningRate)
        for (key, parameter) in parameters {
            let m = tensors["first." + key]!, v = tensors["second." + key]!
            guard m.shape == parameter.shape, v.shape == parameter.shape,
                  m.dtype == parameter.dtype, v.dtype == parameter.dtype,
                  isFinite(m).all().item(Bool.self), isFinite(v).all().item(Bool.self),
                  (v .>= 0).all().item(Bool.self) else {
                throw TrainingEvaluationError.invalid("Saved Adam moments are invalid for parameter \(key).")
            }
            optimizer.first[key] = m; optimizer.second[key] = v
        }
        optimizer.settings = settings
        return optimizer
    }
}
