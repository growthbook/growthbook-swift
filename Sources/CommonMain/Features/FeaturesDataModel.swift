import Foundation

/// Data Object for Feature API Response
@objc class FeaturesDataModel: NSObject, Codable {
    var features: Features?
    var encryptedFeatures: String?
    var dateUpdated: String?
    var savedGroups: JSON?
    var encryptedSavedGroups: String?
    var experiments: [Experiment]?
    var encryptedExperiments: String?
    var contextualBandits: JSON?
    var encryptedContextualBandits: String?
    /// Interleaving experiment definitions, keyed by experiment key. Kept as raw JSON and parsed
    /// leniently on use, so a definition that doesn't fit never fails the payload it came with.
    var interleavings: JSON?
    var encryptedInterleavings: String?

    init(features: Features? = nil, encryptedFeatures: String? = nil, dateUpdated: String? = nil, savedGroups: JSON? = nil, encryptedSavedGroups: String? = nil, experiments: [Experiment]? = nil, encryptedExperiments: String? = nil, contextualBandits: JSON? = nil, encryptedContextualBandits: String? = nil, interleavings: JSON? = nil, encryptedInterleavings: String? = nil) {
        self.features = features
        self.encryptedFeatures = encryptedFeatures
        self.dateUpdated = dateUpdated
        self.savedGroups = savedGroups
        self.encryptedSavedGroups = encryptedSavedGroups
        self.experiments = experiments
        self.encryptedExperiments = encryptedExperiments
        self.contextualBandits = contextualBandits
        self.encryptedContextualBandits = encryptedContextualBandits
        self.interleavings = interleavings
        self.encryptedInterleavings = encryptedInterleavings
    }
}
