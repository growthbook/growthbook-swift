import Foundation

internal class ExperimentHelper {
    static let shared = ExperimentHelper()
    
    private var trackedExperiments: Set<String> = Set<String>()
    private let queue = DispatchQueue(label: "experimentHelper.queue")
    
    /// Identifies one exposure: the unit it was bucketed on, the experiment, and the variation.
    ///
    /// Shared with the deferred-exposure buffer so the two cannot disagree about what "the same
    /// exposure" means — a buffer keyed differently from the dedup history would either drop a
    /// held exposure or deliver one twice.
    static func dedupeKey(_ experiment: Experiment, _ result: ExperimentResult) -> String {
        (result.hashAttribute ?? "") + String(result.valueHash ?? "") + experiment.key + String(result.variationId)
    }

    func isTracked(_ experiment: Experiment, _ result: ExperimentResult) -> Bool {
        let key = Self.dedupeKey(experiment, result)

        return queue.sync {
    
            if trackedExperiments.contains(key) { return true }
            
            trackedExperiments.insert(key)
            
            return false
        }
    }
}
