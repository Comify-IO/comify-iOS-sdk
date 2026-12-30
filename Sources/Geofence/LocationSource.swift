import CoreLocation
import Foundation

/// Permission and one position, for the nearby-zones request. Never asks for permission.
protocol LocationSource: AnyObject {
    /// Called with the permission now, and again each time the user changes it.
    func observePermission(_ handler: @escaping (GeofencePermission) -> Void)
    /// One position: a recent cached one if good enough, else a single fresh fix (at most
    /// `locationTimeout` seconds). nil if none.
    func currentPosition(_ completion: @escaping (CLLocationCoordinate2D?) -> Void)
}

/// `CLLocationManager` wrapper. The manager is created and used on the main thread (its delegate
/// callbacks arrive on the thread that created it).
final class SystemLocationSource: NSObject, LocationSource, CLLocationManagerDelegate {
    private var manager: CLLocationManager?
    private var permissionHandler: ((GeofencePermission) -> Void)?
    private var waiting: [(CLLocationCoordinate2D?) -> Void] = []
    private var timeout: DispatchWorkItem?
    /// iOS 18+: a `CLServiceSession` at the Always level, held while the app has Always permission.
    /// Without it iOS only grants the implicit While Using session to `CLMonitor`, and holds zone
    /// events back whenever the app is in the background or closed. Typed `AnyObject` so the
    /// class still loads on iOS 15–17.
    private var serviceSession: AnyObject?
    private var sessionDiagnostics: Task<Void, Never>?

    /// Main thread, at `Comify.initialize`: creates the location manager and, with Always
    /// permission, the service session at once, without waiting for the authorization callback.
    func prepare() {
        _ = locationManager()
    }

    func observePermission(_ handler: @escaping (GeofencePermission) -> Void) {
        onMain { [self] in
            permissionHandler = handler
            // The manager may already exist (`prepare` creates it at launch) and iOS may have sent
            // its first authorization callback before this handler was set: report the current
            // value now. Later changes arrive through `locationManagerDidChangeAuthorization`.
            handler(Self.permission(of: locationManager()))
        }
    }

    func currentPosition(_ completion: @escaping (CLLocationCoordinate2D?) -> Void) {
        onMain { [self] in
            let manager = locationManager()
            if let cached = manager.location,
               -cached.timestamp.timeIntervalSinceNow <= Constants.Geofence.locationMaxAge,
               cached.horizontalAccuracy >= 0, cached.horizontalAccuracy <= Constants.Geofence.locationMaxAccuracy {
                return completion(cached.coordinate)
            }
            waiting.append(completion)
            guard waiting.count == 1 else { return } // a fix is already on its way
            // Zones are 100 m or more: a coarse fix is enough and costs far less battery than GPS.
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            manager.requestLocation()
            let work = DispatchWorkItem { [weak self] in
                Logger.info(.geofence, "No position within \(Int(Constants.Geofence.locationTimeout)) s")
                self?.finish(nil)
            }
            timeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Constants.Geofence.locationTimeout, execute: work)
        }
    }

    private func locationManager() -> CLLocationManager {
        if let manager { return manager }
        let manager = CLLocationManager()
        manager.delegate = self
        self.manager = manager
        // Don't wait for the authorization callback: on a background relaunch the session must
        // exist before iOS hands over the pending zone event.
        updateServiceSession(for: Self.permission(of: manager))
        return manager
    }

    private func finish(_ coordinate: CLLocationCoordinate2D?) {
        timeout?.cancel()
        timeout = nil
        let completions = waiting
        waiting.removeAll()
        completions.forEach { $0(coordinate) }
    }

    static func permission(of manager: CLLocationManager) -> GeofencePermission {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            if manager.accuracyAuthorization == .reducedAccuracy { return .approximate }
            return manager.authorizationStatus == .authorizedAlways ? .always : .whenInUse
        default:
            return .none
        }
    }

    // MARK: CLLocationManagerDelegate (main thread)

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let permission = Self.permission(of: manager)
        updateServiceSession(for: permission)
        permissionHandler?(permission)
    }

    /// Holds an Always service session only when Always is already granted, so it never shows a
    /// prompt. Created at every launch (including a background relaunch for a crossing), because
    /// the system needs it immediately to deliver the pending event.
    private func updateServiceSession(for permission: GeofencePermission) {
        guard #available(iOS 18.0, *) else { return }
        if permission == .always {
            guard serviceSession == nil else { return }
            let session = CLServiceSession(authorization: .always)
            serviceSession = session
            Logger.info(.geofence, "Always permission: zone events enabled in the background")
            sessionDiagnostics = Task {
                do {
                    for try await diagnostic in session.diagnostics {
                        var notes: [String] = []
                        if diagnostic.alwaysAuthorizationDenied { notes.append("alwaysAuthorizationDenied") }
                        if diagnostic.authorizationDenied { notes.append("authorizationDenied") }
                        if diagnostic.authorizationDeniedGlobally { notes.append("locationServicesOff") }
                        if diagnostic.authorizationRestricted { notes.append("authorizationRestricted") }
                        if diagnostic.insufficientlyInUse { notes.append("insufficientlyInUse") }
                        if diagnostic.fullAccuracyDenied { notes.append("fullAccuracyDenied") }
                        if !notes.isEmpty {
                            Logger.warn(.geofence, "Location session limited: \(notes.joined(separator: ", "))")
                        }
                    }
                } catch {}
            }
        } else if let session = serviceSession as? CLServiceSession {
            session.invalidate()
            serviceSession = nil
            sessionDiagnostics?.cancel()
            sessionDiagnostics = nil
            Logger.info(.geofence, "Permission is not Always: zone events only while the app is in use")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard !waiting.isEmpty else { return }
        let usable = locations.last { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= Constants.Geofence.locationMaxAccuracy }
        finish(usable?.coordinate)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard !waiting.isEmpty else { return }
        Logger.info(.geofence, "Position unavailable: \(error.localizedDescription)")
        finish(nil)
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}
