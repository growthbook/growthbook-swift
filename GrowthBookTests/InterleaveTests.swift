import XCTest

@testable import GrowthBook

/// The SDK side of interleaving that the shared cases don't reach: how definitions arrive, are
/// cached and locked, how exposures reach plugins, and the callback and async plumbing.
class InterleaveTests: XCTestCase {

    private let encryptionKey = "BhB1wORFmZLTDjbvstvS8w=="
    private let testApiHost = "https://host.com"
    /// What the SDK's refresh handler runs; swapped per wait, since the handler is fixed at build time.
    private var onRefresh: () -> Void = {}

    private static let flag = #""$interleave:search":{"defaultValue":"popular","rules":[{"id":"$interleave:search","force":{"interleave":true},"coverage":1,"hashAttribute":"id","seed":"s","hashVersion":2}]}"#

    private static func definition(trackingKey: String = "search-tk") -> String {
        #"{"search":{"trackingKey":"\#(trackingKey)","hashAttribute":"id","seed":"s","variations":[{"key":"popular","config":{"list":"popular"}},{"key":"buyers","config":{"list":"buyers"}}]}}"#
    }

    private static func payload(interleavings: String? = definition()) -> String {
        let section = interleavings.map { #","interleavings":\#($0)"# } ?? ""
        return #"{"features":{\#(flag)}\#(section)}"#
    }

    private let lists: [String: [String]] = ["popular": ["a", "b", "c"], "buyers": ["x", "b", "y"]]

    private func makeNetworkSDK(clientKey: String, client: NetworkProtocol, stableSession: Bool = false,
                                encryptionKey: String? = nil) -> GrowthBookSDK {
        let loaded = expectation(description: "loaded")
        loaded.assertForOverFulfill = false
        onRefresh = { loaded.fulfill() }
        let sdk = GrowthBookBuilder(apiHost: testApiHost, clientKey: clientKey, encryptionKey: encryptionKey,
                                    attributes: ["id": "u1"], trackingCallback: { _, _ in },
                                    backgroundSync: false, ttlSeconds: 0)
            .setStableSession(stableSession)
            .setRefreshHandler(refreshHandler: { [weak self] _ in self?.onRefresh() })
            .setNetworkDispatcher(networkDispatcher: client)
            .initializer()
        wait(for: [loaded], timeout: 2)
        return sdk
    }

    private func refresh(_ sdk: GrowthBookSDK, client: MockNetworkClient, with response: String) {
        let refreshed = expectation(description: "refreshed")
        refreshed.assertForOverFulfill = false
        client.successResponse = response
        onRefresh = { refreshed.fulfill() }
        sdk.refreshCache()
        wait(for: [refreshed], timeout: 2)
    }

    private func preloaded(_ payload: String) -> GrowthBookSDK {
        GrowthBookBuilder(features: payload.data(using: .utf8)!, attributes: ["id": "u1"],
                          trackingCallback: { _, _ in }, refreshHandler: nil, backgroundSync: false)
            .initializer()
    }

    // MARK: - Payload, cache and stableSession

    func testFetchedInterleavingsAreAppliedAndCachedForTheNextLaunch() {
        let clientKey = "interleave-cache-round-trip"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }

        let sdk = makeNetworkSDK(clientKey: clientKey, client: MockNetworkClient(successResponse: Self.payload(), error: nil))
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").map(\.key), ["popular", "buyers"])

        // A later launch that can't reach the network gets them from the cache
        let offline = makeNetworkSDK(clientKey: clientKey,
                                     client: MockNetworkClient(successResponse: nil, error: SDKError.failedToLoadData))
        XCTAssertEqual(offline.getInterleaveRankers(forKey: "search").map(\.key), ["popular", "buyers"])
    }

    func testAPayloadWithoutInterleavingsClearsThemAndTheirCache() {
        let clientKey = "interleave-cleared"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        let client = MockNetworkClient(successResponse: Self.payload(), error: nil)
        let sdk = makeNetworkSDK(clientKey: clientKey, client: client)
        XCTAssertFalse(sdk.getInterleaveRankers().isEmpty)

        refresh(sdk, client: client, with: Self.payload(interleavings: nil))

        XCTAssertTrue(sdk.getInterleaveRankers().isEmpty, "a stopped experiment stops being drafted")
        XCTAssertEqual(manager.getContent(fileName: Constants.interleavingsCache), Data())
    }

    /// A remote-evaluation reply carries only features and experiments (proxy-eval), so it must not
    /// clear the definitions a preloaded payload supplied.
    func testARemoteEvalReplyKeepsTheDefinitions() {
        let clientKey = "interleave-remote-eval"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        let evaluated = #"{"features":{"$interleave:search":{"defaultValue":{"interleave":true}}},"experiments":[]}"#
        let client = MockNetworkClient(successResponse: evaluated, error: nil)
        let sdk = GrowthBookBuilder(apiHost: testApiHost, clientKey: clientKey, attributes: ["id": "u1"],
                                    features: Self.payload().data(using: .utf8)!, trackingCallback: { _, _ in },
                                    backgroundSync: false, remoteEval: true)
            .setNetworkDispatcher(networkDispatcher: client)
            .initializer()
        let before = client.callCount

        sdk.refreshForRemoteEval()

        XCTAssertGreaterThan(client.callCount, before, "re-evaluated remotely")
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").count, 2)
        XCTAssertTrue(try draft(sdk).inExperiment)
    }

    func testAMalformedSectionCountsAsNoneWithoutCostingTheFeatures() {
        let sdk = preloaded(Self.payload(interleavings: #""not an object""#))
        XCTAssertTrue(sdk.getInterleaveRankers().isEmpty)
        XCTAssertTrue(sdk.evalFeature(id: "$interleave:search").value?["interleave"].boolValue ?? false)
    }

    func testEncryptedInterleavingsAreDecryptedAndCachedEncrypted() throws {
        let clientKey = "interleave-encrypted"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        let encrypted = try encrypt(Self.definition())
        let payload = #"{"features":{\#(Self.flag)},"encryptedInterleavings":"\#(encrypted)"}"#

        let sdk = makeNetworkSDK(clientKey: clientKey, client: MockNetworkClient(successResponse: payload, error: nil),
                                 encryptionKey: encryptionKey)
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").count, 2)
        XCTAssertEqual(manager.getContent(fileName: Constants.interleavingsCache), encrypted.data(using: .utf8),
                       "kept encrypted at rest, as the other sections")

        let offline = makeNetworkSDK(clientKey: clientKey,
                                     client: MockNetworkClient(successResponse: nil, error: SDKError.failedToLoadData),
                                     encryptionKey: encryptionKey)
        XCTAssertEqual(offline.getInterleaveRankers(forKey: "search").count, 2)
    }

    func testUnreadableEncryptedInterleavingsKeepThePreviousOnes() {
        let clientKey = "interleave-unreadable"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        let client = MockNetworkClient(successResponse: Self.payload(), error: nil)
        let sdk = makeNetworkSDK(clientKey: clientKey, client: client, encryptionKey: encryptionKey)

        refresh(sdk, client: client,
                with: #"{"features":{\#(Self.flag)},"encryptedInterleavings":"bad.cipher"}"#)

        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").count, 2,
                       "an error, not a payload without interleavings")
    }

    func testStableSessionKeepsTheSessionsInterleavings() {
        let clientKey = "interleave-stable-session"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        let client = MockNetworkClient(successResponse: Self.payload(interleavings: Self.definition(trackingKey: "first")), error: nil)
        let sdk = makeNetworkSDK(clientKey: clientKey, client: client, stableSession: true)

        refresh(sdk, client: client, with: Self.payload(interleavings: Self.definition(trackingKey: "second")))
        XCTAssertEqual(try draft(sdk).trackingProps["experiment_id"], "first")

        refresh(sdk, client: client, with: Self.payload(interleavings: nil))
        XCTAssertEqual(try draft(sdk).trackingProps["experiment_id"], "first", "not cleared mid-session either")
    }

    /// Features cached by an SDK from before interleaving have no interleavings file. Under
    /// stableSession they came from a payload with none, so the session's interleavings lock as
    /// none rather than taking the next payload's beside the locked flags.
    func testStableSessionLocksNoInterleavingsWithFeaturesCachedWithoutThem() throws {
        let clientKey = "interleave-stable-session-upgrade"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        manager.saveContent(fileName: Constants.featureCache, content: Data("{\(Self.flag)}".utf8))
        XCTAssertNil(manager.getContent(fileName: Constants.interleavingsCache))

        let client = MockNetworkClient(successResponse: Self.payload(), error: nil)
        let sdk = makeNetworkSDK(clientKey: clientKey, client: client, stableSession: true)
        refresh(sdk, client: client, with: Self.payload())

        XCTAssertTrue(sdk.getInterleaveRankers().isEmpty)
        XCTAssertEqual(try draft(sdk).reason, .noExperiment)
        XCTAssertEqual(manager.getContent(fileName: Constants.interleavingsCache).map { !$0.isEmpty }, true,
                       "the fetched ones are cached for the next session")
    }

    /// Once a payload was applied, a missing interleavings file is one being written or one that
    /// failed to write, so a cache read must not clear the live definitions.
    func testACacheReadAfterAPayloadKeepsTheDefinitionsWhenTheirFileIsMissing() {
        let clientKey = "interleave-missing-file-after-payload"
        let cache = DroppingCache(dropping: Constants.interleavingsCache, apiKey: clientKey)
        cache.clearCache()
        defer { cache.clearCache() }

        let loaded = expectation(description: "loaded")
        loaded.assertForOverFulfill = false
        onRefresh = { loaded.fulfill() }
        let sdk = GrowthBookBuilder(apiHost: testApiHost, clientKey: clientKey, attributes: ["id": "u1"],
                                    trackingCallback: { _, _ in }, backgroundSync: false, ttlSeconds: 60)
            .setRefreshHandler(refreshHandler: { [weak self] _ in self?.onRefresh() })
            .setNetworkDispatcher(networkDispatcher: MockNetworkClient(successResponse: Self.payload(), error: nil))
            .setCachingManager(cachingManager: cache)
            .initializer()
        wait(for: [loaded], timeout: 2)
        XCTAssertNil(cache.getContent(fileName: Constants.interleavingsCache), "the write was dropped")
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").count, 2)

        // Fresh within the TTL, so this reads the cache only
        let refreshed = expectation(description: "refreshed")
        refreshed.assertForOverFulfill = false
        onRefresh = { refreshed.fulfill() }
        sdk.refreshCache()
        wait(for: [refreshed], timeout: 2)

        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").count, 2)
    }

    /// The same for a supplied payload: the builder applies and caches it before any cache read.
    func testACacheReadAfterASuppliedPayloadKeepsItsDefinitionsWhenTheirFileIsMissing() {
        let clientKey = "interleave-missing-file-after-preload"
        let cache = DroppingCache(dropping: Constants.interleavingsCache, apiKey: clientKey)
        cache.clearCache()
        defer { cache.clearCache() }

        let sdk = GrowthBookBuilder(apiHost: testApiHost, clientKey: clientKey, attributes: ["id": "u1"],
                                    features: Self.payload().data(using: .utf8)!, trackingCallback: { _, _ in },
                                    backgroundSync: false, ttlSeconds: 60)
            .setRefreshHandler(refreshHandler: { [weak self] _ in self?.onRefresh() })
            .setNetworkDispatcher(networkDispatcher: MockNetworkClient(successResponse: nil, error: SDKError.failedToLoadData))
            .setCachingManager(cachingManager: cache)
            .initializer()
        XCTAssertNotNil(cache.getContent(fileName: Constants.featureCache))
        XCTAssertNil(cache.getContent(fileName: Constants.interleavingsCache), "the write was dropped")

        // Offline: the refresh reads the cache, then falls back to it again
        let refreshed = expectation(description: "refreshed")
        refreshed.assertForOverFulfill = false
        onRefresh = { refreshed.fulfill() }
        sdk.refreshCache()
        wait(for: [refreshed], timeout: 2)

        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").count, 2)
        XCTAssertTrue(try draft(sdk).inExperiment)
    }

    /// A payload's sections are applied under one hold of the SDK's lock, so an `interleave` call
    /// can't see the new `$interleave:` flag with the previous payload's definitions.
    func testAPayloadsSectionsAreAppliedUnderOneLockHold() {
        let recorder = LockRecorder()
        let viewModel = FeaturesViewModel(delegate: recorder,
                                          dataSource: FeaturesDataSource(dispatcher: MockNetworkClient(successResponse: nil, error: nil)),
                                          cachingManager: CachingManager(apiKey: "interleave-one-lock-hold"),
                                          ttlSeconds: 0, preloadedFeatures: [:])
        defer { viewModel.manager.clearCache() }

        viewModel.prepareFeaturesData(data: Self.payload().data(using: .utf8)!)

        let applied = recorder.calls.filter { $0.name != "featuresUpdateIsComplete" }
        XCTAssertEqual(applied.map(\.name),
                       ["featuresAPIModel", "features", "savedGroupsCleared", "interleavings", "contextualBanditsCleared"])
        let holds = Set(applied.map(\.hold))
        XCTAssertEqual(holds.count, 1, "all in one hold")
        XCTAssertFalse(holds.contains(0), "and under the lock")
    }

    /// A decrypted section that isn't an object counts as none, as an unencrypted one does: it
    /// clears the definitions rather than failing to decrypt and keeping them.
    func testAnEncryptedSectionThatIsNotAnObjectCountsAsNone() throws {
        let clientKey = "interleave-encrypted-not-object"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        let client = MockNetworkClient(successResponse: Self.payload(), error: nil)
        let sdk = makeNetworkSDK(clientKey: clientKey, client: client, encryptionKey: encryptionKey)
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").count, 2)

        refresh(sdk, client: client,
                with: #"{"features":{\#(Self.flag)},"encryptedInterleavings":"\#(try encrypt("[]"))"}"#)

        XCTAssertTrue(sdk.getInterleaveRankers().isEmpty)
        XCTAssertEqual(manager.getContent(fileName: Constants.interleavingsCache), Data())
    }

    func testASuppliedEncryptedSectionThatIsNotAnObjectCountsAsNone() throws {
        let clientKey = "interleave-preloaded-encrypted-not-object"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        manager.saveContent(fileName: Constants.interleavingsCache, content: Data(Self.definition().utf8))
        let payload = #"{"features":{\#(Self.flag)},"encryptedInterleavings":"\#(try encrypt(#""not an object""#))"}"#

        let sdk = GrowthBookBuilder(apiHost: testApiHost, clientKey: clientKey, encryptionKey: encryptionKey,
                                    attributes: ["id": "u1"], features: payload.data(using: .utf8)!,
                                    trackingCallback: { _, _ in }, backgroundSync: false)
            .setStableSession(true)
            .setNetworkDispatcher(networkDispatcher: MockNetworkClient(successResponse: nil, error: SDKError.failedToLoadData))
            .initializer()

        XCTAssertTrue(sdk.getInterleaveRankers().isEmpty)
        XCTAssertEqual(manager.getContent(fileName: Constants.interleavingsCache), Data(),
                       "cleared, not kept as for one that can't be decrypted")
    }

    func testWithoutStableSessionANewPayloadReplacesTheDefinitions() {
        let clientKey = "interleave-replaced"
        let manager = CachingManager(apiKey: clientKey)
        manager.clearCache()
        defer { manager.clearCache() }
        let client = MockNetworkClient(successResponse: Self.payload(interleavings: Self.definition(trackingKey: "first")), error: nil)
        let sdk = makeNetworkSDK(clientKey: clientKey, client: client)

        refresh(sdk, client: client, with: Self.payload(interleavings: Self.definition(trackingKey: "second")))

        XCTAssertEqual(try draft(sdk).trackingProps["experiment_id"], "second")
    }

    func testRankersNeedTheirFlagAndTwoVariations() {
        let ranker = #"{"key":"a","config":{}}"#
        let interleavings = #"{"search":\#(Self.definition().dropFirst(#"{"search":"#.count).dropLast()),"#
            + #""three":{"trackingKey":"t","hashAttribute":"id","seed":"s","variations":[\#(ranker),\#(ranker),\#(ranker)]},"#
            + #""noflag":{"trackingKey":"t","hashAttribute":"id","seed":"s","variations":[\#(ranker),\#(ranker)]}}"#
        let sdk = preloaded(#"{"features":{\#(Self.flag),"$interleave:three":{"defaultValue":"a"}},"interleavings":\#(interleavings)}"#)

        XCTAssertEqual(Array(sdk.getInterleaveRankers().keys), ["search"])
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "search").last?.config, JSON(["list": "buyers"]))
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "three"), [])
        XCTAssertEqual(sdk.getInterleaveRankers(forKey: "noflag"), [], "a definition that outlived its flag")
    }

    // MARK: - Exposures

    func testADraftIsLoggedToPluginsAsAnInterleaveExposure() throws {
        let plugin = EventRecorder()
        let sdk = GrowthBookBuilder(features: Self.payload().data(using: .utf8)!, attributes: ["id": "u1"],
                                    trackingCallback: { _, _ in }, refreshHandler: nil, backgroundSync: false)
            .addPlugin(plugin)
            .initializer()

        let result = try draft(sdk, rankingId: "r1")

        let event = try XCTUnwrap(plugin.events.first { $0.name == InterleaveExposure.eventName })
        XCTAssertEqual(event.properties["experimentId"], "search-tk")
        XCTAssertEqual(event.properties["rankingId"], "r1")
        XCTAssertEqual(event.properties["hashAttribute"], "id")
        XCTAssertEqual(event.properties["hashValue"], "u1")
        XCTAssertEqual(event.properties["items"].arrayValue.map { $0["itemId"].stringValue },
                       result.result)
        XCTAssertGreaterThan(event.properties["timestamp"].int64Value, 1_700_000_000_000, "milliseconds")
        XCTAssertEqual(event.attributes["id"], "u1")
    }

    /// A plugin can change the user while the flag is evaluated. The exposure reports the user the
    /// flag was evaluated for.
    func testTheExposureReportsTheUserTheFlagWasEvaluatedFor() throws {
        let switcher = AttributeSwitcher()
        let recorder = EventRecorder()
        var exposures: [InterleaveExposure] = []
        let sdk = GrowthBookBuilder(features: Self.payload().data(using: .utf8)!, attributes: ["id": "u1"],
                                    trackingCallback: { _, _ in }, refreshHandler: nil, backgroundSync: false)
            .addPlugin(switcher)
            .addPlugin(recorder)
            .setInterleaveExposureHandler { exposures.append($0) }
            .initializer()
        switcher.sdk = sdk

        XCTAssertTrue(try draft(sdk).inExperiment)

        XCTAssertEqual(exposures.map(\.hashValue), ["u1"])
        let event = try XCTUnwrap(recorder.events.first { $0.name == InterleaveExposure.eventName })
        XCTAssertEqual(event.attributes["id"], "u1")
    }

    func testANonInterleavedListReportsNothing() throws {
        let plugin = EventRecorder()
        let sdk = GrowthBookBuilder(features: Self.payload().data(using: .utf8)!, attributes: ["id": "u1"],
                                    trackingCallback: { _, _ in }, refreshHandler: nil, backgroundSync: false)
            .addPlugin(plugin)
            .initializer()

        let result = try draft(sdk, enabled: false)

        XCTAssertEqual(result.reason, .disabled)
        XCTAssertFalse(plugin.events.contains { $0.name == InterleaveExposure.eventName })
    }

    func testEventPropertiesCarryTheTrackingPropsOnlyWhenInterleaved() throws {
        let sdk = preloaded(Self.payload())
        XCTAssertEqual(try draft(sdk, rankingId: "r1").eventProperties(itemId: "a") as? [String: String],
                       ["item_id": "a", "experiment_id": "search-tk", "ranking_id": "r1"])
        XCTAssertEqual(try draft(sdk, enabled: false).eventProperties(itemId: "a") as? [String: String],
                       ["item_id": "a"])
    }

    // MARK: - Completion-handler plumbing

    func testTheDraftWaitsForBothRankersInWhateverOrderTheyAnswer() {
        let sdk = preloaded(Self.payload())
        var pending: [String: (Result<[String], Error>) -> Void] = [:]
        var outcome: Result<InterleaveResult<String>, Error>?

        sdk.interleave(key: "search", fallbackConfig: [:], rankingId: "r1",
                       getList: { config, completion in pending[config["list"].stringValue] = completion },
                       completion: { outcome = $0 })

        XCTAssertEqual(Set(pending.keys), ["popular", "buyers"], "both rankers asked at once")
        pending["buyers"]?(.success(lists["buyers"]!))
        XCTAssertNil(outcome, "still waiting for the control")
        pending["popular"]?(.success(lists["popular"]!))
        XCTAssertEqual(try outcome?.get().inExperiment, true)
    }

    func testTheControlsFailureIsTheCallersOnceTheSecondRankerHasAnswered() {
        let sdk = preloaded(Self.payload())
        var pending: [String: (Result<[String], Error>) -> Void] = [:]
        var outcome: Result<InterleaveResult<String>, Error>?
        sdk.interleave(key: "search", fallbackConfig: [:],
                       getList: { config, completion in pending[config["list"].stringValue] = completion },
                       completion: { outcome = $0 })

        pending["popular"]?(.failure(URLError(.timedOut)))
        XCTAssertNil(outcome, "settles both before deciding, as the reference SDK")
        pending["buyers"]?(.success(lists["buyers"]!))

        guard case .failure(let error)? = outcome else { return XCTFail("expected the control's error") }
        XCTAssertEqual((error as? URLError)?.code, .timedOut)
    }

    func testARepeatedReportIsIgnored() {
        let sdk = preloaded(Self.payload())
        var completions = 0
        sdk.interleave(key: "search", fallbackConfig: [:],
                       getList: { [lists] config, completion in
                           let list = lists[config["list"].stringValue]!
                           completion(.success(list))
                           completion(.success(list))
                       },
                       completion: { _ in completions += 1 })
        XCTAssertEqual(completions, 1)
    }

    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func testTheCompletionHandlerAndAsyncFormsDraftTheSameList() async throws {
        let sdk = preloaded(Self.payload())
        let callback = try draft(sdk, rankingId: "same")
        let async = try await sdk.interleave(key: "search", fallbackConfig: [:], rankingId: "same",
                                             getList: { [lists] (config: JSON) async throws -> [String] in
                                                 lists[config["list"].stringValue]!
                                             })
        XCTAssertEqual(async.result, callback.result)
        XCTAssertTrue(async.inExperiment)
    }

    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func testAsyncCancelsTheSecondRankerWhenTheControlThrows() async {
        let sdk = preloaded(Self.payload())
        let cancelled = expectation(description: "second ranker cancelled")
        do {
            _ = try await sdk.interleave(key: "search", fallbackConfig: [:], getList: { (config: JSON) async throws -> [String] in
                if config["list"] == "popular" { throw URLError(.timedOut) }
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    cancelled.fulfill()
                    throw error
                }
                return []
            })
            XCTFail("expected the control's error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        await fulfillment(of: [cancelled], timeout: 2)
    }

    /// The README's example, so it keeps compiling: struct items with `getItemId`, an async ranker.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func testTheReadmeExample() async throws {
        struct Product { let id: String }
        let sdkInstance = preloaded(#"{"features":{"$interleave:search-ranking":{"defaultValue":{"interleave":true}}},"interleavings":{"search-ranking":{"trackingKey":"tk","hashAttribute":"id","seed":"s","variations":[{"key":"v1","config":{"algorithm":"v1"}},{"key":"v2","config":{"algorithm":"v2"}}]}}}"#)
        let rank = { (algorithm: String) async throws -> [Product] in
            algorithm == "v1" ? [Product(id: "a"), Product(id: "b")] : [Product(id: "c"), Product(id: "a")]
        }

        let result = try await sdkInstance.interleave(
            key: "search-ranking",
            fallbackConfig: ["algorithm": "v1"],
            getItemId: { (product: Product) in product.id }
        ) { config in
            try await rank(config["algorithm"].stringValue)
        }

        XCTAssertTrue(result.inExperiment)
        XCTAssertEqual(Set(result.result.map(\.id)), ["a", "b", "c"])
    }

    // MARK: - JS value rules

    func testDefaultItemIds() {
        XCTAssertEqual(defaultInterleaveItemId("a"), "a")
        XCTAssertEqual(defaultInterleaveItemId(42), "42")
        XCTAssertEqual(defaultInterleaveItemId(1.5), "1.5")
        XCTAssertEqual(defaultInterleaveItemId(true), "", "a bool is not an id")
        XCTAssertEqual(defaultInterleaveItemId(["id": "p1", "name": "x"] as [String: Any]), "p1")
        XCTAssertEqual(defaultInterleaveItemId(["id": 7] as [String: Any]), "7")
        XCTAssertEqual(defaultInterleaveItemId(["name": "x"] as [String: Any]), "")
        XCTAssertEqual(defaultInterleaveItemId(JSON(["id": "j1"])), "j1")
        // A boolean id field is JS String(id), whichever container carries it
        XCTAssertEqual(defaultInterleaveItemId(JSON(["id": true])), "true")
        XCTAssertEqual(defaultInterleaveItemId(["id": true] as [String: Any]), "true")
        XCTAssertEqual(defaultInterleaveItemId(["id": false] as [String: Any]), "false")
        XCTAssertEqual(defaultInterleaveItemId(JSON(3)), "3")
        struct Product { let id: String }
        XCTAssertEqual(defaultInterleaveItemId(Product(id: "p")), "", "a struct needs getItemId")
    }

    /// 0 and 1 are ids, not booleans; JSON's `true` is not an id.
    func testNumericZeroAndOneAreIds() throws {
        XCTAssertEqual(defaultInterleaveItemId(NSNumber(value: 0)), "0")
        XCTAssertEqual(defaultInterleaveItemId(NSNumber(value: 1)), "1")
        XCTAssertEqual(defaultInterleaveItemId(["id": NSNumber(value: 1)] as [String: Any]), "1")
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data("[true, 1, 0]".utf8)) as? [Any])
        XCTAssertEqual(parsed.map { defaultInterleaveItemId($0) }, ["", "1", "0"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"{"id": true}"#.utf8)))
        XCTAssertEqual(defaultInterleaveItemId(object), "true", "a CFBoolean id field is JS String(id)")
    }

    /// Integer ids past 2^53 keep every digit, so two products never share an id.
    func testLargeIntegerIdsStayExact() {
        XCTAssertEqual(defaultInterleaveItemId(Int64(1_234_567_890_123_456_789)), "1234567890123456789")
        XCTAssertEqual(defaultInterleaveItemId(Int64(1_234_567_890_123_456_790)), "1234567890123456790")
        XCTAssertEqual(defaultInterleaveItemId(UInt64.max), "18446744073709551615")
        XCTAssertEqual(defaultInterleaveItemId(NSNumber(value: Int64(9_007_199_254_740_993))), "9007199254740993")
        XCTAssertEqual(defaultInterleaveItemId(["id": Int64(9_007_199_254_740_993)] as [String: Any]), "9007199254740993")
    }

    func testJSNumberStrings() {
        XCTAssertEqual(jsNumberString(123), "123")
        XCTAssertEqual(jsNumberString(-0.0), "0")
        XCTAssertEqual(jsNumberString(1.5), "1.5")
        XCTAssertEqual(jsNumberString(0.1 + 0.2), "0.30000000000000004")
        XCTAssertEqual(jsNumberString(0.00001), "0.00001")
        XCTAssertEqual(jsNumberString(0.000001), "0.000001")
        XCTAssertEqual(jsNumberString(1e-7), "1e-7")
        XCTAssertEqual(jsNumberString(-2.5e-8), "-2.5e-8")
        XCTAssertEqual(jsNumberString(1e21), "1e+21")
        XCTAssertEqual(jsNumberString(1.5e300), "1.5e+300")
        XCTAssertEqual(jsNumberString(123456.789), "123456.789")
        // Whole numbers between Int64's limit and 1e21, which once trapped
        XCTAssertEqual(jsNumberString(1e20), "100000000000000000000")
        XCTAssertEqual(jsNumberString(9.3e18), "9300000000000000000")
        XCTAssertEqual(jsNumberString(-1e19), "-10000000000000000000")
        XCTAssertEqual(jsNumberString(1_152_921_504_606_846_976), "1152921504606847000")
    }

    func testANegativeMaxItemsCountsAsZero() throws {
        let sdk = preloaded(Self.payload())
        XCTAssertEqual(try draft(sdk, maxItems: -1).result, [])
    }

    // MARK: - Helpers

    /// Draws with the completion-handler API against `lists`, which answer synchronously.
    private func draft(_ sdk: GrowthBookSDK, rankingId: String? = nil, enabled: Bool = true,
                       maxItems: Int? = nil) throws -> InterleaveResult<String> {
        var outcome: Result<InterleaveResult<String>, Error>?
        sdk.interleave(key: "search", fallbackConfig: [:], rankingId: rankingId, enabled: enabled, maxItems: maxItems,
                       getList: { [lists] config, completion in completion(.success(lists[config["list"].stringValue] ?? [])) },
                       completion: { outcome = $0 })
        return try XCTUnwrap(outcome).get()
    }

    private func encrypt(_ plainText: String) throws -> String {
        let keyBytes = [UInt8](Data(base64Encoded: encryptionKey)!)
        let iv = [UInt8]("0123456789abcdef".utf8)
        let cipher = try Crypto().encrypt(key: keyBytes, iv: iv, plainText: [UInt8](plainText.utf8))
        return "\(Data(iv).base64EncodedString()).\(Data(cipher).base64EncodedString())"
    }

    /// A cache whose writes of one file fail, as on a full disk: the write is dropped.
    private final class DroppingCache: CachingManager {
        private let dropped: String

        init(dropping fileName: String, apiKey: String) {
            dropped = fileName
            super.init(apiKey: apiKey)
        }

        override func saveContent(fileName: String, content: Data) {
            guard fileName != dropped else { return }
            super.saveContent(fileName: fileName, content: content)
        }
    }

    /// Switches the user to `u2` when the interleave flag is evaluated.
    private final class AttributeSwitcher: GrowthBookPlugin {
        weak var sdk: GrowthBookSDK?

        func onFeatureEvaluated(featureKey: String, result: FeatureResult, attributes: JSON?) {
            if featureKey.hasPrefix(InterleavingDefinition.featurePrefix) {
                sdk?.setAttributes(attributes: ["id": "u2"])
            }
        }
    }

    /// Records the delegate calls a payload makes, each with the hold of `performLocked` it ran
    /// in: 0 outside, otherwise the hold's 1-based number.
    private final class LockRecorder: FeaturesFlowDelegate {
        struct Call { let name: String; let hold: Int }
        private(set) var calls: [Call] = []
        private var depth = 0
        private var holds = 0

        func performLocked(_ body: () -> Void) {
            if depth == 0 { holds += 1 }
            depth += 1
            body()
            depth -= 1
        }

        private func record(_ name: String) { calls.append(Call(name: name, hold: depth > 0 ? holds : 0)) }

        func featuresFetchedSuccessfully(features: Features, isRemote: Bool) { record("features") }
        func featuresAPIModelSuccessfully(model: FeaturesDataModel) { record("featuresAPIModel") }
        func featuresFetchFailed(error: SDKError, isRemote: Bool) { record("featuresFetchFailed") }
        func savedGroupsFetchFailed(error: SDKError, isRemote: Bool) { record("savedGroupsFetchFailed") }
        func savedGroupsFetchedSuccessfully(savedGroups: JSON, isRemote: Bool) { record("savedGroups") }
        func savedGroupsCleared(isRemote: Bool) { record("savedGroupsCleared") }
        func contextualBanditsFetchFailed(error: SDKError, isRemote: Bool) { record("contextualBanditsFetchFailed") }
        func contextualBanditsFetchedSuccessfully(contextualBandits: JSON, isRemote: Bool) { record("contextualBandits") }
        func contextualBanditsCleared(isRemote: Bool) { record("contextualBanditsCleared") }
        func interleavingsFetchedSuccessfully(interleavings: JSON, isRemote: Bool) { record("interleavings") }
        func interleavingsCleared(isRemote: Bool) { record("interleavingsCleared") }
        func featuresUpdateIsComplete(error: SDKError?, isRemote: Bool) { record("featuresUpdateIsComplete") }
    }

    private final class EventRecorder: GrowthBookPlugin {
        struct Event { let name: String; let properties: JSON; let attributes: JSON }
        private let lock = NSLock()
        private var recorded: [Event] = []
        var events: [Event] { lock.lock(); defer { lock.unlock() }; return recorded }

        func logEvent(eventName: String, properties: JSON?, attributes: JSON?) {
            lock.lock(); defer { lock.unlock() }
            recorded.append(Event(name: eventName, properties: properties ?? JSON(), attributes: attributes ?? JSON()))
        }
    }
}
