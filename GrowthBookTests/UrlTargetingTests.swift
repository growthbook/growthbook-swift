import XCTest

@testable import GrowthBook

/// The fixtures hold outputs of the JS SDK's `isURLTargeted` and of the browser `URL` class.
final class UrlTargetingTests: XCTestCase {

    // MARK: - Parity with JS

    func testUrlParsingMatchesTheBrowser() throws {
        let base = WhatwgURL.parse("https://_")
        for testCase in try cases("whatwg-url-cases") {
            let input = testCase[0].stringValue
            let url = WhatwgURL.parse(input, base: base)
            guard testCase[1].string != nil else {
                XCTAssertNil(url, "\(input) should be invalid")
                continue
            }
            XCTAssertEqual(url?.href, testCase[1].string, "href of \(input)")
            XCTAssertEqual(url?.origin, testCase[2].string, "origin of \(input)")
            XCTAssertEqual(url?.host, testCase[3].string, "host of \(input)")
            XCTAssertEqual(url?.pathname, testCase[4].string, "pathname of \(input)")
            XCTAssertEqual(url?.hash, testCase[5].string, "hash of \(input)")
            XCTAssertEqual(url?.searchParams.map { [$0.name, $0.value] },
                           testCase[6].arrayValue.map { $0.arrayValue.map(\.stringValue) },
                           "searchParams of \(input)")
        }
    }

    func testTargetingMatchesTheJsSdk() throws {
        for testCase in try cases("url-targeting-cases") {
            let targets = testCase[2].arrayValue.map { UrlTarget(json: $0.dictionaryValue) }
            XCTAssertEqual(UrlTargeting.isTargeted(url: testCase[1].stringValue, targets: targets),
                           testCase[3].boolValue, testCase[0].stringValue)
        }
    }

    private func matches(_ pattern: String, _ url: String) -> Bool {
        UrlTargeting.isTargeted(url: url, targets: [UrlTarget(type: .regex, pattern: pattern)])
    }

    func testJsRegexSyntax() {
        XCTAssertTrue(matches("", "https://example.com/a"))
        XCTAssertTrue(matches("#a{2}/{id}$", "https://example.com/#aa/{id}"))
        XCTAssertTrue(matches("^[^[]+$", "https://example.com/a"))
        XCTAssertTrue(matches("/a[&&]b", "https://example.com/a&b"))
        XCTAssertTrue(matches(#"/[\w-]+\.html$"#, "https://example.com/a-b.html"))
        XCTAssertTrue(matches(#"\products"#, "https://example.com/products"))
        XCTAssertTrue(matches("/a[^]c", "https://example.com/abc"))
        XCTAssertFalse(matches("[]", "https://example.com/a"))
        XCTAssertTrue(matches(#"/(?<x>\d)\k<x>$"#, "https://example.com/11"))
        XCTAssertFalse(matches("(", "https://example.com/("))
        XCTAssertFalse(matches("[a", "https://example.com/a"))
        XCTAssertFalse(matches("a\\", "https://example.com/a"))
    }

    func testRegexGroupNames() {
        XCTAssertTrue(matches("/products/(?<product_id>[0-9]+)$", "https://example.com/products/123"))
        XCTAssertTrue(matches(#"/(?<$a>\d)(?<b_1>\d)\k<b_1>\k<$a>$"#, "https://example.com/1221"))
        XCTAssertFalse(matches(#"/(?<$a>\d)(?<b_1>\d)\k<b_1>\k<$a>$"#, "https://example.com/1212"))
        XCTAssertTrue(matches(#"(?<=/)\k$"#, "https://example.com/k"), "A literal, as no group has a name")
        XCTAssertFalse(matches("/(?<1a>b)", "https://example.com/b"))
        XCTAssertFalse(matches(#"/(?<a>b)\k<c>"#, "https://example.com/bb"))
    }

    func testRegexReferences() {
        let optional = #"^/(shop/)?products/\1[0-9]+$"#
        XCTAssertTrue(matches(optional, "https://example.com/products/123"), "The unmatched group is empty")
        XCTAssertTrue(matches(optional, "https://example.com/shop/products/shop/123"))
        XCTAssertFalse(matches(optional, "https://example.com/shop/products/123"))

        XCTAssertTrue(matches(#"^/((a)|b)-\2c\1$"#, "https://example.com/b-cb"))
        XCTAssertTrue(matches(#"^/\1(a)$"#, "https://example.com/a"), "The group comes later")
        XCTAssertTrue(matches(#"^/(a\1)$"#, "https://example.com/a"), "The group isn't closed yet")
        XCTAssertTrue(matches(#"^/\141(b)[\143]$"#, "https://example.com/abc"), "Octal character codes")
    }

    func testRegexSyntaxThatJsRejectsNeverMatches() {
        for pattern in ["^/a++$", "^/a*+", "^/a?+", "^/a{2}+", "^/a**", "^/(?>a)", "^/(?i)a", "^/(?x:a)", "^/(?#b)a",
                        "^*/a", "/|+a", "(*a)", "/a)", "(/a", "/a{2,1}", "{1}a"] {
            XCTAssertFalse(matches(pattern, "https://example.com/aaa"), pattern)
        }
        XCTAssertTrue(matches("^/a+?a{1,}?$", "https://example.com/aaa"))
        XCTAssertTrue(matches("^/(?i:A)+$", "https://example.com/aaa"))
    }

    func testFiveUnderscoresAreAWildcardAsInJs() {
        func matchesSimple(_ pattern: String) -> Bool {
            UrlTargeting.isTargeted(url: "https://example.com/files/report.json",
                                    targets: [UrlTarget(type: .simple, pattern: pattern)])
        }
        XCTAssertTrue(matchesSimple("/files/_____.json"))
        XCTAssertFalse(matchesSimple("/files/____.json"))
    }

    func testParameterNamesAreComparedByCodeUnits() {
        let targets = [UrlTarget(type: .simple, pattern: "/?caf\u{E9}=1")]
        XCTAssertTrue(UrlTargeting.isTargeted(url: "https://example.com/?cafe\u{301}=2&caf\u{E9}=1", targets: targets))
        XCTAssertFalse(UrlTargeting.isTargeted(url: "https://example.com/?cafe\u{301}=1", targets: targets))
    }

    func testPathThatLooksLikeAHostIsKeptApart() {
        XCTAssertEqual(WhatwgURL.parse("mailto:/a/..//b")?.href, "mailto:/.//b")
    }

    // MARK: - Slow patterns

    func testCatastrophicRegexStopsWithoutMatching() {
        let url = "https://example.com/" + String(repeating: "a", count: 60) + "!"
        let regex = "^/(.*a){12}$"
        let start = Date()

        XCTAssertFalse(UrlTargeting.isTargeted(url: url, targets: [UrlTarget(type: .regex, pattern: regex)]))
        XCTAssertTrue(UrlTargeting.isTargeted(url: url, targets: [
            UrlTarget(type: .regex, pattern: regex, include: false),
            UrlTarget(type: .simple, pattern: "example.com/*"),
        ]))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testSlowRegexesShareOneTimeLimit() {
        let url = "https://example.com/" + String(repeating: "a", count: 60) + "!"
        let slow = UrlTarget(type: .regex, pattern: "^/(.*a){12}$")
        let start = Date()

        XCTAssertTrue(UrlTargeting.isTargeted(
            url: url, targets: Array(repeating: slow, count: 20) + [UrlTarget(type: .regex, pattern: "^/a+!$")]
        ), "A quick regex still runs after the limit")
        XCTAssertLessThan(Date().timeIntervalSince(start), 4, "20 rules with a limit each would take 5 s or more")
    }

    func testManyWildcardsAreFast() {
        let url = "https://example.com/" + String(repeating: "a", count: 5000) + "!"
        let start = Date()

        XCTAssertFalse(UrlTargeting.isTargeted(url: url, targets: [
            UrlTarget(type: .simple, pattern: "example.com/*a*a*a*a*a*a*a*a*a*a*b")
        ]))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    // MARK: - Decoding

    func testDecodingUrlPatterns() throws {
        let json = """
        {"key": "exp", "variations": [0, 1], "urlPatterns": [
            {"type": "simple", "pattern": "/a", "include": false},
            {"type": "regex", "pattern": "/b"},
            {"type": "glob", "pattern": "/c", "include": true},
            {"type": "simple", "include": true},
            "invalid"
        ]}
        """
        let decoded = try JSONDecoder().decode(Experiment.self, from: Data(json.utf8))
        let parsed = try Experiment(json: JSON(data: Data(json.utf8)).dictionaryValue)
        let roundTripped = try JSONDecoder().decode(Experiment.self, from: JSONEncoder().encode(decoded))

        for experiment in [decoded, parsed, roundTripped] {
            XCTAssertEqual(experiment.urlPatterns?.map(\.type), [.simple, .regex, .unknown, .unknown, .unknown])
            XCTAssertEqual(experiment.urlPatterns?.map(\.include), [false, true, true, true, true])
        }
    }

    // MARK: - SDK

    private let pricing = Experiment(key: "exp", variations: [0, 1], weights: [0, 1],
                                     urlPatterns: [UrlTarget(type: .simple, pattern: "example.com/pricing")])

    func testExperimentRunsOnlyOnTargetedUrls() {
        var tracked = 0
        let sdk = makeBuilder { tracked += 1 }.initializer()

        XCTAssertFalse(sdk.run(experiment: pricing).inExperiment, "No URL is set")
        sdk.setURL("https://example.com/home")
        XCTAssertFalse(sdk.run(experiment: pricing).inExperiment)
        XCTAssertEqual(tracked, 0)

        sdk.setURL("https://example.com/pricing?from=email")
        XCTAssertTrue(sdk.run(experiment: pricing).inExperiment)
        XCTAssertEqual(tracked, 1)

        sdk.setURL(nil)
        XCTAssertFalse(sdk.run(experiment: pricing).inExperiment)
    }

    func testBuilderUrl() {
        let sdk = makeBuilder().setURL("https://example.com/pricing").initializer()
        XCTAssertTrue(sdk.run(experiment: pricing).inExperiment)
    }

    func testOverridesDoNotApplyOnUntargetedUrls() {
        let sdk = makeBuilder().setForcedVariations(forcedVariations: ["exp": 1]).initializer()

        sdk.setURL("https://example.com/home?exp=1")
        XCTAssertFalse(sdk.run(experiment: pricing).inExperiment)

        sdk.setURL("https://example.com/pricing?exp=0")
        let result = sdk.run(experiment: pricing)
        XCTAssertTrue(result.inExperiment)
        XCTAssertEqual(result.variationId, 0, "The query string wins over forced variations")
        XCTAssertEqual(result.hashUsed, false)
    }

    func testRemoteEvalSendsTheUrlWhenItChanges() {
        let client = PostRecorder(successResponse: MockResponse().successResponse, error: nil as Error?)
        let sdk = makeBuilder(remoteEval: true).setNetworkDispatcher(networkDispatcher: client).initializer()
        client.urls.removeAll()

        sdk.setURL("https://example.com/a")
        sdk.setURL("https://example.com/a")
        sdk.setURL(nil)

        XCTAssertEqual(client.urls, ["https://example.com/a", nil])
    }

    func testSettingTheSameUrlRetriesAFailedRemoteEval() {
        let client = PostRecorder(successResponse: MockResponse().successResponse, error: nil as Error?)
        let sdk = makeBuilder(remoteEval: true).setNetworkDispatcher(networkDispatcher: client).initializer()
        client.urls.removeAll()

        client.successResponse = nil
        client.error = URLError(.notConnectedToInternet)
        sdk.setURL("https://example.com/a")
        client.successResponse = MockResponse().successResponse
        sdk.setURL("https://example.com/a")
        XCTAssertEqual(client.urls.count, 2, "Retried after the failure")

        sdk.setURL("https://example.com/a")
        XCTAssertEqual(client.urls.count, 2, "Not repeated after a success")
    }

    func testARecoveredRefreshStopsTheRetry() {
        let client = PostRecorder(successResponse: MockResponse().successResponse, error: nil as Error?)
        let sdk = makeBuilder(remoteEval: true, ttlSeconds: 0).setNetworkDispatcher(networkDispatcher: client).initializer()

        client.successResponse = nil
        client.error = URLError(.notConnectedToInternet)
        sdk.setURL("https://example.com/a")
        client.successResponse = MockResponse().successResponse
        client.urls.removeAll()
        sdk.refreshCache()
        XCTAssertEqual(client.urls, ["https://example.com/a"])

        sdk.setURL("https://example.com/a")
        XCTAssertEqual(client.urls.count, 1, "The refresh already evaluated this URL")
    }

    func testAnUnusableReplyIsStillRetried() {
        let client = PostRecorder(successResponse: MockResponse().successResponse, error: nil as Error?)
        let sdk = makeBuilder(remoteEval: true).setNetworkDispatcher(networkDispatcher: client).initializer()

        client.successResponse = "not json"
        sdk.setURL("https://example.com/a")
        client.urls.removeAll()
        sdk.setURL("https://example.com/a")
        XCTAssertEqual(client.urls.count, 1)
    }

    func testUrlsThatDifferOnlyInUnicodeFormAreDifferent() {
        let client = PostRecorder(successResponse: MockResponse().successResponse, error: nil as Error?)
        let sdk = makeBuilder(remoteEval: true).setNetworkDispatcher(networkDispatcher: client).initializer()
        client.urls.removeAll()

        sdk.setURL("https://example.com/caf\u{E9}")
        sdk.setURL("https://example.com/cafe\u{301}")
        XCTAssertEqual(client.urls.count, 2)
    }

    func testReadmeExample() {
        let experiment = Experiment(key: "pricing-page", variations: ["control", "new"], urlPatterns: [
            UrlTarget(type: .simple, pattern: "example.com/pricing*"),
            UrlTarget(type: .regex, pattern: "/pricing/internal", include: false),
        ])
        let sdk = makeBuilder().setURL("https://example.com/pricing").initializer()
        XCTAssertTrue(sdk.run(experiment: experiment).inExperiment)
        sdk.setURL("https://example.com/pricing/internal")
        XCTAssertFalse(sdk.run(experiment: experiment).inExperiment)
    }

    // MARK: - Helpers

    private func makeBuilder(remoteEval: Bool = false, ttlSeconds: Int = 60, onTrack: @escaping () -> Void = {}) -> GrowthBookBuilder {
        GrowthBookBuilder(
            apiHost: "https://host.com",
            clientKey: "sdk-url-targeting",
            attributes: ["id": UUID().uuidString],
            trackingCallback: { _, _ in onTrack() },
            backgroundSync: false,
            remoteEval: remoteEval,
            ttlSeconds: ttlSeconds
        )
        .setNetworkDispatcher(networkDispatcher: MockNetworkClient(successResponse: MockResponse().successResponse, error: nil))
    }

    private func cases(_ fixture: String) throws -> [JSON] {
        let cases = try XCTUnwrap(TestHelper().loadJSON(named: fixture, failIfMissing: true)?["cases"].array)
        XCTAssertFalse(cases.isEmpty)
        return cases
    }
}

private class PostRecorder: MockNetworkClient {
    var urls: [String?] = []

    override func consumePOSTRequest(url: String, params: [String: Any], successResult: @escaping (Data) -> Void, errorResult: @escaping (any Error) -> Void) {
        urls.append(params["url"] as? String)
        super.consumePOSTRequest(url: url, params: params, successResult: successResult, errorResult: errorResult)
    }
}
