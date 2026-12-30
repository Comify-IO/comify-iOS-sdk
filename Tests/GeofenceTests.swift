import CoreLocation
import XCTest
@testable import ComifySDK

// MARK: Fakes

private final class FakeLocation: LocationSource {
    var permission: GeofencePermission = .whenInUse
    var position: CLLocationCoordinate2D? = CLLocationCoordinate2D(latitude: 28.5523, longitude: 77.1243)
    private(set) var positionRequests = 0
    private var handler: ((GeofencePermission) -> Void)?

    func observePermission(_ handler: @escaping (GeofencePermission) -> Void) {
        self.handler = handler
        handler(permission)
    }

    func change(to permission: GeofencePermission) {
        self.permission = permission
        handler?(permission)
    }

    func currentPosition(_ completion: @escaping (CLLocationCoordinate2D?) -> Void) {
        positionRequests += 1
        completion(position)
    }
}

private final class FakeEngine: RegionEngine {
    var watched: [String] = []
    private(set) var removed: [String] = []
    private(set) var added: [(id: String, assumedInside: Bool?)] = []
    private(set) var updates = 0
    private var onEvent: ((RegionEvent) -> Void)?

    func open(onEvent: @escaping (RegionEvent) -> Void, completion: @escaping ([String]) -> Void) {
        if self.onEvent == nil { self.onEvent = onEvent }
        completion(watched)
    }

    func update(remove: [String], add: [(zone: ComifyGeofenceZone, assumedInside: Bool?)], completion: @escaping () -> Void) {
        updates += 1
        removed += remove
        added += add.map { ($0.zone.id, $0.assumedInside) }
        watched.removeAll { remove.contains($0) }
        watched += add.map(\.zone.id)
        completion()
    }

    /// What `lastReadings` returns (iOS's saved last reading per zone).
    var saved: [RegionEvent] = []

    func lastReadings(_ completion: @escaping ([RegionEvent]) -> Void) {
        completion(saved)
    }

    func emit(_ id: String, _ state: RegionEvent.State, at seconds: TimeInterval) {
        onEvent?(RegionEvent(zoneId: id, state: state, date: Date(timeIntervalSince1970: seconds)))
    }
}

private func nearbyJSON(version: String = "v1", zones: [[String: Any]]) -> Data {
    try! JSONSerialization.data(withJSONObject: ["version": version, "limit": 20, "total": zones.count,
                                                 "complete": true, "zones": zones])
}

private func zoneJSON(_ id: String, name: String? = nil, latitude: Double = 28.552348, longitude: Double = 77.124344,
                  radius: Double = 200, distance: Double = 100) -> [String: Any] {
    var zone: [String: Any] = ["id": id, "latitude": latitude, "longitude": longitude, "radius": radius, "distance": distance]
    zone["name"] = name
    return zone
}

// MARK: Parsing

final class NearbyZonesTests: XCTestCase {
    func testMonitorNameIsValidForCLMonitor() {
        // CLMonitor raises an exception (crash) unless the name is alphanumeric and not "_"-prefixed.
        let name = Constants.Geofence.legacyMonitorName
        XCTAssertFalse(name.isEmpty)
        XCTAssertTrue(name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII }, name)
    }

    func testParsesTheCollectorResponse() throws {
        let body = Data("""
        {"version":"97c1e21d31f1564a","origin":{"latitude":28.55,"longitude":77.12},"limit":20,"total":1,
         "complete":true,"zones":[{"id":"comify-hq","name":"wework delhi","latitude":28.552348,
         "longitude":77.124344,"radius":200,"distance":298}]}
        """.utf8)
        let nearby = try XCTUnwrap(NearbyZones.parse(body))
        XCTAssertEqual(nearby.version, "97c1e21d31f1564a")
        XCTAssertEqual(nearby.zones, [ComifyGeofenceZone(id: "comify-hq", name: "wework delhi",
                                                         latitude: 28.552348, longitude: 77.124344, radius: 200)])
    }

    func testSkipsInvalidZonesSortsByDistanceAndCaps() throws {
        var zones: [[String: Any]] = [
            zoneJSON("far", distance: 900), zoneJSON("near", distance: 10),
            ["id": "", "latitude": 1, "longitude": 1, "radius": 100],          // no id
            ["id": "bad-lat", "latitude": 95, "longitude": 1, "radius": 100],  // out of range
            ["id": "no-radius", "latitude": 1, "longitude": 1, "radius": 0],
            zoneJSON("near", distance: 500),                                       // duplicate id
        ]
        zones += (0..<30).map { zoneJSON("z\($0)", distance: 1000 + Double($0)) }
        let nearby = try XCTUnwrap(NearbyZones.parse(nearbyJSON(zones: zones)))
        XCTAssertEqual(nearby.zones.count, Constants.Geofence.maxArmedZones)
        XCTAssertEqual(Array(nearby.zones.prefix(3).map(\.id)), ["near", "far", "z0"])
        XCTAssertNil(NearbyZones.parse(Data("not json".utf8)))
    }
}

// MARK: Manager

final class GeofenceManagerTests: XCTestCase {
    private var queue: DispatchQueue!
    private var defaults: UserDefaults!
    private var location: FakeLocation!
    private var engine: FakeEngine!
    private var statusBox: StatusBox!
    private var nearbyReply: Data?
    private var nearbyRequests: [(Double, Double)] = []
    private var recorded: [(name: String, properties: [String: Any], date: Date)] = []

    override func setUp() {
        super.setUp()
        queue = DispatchQueue(label: "geofence-tests")
        let suite = "geofence-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        location = FakeLocation()
        engine = FakeEngine()
        statusBox = StatusBox()
        nearbyReply = nearbyJSON(zones: [zoneJSON("comify-hq", name: "wework delhi")])
        nearbyRequests = []
        recorded = []
    }

    private func makeManager(engine: RegionEngine? = nil) -> GeofenceManager {
        let host = GeofenceManager.Host(
            queue: queue,
            defaults: defaults,
            fetchNearby: { [unowned self] latitude, longitude, completion in
                nearbyRequests.append((latitude, longitude))
                completion(nearbyReply)
            },
            record: { [unowned self] name, properties, date in recorded.append((name, properties, date)) }
        )
        return GeofenceManager(host: host, location: location, engine: engine ?? self.engine, statusBox: statusBox)
    }

    private func run(_ work: @escaping () -> Void) {
        queue.async(execute: work)
        for _ in 0..<4 { queue.sync {} }
    }

    func testForegroundLaunchFetchesOnceAndArmsZones() {
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        XCTAssertEqual(nearbyRequests.count, 1)
        XCTAssertEqual(nearbyRequests.first?.0, 28.5523, "exact position is sent")
        XCTAssertEqual(engine.added.map(\.id), ["comify-hq"])
        XCTAssertNil(engine.added.first?.assumedInside ?? nil, "a new zone starts unknown")
        XCTAssertEqual(statusBox.current.status, .foregroundOnly(zones: 1))
        XCTAssertEqual(statusBox.current.zones.map(\.id), ["comify-hq"])

        // Coming back to the foreground in the same process does not fetch again.
        run { manager.appWillEnterForeground() }
        XCTAssertEqual(nearbyRequests.count, 1)
        XCTAssertEqual(location.positionRequests, 1)
    }

    func testBackgroundRelaunchWaitsForTheForegroundToFetch() {
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: false) }
        XCTAssertEqual(nearbyRequests.count, 0)
        XCTAssertEqual(location.positionRequests, 0, "no GPS while woken in the background")
        run { manager.appWillEnterForeground() }
        XCTAssertEqual(nearbyRequests.count, 1)
    }

    func testNoPermissionMeansNoLocationAndNoRequest() {
        location.permission = .none
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        XCTAssertEqual(location.positionRequests, 0)
        XCTAssertEqual(statusBox.current.status, .noPermission)

        location.permission = .approximate
        run { self.location.change(to: .approximate) }
        XCTAssertEqual(statusBox.current.status, .approximateOnly)
        XCTAssertEqual(nearbyRequests.count, 0, "iOS doesn't monitor zones with approximate location")

        run { self.location.change(to: .always) }
        XCTAssertEqual(nearbyRequests.count, 1, "granting permission later starts it")
        XCTAssertEqual(statusBox.current.status, .active(zones: 1))
    }

    func testFailedPositionRetriesAtNextForeground() {
        location.position = nil
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        XCTAssertEqual(nearbyRequests.count, 0)
        location.position = CLLocationCoordinate2D(latitude: 18.52, longitude: 73.86)
        run { manager.appWillEnterForeground() }
        XCTAssertEqual(nearbyRequests.count, 1)
    }

    func testAlreadyInsideIsSilentThenRealCrossingsAreReported() {
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }

        run { self.engine.emit("comify-hq", .inside, at: 1_000) }
        XCTAssertTrue(recorded.isEmpty, "inside at launch is not an entry")

        run { self.engine.emit("comify-hq", .outside, at: 1_500) }
        XCTAssertEqual(recorded.map(\.name), ["geofence_exited"])
        XCTAssertNil(recorded.last?.properties["dwell_seconds"], "entry time unknown: no dwell")

        run { self.engine.emit("comify-hq", .inside, at: 2_000) }
        run { self.engine.emit("comify-hq", .inside, at: 2_100) } // confirmation, not a new entry
        run { self.engine.emit("comify-hq", .outside, at: 3_260) }
        XCTAssertEqual(recorded.map(\.name), ["geofence_exited", "geofence_entered", "geofence_exited"])
        let entered = recorded[1]
        XCTAssertEqual(entered.properties["zone_id"] as? String, "comify-hq")
        XCTAssertEqual(entered.properties["zone_name"] as? String, "wework delhi")
        XCTAssertEqual(entered.date, Date(timeIntervalSince1970: 2_000), "timestamp is when iOS saw it")
        XCTAssertEqual(recorded[2].properties["dwell_seconds"] as? Int, 1_260)
        XCTAssertEqual(statusBox.current.presence["comify-hq"], .outside)
    }

    func testPresenceFollowsReadings() {
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        XCTAssertEqual(statusBox.current.presence, ["comify-hq": .unknown])
        run { self.engine.emit("comify-hq", .inside, at: 100) }
        XCTAssertEqual(statusBox.current.presence["comify-hq"], .inside(since: nil), "already inside: entry time unknown")
        run { self.engine.emit("comify-hq", .outside, at: 200) }
        run { self.engine.emit("comify-hq", .inside, at: 300) }
        XCTAssertEqual(statusBox.current.presence["comify-hq"], .inside(since: Date(timeIntervalSince1970: 300)))
        run { manager.optOutDidChange(true) }
        XCTAssertTrue(statusBox.current.presence.isEmpty)
    }

    func testCrossingSavedByIOSWhileNotListeningIsReportedAtNextLaunch() {
        var manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        run { self.engine.emit("comify-hq", .outside, at: 10) }
        XCTAssertTrue(recorded.isEmpty)

        // The app was closed; iOS relaunched it for the entry but the event never reached a listener.
        let relaunched = FakeEngine()
        relaunched.watched = ["comify-hq"]
        relaunched.saved = [RegionEvent(zoneId: "comify-hq", state: .inside, date: Date(timeIntervalSince1970: 500))]
        engine = relaunched
        manager = makeManager()
        run { manager.start(enabled: true, inForeground: false) }
        XCTAssertEqual(recorded.map(\.name), ["geofence_entered"])
        XCTAssertEqual(recorded.last?.date, Date(timeIntervalSince1970: 500), "time iOS saw it, not the relaunch time")

        // The same saved reading again (next foreground) is not a second entry.
        run { manager.appWillEnterForeground() }
        XCTAssertEqual(recorded.count, 1)
        // Nor is the live event for it arriving late.
        run { relaunched.emit("comify-hq", .inside, at: 500) }
        XCTAssertEqual(recorded.count, 1)
    }

    func testOutsideFirstThenEnterIsReported() {
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        run { self.engine.emit("comify-hq", .outside, at: 10) }
        run { self.engine.emit("comify-hq", .unknown, at: 11) }
        XCTAssertTrue(recorded.isEmpty)
        run { self.engine.emit("comify-hq", .inside, at: 20) }
        XCTAssertEqual(recorded.map(\.name), ["geofence_entered"])
        run { self.engine.emit("other-zone", .inside, at: 30) }
        XCTAssertEqual(recorded.count, 1, "zones the SDK doesn't know are ignored")
    }

    func testStateSurvivesRelaunchAndIsPassedAsAssumedState() {
        var manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        run { self.engine.emit("comify-hq", .outside, at: 10) }

        // Relaunch with a moved zone and a new one: the moved zone restarts unknown, the kept one keeps state.
        nearbyReply = nearbyJSON(version: "v2", zones: [zoneJSON("comify-hq", name: "renamed"),
                                                        zoneJSON("bandra", latitude: 19.06, longitude: 72.83)])
        engine = FakeEngine()
        engine.watched = ["comify-hq", "forgotten"]
        manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        XCTAssertTrue(engine.removed.contains("forgotten"), "zones iOS watches that the SDK forgot are removed")
        XCTAssertEqual(engine.added.map(\.id), ["bandra"], "same circle: not re-added")
        run { self.engine.emit("comify-hq", .inside, at: 20) }
        XCTAssertEqual(recorded.map(\.name), ["geofence_entered"], "remembered outside → entering is real")
        XCTAssertEqual(recorded.last?.properties["zone_name"] as? String, "renamed")
    }

    func testSavedZonesAreArmedAgainWhenIOSIsNotWatchingThem() {
        var manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        run { self.engine.emit("comify-hq", .inside, at: 10) }

        // New engine (or iOS dropped the regions): nothing watched, app woken in the background.
        engine = FakeEngine()
        manager = makeManager()
        run { manager.start(enabled: true, inForeground: false) }
        XCTAssertEqual(engine.added.map(\.id), ["comify-hq"])
        XCTAssertEqual(engine.added.first?.assumedInside, true, "remembered state kept")
        XCTAssertEqual(nearbyRequests.count, 1, "no fetch in the background")
    }

    func testUnchangedListDoesNotTouchTheEngine() {
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        let updates = engine.updates
        run { manager.apply(NearbyZones.parse(self.nearbyReply!)!) }
        XCTAssertEqual(engine.updates, updates)
    }

    func testDisablingRemovesZonesArmedEarlier() {
        var manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        XCTAssertNotNil(defaults.data(forKey: Constants.DefaultsKey.geofenceState))

        manager = makeManager()
        run { manager.start(enabled: false, inForeground: true) }
        XCTAssertTrue(engine.removed.contains("comify-hq"))
        XCTAssertTrue(engine.watched.isEmpty)
        XCTAssertNil(defaults.data(forKey: Constants.DefaultsKey.geofenceState))
        XCTAssertEqual(statusBox.current.status, .disabled)
        XCTAssertEqual(nearbyRequests.count, 1)
    }

    func testOptOutStopsEverything() {
        let manager = makeManager()
        run { manager.start(enabled: true, inForeground: true) }
        run { manager.optOutDidChange(true) }
        XCTAssertTrue(engine.watched.isEmpty)
        run { self.engine.emit("comify-hq", .inside, at: 10) }
        XCTAssertTrue(recorded.isEmpty)
        XCTAssertEqual(statusBox.current.status, .disabled)
    }

    func testOldIOSReportsUnsupported() {
        let manager = GeofenceManager(
            host: .init(queue: queue, defaults: defaults, fetchNearby: { _, _, done in done(nil) }, record: { _, _, _ in }),
            location: location, engine: nil, statusBox: statusBox)
        run { manager.start(enabled: true, inForeground: true) }
        XCTAssertEqual(statusBox.current.status, .unsupportedOS)
        XCTAssertEqual(location.positionRequests, 0)
    }
}

// MARK: Sending now (POST /v1/track)

final class SendNowTests: ComifyTestCase {
    private var trackRequests: [[String: Any]] {
        MockURLProtocol.requests
            .filter { $0.request.url?.path.hasSuffix(Constants.trackPath) == true }
            .compactMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] }
    }

    private func start(_ core: ComifyCore) {
        core.initialize(makeConfig())
        drain(core)
        waitUntil("idle") { !core.dispatcher.hasRequestInFlight }
        MockURLProtocol.reset()
    }

    private func sendNow(_ core: ComifyCore, at seconds: TimeInterval = 1_798_530_218) {
        let date = Date(timeIntervalSince1970: seconds)
        let stamp = EventStamp(eventId: UUIDv7.make(now: date), timestamp: date.epochMillis, uptimeMs: 0)
        core.queue.async {
            core.recordAndSendNow(.geofence, EventName.geofenceEntered,
                                  ["zone_id": "comify-hq", "zone_name": "Bandra store"], stamp)
        }
    }

    func testSendsOneEventToTrackWithRootFieldsAndDeletesIt() throws {
        preIssueAnonymousId()
        keychain.value = "dd8c0ace-43ad-4e4e-88fa-fa3aa73a79bc"
        let core = makeCore()
        start(core)
        core.login(userId: "cust_1", traits: nil, preferences: nil)
        drain(core)
        core.flush()
        waitUntil("login sent") { MockURLProtocol.sentEvents.count == 1 }
        MockURLProtocol.reset()

        sendNow(core)
        waitUntil("track sent") { trackRequests.count == 1 }
        let body = try XCTUnwrap(trackRequests.first)
        XCTAssertEqual(body["type"] as? String, "track")
        XCTAssertEqual(body["event"] as? String, "geofence_entered")
        XCTAssertEqual(body["userId"] as? String, "cust_1")
        XCTAssertEqual(body["anonymousId"] as? String, MockURLProtocol.testAnonymousId)
        XCTAssertEqual(body["deviceId"] as? String, "dd8c0ace-43ad-4e4e-88fa-fa3aa73a79bc")
        XCTAssertEqual(body["timestamp"] as? Int, 1_798_530_218)
        XCTAssertNotNil(body["messageId"] as? String)
        XCTAssertNotNil(body["sentAt"] as? Int)
        XCTAssertNotNil(body["context"] as? [String: Any])
        XCTAssertNil(body["batch"])
        let properties = try XCTUnwrap(body["properties"] as? [String: Any])
        XCTAssertEqual(properties["zone_id"] as? String, "comify-hq")
        XCTAssertEqual(properties["zone_name"] as? String, "Bandra store")
        waitUntil("row deleted") { rowCount(core) == 0 }
        XCTAssertTrue(MockURLProtocol.sentEvents.isEmpty, "not sent twice through /v1/batch")
    }

    func testServerTroubleFallsBackToTheBatchQueue() {
        preIssueAnonymousId()
        let core = makeCore()
        start(core)
        MockURLProtocol.handler = { request, _ in
            request.url?.path.hasSuffix(Constants.trackPath) == true ? .status(503) : .ok()
        }
        sendNow(core)
        waitUntil("sent through the batch instead") {
            MockURLProtocol.sentEvents.contains { $0["event"] as? String == "geofence_entered" }
        }
        XCTAssertEqual(trackRequests.count, 1)
        waitUntil("row deleted") { rowCount(core) == 0 }
    }

    func testRefusedEventIsDroppedNotRetried() {
        preIssueAnonymousId()
        let core = makeCore()
        start(core)
        MockURLProtocol.handler = { _, _ in
            .status(400, #"{"success":false,"code":"invalid_event","details":[{"index":0,"message":"bad"}]}"#)
        }
        sendNow(core)
        waitUntil("track tried") { trackRequests.count == 1 }
        waitUntil("row dropped") { rowCount(core) == 0 }
        XCTAssertTrue(MockURLProtocol.sentEvents.isEmpty)
        XCTAssertEqual(meta(core, Constants.Meta.droppedEvents), "1")
    }

    func testWaitsInTheQueueUntilTheAnonymousIdArrives() {
        // Signed out and no anonymous ID yet: the event can't be sent alone, the queue sends it later.
        MockURLProtocol.anonymousIdHandler = { _, _ in .status(503) }
        let core = makeCore()
        core.initialize(makeConfig())
        drain(core)
        sendNow(core)
        drain(core)
        XCTAssertTrue(trackRequests.isEmpty)
        XCTAssertEqual(rowCount(core), 1)
    }
}

// MARK: Region monitoring engine

final class RegionMonitorEngineTests: XCTestCase {
    func testCrossingBeforeListenerIsKeptAndOtherRegionsAreIgnored() {
        let engine = RegionMonitorEngine()
        let manager = CLLocationManager()
        let center = CLLocationCoordinate2D(latitude: 28.55, longitude: 77.12)
        // A relaunch delivers the crossing as soon as the manager exists, before the SDK listens.
        engine.locationManager(manager, didExitRegion: CLCircularRegion(center: center, radius: 200, identifier: "comify.comify-hq"))
        // The host app's own region is never reported.
        engine.locationManager(manager, didEnterRegion: CLCircularRegion(center: center, radius: 200, identifier: "store-42"))

        var received: [RegionEvent] = []
        let opened = expectation(description: "opened")
        engine.open(onEvent: { received.append($0) }, completion: { _ in opened.fulfill() })
        wait(for: [opened], timeout: 2)
        XCTAssertEqual(received.map(\.zoneId), ["comify-hq"])
        XCTAssertEqual(received.first?.state, .outside)

        engine.locationManager(manager, didDetermineState: .inside, for: CLCircularRegion(center: center, radius: 200, identifier: "comify.comify-hq"))
        engine.locationManager(manager, didDetermineState: .unknown, for: CLCircularRegion(center: center, radius: 200, identifier: "comify.comify-hq"))
        XCTAssertEqual(received.map(\.state), [.outside, .inside], "unknown states are not readings")
    }
}
