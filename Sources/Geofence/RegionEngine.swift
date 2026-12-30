import CoreLocation
import Foundation

/// One reading from iOS for a zone.
struct RegionEvent: Equatable {
    enum State: Equatable { case inside, outside, unknown }
    let zoneId: String
    let state: State
    /// When iOS saw the change (for region monitoring: when the SDK received it).
    let date: Date
    /// Extra detail for the log only (e.g. which callback delivered it).
    var notes: [String] = []
}

/// The system geofencing behind the manager. Every call is made on the core queue; completions
/// and events may arrive on any thread (the manager hops back to the core queue).
protocol RegionEngine: AnyObject {
    /// Starts receiving events (at every launch, so a crossing that relaunched the app is
    /// delivered). `completion` gets the zone ids iOS is already watching for the SDK.
    func open(onEvent: @escaping (RegionEvent) -> Void, completion: @escaping ([String]) -> Void)
    /// Stops watching `remove`, then watches `add`. `assumedInside` is the state remembered for a
    /// zone (nil: unknown, so iOS reports its first reading).
    func update(remove: [String], add: [(zone: ComifyGeofenceZone, assumedInside: Bool?)], completion: @escaping () -> Void)
    /// iOS's current view of every watched zone. Readings may be returned here or delivered
    /// through `onEvent`; either way the manager applies only real changes.
    func lastReadings(_ completion: @escaping ([RegionEvent]) -> Void)
}

/// Apple's region monitoring (`CLLocationManager` + `CLCircularRegion`, iOS 15+). iOS stores the
/// regions itself, outside the app's data, so a crossing launches a closed app in the background
/// and is delivered even while the phone is locked. Near-zero battery: iOS watches cell and Wi-Fi
/// changes, never continuous GPS.
///
/// The region list is shared by every `CLLocationManager` in the app, so the SDK's regions carry
/// the `comify.` prefix and the SDK never touches any other region. All CoreLocation work runs on
/// the main thread (the manager delivers its callbacks on the thread that created it).
final class RegionMonitorEngine: NSObject, RegionEngine, CLLocationManagerDelegate {
    static let prefix = "comify."

    private var manager: CLLocationManager?
    private var onEvent: ((RegionEvent) -> Void)?
    /// Events that arrived before `open` attached the listener (a relaunch delivers the crossing
    /// as soon as the manager exists).
    private var early: [RegionEvent] = []

    static var isAvailable: Bool { CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) }

    /// Main thread, inside `Comify.initialize`: the manager and its delegate must exist before iOS
    /// hands over the crossing that relaunched the app.
    func prepare() {
        onMain { _ = self.locationManager() }
    }

    func open(onEvent: @escaping (RegionEvent) -> Void, completion: @escaping ([String]) -> Void) {
        onMain { [self] in
            let manager = locationManager()
            self.onEvent = onEvent
            let pending = early
            early.removeAll()
            pending.forEach(onEvent)
            completion(Self.ownIds(manager.monitoredRegions))
        }
    }

    func update(remove: [String], add: [(zone: ComifyGeofenceZone, assumedInside: Bool?)], completion: @escaping () -> Void) {
        onMain { [self] in
            let manager = locationManager()
            let removing = Set(remove.map { Self.prefix + $0 })
            for region in manager.monitoredRegions where removing.contains(region.identifier) {
                manager.stopMonitoring(for: region)
            }
            let maxRadius = manager.maximumRegionMonitoringDistance
            for (zone, _) in add {
                let center = CLLocationCoordinate2D(latitude: zone.latitude, longitude: zone.longitude)
                // A radius iOS can't monitor fails the region: clamp to the device maximum.
                let radius = maxRadius > 0 ? min(zone.radius, maxRadius) : zone.radius
                let region = CLCircularRegion(center: center, radius: radius, identifier: Self.prefix + zone.id)
                region.notifyOnEntry = true
                region.notifyOnExit = true
                manager.startMonitoring(for: region)
                // The first reading (already inside or not) comes back through didDetermineState.
                manager.requestState(for: region)
            }
            completion()
        }
    }

    func lastReadings(_ completion: @escaping ([RegionEvent]) -> Void) {
        // Region monitoring keeps no last event: ask iOS for each zone's current state. The
        // answers arrive through didDetermineState and are applied like any reading.
        onMain { [self] in
            let manager = locationManager()
            for region in manager.monitoredRegions where region.identifier.hasPrefix(Self.prefix) {
                manager.requestState(for: region)
            }
            completion([])
        }
    }

    // MARK: CLLocationManagerDelegate (main thread)

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        deliver(region, .inside, note: "entered")
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        deliver(region, .outside, note: "exited")
    }

    func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        switch state {
        case .inside: deliver(region, .inside, note: "state")
        case .outside: deliver(region, .outside, note: "state")
        default: break
        }
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        guard region == nil || region?.identifier.hasPrefix(Self.prefix) == true else { return }
        Logger.warn(.geofence, "Zone \(region.map { Self.zoneId($0.identifier) } ?? "?") can't be watched: \(error.localizedDescription)")
    }

    // MARK: Helpers

    private func deliver(_ region: CLRegion, _ state: RegionEvent.State, note: String) {
        guard region.identifier.hasPrefix(Self.prefix) else { return } // not ours: the app's own region
        let event = RegionEvent(zoneId: Self.zoneId(region.identifier), state: state, date: Date(), notes: [note])
        if let onEvent { onEvent(event) } else { early.append(event) }
    }

    private func locationManager() -> CLLocationManager {
        if let manager { return manager }
        let manager = CLLocationManager()
        manager.delegate = self
        self.manager = manager
        return manager
    }

    private static func zoneId(_ identifier: String) -> String {
        String(identifier.dropFirst(prefix.count))
    }

    private static func ownIds(_ regions: Set<CLRegion>) -> [String] {
        regions.map(\.identifier).filter { $0.hasPrefix(prefix) }.map(zoneId)
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

/// Zones armed by the earlier `CLMonitor` engine (test builds only) keep waking the app until
/// removed: clear them once, when the device is unlocked (the monitor can't open while locked).
enum LegacyMonitorCleanup {
    static func runOnce(defaults: UserDefaults) {
        guard #available(iOS 17.0, *), !defaults.bool(forKey: Constants.DefaultsKey.geofenceMonitorCleared) else { return }
        Task {
            let monitor = await CLMonitor(Constants.Geofence.legacyMonitorName)
            let ids = await monitor.identifiers
            for id in ids { await monitor.remove(id) }
            defaults.set(true, forKey: Constants.DefaultsKey.geofenceMonitorCleared)
            if !ids.isEmpty { Logger.info(.geofence, "Removed \(ids.count) zone(s) left by the previous engine") }
        }
    }
}
