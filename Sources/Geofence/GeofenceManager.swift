import CoreLocation
import Foundation

/// Geofencing logic. All state lives on the core queue.
///
/// - Zones are fetched once per app process, the first time the app is in the foreground with
///   location permission (a background relaunch for a crossing only reports the crossing).
/// - Up to `maxArmedZones` nearest zones are armed; the rest of the 20 iOS slots stay free for the app.
/// - The first reading for a zone is remembered silently: only real crossings become events.
final class GeofenceManager {
    /// What the manager needs from the SDK, as closures so tests can run it without Core.
    struct Host {
        let queue: DispatchQueue
        let defaults: UserDefaults
        /// `POST /v1/geofences/nearby`; the 200 body or nil.
        let fetchNearby: (_ latitude: Double, _ longitude: Double, _ completion: @escaping (Data?) -> Void) -> Void
        /// Records and sends an event now (on the queue). `date` is when iOS saw the crossing.
        let record: (_ name: String, _ properties: [String: Any], _ date: Date) -> Void
    }

    private let host: Host
    private let location: LocationSource
    /// nil when the device can't monitor regions.
    private let engine: RegionEngine?
    private let statusBox: StatusBox

    private var enabled = false
    private var permission: GeofencePermission = .none
    private var memory = GeofenceMemory()
    private var isForeground = false
    private var engineOpen = false
    private var fetching = false
    private var fetchedThisProcess = false

    init(host: Host, location: LocationSource, engine: RegionEngine?, statusBox: StatusBox) {
        self.host = host
        self.location = location
        self.engine = engine
        self.statusBox = statusBox
    }

    private func onQueue() { dispatchPrecondition(condition: .onQueue(host.queue)) }

    // MARK: Lifecycle (core queue)

    func start(enabled: Bool, inForeground: Bool) {
        onQueue()
        self.enabled = enabled
        isForeground = inForeground
        memory = GeofenceMemory.load(from: host.defaults)
        guard let engine else {
            if !memory.zones.isEmpty { clearMemory() }
            return publishStatus()
        }
        guard enabled else {
            // Turned off since the last launch: stop iOS from waking the app for old zones.
            if !memory.zones.isEmpty {
                Logger.info(.geofence, "Geofencing is off: removing \(memory.zones.count) zone(s)")
                stopMonitoring(engine)
            }
            return publishStatus()
        }
        openEngine(engine)
        location.observePermission { [weak self] permission in
            self?.host.queue.async { self?.permissionChanged(permission) }
        }
        publishStatus()
    }

    func appWillEnterForeground() {
        onQueue()
        isForeground = true
        if engineOpen { catchUp() }
        fetchIfNeeded()
    }

    func optOutDidChange(_ optedOut: Bool) {
        onQueue()
        if optedOut {
            enabled = false
            fetchedThisProcess = true // nothing more in this process
            if let engine { stopMonitoring(engine) }
            publishStatus()
        }
        // Opting back in takes effect at the next launch, like a new install.
    }

    func permissionChanged(_ permission: GeofencePermission) {
        onQueue()
        guard enabled else { return }
        if permission != self.permission {
            Logger.info(.geofence, "Location permission: \(permission)")
        }
        self.permission = permission
        publishStatus()
        fetchIfNeeded()
    }

    // MARK: Zones

    private func openEngine(_ engine: RegionEngine) {
        engine.open(onEvent: { [weak self] event in
            self?.host.queue.async { self?.handle(event) }
        }, completion: { [weak self] watched in
            self?.host.queue.async { self?.engineOpened(watching: watched) }
        })
    }

    /// Zones iOS watches but the SDK no longer knows (its memory was erased) are removed; zones
    /// the SDK knows but iOS doesn't watch (a new engine, or iOS dropped them) are armed again,
    /// keeping their remembered state.
    private func engineOpened(watching watched: [String]) {
        guard let engine else { return }
        engineOpen = true
        let known = Set(memory.zones.map(\.id))
        let watching = Set(watched)
        let stale = watched.filter { !known.contains($0) }
        let missing = memory.zones.filter { !watching.contains($0.id) }
        if !stale.isEmpty || !missing.isEmpty {
            if !stale.isEmpty { Logger.info(.geofence, "Removing \(stale.count) zone(s) no longer in use") }
            if !missing.isEmpty { Logger.info(.geofence, "Watching \(missing.count) saved zone(s) again") }
            engine.update(remove: stale,
                          add: missing.map { ($0, memory.states[$0.id]?.inside) },
                          completion: {})
        }
        catchUp()
        fetchIfNeeded()
    }

    /// Applies iOS's latest saved reading for each zone when it differs from what the SDK remembers.
    /// A crossing iOS processed before the SDK was listening (a closed app relaunched by iOS, a
    /// listener attached late) is still reported, with the time iOS saw it. Readings that match
    /// the memory change nothing, so this is safe to run at every launch and foreground.
    private func catchUp() {
        engine?.lastReadings { [weak self] readings in
            self?.host.queue.async {
                guard let self, self.enabled else { return }
                for reading in readings {
                    if let zone = self.memory.zones.first(where: { $0.id == reading.zoneId }) {
                        self.announce(reading, zone: zone, source: "saved")
                    }
                    let remembered = self.memory.states[reading.zoneId]?.inside
                    let now = reading.state == .inside
                    guard remembered != now else { continue }
                    Logger.info(.geofence, "Catching up on zone \(reading.zoneId) from iOS's saved reading")
                    self.handle(reading)
                }
            }
        }
    }

    private func fetchIfNeeded() {
        guard enabled, engine != nil, engineOpen, isForeground, permission.canMonitor,
              !fetching, !fetchedThisProcess else { return }
        fetching = true
        location.currentPosition { [weak self] coordinate in
            self?.host.queue.async { self?.positionArrived(coordinate) }
        }
    }

    private func positionArrived(_ coordinate: CLLocationCoordinate2D?) {
        guard enabled, let coordinate else {
            fetching = false // try again at the next foreground
            return
        }
        host.fetchNearby(coordinate.latitude, coordinate.longitude) { [weak self] data in
            self?.host.queue.async { self?.nearbyArrived(data) }
        }
    }

    private func nearbyArrived(_ data: Data?) {
        fetching = false
        guard enabled else { return }
        guard let data, let nearby = NearbyZones.parse(data) else {
            Logger.warn(.geofence, "Nearby zones unavailable; keeping \(memory.zones.count) armed zone(s)")
            return
        }
        fetchedThisProcess = true
        apply(nearby)
    }

    /// Arms the new list: unchanged zones keep their state (no re-add), removed zones stop,
    /// new or moved zones start unknown.
    func apply(_ nearby: NearbyZones) {
        onQueue()
        guard let engine else { return }
        if nearby.version != nil && nearby.version == memory.version && nearby.zones == memory.zones {
            Logger.debug(.geofence, "Zones unchanged (\(memory.zones.count))")
            return
        }
        let old = Dictionary(memory.zones.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let new = Set(nearby.zones.map(\.id))
        var remove = memory.zones.map(\.id).filter { !new.contains($0) }
        var add: [(zone: ComifyGeofenceZone, assumedInside: Bool?)] = []
        var states: [String: GeofenceMemory.ZoneState] = [:]
        for zone in nearby.zones {
            if let previous = old[zone.id], previous.hasSameGeometry(as: zone) {
                states[zone.id] = memory.states[zone.id] ?? GeofenceMemory.ZoneState()
            } else {
                if old[zone.id] != nil { remove.append(zone.id) } // moved or resized: start over
                add.append((zone, nil))
                states[zone.id] = GeofenceMemory.ZoneState()
            }
        }
        memory = GeofenceMemory(version: nearby.version, zones: nearby.zones, states: states)
        memory.save(to: host.defaults)
        Logger.info(.geofence, "Watching \(nearby.zones.count) zone(s): \(add.count) new, \(remove.count) removed")
        engine.update(remove: remove, add: add, completion: {})
        publishStatus()
    }

    // MARK: Crossings

    /// Only a change from a known state is an event. The first reading after arming (state not
    /// known yet) is stored silently, so being inside at launch never counts as entering.
    func handle(_ event: RegionEvent) {
        onQueue()
        guard enabled, let zone = memory.zones.first(where: { $0.id == event.zoneId }) else { return }
        announce(event, zone: zone, source: "live")
        Logger.info(.geofence, "iOS reports zone \(zone.id): \(event.state) at \(Int(event.date.timeIntervalSince1970))"
                    + (event.notes.isEmpty ? "" : " [\(event.notes.joined(separator: ", "))]"))
        var state = memory.states[zone.id] ?? GeofenceMemory.ZoneState()
        let time = event.date.timeIntervalSince1970
        switch event.state {
        case .unknown:
            return
        case .inside:
            guard state.inside != true else { return }
            let wasOutside = state.inside == false
            state.inside = true
            state.enteredAt = wasOutside ? time : nil
            if wasOutside {
                host.record(EventName.geofenceEntered, properties(zone), event.date)
            }
        case .outside:
            guard state.inside != false else { return }
            let wasInside = state.inside == true
            var properties = properties(zone)
            if wasInside, let enteredAt = state.enteredAt, time >= enteredAt {
                properties[Constants.Geofence.dwellSeconds] = Int(time - enteredAt)
            }
            state.inside = false
            state.enteredAt = nil
            if wasInside {
                host.record(EventName.geofenceExited, properties, event.date)
            }
        }
        memory.states[zone.id] = state
        memory.save(to: host.defaults)
        publishStatus()
    }

    /// Posts every raw reading (before the SDK decides whether it is an event) for debug screens.
    private func announce(_ event: RegionEvent, zone: ComifyGeofenceZone, source: String) {
        var info: [String: Any] = [
            "zone_id": zone.id,
            "state": "\(event.state)",
            "date": event.date,
            "source": source,
            "remembered": memory.states[zone.id]?.inside.map { $0 ? "inside" : "outside" } ?? "unknown",
            "notes": event.notes,
        ]
        info["zone_name"] = zone.name
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Notification.Name(Constants.Geofence.readingNotification),
                                            object: nil, userInfo: info)
        }
    }

    private func properties(_ zone: ComifyGeofenceZone) -> [String: Any] {
        var properties: [String: Any] = [Constants.Geofence.zoneId: zone.id]
        if let name = zone.name { properties[Constants.Geofence.zoneName] = name }
        return properties
    }

    // MARK: Helpers

    private func stopMonitoring(_ engine: RegionEngine) {
        let ids = memory.zones.map(\.id)
        engine.open(onEvent: { _ in }, completion: { watched in
            engine.update(remove: Array(Set(ids + watched)), add: [], completion: {})
        })
        clearMemory()
    }

    private func clearMemory() {
        memory = GeofenceMemory()
        memory.save(to: host.defaults)
    }

    private func publishStatus() {
        let status: ComifyGeofenceStatus
        if !enabled {
            status = .disabled
        } else if engine == nil {
            status = .unsupportedOS
        } else {
            switch permission {
            case .none: status = .noPermission
            case .approximate: status = .approximateOnly
            case .whenInUse: status = .foregroundOnly(zones: memory.zones.count)
            case .always: status = .active(zones: memory.zones.count)
            }
        }
        var presence: [String: ComifyGeofencePresence] = [:]
        if enabled {
            for zone in memory.zones {
                switch memory.states[zone.id]?.inside {
                case true?: presence[zone.id] = .inside(since: memory.states[zone.id]?.enteredAt.map(Date.init(timeIntervalSince1970:)))
                case false?: presence[zone.id] = .outside
                case nil: presence[zone.id] = .unknown
                }
            }
        }
        statusBox.set(status, zones: enabled ? memory.zones : [], presence: presence)
    }
}

/// Status and zones for the public getters: lock-protected, never waits for the core queue.
final class StatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var status: ComifyGeofenceStatus = .disabled
    private var zones: [ComifyGeofenceZone] = []
    private var presence: [String: ComifyGeofencePresence] = [:]

    func set(_ status: ComifyGeofenceStatus, zones: [ComifyGeofenceZone], presence: [String: ComifyGeofencePresence] = [:]) {
        lock.lock()
        self.status = status
        self.zones = zones
        self.presence = presence
        lock.unlock()
    }

    var current: (status: ComifyGeofenceStatus, zones: [ComifyGeofenceZone], presence: [String: ComifyGeofencePresence]) {
        lock.lock()
        defer { lock.unlock() }
        return (status, zones, presence)
    }
}
