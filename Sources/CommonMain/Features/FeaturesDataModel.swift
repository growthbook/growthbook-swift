import Foundation

/// Data Object for Feature API Response
@objc class FeaturesDataModel: NSObject, Codable {
    var features: Features?
    var encryptedFeatures: String?
    var dateUpdated: String?
    var savedGroups: JSON?
    var encryptedSavedGroups: String?
    /// Auto experiments. Kept as JSON, which is also how they are cached: see `Experiment.list(from:)`.
    var experiments: JSON?
    var encryptedExperiments: String?
    var contextualBandits: JSON?
    var encryptedContextualBandits: String?

    init(features: Features? = nil, encryptedFeatures: String? = nil, dateUpdated: String? = nil, savedGroups: JSON? = nil, encryptedSavedGroups: String? = nil, experiments: JSON? = nil, encryptedExperiments: String? = nil, contextualBandits: JSON? = nil, encryptedContextualBandits: String? = nil) {
        self.features = features
        self.encryptedFeatures = encryptedFeatures
        self.dateUpdated = dateUpdated
        self.savedGroups = savedGroups
        self.encryptedSavedGroups = encryptedSavedGroups
        self.experiments = experiments
        self.encryptedExperiments = encryptedExperiments
        self.contextualBandits = contextualBandits
        self.encryptedContextualBandits = encryptedContextualBandits
    }
}
