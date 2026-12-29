import Foundation
import UserNotifications
#if DEBUG
import UIKit
#endif

/// Public entry point of the Comify SDK.
///
/// ```swift
/// Comify.initialize(with: ComifyConfig(writeKey: "<write key>"))
/// Comify.track("Product Viewed", properties: ["sku": "A1"])
/// ```
/// Every call is non-blocking and safe from any thread. Data is sent as-is: the SDK
/// never validates; the backend does.
@available(iOSApplicationExtension, unavailable)
public enum Comify {
    private static var core: ComifyCore { .shared }

    /// Call once, early in `application(_:didFinishLaunchingWithOptions:)`.
    public static func initialize(with config: ComifyConfig) {
        core.initialize(config)
    }

    /// Records a custom event. Calls made before `initialize` are stored and sent later.
    public static func track(_ name: String, properties: [String: Any]? = nil) {
        core.record(.custom, name, properties: properties)
    }

    /// Records a screen view. Call it when a screen appears (SwiftUI `onAppear`, UIKit
    /// `viewDidAppear`); nothing is tracked automatically.
    ///
    /// ```swift
    /// Comify.screen("Product Detail", properties: ["sku": "A1"])
    /// ```
    public static func screen(_ name: String, properties: [String: Any]? = nil) {
        core.record(.screen, name, properties: properties)
    }

    /// For accounts that hold profiles for several people: the profile the following events are
    /// for, until it changes, `clearProfile()` is called, the user logs out or another user logs in.
    /// Records an identify carrying the profile's `traits` (e.g. `phone`, `email`), which the
    /// collector uses to match the profile to a person. Needs a logged-in user; otherwise it is
    /// ignored (and logged), so traits are never sent while logged out.
    ///
    /// `preferences`, when given, ride on the same identify (see `setPreferences`).
    ///
    /// ```swift
    /// Comify.setProfile(id: "p_1", role: .primary, traits: ["phone": "+919876543210"])
    /// Comify.setProfile(id: "p_2", role: .secondary(profileUserId: "cust_77"), traits: ["email": "kid@example.com"])
    /// ```
    public static func setProfile(id: String, role: ComifyProfileRole, traits: [String: Any]? = nil, preferences: ComifyPreferences? = nil) {
        core.setProfile(id: id, role: role, traits: traits, preferences: preferences?.jsonObject)
    }

    /// Events are no longer tied to a profile.
    public static func clearProfile() {
        core.clearProfile()
    }

    /// Marks the user as logged in and links this device's anonymous activity to them.
    /// `traits` (attributes of the user, e.g. `name`, `plan`) are sent untouched. Traits are only
    /// ever sent here and with `setProfile`, so always for a logged-in user. `preferences`, when
    /// given, ride on the same identify (see `setPreferences`).
    public static func login(userId: String, traits: [String: Any]? = nil, preferences: ComifyPreferences? = nil) {
        core.login(userId: userId, traits: traits, preferences: preferences?.jsonObject)
    }

    /// Whether the person accepts messages on each channel. Only the settings you set change;
    /// the others stay as they were, and a setting never sent stays unknown (not false). Works
    /// signed out too (e.g. push allowed before sign-up): the choice is kept with the anonymous
    /// visitor and carries over at login. Sent as an identify; the newest change wins by time.
    /// A `ComifyPreferences` with nothing set is ignored (and logged).
    ///
    /// ```swift
    /// Comify.setPreferences(ComifyPreferences(email: true, sms: false))
    /// ```
    public static func setPreferences(_ preferences: ComifyPreferences) {
        core.setPreferences(preferences.jsonObject)
    }

    /// Marks the user as logged out. Queued events are sent with the old identity; later
    /// events carry no `userId` and a new anonymous ID.
    public static func logout() {
        core.logout()
    }

    /// Sends queued events now (subject to backoff and connectivity).
    public static func flush() {
        core.flush()
    }

    /// GDPR/CCPA. `true` stops collection and deletes queued events and every identifier the SDK
    /// stored (device ID, anonymous ID, login, profile, push token); persisted across launches.
    /// After `setOptOut(false)` the SDK starts as a new anonymous device: call `login` again.
    public static func setOptOut(_ optedOut: Bool) {
        core.setOptOut(optedOut)
    }

    /// Current opt-out state (see `setOptOut` and `ComifyConfig.optOutByDefault`).
    public static var isOptedOut: Bool {
        core.publicIsOptedOut
    }

    /// The collector address the SDK sends to. Fixed in the SDK; read-only.
    public static var baseURL: URL { Constants.baseURL }

    /// Stable Comify device id, for support and debugging. nil while the Keychain is locked.
    public static var deviceId: String? {
        core.publicDeviceIdValue
    }

    /// Push notification integration (manual forwarding).
    public static let push = ComifyPush()

    /// Posted on the main thread each time the collector accepts a batch (HTTP 200 with
    /// `"success":true`). For debugging and test UIs; `userInfo` keys are in `BatchDeliveredKey`.
    public static let batchDeliveredNotification = Notification.Name("ComifyBatchDelivered")

    public enum BatchDeliveredKey {
        /// `String`: the batch's request ID (`X-Request-Id`).
        public static let batchId = "batch_id"
        /// `Int`: number of events in the batch.
        public static let eventCount = "event_count"
        /// `Int`: events the collector reported as accepted.
        public static let acceptedCount = "accepted_count"
    }

    /// Logs an integration checklist. DEBUG builds only.
    public static func debugValidateSetup() {
        #if DEBUG
        SetupValidator.run(core: core)
        #endif
    }
}

/// Role of the active profile (`Comify.setProfile`).
public enum ComifyProfileRole: Equatable, Sendable {
    /// The signed-in user acting for themselves.
    case primary
    /// The signed-in user acting for another profile of the account. `profileUserId` is that
    /// profile's own account ID, when known; it must differ from the signed-in user's ID.
    case secondary(profileUserId: String? = nil)

    var collectorValue: String {
        switch self {
        case .primary: return "primary"
        case .secondary: return "secondary"
        }
    }
}

/// Communication preferences for `Comify.setPreferences`, `login` and `setProfile`. Each setting
/// is `true` (subscribed), `false` (unsubscribed) or `nil` (not sent: unchanged on the server).
///
/// ```swift
/// ComifyPreferences(email: true, mobilePush: true)              // subscribe to two channels
/// ComifyPreferences(sms: false)                                  // unsubscribe from one
/// ```
public struct ComifyPreferences: Equatable, Sendable {
    public var email: Bool?
    public var sms: Bool?
    public var whatsapp: Bool?
    public var mobilePush: Bool?
    public var webPush: Bool?
    /// `true` keeps the person out of every control group; `false` allows it.
    public var excludeFromControlGroups: Bool?

    public init(email: Bool? = nil,
                sms: Bool? = nil,
                whatsapp: Bool? = nil,
                mobilePush: Bool? = nil,
                webPush: Bool? = nil,
                excludeFromControlGroups: Bool? = nil) {
        self.email = email
        self.sms = sms
        self.whatsapp = whatsapp
        self.mobilePush = mobilePush
        self.webPush = webPush
        self.excludeFromControlGroups = excludeFromControlGroups
    }

    /// True when no setting is set (the collector refuses an empty `preferences`).
    public var isEmpty: Bool { jsonObject.isEmpty }

    /// The collector's `preferences` object: only the settings that are set, as JSON booleans.
    var jsonObject: [String: Bool] {
        var object: [String: Bool] = [:]
        object["email"] = email
        object["sms"] = sms
        object["whatsapp"] = whatsapp
        object["mobilePush"] = mobilePush
        object["webPush"] = webPush
        object["excludeFromControlGroups"] = excludeFromControlGroups
        return object
    }
}

/// Push forwarding calls. Call these from your AppDelegate / UNUserNotificationCenterDelegate.
@available(iOSApplicationExtension, unavailable)
public final class ComifyPush {
    init() {}

    private var handler: PushHandler { ComifyCore.shared.push }

    /// Forward from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    public func setDeviceToken(_ token: Data) {
        handler.setDeviceToken(token)
    }

    /// Forward from `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    /// Records `push_opened` and returns the link for your app to route, if any: the
    /// notification's link for a tap, the tapped carousel image's link (needs
    /// `ComifyConfig.appGroup`), or the tapped button's own link (nil for a button without one, so
    /// the app stays where it is).
    @discardableResult
    public func handleNotificationResponse(_ response: UNNotificationResponse) -> URL? {
        handler.handleResponse(actionIdentifier: response.actionIdentifier,
                               userInfo: response.notification.request.content.userInfo,
                               notificationId: response.notification.request.identifier)
    }

    /// True if the notification was sent by Comify (use to route when other push SDKs exist).
    public func isComifyNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        PushHandler.comifyPayload(userInfo) != nil
    }

    /// Forward from `userNotificationCenter(_:willPresent:withCompletionHandler:)` so Comify
    /// notifications are shown while the app is in the foreground (iOS hides them otherwise).
    /// Returns `[]` for notifications that are not from Comify, so your handling of those is unchanged.
    ///
    /// ```swift
    /// func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
    ///                             withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
    ///     done(Comify.push.willPresent(n))
    /// }
    /// ```
    public func willPresent(_ notification: UNNotification) -> UNNotificationPresentationOptions {
        guard isComifyNotification(notification.request.content.userInfo) else { return [] }
        return [.banner, .list, .sound, .badge]
    }
}

#if DEBUG
@available(iOSApplicationExtension, unavailable)
enum SetupValidator {
    static func run(core: ComifyCore) {
        core.queue.async {
            var lines: [String] = ["Comify setup check (SDK \(Constants.sdkVersion))"]
            func check(_ ok: Bool, _ text: String) { lines.append("\(ok ? "✅" : "❌") \(text)") }

            guard let config = core.config else {
                check(false, "Comify.initialize(with:) has not been called")
                return Logger.always(.setup, lines.joined(separator: "\n"))
            }
            check(!config.writeKey.isEmpty, "Initialized with write key \(Logger.redact(config.writeKey))")
            check(core.storage.ensureOpen(), "Local database open")
            check(core.identity.deviceId() != nil, "device_id available")
            check(core.anonymousId != nil || core.identity.isLoggedIn, "Anonymous ID issued (or a user is logged in)")
            check(core.deviceContext.pushToken != nil, "Push token forwarded (Comify.push.setDeviceToken)")
            check(!core.isOptedOut, "Not opted out")

            DispatchQueue.main.async {
                check(UNUserNotificationCenter.current().delegate != nil, "UNUserNotificationCenter delegate set")
                var request = URLRequest(url: config.baseURL)
                request.timeoutInterval = 10
                URLSession.shared.dataTask(with: request) { _, response, error in
                    // Any HTTP answer (the collector replies 404/405 to a GET) proves it is reachable.
                    check(response != nil, "Comify server reachable at \(config.baseURL.host ?? "?")" + (error.map { " (\($0.localizedDescription))" } ?? ""))
                    Logger.always(.setup, lines.joined(separator: "\n"))
                }.resume()
            }
        }
    }
}
#endif
