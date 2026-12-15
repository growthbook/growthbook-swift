import XCTest

@testable import GrowthBook

/// Runs the shared interleaving cases (`teamDraft`, `interleave`) — see
/// `TestHelper.getInterleaveData` for where they come from. Every `interleave` case runs through
/// both the completion-handler and the async API.
class InterleaveSpecTests: XCTestCase {

    private struct CaseError: Error {}

    func testTeamDraftCases() throws {
        let cases = try XCTUnwrap(TestHelper().getInterleaveData("teamDraft"))
        XCTAssertEqual(cases.count, 19)

        for item in cases {
            let test = item.arrayValue
            let name = test[0].stringValue
            let lists = [test[1].arrayValue, test[2].arrayValue]
            let firstPickers = test[3].arrayValue.map(\.intValue)
            let maxItems = test[4].int
            let expected = test[5]

            let ids = lists.map { $0.map { defaultInterleaveItemId($0) } }
            let picks = teamDraft(ids: ids, firstPicker: { firstPickers[$0 % firstPickers.count] }, maxItems: maxItems)

            let items = picks.map { lists[$0.ranker][$0.index] }
            let meta = picks.enumerated().map { position, pick -> JSON in
                JSON(["itemId": ids[pick.ranker][pick.index], "variation": ["A", "B"][pick.ranker],
                      "position": position, "competitive": pick.competitive] as [String: Any])
            }
            XCTAssertEqual(JSON(items.map(\.object)), expected["items"], name)
            XCTAssertEqual(JSON(meta.map(\.object)), expected["meta"], name)
        }
    }

    func testInterleaveCasesWithCompletionHandlers() throws {
        let cases = try XCTUnwrap(TestHelper().getInterleaveData("interleave"))
        XCTAssertEqual(cases.count, 54)

        for item in cases {
            let test = InterleaveCase(item)
            var exposures: [InterleaveExposure] = []
            let sdk = test.makeSDK { exposures.append($0) }

            var outcome: Result<InterleaveResult<JSON>, Error>?
            sdk.interleave(key: test.key, fallbackConfig: test.fallbackConfig, rankingId: test.rankingId,
                           enabled: test.enabled, maxItems: test.maxItems,
                           getList: { config, completion in completion(test.list(for: config)) },
                           completion: { outcome = $0 })

            // The case's rankers answer synchronously, so the outcome is already in
            test.check(try XCTUnwrap(outcome, test.name), exposures: exposures)
        }
    }

    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func testInterleaveCasesWithAsync() async throws {
        let cases = try XCTUnwrap(TestHelper().getInterleaveData("interleave"))

        for item in cases {
            let test = InterleaveCase(item)
            var exposures: [InterleaveExposure] = []
            let sdk = test.makeSDK { exposures.append($0) }

            let outcome: Result<InterleaveResult<JSON>, Error>
            do {
                outcome = .success(try await sdk.interleave(
                    key: test.key, fallbackConfig: test.fallbackConfig, rankingId: test.rankingId,
                    enabled: test.enabled, maxItems: test.maxItems,
                    getList: { config in try test.list(for: config).get() }))
            } catch {
                outcome = .failure(error)
            }
            test.check(outcome, exposures: exposures)
        }
    }

    /// One `interleave` case: `[name, environment, options, expected]`.
    private struct InterleaveCase {
        let name: String
        let environment: JSON
        let options: JSON
        let expected: JSON

        init(_ json: JSON) {
            let parts = json.arrayValue
            name = parts[0].stringValue
            environment = parts[1]
            options = parts[2]
            expected = parts[3]
        }

        var key: String { options["key"].stringValue }
        var rankingId: String { options["rankingId"].stringValue }
        var fallbackConfig: JSON { options["fallbackConfig"] }
        var enabled: Bool { options["enabled"].bool ?? true }
        var maxItems: Int? { options["maxItems"].int }

        /// A ranker is a named list; a name the case doesn't list stands for a ranker that fails.
        func list(for config: JSON) -> Result<[JSON], Error> {
            guard let list = options["lists"][config["list"].stringValue].array else { return .failure(CaseError()) }
            return .success(list)
        }

        func makeSDK(exposureHandler: @escaping InterleaveExposureHandler) -> GrowthBookSDK {
            let payload = try! environment["payload"].rawData()
            return GrowthBookBuilder(features: payload,
                                     attributes: environment["attributes"].dictionaryObject ?? [:],
                                     trackingCallback: { _, _ in },
                                     refreshHandler: nil,
                                     backgroundSync: false)
                .setEnabled(isEnabled: environment["enabled"].bool ?? true)
                .setQAMode(isEnabled: environment["qaMode"].bool ?? false)
                .setInterleaveExposureHandler(exposureHandler)
                .initializer()
        }

        func check(_ outcome: Result<InterleaveResult<JSON>, Error>, exposures: [InterleaveExposure]) {
            if expected["error"].boolValue {
                if case .success = outcome { XCTFail("\(name): expected an error") }
                XCTAssertTrue(exposures.isEmpty, name)
                return
            }
            guard case .success(let result) = outcome else {
                return XCTFail("\(name): unexpected error \(outcome)")
            }
            XCTAssertEqual(JSON(result.result.map(\.object)), expected["result"], name)
            XCTAssertEqual(result.inExperiment, expected["inExperiment"].boolValue, name)
            XCTAssertEqual(result.variation, expected["variation"].string, name)
            XCTAssertEqual(result.trackingProps, expected["trackingProps"].dictionaryValue.mapValues(\.stringValue), name)
            XCTAssertEqual(result.rankingId, rankingId, name)
            XCTAssertEqual(result.reason == nil, result.inExperiment, "\(name): a reason exactly when not interleaved")

            let expectedExposure = expected["exposure"]
            guard expectedExposure.type == .dictionary else {
                XCTAssertTrue(exposures.isEmpty, "\(name): no exposure expected")
                return
            }
            XCTAssertEqual(exposures.count, 1, name)
            guard let exposure = exposures.first else { return }
            XCTAssertEqual(exposure.experimentId, expectedExposure["experimentId"].stringValue, name)
            XCTAssertEqual(exposure.rankingId, expectedExposure["rankingId"].stringValue, name)
            XCTAssertEqual(exposure.hashAttribute, expectedExposure["hashAttribute"].stringValue, name)
            XCTAssertEqual(exposure.hashValue, expectedExposure["hashValue"].stringValue, name)
            let items = exposure.items.map { item -> JSON in
                JSON(["itemId": item.itemId, "variation": item.variation,
                      "position": item.position, "competitive": item.competitive] as [String: Any])
            }
            XCTAssertEqual(JSON(items.map(\.object)), expectedExposure["items"], name)
        }
    }
}
