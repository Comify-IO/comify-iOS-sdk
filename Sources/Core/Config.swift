import Foundation

/// Settings the client app passes to `Comify.initialize(with:)`.
/// The Comify base URL is fixed in the SDK; clients never pass one.
public final class ComifyConfig {
    /// Write key of this app's source (from the Comify dashboard). It decides the workspace and
    /// the source; not a secret, it ships in the app binary.
    public let writeKey: String
    /// How much the SDK prints to the console. `.error` for release; `.debug` or `.verbose` while
    /// integrating. `.verbose` prints every request and response in full, personal data included:
    /// never ship it.
    public var logLevel: ComifyLogLevel = .error
    /// Events per request. Clamped to 1...500 (the collector's limit).
    public var batchSize: Int = Constants.Defaults.batchSize
    /// Seconds between timer flushes while in foreground. Clamped to 1...300.
    public var flushInterval: TimeInterval = Constants.Defaults.flushInterval
    /// Max events kept on disk; oldest are dropped beyond this. Clamped to 100...50,000.
    public var maxQueueSize: Int = Constants.Defaults.maxQueueSize
    /// Start opted out until the app calls `Comify.setOptOut(false)` (consent flows).
    public var optOutByDefault = false
    /// Records app_installed / app_launched / app_foreground / app_background. Off by default.
    public var trackLifecycleEvents = false
    /// Optional App Group shared by the app and its Notification Content Extension (the same value
    /// as the extension's `appGroup`). With it, tapping a carousel image opens that image's own
    /// `link`; without it, every image opens the push's `link`.
    public var appGroup: String?
    /// Enter/exit events for the Comify zones near the user. Needs the `ComifySDK/Geofence` pod and
    /// location permission, which your app asks for: the SDK never shows a prompt. Off by default.
    public var geofencingEnabled = false

    public var sdkVersion: String { Constants.sdkVersion }

    public init(writeKey: String) {
        self.writeKey = writeKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func resolved() -> ResolvedConfig {
        let resolved = ResolvedConfig(
            writeKey: writeKey,
            logLevel: logLevel,
            batchSize: batchSize.clamped(to: Constants.Defaults.batchSizeRange),
            // NaN passes through min/max, so a non-finite value falls back to the default.
            flushInterval: flushInterval.isFinite
                ? flushInterval.clamped(to: Constants.Defaults.flushIntervalRange)
                : Constants.Defaults.flushInterval,
            maxQueueSize: maxQueueSize.clamped(to: Constants.Defaults.maxQueueSizeRange),
            optOutByDefault: optOutByDefault,
            trackLifecycleEvents: trackLifecycleEvents,
            appGroup: appGroup.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 },
            geofencingEnabled: geofencingEnabled,
            baseURL: Constants.baseURL
        )
        if resolved.batchSize != batchSize || resolved.flushInterval != flushInterval || resolved.maxQueueSize != maxQueueSize {
            Logger.warn(.core, "Config values clamped to safe ranges: batchSize=\(resolved.batchSize) flushInterval=\(resolved.flushInterval) maxQueueSize=\(resolved.maxQueueSize)")
        }
        return resolved
    }
}

/// Immutable snapshot taken at `initialize()`.
struct ResolvedConfig {
    let writeKey: String
    let logLevel: ComifyLogLevel
    let batchSize: Int
    let flushInterval: TimeInterval
    let maxQueueSize: Int
    let optOutByDefault: Bool
    let trackLifecycleEvents: Bool
    let appGroup: String?
    let geofencingEnabled: Bool
    let baseURL: URL
}
