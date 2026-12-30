import XCTest
import SQLite3
@testable import ComifySDK

final class SafeJSONTests: XCTestCase {
    func testConvertsUnsupportedValuesWithoutCrashing() throws {
        struct Custom { let x = 1 }
        let optionalNil: String? = nil
        let input: [String: Any] = [
            "nan": Double.nan,
            "inf": Double.infinity,
            "date": Date(timeIntervalSince1970: 0),
            "url": URL(string: "https://comify.io/a")!,
            "custom": Custom(),
            "nested": [1: "one", "list": [Float.nan, "ok"]] as [AnyHashable: Any],
            "optional": optionalNil as Any,
            "bool": true,
            "int": 42,
        ]
        let data = try XCTUnwrap(SafeJSON.data(input))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(object["nan"] is NSNull)
        XCTAssertTrue(object["inf"] is NSNull)
        XCTAssertEqual(object["date"] as? Int, 0, "dates are Unix timestamps in seconds")
        XCTAssertEqual(SafeJSON.sanitize(Date(timeIntervalSince1970: 1_798_021_151.926)) as? Int64, 1_798_021_151,
                       "whole seconds, never rounded up into the next second")
        XCTAssertEqual(object["url"] as? String, "https://comify.io/a")
        XCTAssertEqual(object["custom"] as? String, "Custom(x: 1)")
        XCTAssertTrue(object["optional"] is NSNull)
        XCTAssertEqual(object["bool"] as? Bool, true)
        XCTAssertEqual(object["int"] as? Int, 42)
        let nested = try XCTUnwrap(object["nested"] as? [String: Any])
        XCTAssertEqual(nested["1"] as? String, "one")
    }

    func testDoesNotChangeMeaningfulValues() throws {
        let input: [String: Any] = ["name": "", "price": 499.5, "tags": ["a", "b"], "empty": [:] as [String: Any]]
        let object = try XCTUnwrap(SafeJSON.sanitize(input) as? [String: Any])
        XCTAssertEqual(object["name"] as? String, "")
        XCTAssertEqual(object["price"] as? Double, 499.5)
        XCTAssertEqual(object["tags"] as? [String], ["a", "b"])
    }
}

final class NetworkClassificationTests: XCTestCase {
    private func classify(_ status: Int, body: String = "{\"success\":true,\"accepted\":2}", headers: [String: String] = [:]) -> SendResult {
        let response = HTTPURLResponse(url: URL(string: "https://x.io")!, statusCode: status, httpVersion: nil, headerFields: headers)
        return Network.classify(data: Data(body.utf8), response: response, error: nil)
    }

    private func failure(_ code: String, details: String = "") -> String {
        "{\"success\":false,\"code\":\"\(code)\",\"error\":\"text that may change\"\(details)}"
    }

    /// The collector's "Status codes" / "Error codes" tables.
    func testResponsePolicyTable() {
        XCTAssertEqual(classify(200), .success(accepted: 2, mute: nil))
        XCTAssertEqual(classify(200, body: "<html>Hotel Wi-Fi login</html>"), .retryable(retryAfter: nil, isNetworkError: false))
        XCTAssertEqual(classify(200, body: "{\"success\":false}"), .retryable(retryAfter: nil, isNetworkError: false))
        XCTAssertEqual(classify(202), .retryable(retryAfter: nil, isNetworkError: false), "only 200 means accepted")
        XCTAssertEqual(classify(400, body: failure("invalid_event", details: ",\"details\":[{\"index\":1,\"message\":\"track requires event\"},{\"index\":3,\"message\":\"x\"}]")),
                       .invalidEvents(indices: [1, 3]))
        XCTAssertEqual(classify(400, body: failure("invalid_json")), .permanentFailure(status: 400, code: "invalid_json"))
        XCTAssertEqual(classify(400, body: failure("invalid_event")), .permanentFailure(status: 400, code: "invalid_event"),
                       "invalid_event without details can't be narrowed down")
        XCTAssertEqual(classify(401, body: failure("user_token_expired")), .authFailure(status: 401, code: "user_token_expired"),
                       "user tokens aren't used: any 401 pauses sending")
        XCTAssertEqual(classify(401, body: failure("unknown_key")), .authFailure(status: 401, code: "unknown_key"))
        XCTAssertEqual(classify(403, body: failure("user_mismatch")), .authFailure(status: 403, code: "user_mismatch"))
        XCTAssertEqual(classify(404, body: ""), .permanentFailure(status: 404, code: nil))
        XCTAssertEqual(classify(405, body: ""), .permanentFailure(status: 405, code: nil))
        XCTAssertEqual(classify(413, body: failure("batch_too_large")), .tooLarge)
        XCTAssertEqual(classify(429, body: failure("rate_limited"), headers: ["Retry-After": "1"]), .retryable(retryAfter: 1, isNetworkError: false))
        XCTAssertEqual(classify(503, body: failure("publish_failed"), headers: ["Retry-After": "1"]), .retryable(retryAfter: 1, isNetworkError: false))
        XCTAssertEqual(classify(500, body: ""), .retryable(retryAfter: nil, isNetworkError: false))
        XCTAssertEqual(classify(408, body: ""), .retryable(retryAfter: nil, isNetworkError: false))
    }

    func testMuteHeaderIsCappedAndOnlyHonouredOnAck() {
        XCTAssertEqual(classify(200, headers: ["X-Comify-Mute": "999999"]), .success(accepted: 2, mute: 86_400))
        XCTAssertEqual(classify(200, body: "<html/>", headers: ["X-Comify-Mute": "60"]), .retryable(retryAfter: nil, isNetworkError: false))
    }

    func testTransportErrors() {
        XCTAssertEqual(Network.classify(data: nil, response: nil, error: URLError(.cancelled)), .cancelled)
        XCTAssertEqual(Network.classify(data: nil, response: nil, error: URLError(.notConnectedToInternet)),
                       .retryable(retryAfter: nil, isNetworkError: true))
    }

    func testRetryAfterParsing() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(Network.parseRetryAfter("30", now: now), 30)
        XCTAssertEqual(Network.parseRetryAfter("999999", now: now), 3600)
        XCTAssertEqual(Network.parseRetryAfter("Mon, 12 Jan 1970 13:47:00 GMT", now: now), 20)
        XCTAssertNil(Network.parseRetryAfter("soon", now: now))
    }
}

final class BackoffTests: XCTestCase {
    func testExponentialWithCapJitterAndRetryAfter() {
        XCTAssertEqual(Backoff.delay(attempts: 1, retryAfter: nil, jitter: 0), 4)
        XCTAssertEqual(Backoff.delay(attempts: 3, retryAfter: nil, jitter: 0), 16)
        XCTAssertEqual(Backoff.delay(attempts: 20, retryAfter: nil, jitter: 0), 600)
        XCTAssertEqual(Backoff.delay(attempts: 1, retryAfter: nil, jitter: 1), 5)
        XCTAssertEqual(Backoff.delay(attempts: 1, retryAfter: nil, jitter: -1), 3)
        XCTAssertEqual(Backoff.delay(attempts: 1, retryAfter: 90, jitter: 0), 90)
    }
}

final class PrimitivesTests: XCTestCase {
    func testUUIDv7IsVersion7AndTimeSortable() {
        let early = UUIDv7.make(now: Date(timeIntervalSince1970: 1_000))
        let late = UUIDv7.make(now: Date(timeIntervalSince1970: 2_000))
        XCTAssertLessThan(early, late)
        XCTAssertEqual(Array(early)[14], "7")
        XCTAssertNotNil(UUID(uuidString: early))
    }

    func testBatchBodyFollowsCollectorFormat() throws {
        let first = Data("{\"type\":\"track\",\"messageId\":\"e1\"}".utf8)
        let last = Data("{\"type\":\"track\",\"messageId\":\"e2\"}".utf8)
        let body = try XCTUnwrap(BatchBody.make(sentAtMillis: 1_797_949_860_250,
                                                identity: BatchIdentity(userId: "cust_1", anonymousId: "anon_x"),
                                                deviceId: "d",
                                                context: ["locale": "en-IN"],
                                                events: [first, last]))
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("\"sentAt\":1797949860,") || text.hasSuffix("\"sentAt\":1797949860}") || text.contains("\"sentAt\":1797949860"),
                      "whole Unix seconds: \(text)")
        XCTAssertFalse(text.contains("1797949860."), "no fraction")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["userId"] as? String, "cust_1")
        XCTAssertEqual(object["anonymousId"] as? String, "anon_x")
        XCTAssertEqual(object["deviceId"] as? String, "d")
        XCTAssertEqual((object["context"] as? [String: Any])?["locale"] as? String, "en-IN")
        XCTAssertEqual((object["batch"] as? [[String: Any]])?.map { $0["messageId"] as? String }, ["e1", "e2"])
    }

    /// Whole Unix seconds, rounded down.
    func testCollectorTimeIsWholeSeconds() throws {
        XCTAssertEqual(CollectorTime.literal(fromMillis: 1_798_020_784_251), "1798020784")
        XCTAssertEqual(CollectorTime.literal(fromMillis: 1_798_021_059_999), "1798021059")
        XCTAssertEqual(CollectorTime.literal(fromMillis: 1_798_021_059_000), "1798021059")
        let json = try XCTUnwrap(CollectorTime.appending("timestamp", millis: 1_798_020_784_251, to: Data("{\"a\":1}".utf8)))
        XCTAssertEqual(String(decoding: json, as: UTF8.self), "{\"a\":1,\"timestamp\":1798020784}")
        XCTAssertEqual(String(decoding: try XCTUnwrap(CollectorTime.appending("t", millis: 1_000, to: Data("{}".utf8))), as: UTF8.self),
                       "{\"t\":1}")
    }

    func testBatchBodyCarriesProfileAtRoot() throws {
        let identity = BatchIdentity(userId: "cust_1", anonymousId: "anon_x",
                                     profile: StoredProfile(id: "p_2", role: "secondary", userId: "cust_77"))
        let body = try XCTUnwrap(BatchBody.make(sentAtMillis: 1_000, identity: identity, deviceId: "d", context: [:],
                                                events: [Data("{}".utf8)]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["profileId"] as? String, "p_2")
        XCTAssertEqual(object["profileRole"] as? String, "secondary")
        XCTAssertEqual(object["profileUserId"] as? String, "cust_77")

        let primary = try XCTUnwrap(BatchBody.make(sentAtMillis: 1_000,
                                                   identity: BatchIdentity(userId: "cust_1", anonymousId: nil,
                                                                           profile: StoredProfile(id: "p_1", role: "primary", userId: nil)),
                                                   deviceId: "d", context: [:], events: [Data("{}".utf8)]))
        let primaryObject = try XCTUnwrap(JSONSerialization.jsonObject(with: primary) as? [String: Any])
        XCTAssertEqual(primaryObject["profileRole"] as? String, "primary")
        XCTAssertNil(primaryObject["profileUserId"])
    }

    func testBatchBodyOmitsMissingIds() throws {
        let body = try XCTUnwrap(BatchBody.make(sentAtMillis: 1_000, identity: BatchIdentity(userId: nil, anonymousId: "anon_x"),
                                                deviceId: "d", context: [:], events: [Data("{}".utf8)]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(object["userId"], "a root value can't be blanked, so absent IDs are not sent at all")
        XCTAssertEqual(object["sentAt"] as? Int, 1)
    }

    func testEventPayloadUsesCollectorFields() throws {
        let stamp = EventStamp(eventId: "m1", timestamp: 1_797_949_841_512, uptimeMs: 77)
        let track = Event(stamp: stamp, type: .custom, name: "Lenses Ordered", properties: ["orderValue": 1499])
        let text = String(decoding: try XCTUnwrap(track.encoded()), as: UTF8.self)
        XCTAssertTrue(text.contains("\"timestamp\":1797949841"), text)
        XCTAssertFalse(text.contains("1797949841."), "whole seconds, no fraction")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "track")
        XCTAssertEqual(object["event"] as? String, "Lenses Ordered")
        XCTAssertEqual(object["messageId"] as? String, "m1")
        XCTAssertEqual((object["properties"] as? [String: Any])?["orderValue"] as? Int, 1499)
        XCTAssertEqual(Set(object.keys), ["type", "event", "messageId", "timestamp", "properties"],
                       "IDs and context are sent at the batch root only")

        let login = Event(stamp: stamp, type: .identity, name: EventName.userLogin, properties: ["email": "a@b.c"])
        let identify = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(login.encoded())) as? [String: Any])
        XCTAssertEqual(identify["type"] as? String, "identify")
        XCTAssertNil(identify["event"])
        XCTAssertEqual((identify["traits"] as? [String: Any])?["email"] as? String, "a@b.c")

        let screen = Event(stamp: stamp, type: .screen, name: "Product Detail", properties: ["sku": "A1"])
        let screenObject = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(screen.encoded())) as? [String: Any])
        XCTAssertEqual(screenObject["type"] as? String, "screen")
        XCTAssertEqual(screenObject["name"] as? String, "Product Detail")
        XCTAssertNil(screenObject["event"])
        XCTAssertEqual((screenObject["properties"] as? [String: Any])?["sku"] as? String, "A1")

        let traits = Event(stamp: stamp, type: .identity, name: EventName.identify, properties: ["phone": "+919876543210"])
        let traitsObject = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(traits.encoded())) as? [String: Any])
        XCTAssertEqual(traitsObject["type"] as? String, "identify")
        XCTAssertEqual((traitsObject["traits"] as? [String: Any])?["phone"] as? String, "+919876543210")

        let logout = Event(stamp: stamp, type: .identity, name: EventName.userLogout, properties: nil)
        let track2 = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(logout.encoded())) as? [String: Any])
        XCTAssertEqual(track2["type"] as? String, "track")
        XCTAssertEqual(track2["event"] as? String, "user_logout")

        // Preferences: beside traits (never inside), as JSON booleans, identify only.
        let prefs = Event(stamp: stamp, type: .identity, name: EventName.preferences, properties: nil,
                          preferences: ["email": true, "sms": false])
        let prefsText = String(decoding: try XCTUnwrap(prefs.encoded()), as: UTF8.self)
        XCTAssertTrue(prefsText.contains("\"email\":true") && prefsText.contains("\"sms\":false"), prefsText)
        let prefsObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(prefsText.utf8)) as? [String: Any])
        XCTAssertEqual(prefsObject["type"] as? String, "identify")
        XCTAssertEqual(Set(prefsObject.keys), ["type", "messageId", "timestamp", "preferences"], "no traits key when none")
        let both = Event(stamp: stamp, type: .identity, name: EventName.userLogin, properties: ["plan": "gold"],
                         preferences: ["mobilePush": true])
        let bothObject = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(both.encoded())) as? [String: Any])
        XCTAssertEqual((bothObject["traits"] as? [String: Any])?["plan"] as? String, "gold")
        XCTAssertEqual((bothObject["preferences"] as? [String: Bool]), ["mobilePush": true])
        XCTAssertNil((bothObject["traits"] as? [String: Any])?["preferences"])
        let ignored = Event(stamp: stamp, type: .custom, name: "x", properties: nil, preferences: ["email": true])
        XCTAssertNil(ignored.jsonObject()["preferences"], "preferences are only accepted on identify")
        let empty = Event(stamp: stamp, type: .identity, name: EventName.preferences, properties: nil, preferences: [:])
        XCTAssertNil(empty.jsonObject()["preferences"], "the collector refuses an empty preferences object")
    }

    /// Values that used to trap inside the SDK (Int(NaN), Int64(inf)): they must be survivable.
    func testNonFiniteInputsDoNotCrash() throws {
        var config = ComifyConfig(writeKey: "wk_test")
        config.logLevel = .off
        config.flushInterval = .nan
        XCTAssertEqual(config.resolved().flushInterval, Constants.Defaults.flushInterval, "NaN falls back to the default")
        config.flushInterval = .infinity
        XCTAssertEqual(config.resolved().flushInterval, Constants.Defaults.flushInterval)

        let clean = try XCTUnwrap(SafeJSON.sanitizeDictionary([
            "nanDate": Date(timeIntervalSince1970: .nan),
            "infDate": Date(timeIntervalSince1970: .infinity),
            "farDate": Date(timeIntervalSince1970: 1e300),
            "nanDecimal": Decimal.nan,
            "ok": Date(timeIntervalSince1970: 1_797_949_841.9),
        ]))
        XCTAssertTrue(clean["nanDate"] is NSNull)
        XCTAssertTrue(clean["infDate"] is NSNull)
        XCTAssertTrue(clean["farDate"] is NSNull)
        XCTAssertTrue(clean["nanDecimal"] is NSNull)
        XCTAssertEqual(clean["ok"] as? Int64, 1_797_949_841)
        XCTAssertNotNil(SafeJSON.data(clean))
    }

    func testComifyPreferencesSendsOnlySetValues() {
        XCTAssertTrue(ComifyPreferences().isEmpty)
        let prefs = ComifyPreferences(email: true, sms: false, excludeFromControlGroups: true)
        XCTAssertEqual(prefs.jsonObject, ["email": true, "sms": false, "excludeFromControlGroups": true])
        XCTAssertEqual(ComifyPreferences(whatsapp: nil, mobilePush: false, webPush: true).jsonObject,
                       ["mobilePush": false, "webPush": true])
    }

    func testConfigClampsUnsafeValues() {
        let config = ComifyConfig(writeKey: "  wk  ")
        config.logLevel = .off
        config.batchSize = 0
        config.flushInterval = 0.001
        config.maxQueueSize = 10_000_000
        let resolved = config.resolved()
        XCTAssertEqual(resolved.batchSize, 1)
        XCTAssertEqual(resolved.flushInterval, 1)
        XCTAssertEqual(resolved.maxQueueSize, 50_000)
        XCTAssertEqual(resolved.baseURL, Constants.baseURL)
        XCTAssertEqual(resolved.writeKey, "wk")
        config.batchSize = 9_999
        XCTAssertEqual(config.resolved().batchSize, 500, "collector limit")
    }

    func testRedactsPushTokenInLogs() {
        let saved = Logger.level
        Logger.level = .debug
        defer { Logger.level = saved }
        let body = "{\"pushToken\":\"abcdef1234567890\",\"x\":1}"
        XCTAssertEqual(Logger.redactBody(body), "{\"pushToken\":\"abcd…7890\",\"x\":1}")
    }

    func testLogsHidePersonalDataBelowVerbose() {
        let saved = Logger.level
        Logger.level = .debug
        defer { Logger.level = saved }
        let body = """
        {"userId":"cust_123456789","batch":[{"type":"track","properties":{"token":"f00dfeedcafe1234"}},
         {"type":"identify","traits":{"email":"asha@example.com","plan":"gold","phone":"+919876543210","name":"Asha Rao"}},
         {"type":"screen","name":"Product Detail"}],
         "context":{"os":{"name":"iOS"},"library":{"name":"comify-ios"},"raw":{"idfv":"ABCDEFGH-1234","email":"x@y.z"}}}
        """
        let shown = Logger.redactBody(body)
        for secret in ["asha@example.com", "+919876543210", "gold", "Asha Rao", "x@y.z", "f00dfeedcafe1234"] {
            XCTAssertFalse(shown.contains(secret), "\(secret) leaked: \(shown)")
        }
        for visible in ["\"name\":\"Product Detail\"", "\"name\":\"iOS\"", "\"name\":\"comify-ios\""] {
            XCTAssertTrue(shown.contains(visible), "non-personal name hidden: \(visible) in \(shown)")
        }
        XCTAssertTrue(shown.contains("\"plan\":\"***\""), "trait keys kept, values hidden")
        XCTAssertTrue(shown.contains("\"userId\":\"cust_123456789\""), "IDs are shown in full")
        XCTAssertTrue(shown.contains("\"idfv\":\"ABCDEFGH-1234\""), "IDs are shown in full")
        XCTAssertTrue(shown.contains("\"token\":\"f00d…1234\""), "credentials stay shortened")
        XCTAssertEqual(Logger.redactBody("<html>proxy</html>"), "<18 bytes>", "non-JSON prints as its size")
    }

    func testVerboseShowsEverything() {
        let saved = Logger.level
        Logger.level = .verbose
        defer { Logger.level = saved }
        let body = #"{"traits":{"email":"asha@example.com","phone":"+919876543210"},"pushToken":"abcdef1234567890","latitude":28.5523}"#
        XCTAssertEqual(Logger.redactBody(body), body, "printed exactly as sent")
        XCTAssertEqual(Logger.redact("FtMx5PLB8lcCzQAAeiQwuWzIlXX9bx1"), "FtMx5PLB8lcCzQAAeiQwuWzIlXX9bx1")
        Logger.level = .info
        XCTAssertEqual(Logger.redact("FtMx5PLB8lcCzQAAeiQwuWzIlXX9bx1"), "FtMx…9bx1", "shortened below verbose")
    }

    func testRedirectsOnlyToTheSameHost() {
        let collector = URL(string: "https://cdp.comify.io/v1/batch")
        XCTAssertTrue(SameHostRedirects.allows(from: collector, to: URL(string: "https://CDP.comify.io/v2/batch")))
        XCTAssertFalse(SameHostRedirects.allows(from: collector, to: URL(string: "https://evil.example/v1/batch")))
        XCTAssertFalse(SameHostRedirects.allows(from: collector, to: URL(string: "http://cdp.comify.io/v1/batch")), "no downgrade")
        XCTAssertFalse(SameHostRedirects.allows(from: collector, to: URL(string: "https://cdp.comify.io:8443/v1/batch")))
    }
}

final class IdentityStoreTests: XCTestCase {
    func testDeviceIdNeverRegeneratedWhileKeychainLocked() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let keychain = InMemoryKeychain()
        keychain.failure = errSecInteractionNotAllowed
        XCTAssertNil(IdentityStore(defaults: defaults, keychain: keychain).deviceId())
        XCTAssertNil(keychain.value, "must not create a new id on a locked keychain")

        keychain.failure = nil
        let id = IdentityStore(defaults: defaults, keychain: keychain).deviceId()
        XCTAssertNotNil(id)
        XCTAssertEqual(IdentityStore(defaults: defaults, keychain: keychain).deviceId(), id)
    }
}

final class EventDatabaseTests: ComifyTestCase {
    private func makeDB() throws -> EventDatabase {
        let db = EventDatabase(directory: directory)
        try db.open()
        return db
    }

    private func row(_ id: String, bytes: Int = 10, createdAt: Int64 = 1,
                     anonymousId: String? = "anon_a", userId: String? = nil, profile: StoredProfile? = nil) -> NewRow {
        NewRow(eventId: id, type: "custom", payload: Data(repeating: 0x61, count: bytes), createdAt: createdAt,
               anonymousId: anonymousId, userId: userId, profile: profile)
    }

    private func next(_ db: EventDatabase, limit: Int = 10, maxBytes: Int = 1_000) throws -> [String] {
        try db.fetchNextBatch(limit: limit, maxBytes: maxBytes)?.rows.map(\.eventId) ?? []
    }

    func testInsertFetchOrderAndDuplicateIgnored() throws {
        let db = try makeDB()
        XCTAssertEqual(try db.insert([row("a"), row("b"), row("c")]), 3)
        XCTAssertEqual(try db.insert([row("b")]), 0, "event_id is UNIQUE")
        XCTAssertEqual(try next(db), ["a", "b", "c"])
    }

    func testFetchRespectsByteLimitButReturnsAtLeastOneRow() throws {
        let db = try makeDB()
        try db.insert([row("big", bytes: 5_000), row("small")])
        XCTAssertEqual(try next(db, maxBytes: 100), ["big"])
    }

    func testInFlightRowsAreSkippedThenRecoveredAfterCrash() throws {
        let db = try makeDB()
        try db.insert([row("a"), row("b")])
        let first = try XCTUnwrap(db.fetchNextBatch(limit: 1, maxBytes: 1_000)).rows
        try db.markInFlight(ids: first.map(\.id), batchId: "batch")
        XCTAssertEqual(try next(db), ["b"])
        try db.resetInFlight()
        XCTAssertEqual(try next(db), ["a", "b"])
    }

    func testTrimDropsOldestByCountAndBytes() throws {
        let db = try makeDB()
        try db.insert((0..<10).map { row("e\($0)", bytes: 100) })
        XCTAssertEqual(try db.trim(maxCount: 8, maxBytes: 10_000), 2)
        XCTAssertEqual(try db.trim(maxCount: 100, maxBytes: 500), 3)
        XCTAssertEqual(try next(db, maxBytes: 10_000), ["e5", "e6", "e7", "e8", "e9"])
    }

    /// A batch carries one identity at its root (a root value can't be blanked by an event).
    func testBatchesNeverMixIdentities() throws {
        let db = try makeDB()
        try db.insert([row("anon1"), row("u1", userId: "cust_1"), row("anon2"), row("u2", userId: "cust_1"),
                       row("other", anonymousId: "anon_b", userId: "cust_2")])
        let first = try XCTUnwrap(db.fetchNextBatch(limit: 10, maxBytes: 1_000))
        XCTAssertEqual(first.identity, BatchIdentity(userId: nil, anonymousId: "anon_a"))
        XCTAssertEqual(first.rows.map(\.eventId), ["anon1", "anon2"])
        try db.delete(ids: first.rows.map(\.id))
        let second = try XCTUnwrap(db.fetchNextBatch(limit: 10, maxBytes: 1_000))
        XCTAssertEqual(second.identity, BatchIdentity(userId: "cust_1", anonymousId: "anon_a"))
        XCTAssertEqual(second.rows.map(\.eventId), ["u1", "u2"])
    }

    func testBatchesNeverMixProfiles() throws {
        let p1 = StoredProfile(id: "p_1", role: "primary", userId: nil)
        let p2 = StoredProfile(id: "p_2", role: "secondary", userId: "cust_77")
        let db = try makeDB()
        try db.insert([row("a", userId: "cust_1", profile: p1), row("b", userId: "cust_1", profile: p2),
                       row("c", userId: "cust_1", profile: p1), row("d", userId: "cust_1")])
        let first = try XCTUnwrap(db.fetchNextBatch(limit: 10, maxBytes: 1_000))
        XCTAssertEqual(first.identity.profile, p1)
        XCTAssertEqual(first.rows.map(\.eventId), ["a", "c"])
        try db.delete(ids: first.rows.map(\.id))
        let second = try XCTUnwrap(db.fetchNextBatch(limit: 10, maxBytes: 1_000))
        XCTAssertEqual(second.identity.profile, p2)
        XCTAssertEqual(second.rows.map(\.eventId), ["b"])
        try db.delete(ids: second.rows.map(\.id))
        let third = try XCTUnwrap(db.fetchNextBatch(limit: 10, maxBytes: 1_000))
        XCTAssertNil(third.identity.profile)
        XCTAssertEqual(third.rows.map(\.eventId), ["d"])
    }

    func testRowsWaitForTheirAnonymousId() throws {
        let db = try makeDB()
        try db.insert([row("waiting", anonymousId: nil), row("signed in", anonymousId: nil, userId: "cust_1"),
                       row("anon", anonymousId: "anon_a")])
        XCTAssertEqual(try next(db), ["anon"], "rows without an anonymous ID wait, signed-in ones too")
        XCTAssertEqual(try db.fetchNextBatch(limit: 10, maxBytes: 1_000, allowUserOnly: true)?.rows.map(\.eventId),
                       ["signed in"], "with ID issuing off, a signed-in event goes out with its userId alone")
    }

    /// v1/v2 databases hold events in the old format: they are discarded and the table gains
    /// `anonymous_id` and `user_id`.
    func testOldDatabaseMigratesToCurrentSchema() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent(Constants.Storage.databaseFileName).path, &handle), SQLITE_OK)
        let v1 = """
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
        INSERT INTO meta VALUES ('schema_version', '1');
        CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, event_id TEXT NOT NULL UNIQUE, type TEXT NOT NULL,
          payload BLOB NOT NULL, payload_v INTEGER NOT NULL, size_bytes INTEGER NOT NULL, created_at INTEGER NOT NULL,
          status INTEGER NOT NULL DEFAULT 0, batch_id TEXT);
        INSERT INTO events (event_id, type, payload, payload_v, size_bytes, created_at) VALUES ('old', 'custom', x'7B7D', 1, 2, 1);
        """
        XCTAssertEqual(sqlite3_exec(handle, v1, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let db = try makeDB()
        XCTAssertEqual(try db.meta(Constants.Meta.schemaVersion), "5")
        XCTAssertEqual(try db.stats().count, 0, "old-format events are discarded")
        try db.insert([row("new", anonymousId: nil), row("x", anonymousId: "anon_x", userId: "cust_1")])
        XCTAssertEqual(try db.oldestEpochAwaitingAnonymousId(), 0)
        XCTAssertEqual(try db.assignAnonymousId("anon_first", epoch: 0), 1, "only the pre-ID row is backfilled")
        XCTAssertEqual(try db.anonymousIds(), ["anon_first", "anon_x"])
        XCTAssertNil(try db.oldestEpochAwaitingAnonymousId())
    }

    /// A schema-3 database from an early build without `anon_epoch` gains the column.
    func testSchema3WithoutEpochColumnIsRepaired() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent(Constants.Storage.databaseFileName).path, &handle), SQLITE_OK)
        let v3 = """
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
        INSERT INTO meta VALUES ('schema_version', '3');
        CREATE TABLE events (id INTEGER PRIMARY KEY AUTOINCREMENT, event_id TEXT NOT NULL UNIQUE, type TEXT NOT NULL,
          payload BLOB NOT NULL, payload_v INTEGER NOT NULL, size_bytes INTEGER NOT NULL, created_at INTEGER NOT NULL,
          status INTEGER NOT NULL DEFAULT 0, batch_id TEXT, anonymous_id TEXT, user_id TEXT);
        """
        XCTAssertEqual(sqlite3_exec(handle, v3, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let db = try makeDB()
        XCTAssertEqual(try db.meta(Constants.Meta.schemaVersion), "5")
        XCTAssertEqual(try db.insert([row("a", anonymousId: nil)]), 1)
        XCTAssertEqual(try db.oldestEpochAwaitingAnonymousId(), 0)
    }

    func testNewerSchemaIsRecreatedAndFlagged() throws {
        let db = try makeDB()
        try db.insert([row("a")])
        try db.setMeta(Constants.Meta.schemaVersion, "99")
        db.close()

        let storage = StorageController(directory: directory)
        XCTAssertTrue(storage.ensureOpen())
        XCTAssertEqual(try storage.database.stats().count, 0)
        XCTAssertTrue(try storage.database.metaBool(Constants.Meta.dbReset))
    }

    func testCorruptFileIsRecreated() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 4096).write(to: directory.appendingPathComponent(Constants.Storage.databaseFileName))
        let storage = StorageController(directory: directory)
        XCTAssertTrue(storage.ensureOpen())
        XCTAssertTrue(try storage.database.metaBool(Constants.Meta.dbReset))
        XCTAssertEqual(try storage.database.insert([row("x")]), 1)
    }
}

/// `POST /v1/anonymous-id` is classified by status code only.
final class AnonymousIdClassificationTests: XCTestCase {
    private func classify(_ status: Int, _ body: String = "{}", headers: [String: String] = [:]) -> AnonymousIdResult {
        let response = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: status, httpVersion: nil, headerFields: headers)
        return Network.classifyAnonymousId(data: Data(body.utf8), response: response, error: nil)
    }

    func testPolicyTable() {
        let id = "anon_AaKec5q9d-CGo0D3hHvU2w.Ty2t6CAsXrcQuA8A"
        XCTAssertEqual(classify(200, "{\"success\":true,\"anonymousId\":\"\(id)\"}"), .success(id))
        XCTAssertEqual(classify(200, "<html>captive portal</html>"), .retryable(retryAfter: nil))
        XCTAssertEqual(classify(200, "{\"success\":true,\"anonymousId\":\"\"}"), .retryable(retryAfter: nil))
        XCTAssertEqual(classify(401), .authFailure(status: 401))
        XCTAssertEqual(classify(403, "{\"success\":false}"), .authFailure(status: 403))
        XCTAssertEqual(classify(429, headers: ["Retry-After": "30"]), .retryable(retryAfter: 30))
        XCTAssertEqual(classify(503), .retryable(retryAfter: nil))
        XCTAssertEqual(classify(404), .retryable(retryAfter: nil), "other 4xx back off, capped")
    }

    func testTransportErrors() {
        XCTAssertEqual(Network.classifyAnonymousId(data: nil, response: nil, error: URLError(.notConnectedToInternet)),
                       .retryable(retryAfter: nil))
        XCTAssertEqual(Network.classifyAnonymousId(data: nil, response: nil, error: URLError(.cancelled)), .cancelled)
    }
}
