import Foundation

/// Finds the URL that a URL redirect (split-URL) experiment sends the user to. Mirrors the redirect
/// part of the JS SDK's auto experiments, except that navigating is left to the caller.
enum UrlRedirects {

    private static let urlRedirectKey = "urlRedirect"

    /// Runs the redirect experiments in order until the user is in one, which decides alone: no later
    /// experiment is run, even when the variation has no redirect.
    ///
    /// - Parameters:
    ///   - experiments: Other kinds of experiments in it are ignored.
    ///   - currentUrl: The URL the user is on. Without an absolute URL, nothing is run.
    ///   - run: Runs one experiment, with tracking.
    /// - Returns: `nil` when the user stays on the current URL.
    static func redirectUrl(experiments: [Experiment], currentUrl: String?,
                            run: (Experiment) -> ExperimentResult) -> String? {
        guard let currentUrl, WhatwgURL.parse(currentUrl) != nil else { return nil }

        for experiment in experiments where isRedirect(experiment) {
            guard hasValidRedirects(experiment) else {
                logger.warning("Skip \(experiment.key) because a redirect URL is not an absolute URL")
                continue
            }
            let result = run(experiment)
            guard result.inExperiment else { continue }

            // Unlike JS, always the encoded form: a browser accepts the URL as it was typed, but
            // `URL(string:)` can fail on spaces and non-ASCII characters
            guard let redirect = result.value.dictionary?[urlRedirectKey]?.string,
                  let encoded = WhatwgURL.parse(redirect)?.href else { return nil }
            let url = experiment.persistQueryString == true
                ? mergeQueryStrings(from: currentUrl, into: encoded)
                : encoded
            // The experiment also runs on the redirect URL, so the user would be redirected again there
            if UrlTargeting.isTargeted(url: url, targets: experiment.urlPatterns ?? []) {
                logger.info("Skip redirect of \(experiment.key) because it targets the redirect URL too")
                return nil
            }
            return url
        }
        return nil
    }

    /// Adds the query parameters of `currentUrl` that `redirectUrl` doesn't set itself.
    static func mergeQueryStrings(from currentUrl: String, into redirectUrl: String) -> String {
        guard let current = WhatwgURL.parse(currentUrl), var redirect = WhatwgURL.parse(redirectUrl) else {
            return redirectUrl
        }
        var params = redirect.searchParams
        let ownCount = params.count
        for param in current.searchParams
        where !params.contains(where: { Common.sameCodeUnits($0.name, param.name) }) {
            params.append(param)
        }
        // Setting the parameters encodes all of them again, which JS also does only when one is added
        if params.count > ownCount { redirect.setSearchParams(params) }
        return redirect.href
    }

    private static func isRedirect(_ experiment: Experiment) -> Bool {
        experiment.urlPatterns != nil && experiment.variations.contains { $0.dictionary?[urlRedirectKey] != nil }
    }

    /// The control has no redirect, or an empty one.
    private static func hasValidRedirects(_ experiment: Experiment) -> Bool {
        experiment.variations.allSatisfy { variation in
            guard let redirect = variation.dictionary?[urlRedirectKey], redirect.type != .null else { return true }
            guard let url = redirect.string else { return false }
            return url.isEmpty || WhatwgURL.parse(url) != nil
        }
    }
}
