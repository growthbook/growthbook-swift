import Foundation

/// Remembers which exposures have already been reported, so a tracking callback fires once per
/// unique assignment rather than once per evaluation.
///
/// One of these belongs to one SDK instance, owned by its `ContextManager` and reached through
/// `ClientOptions`. Not `GlobalConfig`: that is immutable and publicly constructible, so one
/// config handed to two SDKs would share the history again. It must not be shared between
/// instances or rebuilt with the evaluation context: sharing lets one instance silence another,
/// and rebuilding on every `setAttributes` would re-report every exposure. The reference SDK
/// draws the same two lines — its `trackedExperiments` is a field on the `GrowthBook` instance,
/// handed to the user context by reference and cleared in `destroy()`.
internal class ExperimentHelper {

    private var trackedExperiments: Set<ExposureKey> = []
    private let queue = DispatchQueue(label: "experimentHelper.queue")

    /// Identifies one exposure: the unit it was bucketed on, the experiment, and the variation.
    ///
    /// Kept as separate fields rather than one string. Concatenated bare, user `12` in experiment
    /// `x` and user `1` in experiment `2x` both gave `id12x0`, so after `setAttributes` switched
    /// from one to the other the second exposure was taken as already reported and never sent. A
    /// separator would only move the problem — the hash value is the user's attribute and the
    /// experiment key comes from the payload, so either can contain it. The JS SDK's
    /// `getExperimentDedupeKey` concatenates bare and has the same collision; the key never leaves
    /// the process, so keying differently changes nothing observable.
    ///
    /// Shared with the deferred-exposure buffer so the two cannot disagree about what "the same
    /// exposure" means — a buffer keyed differently from the dedup history would either drop a
    /// held exposure or deliver one twice.
    struct ExposureKey: Hashable {
        let hashAttribute: String?
        let hashValue: String?
        let experimentKey: String
        let variationId: Int
    }

    static func dedupeKey(_ experiment: Experiment, _ result: ExperimentResult) -> ExposureKey {
        ExposureKey(hashAttribute: result.hashAttribute, hashValue: result.valueHash,
                    experimentKey: experiment.key, variationId: result.variationId)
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
