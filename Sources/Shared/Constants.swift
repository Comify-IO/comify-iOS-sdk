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
    /// One event, sent at once (geofence crossings); the body is a single event with the batch's
    /// root fields (`deviceId`, `userId`/`anonymousId`, `context`, `sentAt`).
    static let trackPath = "v1/track"
    /// Zones near a position: `{"latitude", "longitude"}` → `{"version", "zones": [...]}`.
    static let nearbyGeofencesPath = "v1/geofences/nearby"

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

    /// Geofencing (ComifySDK/Geofence). Core only knows the plugin's class name.
    enum Geofence {
        /// Objective-C name of the plugin class, looked up at `initialize` when the pod is present.
        static let pluginClass = "ComifyGeofencePlugin"
        /// Name of the `CLMonitor` used by test builds before region monitoring; its zones are
        /// removed once. Letters and digits only: iOS throws (crashing the app) for any other character.
        static let legacyMonitorName = "ComifyGeofence"
        /// iOS allows 20 monitored conditions per app, shared with the host app: 2 are left free.
        static let maxArmedZones = 18
        /// A cached position younger than this is used instead of asking for a new one.
        static let locationMaxAge: TimeInterval = 15 * 60
        /// A position less accurate than this is not used for the nearby request.
        static let locationMaxAccuracy: Double = 1000
        /// How long to wait for one position before giving up until the next launch.
        static let locationTimeout: TimeInterval = 15
        static let requestTimeout: TimeInterval = 15
        /// Event properties (the backend's field names).
        static let zoneId = "zone_id"
        static let zoneName = "zone_name"
        static let dwellSeconds = "dwell_seconds"
        /// Debug notification for every raw reading iOS gives the SDK (`Comify.geofenceReadingNotification`).
        static let readingNotification = "ComifyGeofenceReading"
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
        /// Geofencing: armed zones and the last known inside/outside state of each. Erased with
        /// every other `com.comify.*` key on opt-out.
        static let geofenceState = prefix + "geofenceState"
        /// Set once the zones of the earlier `CLMonitor` engine have been removed.
        static let geofenceMonitorCleared = prefix + "geofenceMonitorCleared"
    }

    enum Push {
        /// Payload v1, the only push structure the SDK reads:
        /// `comify: {v, id, campaign, link?, media?: {type, url}, carousel?: [...], buttons?: [...]}`.
        static let payloadKey = "comify"
        static let version = "v"
        static let id = "id"
        static let campaign = "campaign"
        static let link = "link"
        /// `media`: one attachment `{"type": "image|gif|video|audio", "url"}`.
        static let media = "media"
        static let mediaKind = "type"
        static let mediaURL = "url"
        /// Action buttons: `[{"id", "title", "link"?}]`, at most `maxButtons` (iOS shows up to 4).
        static let buttons = "buttons"
        static let buttonId = "id"
        static let buttonTitle = "title"
        static let buttonLink = "link"
        static let maxButtons = 4
        /// Notification category registered by the Notification Service Extension for a push with
        /// buttons: `comify_actions.<message id>`, so each message keeps its own buttons.
        static let actionCategoryPrefix = "comify_actions"
        /// Carousel (payload v1): `carousel: [{"image", "title"?, "link"?}]`, sent with
        /// `aps.category = "comify_carousel"`. Up to `Defaults.carouselMaxItems` items are shown.
        static let carousel = "carousel"
        static let carouselImage = "image"
        static let carouselTitle = "title"
        static let carouselLink = "link"
        /// Category of a carousel push; the content extension declares it in
        /// `UNNotificationExtensionCategory`. Identifiers are case sensitive.
        static let carouselCategory = "comify_carousel"
        /// App Group defaults key where the content extension leaves the tapped carousel image.
        static let carouselTapKey = "com.comify.carouselTap"
        /// A tap record older than this is ignored (the app should open within seconds).
        static let carouselTapMaxAge: TimeInterval = 600
        /// Attachment identifiers set by the Notification Service Extension: prefix + item position.
        static let attachmentPrefix = "comify-media-"
        /// `push_opened` event properties (collector field names, not payload keys).
        static let actionId = "action_id"
        static let openedCampaignId = "campaign_id"
        static let openedMessageId = "message_id"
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
    case custom, lifecycle, identity, push, screen, geofence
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
    static let geofenceEntered = "geofence_entered"
    static let geofenceExited = "geofence_exited"
}
