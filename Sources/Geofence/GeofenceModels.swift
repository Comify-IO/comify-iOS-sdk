import Foundation

/// A Comify zone the SDK is watching: a circle defined in the Comify dashboard.
public struct ComifyGeofenceZone: Equatable, Codable, Sendable {
    public let id: String
    public let name: String?
    public let latitude: Double
    public let longitude: Double
    /// Metres.
    public let radius: Double

    /// Same circle (a renamed zone keeps its inside/outside state).
    func hasSameGeometry(as other: ComifyGeofenceZone) -> Bool {
        latitude == other.latitude && longitude == other.longitude && radius == other.radius
    }
}

/// What geofencing is doing right now (`Comify.geofence.status`).
public enum ComifyGeofenceStatus: Equatable, Sendable {
    /// `ComifyConfig.geofencingEnabled` is false, or the user opted out.
    case disabled
    /// This device can't watch zones (no region monitoring hardware).
    case unsupportedOS
    /// The app has no location permission (or it was denied).
    case noPermission
    /// The user allowed only approximate location: iOS does not monitor zones then.
    case approximateOnly
    /// "While Using the App": crossings are detected only while the app is open.
    case foregroundOnly(zones: Int)
    /// "Always": crossings are detected even when the app is closed.
    case active(zones: Int)
}

/// Where the user is relative to one zone, as iOS last reported it (`Comify.geofence.presence`).
public enum ComifyGeofencePresence: Equatable, Sendable {
    /// No reading from iOS yet for this zone (just armed, or permission missing).
    case unknown
    /// Inside the zone. `since` is when the entry was seen; nil when the user was already inside
    /// when the zone was armed (no `geofence_entered` was sent for that).
    case inside(since: Date?)
    case outside
}

/// Location permission as geofencing needs it.
enum GeofencePermission: Equatable {
    case none, approximate, whenInUse, always

    var canMonitor: Bool { self == .whenInUse || self == .always }
}

/// `POST /v1/geofences/nearby` response: `{"version", "zones": [{"id", "name", "latitude",
/// "longitude", "radius", "distance"}]}`.
struct NearbyZones: Equatable {
    let version: String?
    /// Valid zones, nearest first, at most `maxArmedZones`.
    let zones: [ComifyGeofenceZone]

    static func parse(_ data: Data) -> NearbyZones? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = object["zones"] as? [[String: Any]] else { return nil }
        let ranked: [(zone: ComifyGeofenceZone, distance: Double)] = list.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty,
                  let latitude = (entry["latitude"] as? NSNumber)?.doubleValue, (-90...90).contains(latitude),
                  let longitude = (entry["longitude"] as? NSNumber)?.doubleValue, (-180...180).contains(longitude),
                  let radius = (entry["radius"] as? NSNumber)?.doubleValue, radius.isFinite, radius > 0 else { return nil }
            let name = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let distance = (entry["distance"] as? NSNumber)?.doubleValue ?? .greatestFiniteMagnitude
            return (ComifyGeofenceZone(id: id, name: name, latitude: latitude, longitude: longitude, radius: radius),
                    distance.isFinite ? distance : .greatestFiniteMagnitude)
        }
        // Nearest first; a duplicate id keeps its nearest entry.
        var seen = Set<String>()
        let zones = ranked
            .enumerated()
            .sorted { ($0.element.distance, $0.offset) < ($1.element.distance, $1.offset) }
            .map(\.element.zone)
            .filter { seen.insert($0.id).inserted }
        return NearbyZones(version: object["version"] as? String,
                           zones: Array(zones.prefix(Constants.Geofence.maxArmedZones)))
    }
}

/// What the SDK remembers between launches: the armed zones and whether the user was last seen
/// inside each. `inside == nil` means not known yet: the first reading after arming is recorded
/// without an event, so a user who is already inside is never reported as entering.
struct GeofenceMemory: Codable, Equatable {
    struct ZoneState: Codable, Equatable {
        var inside: Bool?
        /// When the user entered (Unix seconds), for `dwell_seconds`; nil when the entry was not seen.
        var enteredAt: Double?
    }

    var version: String?
    var zones: [ComifyGeofenceZone] = []
    var states: [String: ZoneState] = [:]

    static func load(from defaults: UserDefaults) -> GeofenceMemory {
        guard let data = defaults.data(forKey: Constants.DefaultsKey.geofenceState),
              let memory = try? JSONDecoder().decode(GeofenceMemory.self, from: data) else { return GeofenceMemory() }
        return memory
    }

    func save(to defaults: UserDefaults) {
        if zones.isEmpty && version == nil {
            defaults.removeObject(forKey: Constants.DefaultsKey.geofenceState)
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Constants.DefaultsKey.geofenceState)
        }
    }
}
