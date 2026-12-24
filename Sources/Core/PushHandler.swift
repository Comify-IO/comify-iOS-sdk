import Foundation
import UserNotifications

/// Device token, open tracking and deep links. No swizzling.
@available(iOSApplicationExtension, unavailable)
final class PushHandler {
    /// Set once by ComifyCore.init, before the core is shared with any other thread.
    weak var core: ComifyCore?
    /// `messageId` of the last recorded push_token, so a newer token can replace it while it is
    /// still unsent. Core queue only.
    private var lastTokenEventId: String?

    static func hexString(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    static func comifyPayload(_ userInfo: [AnyHashable: Any]) -> [String: Any]? {
        userInfo[Constants.Push.payloadKey] as? [String: Any]
    }

    /// Adds the carousel category to the app's notification categories, keeping the
    /// app's own. If the app later calls `setNotificationCategories` itself, it must include
    /// `COMIFY_CAROUSEL` or carousels fall back to a single image.
    func registerCarouselCategory() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            guard !existing.contains(where: { $0.identifier == Constants.Push.carouselCategory }) else { return }
            let carousel = UNNotificationCategory(identifier: Constants.Push.carouselCategory,
                                                  actions: [], intentIdentifiers: [], options: [])
            center.setNotificationCategories(existing.union([carousel]))
        }
    }

    /// Records `push_token` (as a track event in the normal batch) on first registration and
    /// whenever the token changes. No periodic resend. If the previous push_token has not been
    /// sent yet (iOS can hand over two tokens right after install), it is replaced, so the server
    /// receives only the current token.
    func setDeviceToken(_ token: Data) {
        guard let core else { return }
        let hex = Self.hexString(token)
        core.deviceContext.pushToken = hex
        let stamp = EventStamp.capture(core.clock)
        core.queue.async {
            let defaults = core.environment.defaults
            guard defaults.string(forKey: Constants.DefaultsKey.pushToken) != hex, !core.isOptedOut else { return }
            if let previous = self.lastTokenEventId, core.dropUnsent(eventId: previous) {
                Logger.info(.push, "Unsent push token replaced by a newer one")
            }
            self.lastTokenEventId = stamp.eventId
            core.enqueue(.push, EventName.pushToken, [
                Constants.Push.token: hex,
                Constants.Push.provider: "apns",
                Constants.Push.environment: Self.apnsEnvironment,
            ], stamp)
            defaults.set(hex, forKey: Constants.DefaultsKey.pushToken)
            Logger.info(.push, "Push token recorded \(Logger.redact(hex))")
        }
    }

    /// On initialize: puts the last known token into the device context. Must be called on the core queue.
    func loadStoredToken() {
        guard let core, let hex = core.environment.defaults.string(forKey: Constants.DefaultsKey.pushToken) else { return }
        core.deviceContext.pushToken = hex
    }

    /// APNs environment of this build, from the `aps-environment` entitlement in the embedded
    /// provisioning profile: "development" (sandbox) for Xcode/ad-hoc development builds,
    /// "production" for App Store and TestFlight builds (which carry no embedded profile).
    static let apnsEnvironment: String = {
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
    func handleResponse(actionIdentifier: String, userInfo: [AnyHashable: Any]) -> URL? {
        guard let core, let payload = Self.comifyPayload(userInfo) else { return nil }
        let action: String
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier: action = "default"
        case UNNotificationDismissActionIdentifier: action = "dismiss"
        default: action = actionIdentifier
        }
        var properties: [String: Any] = [Constants.Push.actionId: action]
        properties[Constants.Push.campaignId] = payload[Constants.Push.campaignId]
        properties[Constants.Push.messageId] = payload[Constants.Push.messageId]
        core.record(.push, EventName.pushOpened, properties: properties)

        guard let link = payload[Constants.Push.deepLink] as? String else { return nil }
        return URL(string: link)
    }
}
