import XCTest

@testable import GrowthBook

final class UrlRedirectTests: XCTestCase {

    private let home = "https://example.com/home"
    private let newHome = "https://example.com/home-new"

    // MARK: - Conformance

    func testMergedParameterNamesAreComparedByCodeUnits() {
        XCTAssertEqual(UrlRedirects.mergeQueryStrings(from: "https://example.com/?cafe\u{301}=1",
                                                      into: "https://example.com/new?caf\u{E9}=2"),
                       "https://example.com/new?caf%C3%A9=2&cafe%CC%81=1")
    }

    func testMergeQueryStringsMatchesJs() throws {
        let cases = try XCTUnwrap(TestHelper().loadJSON(named: "merge-query-strings-cases", failIfMissing: true)?["cases"].array)
        XCTAssertFalse(cases.isEmpty)
        for test in cases {
            XCTAssertEqual(UrlRedirects.mergeQueryStrings(from: test[1].stringValue, into: test[2].stringValue),
                           test[3].stringValue, test[0].stringValue)
        }
    }

    func testUrlRedirectSpec() throws {
        let cases = try XCTUnwrap(TestHelper().getSpecData()?["urlRedirect"].array)
        XCTAssertFalse(cases.isEmpty)
        for test in cases {
            let name = test[0].stringValue
            let context = test[1]
            let payload = JSON(["features": [:], "experiments": context["experiments"].arrayObject ?? []])
            let sdk = makeBuilder(attributes: context["attributes"].dictionaryObject ?? [:], payload: try payload.rawData())
                .setURL(context["url"].stringValue)
                .initializer()
            var results: [ExperimentResult] = []
            sdk.subscribe { _, result in if result.inExperiment { results.append(result) } }

            let url = sdk.getRedirectUrl()

            let expected = test[2].arrayValue
            XCTAssertEqual(results.map { $0.value["urlRedirect"].string }, expected.map { $0["urlRedirect"].string }, name)
            XCTAssertEqual(url, expected.last?["urlWithParams"].string, name)
        }
    }

    // MARK: - Choosing the redirect

    func testFirstExperimentTheUserIsInDecides() {
        let sdk = makeSDK(url: home)
        var ran: [String] = []
        sdk.subscribe { experiment, _ in ran.append(experiment.key) }

        let experiments = [redirect("skipped", isActive: false), redirect("control", variation: 0), redirect("later")]
        XCTAssertNil(sdk.getRedirectUrl(experiments: experiments), "The user got the control")
        XCTAssertEqual(ran, ["skipped", "control"])
        XCTAssertEqual(sdk.getRedirectUrl(experiments: [redirect("later")]), newHome)
    }

    func testOtherExperimentsAreNotRun() {
        let sdk = makeSDK(url: home)
        sdk.subscribe { experiment, _ in XCTFail("\(experiment.key) was run") }
        let everywhere = [UrlTarget(type: .simple, pattern: "/*")]

        XCTAssertNil(sdk.getRedirectUrl(experiments: [
            Experiment(key: "visual", variations: [[:], ["css": "a{}"]], urlPatterns: everywhere),
            Experiment(key: "values", variations: ["a", "b"], urlPatterns: everywhere),
            Experiment(key: "no-patterns", variations: [[:], ["urlRedirect": newHome]]),
            redirect("relative", to: "/home-new"),
            redirect("not-a-string", to: 5),
        ]))
    }

    func testNeedsAnAbsoluteCurrentUrl() {
        let sdk = makeSDK(url: nil)
        let anywhere = redirect("exp", pattern: "/*")
        XCTAssertNil(sdk.getRedirectUrl(experiments: [anywhere]))
        sdk.setURL("/home")
        XCTAssertNil(sdk.getRedirectUrl(experiments: [anywhere]))
    }

    func testNoRedirectToAUrlTheExperimentTargets() {
        let sdk = makeSDK(url: home)
        XCTAssertNil(sdk.getRedirectUrl(experiments: [redirect("exp", pattern: "example.com/home*")]))
    }

    func testRedirectUrlIsEncoded() {
        let sdk = makeSDK(url: home)
        let expected = [
            "https://example.com/new page": "https://example.com/new%20page",
            "https://example.com/caf\u{E9}": "https://example.com/caf%C3%A9",
            " https://example.com/new ": "https://example.com/new",
        ]
        for (typed, encoded) in expected {
            XCTAssertEqual(sdk.getRedirectUrl(experiments: [redirect("exp", to: typed)]), encoded)
        }
    }

    func testDraftAndStoppedExperiments() {
        let sdk = makeSDK(url: home)
        XCTAssertNil(sdk.getRedirectUrl(experiments: [redirect("exp", status: "draft")]))
        XCTAssertNil(sdk.getRedirectUrl(experiments: [redirect("exp", status: "stopped")]))
        XCTAssertEqual(sdk.getRedirectUrl(experiments: [redirect("exp", status: "stopped", force: 1)]), newHome,
                       "A stopped experiment still rolls out its winner")
        XCTAssertEqual(sdk.getRedirectUrl(experiments: [redirect("exp", status: "running")]), newHome)
    }

    // MARK: - Payload

    func testExperimentsFromTheNetworkSurviveInTheCache() throws {
        for key in [nil, encryptionKey] {
            let clientKey = "redirect-\(UUID().uuidString)"
            let network = MockNetworkClient(successResponse: try payload(to: newHome, encryptedWith: key), error: nil as Error?)
            let first = makeBuilder(clientKey: clientKey, encryptionKey: key, network: network).setURL(home).initializer()
            XCTAssertEqual(first.getRedirectUrl(), newHome)

            let offline = MockNetworkClient(successResponse: nil, error: URLError(.notConnectedToInternet))
            let second = makeBuilder(clientKey: clientKey, encryptionKey: key, network: offline).setURL(home).initializer()
            XCTAssertEqual(second.getRedirectUrl(), newHome, "Read from the cache")
            second.clearCache()
        }
    }

    func testPreloadedExperimentsSurviveInTheCache() throws {
        for key in [nil, encryptionKey] {
            let clientKey = "redirect-\(UUID().uuidString)"
            let data = Data(try payload(to: newHome, encryptedWith: key).utf8)
            let first = makeBuilder(clientKey: clientKey, encryptionKey: key, payload: data).setURL(home).initializer()
            XCTAssertEqual(first.getRedirectUrl(), newHome)

            let offline = MockNetworkClient(successResponse: nil, error: URLError(.notConnectedToInternet))
            let second = makeBuilder(clientKey: clientKey, encryptionKey: key, network: offline).setURL(home).initializer()
            XCTAssertEqual(second.getRedirectUrl(), newHome, "Read from the cache")
            second.clearCache()
        }
    }

    func testPayloadWithoutExperimentsRemovesThem() throws {
        let clientKey = "redirect-\(UUID().uuidString)"
        let network = MockNetworkClient(successResponse: try payload(to: newHome), error: nil as Error?)
        let sdk = makeBuilder(clientKey: clientKey, network: network).setURL(home).initializer()
        XCTAssertEqual(sdk.getRedirectUrl(), newHome)

        network.successResponse = #"{"features":{"flag":{"defaultValue":true}}}"#
        sdk.refreshCache()
        XCTAssertNil(sdk.getRedirectUrl())

        network.successResponse = nil
        network.error = URLError(.notConnectedToInternet)
        let next = makeBuilder(clientKey: clientKey, network: network).setURL(home).initializer()
        XCTAssertNil(next.getRedirectUrl(), "Also removed from the cache")
        next.clearCache()
    }

    func testUnreadableEncryptedExperimentsKeepTheEarlierOnes() throws {
        let network = MockNetworkClient(successResponse: try payload(to: newHome, encryptedWith: encryptionKey), error: nil as Error?)
        var errors: [SDKError?] = []
        let sdk = makeBuilder(encryptionKey: encryptionKey, network: network)
            .setRefreshHandler { errors.append($0) }
            .setURL(home).initializer()

        network.successResponse = #"{"features":{"flag":{"defaultValue":true}},"encryptedExperiments":"broken"}"#
        sdk.refreshCache()

        XCTAssertEqual(errors.last??.code, .failedEncryptedExperiments)
        XCTAssertEqual(sdk.getRedirectUrl(), newHome)
        sdk.clearCache()
    }

    func testStableSessionKeepsItsExperiments() throws {
        let clientKey = "redirect-\(UUID().uuidString)"
        let network = MockNetworkClient(successResponse: try payload(to: newHome), error: nil as Error?)
        let sdk = makeBuilder(clientKey: clientKey, network: network).setStableSession(true).setURL(home).initializer()
        XCTAssertEqual(sdk.getRedirectUrl(), newHome)

        network.successResponse = try payload(to: "https://example.com/other")
        sdk.refreshCache()
        XCTAssertEqual(sdk.getRedirectUrl(), newHome)

        let next = makeBuilder(clientKey: clientKey, network: network).setURL(home).initializer()
        XCTAssertEqual(next.getRedirectUrl(), "https://example.com/other")
        next.clearCache()
    }

    func testPreloadWithOnlyExperimentsIsCached() throws {
        let clientKey = "redirect-\(UUID().uuidString)"
        let older = Data(try payload(to: "https://example.com/older").utf8)
        _ = makeBuilder(clientKey: clientKey, payload: older).initializer()

        var redirectOnly = try JSON(data: Data(payload(to: newHome).utf8))
        redirectOnly["features"] = [:]
        let first = makeBuilder(clientKey: clientKey, payload: try redirectOnly.rawData()).setURL(home).initializer()
        XCTAssertEqual(first.getRedirectUrl(), newHome)

        let offline = MockNetworkClient(successResponse: nil, error: URLError(.notConnectedToInternet))
        let second = makeBuilder(clientKey: clientKey, network: offline).setURL(home).initializer()
        XCTAssertEqual(second.getRedirectUrl(), newHome)
        XCTAssertFalse(second.isOn(feature: "flag"), "The features are cached with the experiments")

        _ = makeBuilder(clientKey: clientKey, payload: Data(#"{"features":{}}"#.utf8)).initializer()
        let third = makeBuilder(clientKey: clientKey, network: offline).setURL(home).initializer()
        XCTAssertEqual(third.getRedirectUrl(), newHome, "An empty preload leaves the cache alone")
        third.clearCache()
    }

    func testStableSessionKeepsItsStickyAssignments() throws {
        let service = InMemoryStickyBucketService()
        service.docs["id||1"] = StickyAssignmentsDocument(attributeName: "id", attributeValue: "1",
                                                          assignments: ["split__0": "0"])
        let network = MockNetworkClient(successResponse: try payload(to: newHome), error: nil as Error?)
        let sdk = makeBuilder(network: network).setStableSession(true)
            .setStickyBucketService(stickyBucketService: service).setURL(home).initializer()
        XCTAssertNil(sdk.getRedirectUrl(), "Assigned to the control, although the weights now give the redirect")

        network.successResponse = #"{"features":{"flag":{"defaultValue":true}},"experiments":[]}"#
        sdk.refreshCache()
        XCTAssertNil(sdk.getRedirectUrl())
        XCTAssertEqual(service.docs["id||1"]?.assignments, ["split__0": "0"])
        sdk.clearCache()
    }

    func testAppExperimentsKeepTheirStickyAssignments() {
        let assignments = ["exp__0": "0", "other__0": "1"]
        for stored in ["deviceId", "company"] {
            let service = InMemoryStickyBucketService()
            service.docs["\(stored)||x"] = StickyAssignmentsDocument(attributeName: stored, attributeValue: "x",
                                                                    assignments: assignments)
            let sdk = makeBuilder(attributes: ["deviceId": "x", "company": "x"])
                .setStickyBucketService(stickyBucketService: service).setURL(home).initializer()
            let experiment = Experiment(key: "exp", variations: [[:], ["urlRedirect": newHome]],
                                        hashAttribute: "deviceId", fallBackAttribute: "company", weights: [0, 1],
                                        meta: ["0", "1"].map { VariationMeta(json: ["key": JSON($0)]) },
                                        urlPatterns: [UrlTarget(type: .simple, pattern: "example.com/home")])

            XCTAssertNil(sdk.getRedirectUrl(experiments: [experiment]), "Assigned to the control by \(stored)")
            XCTAssertEqual(service.docs["\(stored)||x"]?.assignments, assignments)

            sdk.setAttributes(attributes: ["deviceId": "new", "company": "new"])
            XCTAssertEqual(sdk.getRedirectUrl(experiments: [experiment]), newHome, "Another user")
        }
    }

    func testUnreadableCachedExperimentsAreReportedAfterA304() throws {
        let clientKey = "redirect-\(UUID().uuidString)"
        let network = MockNetworkClient(successResponse: try payload(to: newHome, encryptedWith: encryptionKey), error: nil as Error?)
        _ = makeBuilder(clientKey: clientKey, encryptionKey: encryptionKey, network: network).initializer()

        network.successResponse = nil
        network.error = NSError(domain: "HTTPError", code: 304)
        let otherKey = Data(repeating: 9, count: 16).base64EncodedString()
        for (key, expected) in [(encryptionKey, nil), (otherKey, SDKErrorCode.failedEncryptedExperiments)] {
            var errors: [SDKError?] = []
            let sdk = makeBuilder(clientKey: clientKey, encryptionKey: key, network: network)
                .setRefreshHandler { errors.append($0) }.setURL(home).initializer()
            XCTAssertEqual(errors.count, 1)
            XCTAssertEqual(errors.last??.code, expected)
            XCTAssertEqual(sdk.getRedirectUrl(), expected == nil ? newHome : nil)
        }
        makeBuilder(clientKey: clientKey).initializer().clearCache()
    }

    func testStickyBucketAttributesIncludeThePayloadExperiments() {
        let experiment = Experiment(key: "exp", variations: [[:], [:]], hashAttribute: "deviceId", fallBackAttribute: "company")
        let context = EvalContext(globalContext: GlobalContext(experiments: [experiment]),
                                  userContext: UserContext(attributes: JSON([:])),
                                  stackContext: StackContext(), options: ClientOptions(isEnabled: true, isQaMode: false, trackingClosure: { _, _ in }))
        XCTAssertEqual(Set(Utils.deriveStickyBucketIdentifierAttributes(context: context, data: nil)), ["deviceId", "company"])
    }

    // MARK: - Helpers

    /// Made for this test, not a real key
    private let encryptionKey = Data((0..<16).map { UInt8($0) }).base64EncodedString()

    /// An experiment on `/home` that puts everyone in `variation`.
    private func redirect(_ key: String, to url: Any = "https://example.com/home-new", pattern: String = "example.com/home",
                          variation: Int = 1, isActive: Bool = true, status: String? = nil, force: Int? = nil) -> Experiment {
        Experiment(key: key, variations: [[String: Any](), ["urlRedirect": url]],
                   weights: variation == 0 ? [1, 0] : [0, 1], isActive: isActive, force: force,
                   urlPatterns: [UrlTarget(type: .simple, pattern: pattern)], status: status)
    }

    /// As the GrowthBook API writes it, with a visual experiment after the redirect.
    private func payload(to url: String, encryptedWith key: String? = nil) throws -> String {
        let features = #"{"flag":{"defaultValue":true}}"#
        let experiments = """
        [{"key":"split","changeId":"c1","status":"running","variations":[{"urlRedirect":""},{"urlRedirect":"\(url)"}],
          "hashVersion":2,"hashAttribute":"id","urlPatterns":[{"include":true,"pattern":"\(home)","type":"simple"}],
          "weights":[0,1],"meta":[{"key":"0"},{"key":"1"}],"seed":"s","phase":"0","coverage":1,
          "filters":[{"attribute":"id","seed":"n","hashVersion":2,"ranges":[[0,1]]}]},
         {"key":"visual","status":"running","variations":[{"css":"","js":"","domMutations":[]},{"css":"a{}","js":"","domMutations":[]}],
          "urlPatterns":[{"include":true,"pattern":"/*","type":"simple"}],"weights":[0.5,0.5]}]
        """
        guard let key else { return #"{"features":\#(features),"experiments":\#(experiments)}"# }
        return #"{"features":{},"experiments":[],"encryptedFeatures":"\#(try encrypt(features, key))","encryptedExperiments":"\#(try encrypt(experiments, key))"}"#
    }

    private func encrypt(_ text: String, _ key: String) throws -> String {
        let iv = [UInt8](repeating: 7, count: 16)
        let cipherText = try Crypto().encrypt(key: [UInt8](XCTUnwrap(Data(base64Encoded: key))), iv: iv, plainText: Array(text.utf8))
        return Data(iv).base64EncodedString() + "." + Data(cipherText).base64EncodedString()
    }

    private func makeSDK(url: String?) -> GrowthBookSDK {
        let sdk = makeBuilder().initializer()
        sdk.setURL(url)
        return sdk
    }

    private func makeBuilder(clientKey: String = "redirect-\(UUID().uuidString)", attributes: [String: Any] = ["id": "1"],
                             encryptionKey: String? = nil, payload: Data? = nil,
                             network: MockNetworkClient? = nil) -> GrowthBookBuilder {
        GrowthBookBuilder(
            apiHost: "https://host.com",
            clientKey: clientKey,
            encryptionKey: encryptionKey,
            attributes: attributes,
            features: payload,
            trackingCallback: { _, _ in },
            backgroundSync: false,
            ttlSeconds: 0
        )
        .setNetworkDispatcher(networkDispatcher: network ?? MockNetworkClient(successResponse: nil, error: nil as Error?))
    }
}

private class InMemoryStickyBucketService: NSObject, StickyBucketServiceProtocol {
    var docs: [String: StickyAssignmentsDocument] = [:]

    func getAssignments(attributeName: String, attributeValue: String,
                        completion: @escaping (StickyAssignmentsDocument?, Error?) -> Void) {
        completion(docs["\(attributeName)||\(attributeValue)"], nil)
    }

    func saveAssignments(doc: StickyAssignmentsDocument, completion: @escaping (Error?) -> Void) {
        docs["\(doc.attributeName)||\(doc.attributeValue)"] = doc
        completion(nil)
    }

    func getAllAssignments(attributes: [String: String],
                           completion: @escaping ([String: StickyAssignmentsDocument]?, Error?) -> Void) {
        completion(docs.filter { attributes[$0.value.attributeName] == $0.value.attributeValue }, nil)
    }
}
