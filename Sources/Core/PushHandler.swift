import Foundation
import UserNotifications

/// Device token, open tracking and deep links. No swizzling.
@available(iOSApplicationExtension, unavailable)
final class PushHandler {
    /// Set once by ComifyCore.init, before the core is shared with any other thread.
    weak var core: ComifyCore?
    /// `messageId` of the last recorded push registration, so a newer one can replace it while it
    /// is still unsent. Core queue only.
    private var lastRegistrationEventId: String?
    private let appGroupLock = NSLock()
    private var storedAppGroup: String?
    /// `ComifyConfig.appGroup`; read on whichever thread delivers notification responses.
    var appGroup: String? {
        get { appGroupLock.lock(); defer { appGroupLock.unlock() }; return storedAppGroup }
        set { appGroupLock.lock(); storedAppGroup = newValue; appGroupLock.unlock() }
    }

    static func hexString(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    static func comifyPayload(_ userInfo: [AnyHashable: Any]) -> [String: Any]? {
        userInfo[Constants.Push.payloadKey] as? [String: Any]
    }

    /// Adds the carousel category to the app's notification categories, keeping the
    /// app's own. If the app later calls `setNotificationCategories` itself, it must include
    /// `comify_carousel` or carousels fall back to a single image.
    func registerCarouselCategory() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            guard !existing.contains(where: { $0.identifier == Constants.Push.carouselCategory }) else { return }
            let carousel = UNNotificationCategory(identifier: Constants.Push.carouselCategory,
                                                  actions: [], intentIdentifiers: [], options: [])
            center.setNotificationCategories(existing.union([carousel]))
        }
    }

    /// Push registration: an `identify` with a `push` object `{token, provider, environment, appId,
    /// enabled}`. Recorded on the first token, when the token changes and when notifications are
    /// switched on or off; never periodically. If the previous registration has not been sent yet
    /// (iOS can hand over two tokens right after install), it is replaced, so the server receives
    /// only the current state.
    func setDeviceToken(_ token: Data) {
        guard let core else { return }
        let hex = Self.hexString(token)
        core.deviceContext.pushToken = hex
        let stamp = EventStamp.capture(core.clock)
        let enabled = Self.isEnabled(permission: core.deviceContext.pushPermission)
        core.queue.async { self.recordIfChanged(token: hex, enabled: enabled, stamp: stamp) }
    }

    /// Notification permission changed (checked at launch and on foreground). Must be called on the core queue.
    func permissionChanged(enabled: Bool) {
        guard let core, let token = core.environment.defaults.string(forKey: Constants.DefaultsKey.pushToken)
                ?? core.deviceContext.pushToken else { return }
        recordIfChanged(token: token, enabled: enabled, stamp: .capture(core.clock))
    }

    /// Notifications count as enabled when the user allowed them, fully or quietly.
    static func isEnabled(permission: String) -> Bool {
        ["authorized", "provisional", "ephemeral"].contains(permission)
    }

    /// Core queue only.
    private func recordIfChanged(token: String, enabled: Bool, stamp: EventStamp) {
        guard let core, !core.isOptedOut else { return }
        let defaults = core.environment.defaults
        let push: [String: Any] = [
            Constants.Push.token: token,
            Constants.Push.provider: "apns",
            Constants.Push.environment: Self.apnsEnvironment,
            Constants.Push.appId: Bundle.main.bundleIdentifier ?? "",
            Constants.Push.enabled: enabled,
        ]
        // Any difference from the last recorded registration (token, enabled, environment, appId,
        // or a format change in a newer SDK) records it again.
        let signature = Self.signature(push)
        guard defaults.string(forKey: Constants.DefaultsKey.pushRegistration) != signature else { return }
        if let previous = lastRegistrationEventId, core.dropUnsent(eventId: previous) {
            Logger.info(.push, "Unsent push registration replaced by a newer one")
        }
        lastRegistrationEventId = stamp.eventId
        core.enqueue(.identity, EventName.pushToken, nil, stamp, push: push)
        defaults.set(token, forKey: Constants.DefaultsKey.pushToken)
        defaults.set(signature, forKey: Constants.DefaultsKey.pushRegistration)
        Logger.info(.push, "Push registration recorded \(Logger.redact(token)) enabled=\(enabled)")
    }

    /// On initialize: puts the last known token into the device context. Must be called on the core queue.
    func loadStoredToken() {
        guard let core, let hex = core.environment.defaults.string(forKey: Constants.DefaultsKey.pushToken) else { return }
        core.deviceContext.pushToken = hex
    }

    /// Stable text form of a registration, to tell whether it changed.
    static func signature(_ push: [String: Any]) -> String {
        push.keys.sorted().map { "\($0)=\(push[$0] ?? "")" }.joined(separator: "|")
    }

    /// APNs server this build's tokens belong to, as the collector names it: "sandbox" for
    /// Xcode/ad-hoc development builds (`aps-environment` = development in the embedded
    /// provisioning profile), "production" for App Store and TestFlight builds (no embedded profile).
    static let apnsEnvironment: String = {
        apsEnvironment == "development" ? "sandbox" : "production"
    }()

    /// The `aps-environment` entitlement value ("development" or "production").
    private static let apsEnvironment: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            #if targetEnvironment(simulator)
            return "development"
            #else
            return "production"
            #endif
        }
        // The profile is a signed CMS blob with a plain-text plist inside.
        let text = String(decoding: data, as: UTF8.self)
        guard let keyRange = text.range(of: "<key>aps-environment</key>"),
              let open = text.range(of: "<string>", range: keyRange.upperBound..<text.endIndex),
              let close = text.range(of: "</string>", range: open.upperBound..<text.endIndex) else {
            return "production"
        }
        return String(text[open.upperBound..<close.lowerBound])
    }()

    /// Records `push_opened` for Comify notifications and returns the deep link, if any.
    /// Records `push_opened` for Comify notifications and returns the link to open: the
    /// notification's link for a tap on the notification, the button's own link for a button
    /// (nil for a button without one, and for dismiss).
    func handleResponse(actionIdentifier: String, userInfo: [AnyHashable: Any], notificationId: String? = nil) -> URL? {
        guard let core, let payload = Self.comifyPayload(userInfo) else { return nil }
        let action: String
        let link: URL?
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            action = "default"
            link = tappedCarouselLink(payload, notificationId: notificationId) ?? PushPayload.deepLink(payload)
        case UNNotificationDismissActionIdentifier:
            action = "dismiss"
            link = nil
        default:
            action = actionIdentifier
            link = PushPayload.buttons(payload).first { $0.id == actionIdentifier }?.link
        }
        var properties: [String: Any] = [Constants.Push.actionId: action]
        properties[Constants.Push.openedCampaignId] = PushPayload.campaignId(payload)
        properties[Constants.Push.openedMessageId] = PushPayload.messageId(payload)
        core.record(.push, EventName.pushOpened, properties: properties)
        return link
    }

    /// The link of the carousel image the user tapped, left in the App Group by the content extension.
    private func tappedCarouselLink(_ payload: [String: Any], notificationId: String?) -> URL? {
        guard let notificationId, let appGroup,
              let position = CarouselTap.take(notificationId: notificationId, appGroup: appGroup) else { return nil }
        let items = PushPayload.carouselItems(payload)
        return items.indices.contains(position) ? items[position].link : nil
    }
}
