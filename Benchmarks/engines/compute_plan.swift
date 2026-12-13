// Which chip Core ML plans to run each operation of a compiled model on.
//
//     swift Benchmarks/engines/compute_plan.swift MODEL.mlmodelc ane|gpu|all
//
// Prints operation counts and estimated cost share per chip, and the most
// costly operations that do not run on the preferred chip.
import CoreML
import Foundation

@main
struct ComputePlanReport {
    static func main() async throws {
        let arguments = CommandLine.arguments
        let url = URL(fileURLWithPath: arguments[1])
        let configuration = MLModelConfiguration()
        configuration.computeUnits =
            switch arguments.count > 2 ? arguments[2] : "ane" {
            case "gpu": .cpuAndGPU
            case "all": .all
            default: .cpuAndNeuralEngine
            }
        let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
        guard case .program(let program) = plan.modelStructure, let main = program.functions["main"] else {
            print("not an ML program")
            return
        }
        var count: [String: Int] = [:]
        var cost: [String: Double] = [:]
        var offDevice: [(String, Double)] = [:].map { ($0, $1) }
        func device(_ d: MLComputeDevice) -> String {
            switch d {
            case .cpu: "CPU"
            case .gpu: "GPU"
            case .neuralEngine: "ANE"
            @unknown default: "other"
            }
        }
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                for inner in operation.blocks { walk(inner) }
                guard let usage = plan.deviceUsage(for: operation) else { continue }
                let name = device(usage.preferred)
                let estimate = plan.estimatedCost(of: operation)?.weight ?? 0
                count[name, default: 0] += 1
                cost[name, default: 0] += estimate
                if name == "CPU" { offDevice.append((operation.operatorName, estimate)) }
            }
        }
        walk(main.block)
        for (name, n) in count.sorted(by: { $0.key < $1.key }) {
            print(String(format: "%@: %d operations, %.1f%% of estimated cost", name, n, 100 * (cost[name] ?? 0)))
        }
        let byOperator = Dictionary(grouping: offDevice, by: \.0).mapValues { ($0.count, $0.reduce(0) { $0 + $1.1 }) }
        for (op, (n, c)) in byOperator.sorted(by: { $0.value.1 > $1.value.1 }).prefix(10) {
            print(String(format: "  on CPU: %@ x%d, %.2f%% of cost", op, n, 100 * c))
        }
    }
}
