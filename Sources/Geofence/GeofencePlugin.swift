import Foundation
import UIKit

/// Started by Core at `initialize` when this pod is installed (found by its Objective-C name).
@available(iOSApplicationExtension, unavailable)
@objc(ComifyGeofencePlugin)
final class GeofencePlugin: NSObject, ComifyPlugin {
    /// Read by `Comify.geofence`; written by the manager.
    static let statusBox = StatusBox()

    private let manager: GeofenceManager
    private let location: SystemLocationSource
    /// Written in `prepare` (main thread), read in `start` (queued after it).
    private var launchedInForeground = true
    private let engine: RegionMonitorEngine?
    private let defaults: UserDefaults

    private init(manager: GeofenceManager, location: SystemLocationSource, engine: RegionMonitorEngine?, defaults: UserDefaults) {
        self.manager = manager
        self.location = location
        self.engine = engine
        self.defaults = defaults
    }

    static func make(core: ComifyCore) -> ComifyPlugin {
        let engine = RegionMonitorEngine.isAvailable ? RegionMonitorEngine() : nil
        let host = GeofenceManager.Host(
            queue: core.queue,
            defaults: core.environment.defaults,
            fetchNearby: { [weak core] latitude, longitude, completion in
                guard let core, let config = core.config else { return completion(nil) }
                core.network.nearbyGeofences(latitude: latitude, longitude: longitude, baseURL: config.baseURL,
                                             writeKey: config.writeKey, completion: completion)
            },
            record: { [weak core] name, properties, date in
                guard let core else { return }
                let stamp = EventStamp(eventId: UUIDv7.make(now: date), timestamp: date.epochMillis,
                                       uptimeMs: core.clock.uptimeMillis)
                core.recordAndSendNow(.geofence, name, properties, stamp)
                var info: [String: Any] = [Comify.GeofenceEventKey.event: name, Comify.GeofenceEventKey.date: date]
                info[Comify.GeofenceEventKey.zoneId] = properties[Constants.Geofence.zoneId]
                info[Comify.GeofenceEventKey.zoneName] = properties[Constants.Geofence.zoneName]
                info[Comify.GeofenceEventKey.dwellSeconds] = properties[Constants.Geofence.dwellSeconds]
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Comify.geofenceEventNotification, object: nil, userInfo: info)
                }
            }
        )
        let location = SystemLocationSource()
        let manager = GeofenceManager(host: host, location: location, engine: engine, statusBox: statusBox)
        return GeofencePlugin(manager: manager, location: location, engine: engine, defaults: core.environment.defaults)
    }

    /// Main thread, inside `Comify.initialize`. When iOS relaunches a closed app for a crossing,
    /// the location manager and the Always service session must exist right away.
    func prepare(config: ResolvedConfig) {
        launchedInForeground = UIApplication.shared.applicationState != .background
        if !launchedInForeground {
            Logger.info(.geofence, "App launched in the background (zone crossing or other system wake)"
                        + (UIApplication.shared.isProtectedDataAvailable ? "" : ", device locked"))
        }
        // Region monitoring hands the crossing that relaunched the app to the manager's delegate:
        // create it now, also when geofencing is off (old zones are then removed in `start`).
        engine?.prepare()
        if config.geofencingEnabled {
            location.prepare()
        }
        if UIApplication.shared.isProtectedDataAvailable {
            LegacyMonitorCleanup.runOnce(defaults: defaults)
        }
    }

    func start(config: ResolvedConfig) {
        // A relaunch for a crossing starts in the background: zones are fetched later, at the
        // first foreground, not now.
        manager.start(enabled: config.geofencingEnabled, inForeground: launchedInForeground)
    }

    func appWillEnterForeground() {
        manager.appWillEnterForeground()
    }

    func optOutDidChange(_ optedOut: Bool) {
        manager.optOutDidChange(optedOut)
    }
}

/// Geofencing (`ComifySDK/Geofence`): enter/exit events for the Comify zones near the user.
/// Turn it on with `ComifyConfig.geofencingEnabled`; your app asks for location permission.
@available(iOSApplicationExtension, unavailable)
public final class ComifyGeofencing {
    init() {}

    /// What geofencing is doing now. Safe from any thread; never waits for the SDK.
    public var status: ComifyGeofenceStatus { GeofencePlugin.statusBox.current.status }

    /// The zones being watched (nearest first), for debug screens.
    public var zones: [ComifyGeofenceZone] { GeofencePlugin.statusBox.current.zones }

    /// For each watched zone (by `id`), whether the user is inside, outside or not known yet, as
    /// iOS last reported it. Safe from any thread.
    public var presence: [String: ComifyGeofencePresence] { GeofencePlugin.statusBox.current.presence }
}

@available(iOSApplicationExtension, unavailable)
extension Comify {
    /// Geofencing status and zones. Present only when the `ComifySDK/Geofence` pod is installed.
    public static let geofence = ComifyGeofencing()

    /// Posted on the main thread each time the SDK records `geofence_entered` or `geofence_exited`
    /// (also during a background relaunch), before it is sent. For debug and test UIs; `userInfo`
    /// keys are in `GeofenceEventKey`. Observe it before `Comify.initialize` to catch every event.
    public static let geofenceEventNotification = Notification.Name("ComifyGeofenceEvent")

    /// Debug only: posted on the main thread for every raw reading iOS gives the SDK, live or
    /// caught up from iOS's saved state, before the SDK decides whether it is an entry or exit.
    /// `userInfo`: `zone_id`, `zone_name`, `state` (inside/outside/unknown), `date`, `source`
    /// (live/saved), `remembered` (what the SDK knew before), `notes` (iOS's reasons, if any).
    public static let geofenceReadingNotification = Notification.Name(Constants.Geofence.readingNotification)

    public enum GeofenceEventKey {
        /// `String`: `geofence_entered` or `geofence_exited`.
        public static let event = "event"
        /// `String`: the zone's id.
        public static let zoneId = "zone_id"
        /// `String`, when the zone has a name.
        public static let zoneName = "zone_name"
        /// `Int`, on an exit whose entry was seen.
        public static let dwellSeconds = "dwell_seconds"
        /// `Date`: when iOS saw the crossing.
        public static let date = "date"
    }
}
