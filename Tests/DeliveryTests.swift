import XCTest
import UserNotifications
@testable import ComifySDK
#if canImport(ComifyShared) // Swift Package Manager: one module per folder
@testable import ComifyShared
@testable import ComifyNotificationService
@testable import ComifyNotificationContent
#endif

/// End-to-end: track → SQLite → BatchDispatcher → mock server.
final class DeliveryTests: ComifyTestCase {
    private func start(_ configure: (ComifyConfig) -> Void = { _ in }) -> ComifyCore {
        let core = makeCore()
        core.initialize(makeConfig(configure))
        drain(core)
        return core
    }

    func testSuccessSendsEnvelopeAndDeletesRows() throws {
        let core = start()
        for index in 0..<3 { core.record(.custom, "Product Viewed", properties: ["i": index]) }
        core.flush()
        waitUntil("rows sent") { rowCount(core) == 0 && MockURLProtocol.sentEvents.count == 3 }

        let request = try XCTUnwrap(MockURLProtocol.requests.first?.request)
        XCTAssertEqual(request.url?.path, "/v1/batch")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Write-Key"), "wk_test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNotNil(UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-Id") ?? ""))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-User-Token"), "no user, no token")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Comify-Account-Id"))

        let body = try XCTUnwrap(MockURLProtocol.bodies.first)
        XCTAssertEqual(body["anonymousId"] as? String, MockURLProtocol.testAnonymousId)
        XCTAssertNil(body["userId"])
        XCTAssertEqual(body["deviceId"] as? String, keychain.value)
        XCTAssertNotNil(body["sentAt"] as? NSNumber)
        let context = try XCTUnwrap(body["context"] as? [String: Any])
        XCTAssertEqual((context["os"] as? [String: Any])?["name"] as? String, "iOS")
        XCTAssertEqual((context["device"] as? [String: Any])?["id"] as? String, keychain.value)
        let raw = try XCTUnwrap(context["raw"] as? [String: Any])
        XCTAssertEqual(raw["deviceId"] as? String, keychain.value, "device fields under raw")
        XCTAssertEqual(raw["batchId"] as? String, request.value(forHTTPHeaderField: "X-Request-Id"))
        XCTAssertNil(raw["sentUptimeMs"], "boot data never leaves the device")
        XCTAssertNil(raw["bootId"])
        XCTAssertEqual(raw["payloadV"] as? Int, 1)
        XCTAssertEqual(raw["firstSeenAt"] as? Int, 1_765_280_000, "Unix seconds, like timestamp")
        // Every key under raw, nested ones included, is camelCase.
        func keys(_ value: Any) -> [String] {
            guard let object = value as? [String: Any] else { return [] }
            return object.flatMap { [$0.key] + keys($0.value) }
        }
        XCTAssertEqual(keys(raw).filter { $0.contains("_") }, [], "no snake_case keys in context.raw")

        let first = try XCTUnwrap(MockURLProtocol.sentEvents.first)
        XCTAssertEqual(first["type"] as? String, "track")
        XCTAssertEqual(first["event"] as? String, "Product Viewed")
        XCTAssertEqual((first["properties"] as? [String: Any])?["i"] as? Int, 0)
        XCTAssertNotNil(first["messageId"])
        for event in MockURLProtocol.sentEvents {
            XCTAssertNil(event["context"], "context is sent at the root only")
            XCTAssertNil(event["deviceId"]); XCTAssertNil(event["anonymousId"]); XCTAssertNil(event["userId"])
        }
    }

    func testReachingBatchSizeFlushesWithoutManualCall() {
        let core = start { $0.batchSize = 5 }
        for index in 0..<5 { core.record(.custom, "e\(index)", properties: nil) }
        waitUntil("auto flush, rows deleted after ack") { MockURLProtocol.sentEvents.count == 5 && rowCount(core) == 0 }
    }

    func testServerErrorKeepsRowsAndBacksOff() {
        MockURLProtocol.handler = { _, _ in .status(503) }
        let core = start()
        core.record(.custom, "a", properties: nil)
        core.flush()
        waitUntil("backoff stored") { meta(core, Constants.Meta.backoffUntil) != nil }
        XCTAssertEqual(rowCount(core), 1)
        XCTAssertEqual(meta(core, Constants.Meta.batchAttempts), "1")

        // While backing off, a manual flush sends nothing.
        let sent = MockURLProtocol.requests.count
        core.flush()
        drain(core)
        XCTAssertEqual(MockURLProtocol.requests.count, sent)
    }

    func testCaptivePortalIsNotTreatedAsSuccess() {
        MockURLProtocol.handler = { _, _ in .status(200, "<html>Sign in to Hotel Wi-Fi</html>") }
        let core = start()
        core.record(.custom, "a", properties: nil)
        core.flush()
        waitUntil("retry scheduled") { meta(core, Constants.Meta.backoffUntil) != nil }
        XCTAssertEqual(rowCount(core), 1)
    }

    func testPermanentFailureDropsAndReportsDroppedCount() {
        MockURLProtocol.handler = { _, _ in .status(400, "{\"success\":false,\"code\":\"invalid_json\"}") }
        let core = start()
        core.record(.custom, "a", properties: nil)
        core.record(.custom, "b", properties: nil)
        core.flush()
        waitUntil("dropped") { rowCount(core) == 0 }
        XCTAssertEqual(meta(core, Constants.Meta.droppedEvents), "2")

        MockURLProtocol.handler = { _, _ in .ok() }
        core.record(.custom, "c", properties: nil)
        core.flush()
        waitUntil("dropped count cleared after ack") { meta(core, Constants.Meta.droppedEvents) == nil }
        let raw = (MockURLProtocol.bodies.last?["context"] as? [String: Any])?["raw"] as? [String: Any]
        XCTAssertEqual(raw?["droppedEvents"] as? Int, 2)
    }

    /// All or nothing: the collector names the bad events; only those are dropped.
    func testInvalidEventsAreDroppedAndTheRestResent() {
        MockURLProtocol.handler = { _, body in
            let events = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["batch"] as? [[String: Any]] ?? []
            if let bad = events.firstIndex(where: { $0["event"] as? String == "bad" }) {
                return .status(400, "{\"success\":false,\"code\":\"invalid_event\",\"error\":\"x\",\"details\":[{\"index\":\(bad),\"message\":\"y\"}]}")
            }
            return .ok(accepted: events.count)
        }
        let core = start()
        for name in ["a", "bad", "c"] { core.record(.custom, name, properties: nil) }
        core.flush()
        waitUntil("rest delivered") { rowCount(core) == 0 }
        let accepted = MockURLProtocol.bodies.last?["batch"] as? [[String: Any]]
        XCTAssertEqual(accepted?.map { $0["event"] as? String }, ["a", "c"])
        XCTAssertEqual(meta(core, Constants.Meta.droppedEvents), nil, "dropped count was reported and cleared by the ack")
    }

    func test413SplitsUntilEveryEventIsDelivered() {
        MockURLProtocol.handler = { _, body in
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let count = (object?["batch"] as? [Any])?.count ?? 0
            return count > 1 ? .status(413) : .ok()
        }
        let core = start()
        for index in 0..<4 { core.record(.custom, "e\(index)", properties: nil) }
        core.flush()
        waitUntil("all delivered one by one") { rowCount(core) == 0 }
        let delivered = MockURLProtocol.bodies.filter { ($0["batch"] as? [Any])?.count == 1 }
        XCTAssertEqual(delivered.compactMap { ($0["batch"] as? [[String: Any]])?.first?["event"] as? String },
                       ["e0", "e1", "e2", "e3"], "order preserved across splits")
    }

    func testAuthFailurePausesUntilForeground() {
        MockURLProtocol.handler = { _, _ in .status(401, "{\"success\":false,\"code\":\"unknown_key\"}") }
        let core = start()
        core.record(.custom, "a", properties: nil)
        core.flush()
        waitUntil("auth pause") { meta(core, Constants.Meta.authPausedUntil) != nil }
        let sent = MockURLProtocol.requests.count
        core.flush()
        drain(core)
        XCTAssertEqual(MockURLProtocol.requests.count, sent, "paused")
        XCTAssertEqual(rowCount(core), 1)

        MockURLProtocol.handler = { _, _ in .ok() }
        core.queue.async { core.dispatcher.flush(.foreground) }
        waitUntil("resumed on foreground") { rowCount(core) == 0 }
    }

    func testPoisonBatchIsDroppedAfterMaxAttemptsAndAge() {
        MockURLProtocol.handler = { _, _ in .status(500) }
        let core = start()
        testClock.now = testClock.now.addingTimeInterval(-2 * 24 * 3600) // recorded two days ago
        core.record(.custom, "poison", properties: nil)
        drain(core)
        testClock.now = testClock.now.addingTimeInterval(2 * 24 * 3600)
        core.queue.sync { _ = core.storage.perform("seed") { try $0.setMeta(Constants.Meta.batchAttempts, int: 14) } }
        core.flush()
        waitUntil("poison dropped") { rowCount(core) == 0 }
        XCTAssertEqual(meta(core, Constants.Meta.droppedEvents), "1")
    }

    func testMuteHeaderStopsSendingButNotCollecting() {
        MockURLProtocol.handler = { _, _ in
            MockURLProtocol.Reply(status: 200, body: Data("{\"success\":true,\"accepted\":1}".utf8), headers: ["X-Comify-Mute": "600"])
        }
        let core = start()
        core.record(.custom, "a", properties: nil)
        core.flush()
        waitUntil("muted") { meta(core, Constants.Meta.muteUntil) != nil }
        let sent = MockURLProtocol.requests.count
        core.record(.custom, "b", properties: nil)
        core.flush()
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "still collecting")
        XCTAssertEqual(MockURLProtocol.requests.count, sent, "not sending")
    }

    func testDeviceClockJumpDoesNotStallBackoff() {
        MockURLProtocol.handler = { _, _ in .status(500) }
        let core = start()
        core.record(.custom, "a", properties: nil)
        core.flush()
        waitUntil("backoff") { meta(core, Constants.Meta.backoffUntil) != nil }
        // Clock moved back a week: the stored deadline is now absurdly far away and is discarded.
        testClock.now = testClock.now.addingTimeInterval(-7 * 24 * 3600)
        MockURLProtocol.handler = { _, _ in .ok() }
        core.flush()
        waitUntil("sent despite clock jump") { rowCount(core) == 0 }
    }

    func testOptOutPurgesAndStopsCollection() {
        let core = start()
        core.record(.custom, "a", properties: nil)
        drain(core)
        core.setOptOut(true)
        drain(core)
        XCTAssertEqual(rowCount(core), 0)
        core.record(.custom, "b", properties: nil)
        drain(core)
        XCTAssertEqual(rowCount(core), 0)
        XCTAssertTrue(core.queue.sync { core.isOptedOut })
    }

    func testOptOutErasesEveryIdentifier() throws {
        let core = start()
        core.login(userId: "cust_1", traits: nil)
        core.setProfile(id: "p_1", role: .primary, traits: nil)
        drain(core)
        let oldDeviceId = try XCTUnwrap(keychain.value)
        XCTAssertNotNil(core.publicDeviceIdValue)

        core.setOptOut(true)
        drain(core)
        let left = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(Constants.DefaultsKey.prefix) }
        XCTAssertEqual(left, [Constants.DefaultsKey.optedOut], "only the opt-out choice is kept")
        XCTAssertNil(keychain.value, "device ID deleted from the Keychain")
        XCTAssertNil(core.publicDeviceIdValue)

        // Opting back in is a new anonymous device: new device ID, no user, no profile.
        preIssueAnonymousId()
        core.setOptOut(false)
        core.record(.custom, "after", properties: nil)
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 1 }
        let body = try XCTUnwrap(MockURLProtocol.bodies.last)
        XCTAssertNotEqual(body["deviceId"] as? String, oldDeviceId)
        XCTAssertNil(body["userId"])
        XCTAssertNil(body["profileId"])
    }

    func testOptOutByDefaultUntilConsent() {
        let core = start { $0.optOutByDefault = true }
        core.record(.custom, "before consent", properties: nil)
        drain(core)
        XCTAssertEqual(rowCount(core), 0)
        core.setOptOut(false)
        core.record(.custom, "after consent", properties: nil)
        drain(core)
        XCTAssertEqual(rowCount(core), 1)
    }

    func testLoginStateIsSnapshottedAndBatchesSplitByIdentity() throws {
        let core = start()
        waitUntil("anonymous id") { core.queue.sync { core.anonymousId } != nil }
        core.login(userId: "user_42", traits: ["email": "a@x.com", "plan": NSNull()])
        core.record(.custom, "while logged in", properties: nil)
        core.logout()
        core.record(.custom, "after logout", properties: nil)
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 4 && rowCount(core) == 0 }

        let signedIn = try XCTUnwrap(MockURLProtocol.bodies.first { $0["userId"] as? String == "user_42" })
        XCTAssertEqual(signedIn["anonymousId"] as? String, MockURLProtocol.testAnonymousId, "links the anonymous ID to the user")
        let events = try XCTUnwrap(signedIn["batch"] as? [[String: Any]])
        XCTAssertEqual(events.map { $0["type"] as? String }, ["identify", "track", "track"])
        XCTAssertEqual(events.map { $0["event"] as? String }, [nil, "while logged in", "user_logout"],
                       "logout carries the user who logged out")
        XCTAssertEqual((events[0]["traits"] as? [String: Any])?["email"] as? String, "a@x.com")

        let signedOut = try XCTUnwrap(MockURLProtocol.bodies.first { ($0["batch"] as? [[String: Any]])?.first?["event"] as? String == "after logout" })
        XCTAssertNil(signedOut["userId"], "never mixed into the signed-in batch")
        XCTAssertEqual((signedOut["batch"] as? [Any])?.count, 1)
    }

    func testEventsBeforeInitializeArePersistedAndSent() {
        let core = makeCore()
        core.record(.custom, "early", properties: nil)
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "stored before initialize")
        core.initialize(makeConfig())
        waitUntil("sent after initialize") { MockURLProtocol.sentEvents.count == 1 }
    }

    func testLifecycleEventsOffByDefault() {
        let core = start()
        drain(core)
        XCTAssertEqual(rowCount(core), 0)
    }

    func testLifecycleEventsWhenEnabled() {
        // Keep the first core alive: its first batch waits for the anonymous-ID reply.
        let first = start { $0.trackLifecycleEvents = true }
        waitUntil("app_installed sent") { MockURLProtocol.sentEvents.first?["event"] as? String == "app_installed" }
        let second = makeCore()
        second.initialize(makeConfig { $0.trackLifecycleEvents = true })
        waitUntil("app_launched on next launch") { MockURLProtocol.sentEvents.contains { $0["event"] as? String == "app_launched" } }
        withExtendedLifetime(first) {}
    }

    /// Public getters must not wait for the SDK queue: a UserDefaults write on that queue can call
    /// into SwiftUI (@AppStorage) while the main thread, inside a SwiftUI update, would be waiting.
    func testPublicGettersNeverWaitForTheSdkQueue() {
        keychain.value = "device-x"
        let core = start { $0.optOutByDefault = true }
        let blocked = DispatchSemaphore(value: 0)
        core.queue.async { blocked.wait() }   // the SDK queue is busy
        let started = Date()
        XCTAssertTrue(core.publicIsOptedOut)
        XCTAssertEqual(core.publicDeviceIdValue, "device-x")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5, "answered without waiting")
        blocked.signal()
        core.setOptOut(false)
        drain(core)
        XCTAssertFalse(core.publicIsOptedOut)
    }

    func testInitializeTwiceIsIgnored() {
        let core = start()
        core.initialize(makeConfig { $0.batchSize = 1 })
        drain(core)
        XCTAssertEqual(core.config?.batchSize, 50)
    }

    func testRowsLeftInFlightByAKillAreResentOnLaunch() {
        let core = makeCore()
        core.record(.custom, "a", properties: nil)
        drain(core)
        core.queue.sync {
            _ = core.storage.perform("simulate kill") { db in
                try db.assignAnonymousId(MockURLProtocol.testAnonymousId, epoch: 0)
                let rows = try db.fetchNextBatch(limit: 10, maxBytes: 10_000)?.rows ?? []
                try db.markInFlight(ids: rows.map(\.id), batchId: "dead")
            }
        }
        core.initialize(makeConfig())
        waitUntil("resent") { MockURLProtocol.sentEvents.count == 1 && rowCount(core) == 0 }
    }
}

final class PushTests: ComifyTestCase {
    private func start() -> ComifyCore {
        let core = makeCore()
        core.initialize(makeConfig())
        drain(core)
        return core
    }

    func testRecognisesComifyPayloads() {
        XCTAssertNotNil(PushHandler.comifyPayload(["comify": ["v": 1, "campaign": "c"]]))
        XCTAssertNil(PushHandler.comifyPayload(["aps": ["alert": "x"]]))
    }

    func testOpenTrackingReturnsDeepLink() {
        let core = start()
        let link = core.push.handleResponse(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: ["comify": ["v": 1, "campaign": "cmp_1", "id": "msg_1", "link": "myapp://product/A1"]]
        )
        XCTAssertEqual(link, URL(string: "myapp://product/A1"))
        core.flush()
        waitUntil("push_opened sent") { MockURLProtocol.sentEvents.count == 1 }
        let event = MockURLProtocol.sentEvents[0]
        XCTAssertEqual(event["event"] as? String, "push_opened")
        let properties = event["properties"] as? [String: Any]
        XCTAssertEqual(properties?["campaign_id"] as? String, "cmp_1")
        XCTAssertEqual(properties?["action_id"] as? String, "default")
    }

    func testNonComifyNotificationIsIgnored() {
        let core = start()
        XCTAssertNil(core.push.handleResponse(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: ["aps": [:]]))
        drain(core)
        XCTAssertEqual(rowCount(core), 0)
    }

    /// The backend's payload v1: `id`, `campaign`, `link`, a `media` object and `buttons`.
    private let v1Payload: [String: Any] = [
        "v": 1, "id": "01a2bc8c-998d-7ca4-bef8-9f2ce6238404", "campaign": "diwali-sale",
        "link": "comify://sale",
        "media": ["type": "image", "url": "https://cdn.example.com/sale.jpg"],
        "buttons": [["id": "shop", "title": "Shop now", "link": "comify://sale"],
                    ["id": "later", "title": "Remind me later"]],
    ]

    func testPayloadV1KeysAreRead() {
        XCTAssertEqual(PushPayload.messageId(v1Payload), "01a2bc8c-998d-7ca4-bef8-9f2ce6238404")
        XCTAssertEqual(PushPayload.campaignId(v1Payload), "diwali-sale")
        XCTAssertEqual(PushPayload.deepLink(v1Payload), URL(string: "comify://sale"))
        XCTAssertEqual(RichMedia.items(in: v1Payload),
                       [RichMedia.Item(url: URL(string: "https://cdn.example.com/sale.jpg")!, type: "image")])
        XCTAssertEqual(PushPayload.buttons(v1Payload), [
            PushPayload.Button(id: "shop", title: "Shop now", link: URL(string: "comify://sale")),
            PushPayload.Button(id: "later", title: "Remind me later", link: nil),
        ])
        XCTAssertEqual(PushPayload.actionCategoryIdentifier(v1Payload), "comify_actions.01a2bc8c-998d-7ca4-bef8-9f2ce6238404")

        // Old keys are no longer read, and a payload without buttons has no action category.
        let old: [String: Any] = ["campaign_id": "cmp_1", "message_id": "msg_1", "deep_link": "myapp://a",
                                  "media_url": "https://cdn.x/a.jpg", "media": ["https://cdn.x/b.jpg"]]
        XCTAssertNil(PushPayload.messageId(old))
        XCTAssertNil(PushPayload.campaignId(old))
        XCTAssertNil(PushPayload.deepLink(old))
        XCTAssertTrue(RichMedia.items(in: old).isEmpty)
        XCTAssertTrue(PushPayload.buttons(old).isEmpty)
        XCTAssertNil(PushPayload.actionCategoryIdentifier(old))

        // Malformed buttons are skipped; at most four are kept.
        var many = v1Payload
        many["buttons"] = (1...6).map { ["id": "b\($0)", "title": "B\($0)"] } + [["title": "no id"]]
        XCTAssertEqual(PushPayload.buttons(many).count, 4)
    }

    func testMediaKindMapsToExtension() {
        let plain = URL(string: "https://cdn.x/sale")!
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "image", url: plain), "jpg")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "image", url: URL(string: "https://cdn.x/a.png")!), "png")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "image", url: URL(string: "https://cdn.x/a.webp")!), "jpg", "unsupported kind falls back")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "gif", url: plain), "gif")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "video", url: plain), "mp4")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "audio", url: URL(string: "https://cdn.x/a.wav")!), "wav")
        // A server MIME type beats a bare kind, but not an explicit MIME type from the payload.
        XCTAssertEqual(RichMedia.resolvedType(payload: "image", response: "image/png"), "image/png")
        XCTAssertEqual(RichMedia.resolvedType(payload: "image/jpeg", response: "image/png"), "image/jpeg")
        XCTAssertEqual(RichMedia.resolvedType(payload: "image", response: nil), "image")
    }

    func testButtonTapReturnsTheButtonLinkAndReportsItsId() throws {
        let core = start()
        let userInfo: [AnyHashable: Any] = ["comify": v1Payload]
        XCTAssertEqual(core.push.handleResponse(actionIdentifier: "shop", userInfo: userInfo), URL(string: "comify://sale"))
        XCTAssertNil(core.push.handleResponse(actionIdentifier: "later", userInfo: userInfo), "button without a link opens nothing")
        XCTAssertEqual(core.push.handleResponse(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: userInfo),
                       URL(string: "comify://sale"))
        XCTAssertNil(core.push.handleResponse(actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: userInfo))
        core.flush()
        waitUntil("push_opened sent") { MockURLProtocol.sentEvents.count == 4 }
        let actions = MockURLProtocol.sentEvents.compactMap { ($0["properties"] as? [String: Any])?["action_id"] as? String }
        XCTAssertEqual(actions, ["shop", "later", "default", "dismiss"])
        let first = try XCTUnwrap(MockURLProtocol.sentEvents.first?["properties"] as? [String: Any])
        XCTAssertEqual(first["campaign_id"] as? String, "diwali-sale")
        XCTAssertEqual(first["message_id"] as? String, "01a2bc8c-998d-7ca4-bef8-9f2ce6238404")
    }

    private let carouselPayload: [String: Any] = [
        "v": 1, "id": "01a2bca1-a7c7-7ad8-b5d7-b228ef122011", "campaign": "new-arrivals",
        "carousel": [
            ["image": "https://cdn.example.com/1.jpg", "link": "comify://p/1", "title": "Aviators"],
            ["image": "http://cdn.example.com/insecure.jpg", "link": "comify://p/x", "title": "Skipped"],
            ["image": "https://cdn.example.com/2.jpg", "title": "Wayfarers"],
            ["image": "https://cdn.example.com/3.jpg", "link": "comify://p/3"],
        ],
    ]

    func testCarouselPayloadIsRead() {
        let items = PushPayload.carouselItems(carouselPayload)
        XCTAssertEqual(items.map(\.title), ["Aviators", "Wayfarers", nil], "non-https image skipped")
        XCTAssertEqual(items.map(\.link), [URL(string: "comify://p/1"), nil, URL(string: "comify://p/3")])
        XCTAssertEqual(RichMedia.items(in: carouselPayload).map(\.url.absoluteString),
                       ["https://cdn.example.com/1.jpg", "https://cdn.example.com/2.jpg", "https://cdn.example.com/3.jpg"])

        var many = carouselPayload
        many["carousel"] = (1...14).map { ["image": "https://cdn.example.com/\($0).jpg"] }
        XCTAssertEqual(RichMedia.items(in: many).count, 10)
    }

    func testCarouselImageTapReturnsThatImagesLink() throws {
        let group = "test.comify.carousel.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: group) }
        let core = start()
        core.push.appGroup = group
        let userInfo: [AnyHashable: Any] = ["comify": carouselPayload]
        let tap = UNNotificationDefaultActionIdentifier

        // Third item (position 2 after the http image is skipped) was on screen when tapped.
        XCTAssertTrue(CarouselTap.save(position: 2, notificationId: "n1", appGroup: group))
        XCTAssertEqual(core.push.handleResponse(actionIdentifier: tap, userInfo: userInfo, notificationId: "n1"),
                       URL(string: "comify://p/3"))
        // The record is used once: a second tap without an image tap gets the push's link (none here).
        XCTAssertNil(core.push.handleResponse(actionIdentifier: tap, userInfo: userInfo, notificationId: "n1"))
        // A record for another notification is ignored.
        CarouselTap.save(position: 0, notificationId: "other", appGroup: group)
        var withLink = carouselPayload
        withLink["link"] = "comify://all"
        XCTAssertEqual(core.push.handleResponse(actionIdentifier: tap, userInfo: ["comify": withLink], notificationId: "n2"),
                       URL(string: "comify://all"))
        // A stale record is ignored.
        CarouselTap.save(position: 0, notificationId: "n3", appGroup: group, now: Date().addingTimeInterval(-3600))
        XCTAssertEqual(core.push.handleResponse(actionIdentifier: tap, userInfo: ["comify": withLink], notificationId: "n3"),
                       URL(string: "comify://all"))
        // Without an App Group the push's link is used.
        core.push.appGroup = nil
        CarouselTap.save(position: 0, notificationId: "n4", appGroup: group)
        XCTAssertEqual(core.push.handleResponse(actionIdentifier: tap, userInfo: ["comify": withLink], notificationId: "n4"),
                       URL(string: "comify://all"))

        core.flush()
        waitUntil("push_opened sent") { MockURLProtocol.sentEvents.count == 5 }
        let first = try XCTUnwrap(MockURLProtocol.sentEvents.first?["properties"] as? [String: Any])
        XCTAssertEqual(first["action_id"] as? String, "default")
        XCTAssertEqual(first["campaign_id"] as? String, "new-arrivals")
    }

    private var sentRegistrations: [[String: Any]] {
        MockURLProtocol.sentEvents.compactMap { $0["push"] as? [String: Any] }
    }

    func testPushRegistrationIsAnIdentifyWithPushObject() throws {
        preIssueAnonymousId()
        let core = start()
        core.push.setDeviceToken(Data([0xde, 0xad, 0xbe, 0xef]))
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 1 }
        let event = try XCTUnwrap(MockURLProtocol.sentEvents.first)
        XCTAssertEqual(event["type"] as? String, "identify")
        XCTAssertNil(event["event"], "no more track push_token")
        XCTAssertNil(event["traits"])
        let push = try XCTUnwrap(event["push"] as? [String: Any])
        XCTAssertEqual(push["token"] as? String, "deadbeef")
        XCTAssertEqual(push["provider"] as? String, "apns")
        XCTAssertTrue(["sandbox", "production"].contains(push["environment"] as? String ?? ""),
                      "collector accepts only sandbox or production")
        XCTAssertNotNil(push["appId"] as? String)
        XCTAssertEqual(push["enabled"] as? Bool, false, "permission not granted in tests")
    }

    func testRegistrationRecordedOnlyWhenTokenOrEnabledChanges() {
        preIssueAnonymousId()
        MockURLProtocol.handler = { _, _ in .status(503) } // keep rows queued so they can be counted
        let core = start()
        let token = Data([0xde, 0xad, 0xbe, 0xef])
        core.push.setDeviceToken(token)
        core.push.setDeviceToken(token)
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "same token is not re-recorded")

        testClock.now = testClock.now.addingTimeInterval(25 * 3600)
        core.push.setDeviceToken(token)
        core.queue.sync { core.push.permissionChanged(enabled: false) }
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "no periodic resend, no change")

        core.queue.sync { core.push.permissionChanged(enabled: true) }
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "enabled changed: the unsent registration is replaced")
        XCTAssertTrue(defaults.string(forKey: Constants.DefaultsKey.pushRegistration)?.contains("enabled=true") == true)

        core.push.setDeviceToken(Data([0x01]))
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "changed token replaces the unsent one")
        XCTAssertEqual(core.deviceContext.pushToken, "01")
    }

    func testPermissionChangeWithoutTokenRecordsNothing() {
        preIssueAnonymousId()
        let core = start()
        core.queue.sync { core.push.permissionChanged(enabled: true) }
        drain(core)
        XCTAssertEqual(rowCount(core), 0)
    }

    func testOnlyTheLatestUnsentRegistrationIsDelivered() throws {
        preIssueAnonymousId()
        let core = start()
        core.push.setDeviceToken(Data([0xaa]))
        core.push.setDeviceToken(Data([0xbb]))   // e.g. iOS hands over a second token right after install
        core.queue.sync { core.push.permissionChanged(enabled: true) }
        core.record(.custom, "other", properties: nil)
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 2 }
        XCTAssertEqual(sentRegistrations.count, 1, "only one push registration reaches the server")
        XCTAssertEqual(sentRegistrations.first?["token"] as? String, "bb")
        XCTAssertEqual(sentRegistrations.first?["enabled"] as? Bool, true)

        // Once delivered it is never removed; turning notifications off is a new registration.
        core.queue.sync { core.push.permissionChanged(enabled: false) }
        core.flush()
        waitUntil("sent again") { MockURLProtocol.sentEvents.count == 3 }
        XCTAssertEqual(sentRegistrations.count, 2)
        XCTAssertEqual(sentRegistrations.last?["token"] as? String, "bb")
        XCTAssertEqual(sentRegistrations.last?["enabled"] as? Bool, false)
    }

    func testNotificationServiceFileExtensionMapping() {
        let url = URL(string: "https://cdn.comify.io/a/b")!
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "image/png", url: url), "png")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: nil, url: URL(string: "https://x/y.gif")!), "gif")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: nil, url: url), "jpg")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "video/mp4", url: url), "mp4")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "audio/mpeg; charset=binary", url: url), "mp3")
        XCTAssertEqual(RichMedia.fileExtension(mediaType: "image/webp", url: URL(string: "https://x/y.webp")!), "webp")
    }

    func testMediaItemsParsing() {
        typealias Item = RichMedia.Item
        let a = URL(string: "https://cdn.x/a.jpg")!, b = URL(string: "https://cdn.x/b.png")!

        // One `media` object.
        XCTAssertEqual(RichMedia.items(in: ["media": ["type": "image", "url": a.absoluteString]]),
                       [Item(url: a, type: "image")])
        // `carousel` wins over `media`; items without an https image are skipped.
        let carousel: [String: Any] = [
            "media": ["type": "image", "url": "https://cdn.x/ignored.jpg"],
            "carousel": [["image": a.absoluteString], ["image": b.absoluteString, "title": "B"], ["title": "no image"]],
        ]
        XCTAssertEqual(RichMedia.items(in: carousel), [Item(url: a, type: "image"), Item(url: b, type: "image")])
        // Nothing at all → no items.
        XCTAssertTrue(RichMedia.items(in: ["campaign": "c"]).isEmpty)
        // Only https: never a local file, inline data or plain http.
        for unsafe in ["file:///private/var/mobile/secret.jpg", "http://cdn.x/a.jpg", "data:image/png;base64,AAAA", "https:///nohost.jpg"] {
            XCTAssertTrue(RichMedia.items(in: ["media": ["type": "image", "url": unsafe]]).isEmpty, unsafe)
            XCTAssertTrue(RichMedia.items(in: ["carousel": [["image": unsafe]]]).isEmpty, unsafe)
        }
        XCTAssertEqual(RichMedia.maxBytes(forExtension: "mp3"), 5 * 1_048_576)
        XCTAssertEqual(RichMedia.maxBytes(forExtension: "mp4"), 50 * 1_048_576)
        XCTAssertEqual(RichMedia.maxBytes(forExtension: "gif"), 10 * 1_048_576)
    }

    func testBatchDeliveredNotificationPostedOnSuccessOnly() {
        var received: [[AnyHashable: Any]] = []
        let token = NotificationCenter.default.addObserver(forName: Comify.batchDeliveredNotification, object: nil, queue: nil) { note in
            XCTAssertTrue(Thread.isMainThread)
            received.append(note.userInfo ?? [:])
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // The notification is app-wide, and SDK instances left over from earlier tests may still
        // deliver batches in the background. Only count batches that carried this test's events.
        let marker = "delivered-\(UUID().uuidString)"
        func ourBatchIds() -> Set<String> {
            Set(MockURLProtocol.requests
                .filter { String(decoding: $0.body, as: UTF8.self).contains(marker) }
                .compactMap { $0.request.value(forHTTPHeaderField: "X-Request-Id") })
        }
        func ours() -> [[AnyHashable: Any]] {
            let ids = ourBatchIds()
            return received.filter { ids.contains($0[Comify.BatchDeliveredKey.batchId] as? String ?? "") }
        }

        MockURLProtocol.handler = { _, _ in .status(503) }
        let core = start()
        core.record(.custom, "\(marker)-a", properties: nil)
        core.flush()
        waitUntil("failed attempt") { !ourBatchIds().isEmpty }
        drain(core)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(ours().isEmpty, "no notification for a failed send")

        MockURLProtocol.handler = { _, _ in .ok(accepted: 2) }
        waitUntil("no request in flight") { !core.queue.sync { core.dispatcher.hasRequestInFlight } }
        core.queue.sync { _ = core.storage.perform("clear backoff") { try $0.setMeta(Constants.Meta.backoffUntil, nil) } }
        core.record(.custom, "\(marker)-b", properties: nil)
        core.flush()
        waitUntil("delivered notification") { ours().count == 1 }
        XCTAssertEqual(ours().first?[Comify.BatchDeliveredKey.eventCount] as? Int, 2)
        XCTAssertEqual(ours().first?[Comify.BatchDeliveredKey.acceptedCount] as? Int, 2)
    }

    func testLegacyComifyIdIsRemovedOnLaunch() {
        legacyComifyKeychain.value = "{\"comify_id\":\"cfy_old\",\"device_id\":\"d\"}"
        defaults.set("cfy_old", forKey: Constants.DefaultsKey.legacyComifyId)
        let core = start()
        drain(core)
        XCTAssertNil(legacyComifyKeychain.value)
        XCTAssertNil(defaults.string(forKey: Constants.DefaultsKey.legacyComifyId))
    }
}

/// Server-issued anonymous ID: fetch, storage, track-time stamping and logout rotation.
final class AnonymousIdTests: ComifyTestCase {
    private let id1 = "anon_AaKec5q9d-CGo0D3hHvU2w.Ty2t6CAsXrcQuA8A"
    private let id2 = "anon_BbLfd6r0e-DHp1E4iIwV3x.Uz3u7DBtYsdRvB9B"

    private func start(writeKey: String = "wk_test", _ configure: (ComifyConfig) -> Void = { _ in }) -> ComifyCore {
        let core = makeCore()
        let config = ComifyConfig(writeKey: writeKey)
        config.logLevel = .off
        configure(config)
        core.initialize(config)
        drain(core)
        return core
    }

    private func storedIds(_ core: ComifyCore) -> [String?] {
        core.queue.sync {
            core.commitPending()
            return core.storage.perform("test") { try $0.anonymousIds() } ?? []
        }
    }

    func testFetchesAtFirstLaunchWithWriteKeyAndNoBody() throws {
        let core = start()
        waitUntil("anonymous id stored") { self.defaults.string(forKey: Constants.DefaultsKey.anonymousId) == self.id1 }
        drain(core)
        let request = try XCTUnwrap(MockURLProtocol.anonymousIdRequests.first)
        XCTAssertEqual(request.request.httpMethod, "POST")
        XCTAssertEqual(request.request.url?.path, "/v1/anonymous-id")
        XCTAssertEqual(request.request.value(forHTTPHeaderField: "X-Write-Key"), "wk_test")
        XCTAssertTrue(request.body.isEmpty)
        XCTAssertEqual(defaults.string(forKey: Constants.DefaultsKey.anonymousIdWriteKey), "wk_test")
        XCTAssertEqual(MockURLProtocol.anonymousIdRequests.count, 1)
        withExtendedLifetime(core) {}
    }

    func testEmptyWriteKeyMeansNoRequest() {
        let core = start(writeKey: "")
        core.record(.custom, "e", properties: nil)
        drain(core)
        XCTAssertTrue(MockURLProtocol.anonymousIdRequests.isEmpty)
    }

    func testStoredIdIsReusedAndStampedOnEvents() {
        defaults.set(id1, forKey: Constants.DefaultsKey.anonymousId)
        defaults.set("wk_test", forKey: Constants.DefaultsKey.anonymousIdWriteKey)
        MockURLProtocol.handler = { _, _ in .status(503) } // keep rows queued for inspection
        let core = start()
        core.record(.custom, "e", properties: nil)
        XCTAssertEqual(storedIds(core), [id1])
        XCTAssertTrue(MockURLProtocol.anonymousIdRequests.isEmpty)
    }

    func testEventsTrackedBeforeAnIdExistGetTheFirstId() {
        MockURLProtocol.anonymousIdHandler = { _, _ in .status(503) }
        MockURLProtocol.handler = { _, _ in .status(503) }
        let core = start()
        core.record(.custom, "early 1", properties: nil)
        core.record(.custom, "early 2", properties: nil)
        XCTAssertEqual(storedIds(core), [nil, nil], "recorded and kept while no ID exists")

        MockURLProtocol.anonymousIdHandler = { _, _ in MockURLProtocol.anonymousIdReply(self.id1) }
        core.queue.async { core.fetchAnonymousIdIfNeeded(force: true) }
        waitUntil("backfilled") { self.storedIds(core) == [self.id1, self.id1] }
        core.record(.custom, "later", properties: nil)
        XCTAssertEqual(storedIds(core), [id1, id1, id1])
    }

    func testFailedFetchBacksOffInsteadOfRetryingOnEveryEvent() {
        MockURLProtocol.anonymousIdHandler = { _, _ in .status(503) }
        let core = start()
        waitUntil("first attempt") { MockURLProtocol.anonymousIdRequests.count == 1 }
        drain(core)
        for index in 0..<5 { core.record(.custom, "e\(index)", properties: nil) }
        drain(core)
        XCTAssertEqual(MockURLProtocol.anonymousIdRequests.count, 1)
    }

    func testAuthFailureIsNotRetriedOnATimer() {
        MockURLProtocol.anonymousIdHandler = { _, _ in .status(401) }
        let core = start()
        waitUntil("first attempt") { MockURLProtocol.anonymousIdRequests.count == 1 }
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(MockURLProtocol.anonymousIdRequests.count, 1)
        XCTAssertNil(defaults.string(forKey: Constants.DefaultsKey.anonymousId))
        withExtendedLifetime(core) {}
    }

    func testLogoutFlushesWithOldIdAndFetchesNewIdOnNextEvent() {
        defaults.set(id1, forKey: Constants.DefaultsKey.anonymousId)
        defaults.set("wk_test", forKey: Constants.DefaultsKey.anonymousIdWriteKey)
        MockURLProtocol.handler = { _, _ in .status(503) } // flush attempted, rows stay for inspection
        MockURLProtocol.anonymousIdHandler = { _, _ in MockURLProtocol.anonymousIdReply(self.id2) }
        let core = start()
        core.login(userId: "u1", traits: nil)
        core.record(.custom, "signed in", properties: nil)
        core.logout()
        waitUntil("logout flush attempted") { !MockURLProtocol.requests.isEmpty }
        drain(core)
        XCTAssertTrue(MockURLProtocol.anonymousIdRequests.isEmpty, "new ID is fetched lazily, not at logout")
        XCTAssertNil(defaults.string(forKey: Constants.DefaultsKey.anonymousId))

        core.record(.custom, "after logout", properties: nil)
        waitUntil("new id fetched") { self.defaults.string(forKey: Constants.DefaultsKey.anonymousId) == self.id2 }
        XCTAssertEqual(MockURLProtocol.anonymousIdRequests.count, 1)
        XCTAssertEqual(storedIds(core), [id1, id1, id1, id2], "login, event and logout keep the old ID")
    }

    func testLogoutRotationSurvivesRelaunchWithoutFetchingAtLaunch() {
        defaults.set(id1, forKey: Constants.DefaultsKey.anonymousId)
        defaults.set("wk_test", forKey: Constants.DefaultsKey.anonymousIdWriteKey)
        // The first launch ends before the second starts (one SDK instance per process, as in an app).
        weak var ended: ComifyCore?
        do {
            let first = start()
            first.logout()
            drain(first)
            ended = first
        }
        waitUntil("first launch released") { ended == nil }

        MockURLProtocol.reset()
        let relaunched = start()
        drain(relaunched)
        XCTAssertTrue(MockURLProtocol.anonymousIdRequests.isEmpty, "no fetch at launch while a logout rotation is pending")
        relaunched.record(.custom, "first event", properties: nil)
        waitUntil("fetched on first event") { MockURLProtocol.anonymousIdRequests.count == 1 }
    }

    func testWriteKeyChangeDiscardsStoredIdAndRefetches() {
        defaults.set(id1, forKey: Constants.DefaultsKey.anonymousId)
        defaults.set("wk_other_workspace", forKey: Constants.DefaultsKey.anonymousIdWriteKey)
        MockURLProtocol.anonymousIdHandler = { _, _ in MockURLProtocol.anonymousIdReply(self.id2) }
        let core = start()
        waitUntil("refetched") { self.defaults.string(forKey: Constants.DefaultsKey.anonymousId) == self.id2 }
        drain(core)
        XCTAssertEqual(defaults.string(forKey: Constants.DefaultsKey.anonymousIdWriteKey), "wk_test")
        withExtendedLifetime(core) {}
    }

    func testOptedOutNeverFetchesUntilOptIn() {
        let core = start { $0.optOutByDefault = true }
        core.record(.custom, "e", properties: nil)
        drain(core)
        XCTAssertTrue(MockURLProtocol.anonymousIdRequests.isEmpty)

        core.setOptOut(false)
        waitUntil("fetched after opt-in") { MockURLProtocol.anonymousIdRequests.count == 1 }
    }

    /// Login and logout before the first ID arrives (first launch, slow network): the reply
    /// belongs to the pre-logout session, so the signed-in events are linked to the anonymous
    /// activity they came from, and the next session gets its own ID.
    func testIdArrivingAfterLogoutGoesToThePreLogoutSessionOnly() throws {
        let gate = DispatchSemaphore(value: 0)
        var issued = [id1, id2]
        MockURLProtocol.anonymousIdHandler = { _, _ in
            gate.wait()
            return MockURLProtocol.anonymousIdReply(issued.removeFirst())
        }
        MockURLProtocol.handler = { _, _ in .status(503) } // keep rows queued for inspection
        let core = start()
        core.record(.custom, "anonymous", properties: nil)
        core.login(userId: "cust_1", traits: nil)
        core.record(.custom, "signed in", properties: nil)
        core.logout()
        core.record(.custom, "next session", properties: nil)
        drain(core)
        XCTAssertTrue(MockURLProtocol.requests.isEmpty, "nothing leaves before the IDs exist")

        gate.signal() // first reply → pre-logout session
        waitUntil("first id assigned") { self.storedIds(core).filter { $0 == self.id1 }.count == 4 }
        gate.signal() // second reply → the new session
        waitUntil("second id assigned") { self.storedIds(core).last == self.id2 }
        XCTAssertEqual(storedIds(core), [id1, id1, id1, id1, id2])
        XCTAssertEqual(defaults.string(forKey: Constants.DefaultsKey.anonymousId), id2)

        MockURLProtocol.handler = { _, _ in .ok() }
        // A 503 still in flight would set a fresh backoff after we clear it: wait it out first.
        waitUntil("no request in flight") { !core.queue.sync { core.dispatcher.hasRequestInFlight } }
        core.queue.sync { _ = core.storage.perform("clear backoff") { try $0.setMeta(Constants.Meta.backoffUntil, nil) } }
        core.flush()
        waitUntil("all sent", timeout: 10) { rowCount(core) == 0 }
        let signedIn = try XCTUnwrap(MockURLProtocol.bodies.first { $0["userId"] as? String == "cust_1" })
        XCTAssertEqual(signedIn["anonymousId"] as? String, id1, "identify links cust_1 to the session they logged in from")
    }
}

/// 501 id_issuing_disabled: the SDK stops asking for anonymous IDs until the next launch.
final class IdIssuingDisabledTests: ComifyTestCase {
    func testIdIssuingDisabledStopsAskingButSignedInEventsFlow() {
        MockURLProtocol.anonymousIdHandler = { _, _ in .status(501, "{\"success\":false,\"code\":\"id_issuing_disabled\"}") }
        let core = makeCore()
        core.initialize(makeConfig())
        waitUntil("asked once") { MockURLProtocol.anonymousIdRequests.count == 1 }
        drain(core)
        core.record(.custom, "signed out", properties: nil)
        core.queue.async { core.fetchAnonymousIdIfNeeded(force: true) }
        drain(core)
        XCTAssertEqual(MockURLProtocol.anonymousIdRequests.count, 1, "not asked again this launch")

        core.login(userId: "cust_1", traits: nil)
        core.flush()
        waitUntil("signed-in event sent") { MockURLProtocol.bodies.contains { $0["userId"] as? String == "cust_1" } }
        // The mock sees the request before the SDK has handled the reply and deleted the sent row.
        waitUntil("reply handled") { !core.queue.sync { core.dispatcher.hasRequestInFlight } }
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "the signed-out event stays queued")
    }
}

/// Comify.screen and profiles within an account (setProfile carries the profile's traits).
final class ScreenAndProfileTests: ComifyTestCase {
    private func start() -> ComifyCore {
        preIssueAnonymousId()
        let core = makeCore()
        core.initialize(makeConfig())
        drain(core)
        return core
    }

    private func setProfile(_ core: ComifyCore, _ id: String, _ role: ComifyProfileRole) {
        core.setProfile(id: id, role: role, traits: nil)
        drain(core)
    }

    private var storedProfile: [String?] {
        [defaults.string(forKey: Constants.DefaultsKey.profileId),
         defaults.string(forKey: Constants.DefaultsKey.profileRole),
         defaults.string(forKey: Constants.DefaultsKey.profileUserId)]
    }

    func testScreenSendsAScreenEventWithName() throws {
        let core = start()
        core.record(.screen, "Product Detail", properties: ["sku": "A1"])
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 1 }
        let event = try XCTUnwrap(MockURLProtocol.sentEvents.first)
        XCTAssertEqual(event["type"] as? String, "screen")
        XCTAssertEqual(event["name"] as? String, "Product Detail")
        XCTAssertNil(event["event"])
    }

    func testProfileAndTraitsNeedALoggedInUser() {
        let core = start()
        core.setProfile(id: "p_1", role: .primary, traits: ["phone": "+919876543210"])
        drain(core)
        XCTAssertEqual(storedProfile, [nil, nil, nil], "ignored while logged out")
        XCTAssertEqual(rowCount(core), 0, "no identify, so traits are never sent while logged out")
    }

    func testSecondaryProfileUserIdMustDifferFromUserId() {
        let core = start()
        core.login(userId: "cust_1", traits: nil)
        setProfile(core, "p_2", .secondary(profileUserId: "cust_1"))
        XCTAssertEqual(storedProfile, [nil, nil, nil])
        setProfile(core, "p_2", .secondary(profileUserId: "cust_77"))
        XCTAssertEqual(storedProfile, ["p_2", "secondary", "cust_77"])
        setProfile(core, "p_3", .secondary())
        XCTAssertEqual(storedProfile, ["p_3", "secondary", nil], "profileUserId is optional")
        setProfile(core, "p_1", .primary)
        XCTAssertEqual(storedProfile, ["p_1", "primary", nil])
    }

    func testProfileIsSentAtRootAndBatchesSplitWhenItChanges() throws {
        let core = start()
        core.login(userId: "cust_1", traits: nil)
        core.record(.custom, "no profile", properties: nil)
        core.setProfile(id: "p_1", role: .primary, traits: nil)
        core.record(.custom, "as primary", properties: nil)
        core.setProfile(id: "p_2", role: .secondary(profileUserId: "cust_77"),
                        traits: ["phone": "+919876543210", "email": "kid@example.com"])
        core.record(.screen, "Kids Home", properties: nil)
        core.flush()
        waitUntil("all sent") { MockURLProtocol.sentEvents.count == 6 && rowCount(core) == 0 }

        func body(containing name: String) throws -> [String: Any] {
            try XCTUnwrap(MockURLProtocol.bodies.first { body in
                (body["batch"] as? [[String: Any]])?.contains { ($0["event"] ?? $0["name"]) as? String == name } == true
            })
        }
        let none = try body(containing: "no profile")
        XCTAssertNil(none["profileId"])
        let primary = try body(containing: "as primary")
        XCTAssertEqual(primary["profileId"] as? String, "p_1")
        XCTAssertEqual(primary["profileRole"] as? String, "primary")
        XCTAssertNil(primary["profileUserId"])
        XCTAssertEqual((primary["batch"] as? [[String: Any]])?.map { $0["type"] as? String }, ["identify", "track"],
                       "every profile change records an identify")
        let secondary = try body(containing: "Kids Home")
        XCTAssertEqual(secondary["userId"] as? String, "cust_1")
        XCTAssertEqual(secondary["profileId"] as? String, "p_2")
        XCTAssertEqual(secondary["profileRole"] as? String, "secondary")
        XCTAssertEqual(secondary["profileUserId"] as? String, "cust_77")
        let events = try XCTUnwrap(secondary["batch"] as? [[String: Any]])
        XCTAssertEqual(events.map { $0["type"] as? String }, ["identify", "screen"],
                       "the identify describes the secondary profile it was sent with")
        XCTAssertEqual((events[0]["traits"] as? [String: Any])?["phone"] as? String, "+919876543210")
        XCTAssertEqual((events[0]["traits"] as? [String: Any])?["email"] as? String, "kid@example.com")
        for event in MockURLProtocol.sentEvents { XCTAssertNil(event["profileId"], "root only") }
    }

    func testLogoutAndAnotherUsersLoginClearTheProfile() {
        let core = start()
        core.login(userId: "cust_1", traits: nil)
        setProfile(core, "p_1", .primary)
        core.login(userId: "cust_1", traits: nil)
        drain(core)
        XCTAssertEqual(storedProfile, ["p_1", "primary", nil], "same user logging in again keeps it")
        core.login(userId: "cust_2", traits: nil)
        drain(core)
        XCTAssertEqual(storedProfile, [nil, nil, nil], "another user's login clears it")

        setProfile(core, "p_9", .primary)
        core.logout()
        drain(core)
        XCTAssertEqual(storedProfile, [nil, nil, nil], "logout clears it")

        core.login(userId: "cust_3", traits: nil)
        setProfile(core, "p_1", .primary)
        core.clearProfile()
        drain(core)
        XCTAssertEqual(storedProfile, [nil, nil, nil])
    }
}

/// Communication preferences (`preferences` on identify events).
final class PreferencesTests: ComifyTestCase {
    private func start() -> ComifyCore {
        preIssueAnonymousId()
        let core = makeCore()
        core.initialize(makeConfig())
        drain(core)
        return core
    }

    private func sentIdentifies() -> [[String: Any]] {
        MockURLProtocol.sentEvents.filter { $0["type"] as? String == "identify" }
    }

    func testPreferencesAreSentSignedOutWithTheAnonymousId() throws {
        let core = start()
        core.setPreferences(["mobilePush": true])
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 1 }
        let body = try XCTUnwrap(MockURLProtocol.bodies.first)
        XCTAssertEqual(body["anonymousId"] as? String, MockURLProtocol.testAnonymousId)
        XCTAssertNil(body["userId"], "a visitor's preferences travel with anonymousId only")
        let event = try XCTUnwrap(sentIdentifies().first)
        XCTAssertEqual(event["preferences"] as? [String: Bool], ["mobilePush": true])
        XCTAssertNil(event["traits"], "no traits while logged out")
    }

    func testPreferencesRideOnLoginAndSetProfileIdentifies() throws {
        let core = start()
        core.login(userId: "cust_1", traits: ["plan": "gold"], preferences: ["email": true, "sms": false])
        core.setProfile(id: "p_1", role: .primary, traits: ["phone": "+919876543210"], preferences: ["whatsapp": true])
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 2 }
        let events = sentIdentifies()
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual((events[0]["traits"] as? [String: Any])?["plan"] as? String, "gold")
        XCTAssertEqual(events[0]["preferences"] as? [String: Bool], ["email": true, "sms": false])
        XCTAssertEqual((events[1]["traits"] as? [String: Any])?["phone"] as? String, "+919876543210")
        XCTAssertEqual(events[1]["preferences"] as? [String: Bool], ["whatsapp": true])
        XCTAssertEqual(MockURLProtocol.bodies.last?["userId"] as? String, "cust_1")
        XCTAssertEqual(MockURLProtocol.bodies.last?["profileId"] as? String, "p_1")
    }

    func testEmptyPreferencesAreNotRecorded() {
        let core = start()
        core.setPreferences([:])
        core.login(userId: "cust_1", traits: nil, preferences: [:])
        drain(core)
        XCTAssertEqual(rowCount(core), 1, "only the login identify; the empty standalone call is dropped")
        core.flush()
        waitUntil("sent") { MockURLProtocol.sentEvents.count == 1 }
        XCTAssertNil(MockURLProtocol.sentEvents.first?["preferences"], "an empty object would be refused (400)")
    }
}
