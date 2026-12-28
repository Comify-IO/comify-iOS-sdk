import Foundation

/// Every literal the SDK uses. Nothing else in the SDK hard-codes a string or number.
enum Constants {
    /// Must equal `s.version` in ComifySDK.podspec.
    static let sdkVersion = "1.0.0"
    static let platform = "ios"
    /// Sent as `context.library.name`, with `sdkVersion`, so the backend knows which SDK sent an event.
    static let libraryName = "comify-ios"
    static let schemaVersion = 1
    static let payloadVersion = 1

    /// The collector every event goes to: the only place the address is set (client apps never
    /// pass a URL). Currently the development collector; it must be the production host before
    /// a release.
    static let baseURL = URL(string: "https://cdp-dev.comify.io/")!
    static let batchPath = "v1/batch"
    /// Issues a server-signed anonymous ID; no request body, authenticated by `X-Write-Key`.
    static let anonymousIdPath = "v1/anonymous-id"

    enum Header {
        static let contentType = "Content-Type"
        static let sdk = "X-Comify-SDK"
        /// UUID per batch, reused on retries of the same batch. Not in the collector spec
        /// (unknown headers are ignored); it lets an SDK log line be matched to a server log line.
        static let requestId = "X-Request-Id"
        static let mute = "X-Comify-Mute"
        static let writeKey = "X-Write-Key"
        static let retryAfter = "Retry-After"
    }

    enum Defaults {
        static let batchSize = 50
        static let batchSizeRange = 1...500
        static let flushInterval: TimeInterval = 15
        static let flushIntervalRange: ClosedRange<TimeInterval> = 1...300
        static let maxQueueSize = 10_000
        static let maxQueueSizeRange = 100...50_000
        static let maxQueueBytes = 20 * 1024 * 1024
        /// Collector limit is 1 MB per request; event payloads are capped below it to leave room
        /// for the envelope and root context.
        static let maxBatchBytes = 900 * 1024
        static let batchBytesResetInterval: TimeInterval = 24 * 3600
        static let requestTimeout: TimeInterval = 30
        static let backoffBase: TimeInterval = 2
        static let backoffCap: TimeInterval = 600
        static let backoffJitter = 0.25
        static let retryAfterCap: TimeInterval = 3600
        static let poisonAttempts = 15
        static let poisonAge: TimeInterval = 24 * 3600
        static let authPause: TimeInterval = 3600
        static let maxMute: TimeInterval = 24 * 3600
        static let memoryBufferLimit = 500
        static let insertTransactionMax = 100
        static let pathDebounce: TimeInterval = 2
        static let mediaDownloadTimeout: TimeInterval = 15
        static let carouselMaxItems = 10
        static let diskFullTrimFraction = 0.10
    }

    enum Storage {
        static let directoryName = "Comify"
        static let databaseFileName = "comify.sqlite"
        static let keychainService = "com.comify.sdk"
        static let keychainDeviceIdAccount = "device_id"
        /// Keychain item of the retired server-assigned comify_id; deleted on launch.
        static let legacyKeychainComifyIdAccount = "comify_id"
    }

    enum DefaultsKey {
        /// Every SDK key starts with this (used to erase them all on opt-out).
        static let prefix = "com.comify."
        static let isLoggedIn = prefix + "isLoggedIn"
        static let userId = prefix + "userId"
        static let optedOut = prefix + "optedOut"
        static let installed = prefix + "installed"
        static let firstSeenAt = prefix + "firstSeenAt"
        static let deviceIdFallback = prefix + "deviceIdFallback"
        /// Retired comify_id keys; removed on launch.
        static let legacyComifyId = prefix + "comifyId"
        static let legacyComifyIdDeviceId = prefix + "comifyIdDeviceId"
        /// Server-issued anonymous ID, and the write key it was issued under (IDs are bound to one workspace).
        static let anonymousId = prefix + "anonymousId"
        static let anonymousIdWriteKey = prefix + "anonymousIdWriteKey"
        /// Set by logout: the next ID is fetched when the next event is tracked, not at launch.
        static let anonymousIdRotationPending = prefix + "anonymousIdRotationPending"
        /// Active profile within the signed-in account (`Comify.setProfile`).
        static let profileId = prefix + "profileId"
        static let profileRole = prefix + "profileRole"
        static let profileUserId = prefix + "profileUserId"
        /// Current anonymous session number; increases at each logout.
        static let anonymousEpoch = prefix + "anonymousEpoch"
        /// Last push token, and the last push registration recorded (all its fields), to send only changes.
        static let pushToken = prefix + "pushToken"
        static let pushRegistration = prefix + "pushRegistration"
        /// Retired boot-session keys (boot data is no longer sent); removed on launch.
        static let legacyBootId = prefix + "bootId"
        static let legacyLastUptime = prefix + "lastUptime"
    }

    enum Push {
        static let payloadKey = "comify"
        static let campaignId = "campaign_id"
        static let messageId = "message_id"
        static let deepLink = "deep_link"
        static let mediaURL = "media_url"
        static let mediaType = "media_type"
        /// Carousel: list of URL strings or `{"url", "type"}` objects.
        static let mediaList = "media"
        /// Category the Notification Service Extension sets for 2+ images; the content extension
        /// declares it in `UNNotificationExtensionCategory`.
        static let carouselCategory = "COMIFY_CAROUSEL"
        static let actionId = "action_id"
        /// `push` object of the push-registration identify.
        static let registration = "push"
        static let token = "token"
        static let provider = "provider"
        static let environment = "environment"
        static let appId = "appId"
        static let enabled = "enabled"
    }

    enum Meta {
        static let schemaVersion = "schema_version"
        static let batchAttempts = "batch_attempts"
        static let backoffUntil = "backoff_until"
        static let authPausedUntil = "auth_paused_until"
        static let muteUntil = "mute_until"
        static let maxBatchBytes = "max_batch_bytes"
        static let maxBatchBytesSetAt = "max_batch_bytes_set_at"
        static let droppedEvents = "dropped_events"
        static let dbReset = "db_reset"
        static let lastErrorWasNetwork = "last_error_was_network"
    }
}

/// What the SDK recorded. Sent to the collector as `track`, except login which is `identify`.
enum EventType: String {
    case custom, lifecycle, identity, push, screen
}

/// Collector event types used by the SDK (CDP event API: track, screen, page, identify, group, alias).
enum CollectorType {
    static let track = "track"
    static let identify = "identify"
    static let screen = "screen"
}

/// Canonical SDK-generated event names.
enum EventName {
    static let appInstalled = "app_installed"
    static let appLaunched = "app_launched"
    static let appForeground = "app_foreground"
    static let appBackground = "app_background"
    static let userLogin = "user_login"
    /// Identify recorded by `Comify.setProfile` (the profile's traits).
    static let identify = "identify"
    /// Identify recorded by `Comify.setPreferences` (communication preferences, no traits).
    static let preferences = "preferences"
    static let userLogout = "user_logout"
    /// Push registration: sent as an `identify` carrying a `push` object (internal name only).
    static let pushToken = "push_token"
    static let pushOpened = "push_opened"
}
