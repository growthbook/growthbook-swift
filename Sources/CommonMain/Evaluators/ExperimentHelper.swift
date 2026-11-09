import Foundation

/// Remembers which exposures have already been reported, so a tracking callback fires once per
/// unique assignment rather than once per evaluation.
///
/// One of these belongs to one SDK instance, held by its `GlobalConfig` and reached through
/// `ClientOptions`. It must not be shared between instances or rebuilt with the evaluation
/// context: sharing lets one instance silence another, and rebuilding on every `setAttributes`
/// would re-report every exposure. The reference SDK draws the same two lines — its
/// `trackedExperiments` is a field on the `GrowthBook` instance, handed to the user context by
/// reference and cleared in `destroy()`.
internal class ExperimentHelper {

    private var trackedExperiments: Set<String> = Set<String>()
    private let queue = DispatchQueue(label: "experimentHelper.queue")

    func isTracked(_ experiment: Experiment, _ result: ExperimentResult) -> Bool {
        let experimentKey = experiment.key

        let key = (result.hashAttribute ?? "") + String(result.valueHash ?? "") + experimentKey + String(result.variationId)

        return queue.sync {

            if trackedExperiments.contains(key) { return true }

            trackedExperiments.insert(key)

            return false
        }
    }

    /// Forgets every exposure, so a later evaluation reports again. Called when the SDK shuts
    /// down, matching `destroy()` in the reference SDK.
    func clear() {
        queue.sync { trackedExperiments.removeAll() }
    }

    /// The number of exposures remembered. For tests that need to see the set actually released.
    var trackedCount: Int {
        queue.sync { trackedExperiments.count }
    }
}
