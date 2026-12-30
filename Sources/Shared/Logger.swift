import Foundation
import os

/// Verbosity of the SDK's own logs (Xcode console / Console.app, subsystem `com.comify.sdk`).
public enum ComifyLogLevel: Int, Comparable, Sendable {
    case off = 0, error, warn, info, debug, verbose

    public static func < (lhs: ComifyLogLevel, rhs: ComifyLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Leveled logging for every component. Below `.verbose`, credentials are shortened and personal
/// data is hidden; at `.verbose` (opted into by the developer) everything is printed as is.
enum Logger {
    enum Category: String {
        case core, db, network, dispatcher, push, nse, identity, setup, geofence
    }

    private static let lock = NSLock()
    private static var currentLevel: ComifyLogLevel = .error
    private static let subsystem = "com.comify.sdk"

    static var level: ComifyLogLevel {
        get { lock.lock(); defer { lock.unlock() }; return currentLevel }
        set { lock.lock(); currentLevel = newValue; lock.unlock() }
    }

    static func error(_ category: Category, _ message: @autoclosure () -> String) { log(.error, category, message) }
    static func warn(_ category: Category, _ message: @autoclosure () -> String) { log(.warn, category, message) }
    static func info(_ category: Category, _ message: @autoclosure () -> String) { log(.info, category, message) }
    static func debug(_ category: Category, _ message: @autoclosure () -> String) { log(.debug, category, message) }
    static func verbose(_ category: Category, _ message: @autoclosure () -> String) { log(.verbose, category, message) }

    /// Printed regardless of level. Used only by `debugValidateSetup()`.
    static func always(_ category: Category, _ message: String) {
        os.Logger(subsystem: subsystem, category: category.rawValue).notice("\(message, privacy: .public)")
    }

    static func isEnabled(_ level: ComifyLogLevel) -> Bool {
        level != .off && level <= self.level
    }

    private static func log(_ level: ComifyLogLevel, _ category: Category, _ message: () -> String) {
        guard isEnabled(level) else { return }
        let text = message()
        let logger = os.Logger(subsystem: subsystem, category: category.rawValue)
        switch level {
        case .error: logger.error("\(text, privacy: .public)")
        case .warn: logger.warning("\(text, privacy: .public)")
        case .info: logger.info("\(text, privacy: .public)")
        // Debug/verbose lines describe requests: shown in Xcode while debugging, but `<private>`
        // in Console.app and sysdiagnose logs on users' devices.
        case .debug, .verbose: logger.debug("\(text, privacy: .private)")
        case .off: break
        }
    }

    /// `abcd…wxyz` for secrets and push tokens; the full value at `.verbose`.
    static func redact(_ value: String?) -> String {
        if level == .verbose, let value { return value }
        guard let value, value.count > 8 else { return "***" }
        return "\(value.prefix(4))…\(value.suffix(4))"
    }

    /// Credentials: shown as `abcd…wxyz`, enough to tell two apart while debugging. IDs
    /// (userId, anonymousId, deviceId, idfv, profileUserId) are printed in full.
    private static let secretKeys: Set<String> = ["token", "pushToken", "writeKey"]
    /// Personal data: never shown, not even in part. (`name` is not listed: it also names the
    /// app, OS, device model, library and screens. A person's name in traits is hidden anyway.)
    /// Coordinates (the nearby-zones request and zone centres) are shown: they only appear in
    /// `.verbose` request/response bodies, which the developer turns on to debug.
    private static let personalKeys: Set<String> = ["email", "phone"]
    /// Objects filled by the app (user attributes): every value hidden, keys kept.
    private static let appDataKeys: Set<String> = ["traits"]

    /// A request or response body for the log. At `.verbose` it is printed exactly as sent or
    /// received, nothing hidden. Below that, credentials are shortened, personal data and traits
    /// values hidden, IDs shown, and anything that is not JSON prints as its size only.
    static func redactBody(_ body: String) -> String {
        if level == .verbose { return body }
        guard let object = try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed]),
              let data = try? JSONSerialization.data(withJSONObject: masked(object, hideAll: false),
                                                     options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]) else {
            return "<\(body.utf8.count) bytes>"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func masked(_ value: Any, hideAll: Bool) -> Any {
        switch value {
        case let dictionary as [String: Any]:
            var result: [String: Any] = [:]
            for (key, item) in dictionary {
                if hideAll || personalKeys.contains(key) || appDataKeys.contains(key) {
                    result[key] = masked(item, hideAll: true)
                } else if secretKeys.contains(key), let string = item as? String {
                    result[key] = redact(string)
                } else {
                    result[key] = masked(item, hideAll: false)
                }
            }
            return result
        case let array as [Any]:
            return array.map { masked($0, hideAll: hideAll) }
        default:
            return hideAll ? "***" : value
        }
    }
}
