import Foundation

/// Every literal the SDK uses. Nothing else in the SDK hard-codes a string or number.
package enum Constants {
    /// Must equal `s.version` in ComifySDK.podspec.
    package static let sdkVersion = "1.0.0"
    package static let platform = "ios"
    /// Sent as `context.library.name`, with `sdkVersion`, so the backend knows which SDK sent an event.
    package static let libraryName = "comify-ios"
    package static let schemaVersion = 1
    package static let payloadVersion = 1

    /// The collector every event goes to: the only place the address is set (client apps never
    /// pass a URL). Currently the development collector; it must be the production host before
    /// a release.
    package static let baseURL = URL(string: "https://cdp-dev.comify.io/")!
    package static let batchPath = "v1/batch"
    /// Issues a server-signed anonymous ID; no request body, authenticated by `X-Write-Key`.
    package static let anonymousIdPath = "v1/anonymous-id"

    package enum Header {
        package static let contentType = "Content-Type"
        package static let sdk = "X-Comify-SDK"
        /// UUID per batch, reused on retries of the same batch. Not in the collector spec
        /// (unknown headers are ignored); it lets an SDK log line be matched to a server log line.
        package static let requestId = "X-Request-Id"
        package static let mute = "X-Comify-Mute"
        package static let writeKey = "X-Write-Key"
        package static let retryAfter = "Retry-After"
    }

    package enum Defaults {
        package static let batchSize = 50
        package static let batchSizeRange = 1...500
        package static let flushInterval: TimeInterval = 15
        package static let flushIntervalRange: ClosedRange<TimeInterval> = 1...300
        package static let maxQueueSize = 10_000
        package static let maxQueueSizeRange = 100...50_000
        package static let maxQueueBytes = 20 * 1024 * 1024
        /// Collector limit is 1 MB per request; event payloads are capped below it to leave room
        /// for the envelope and root context.
        package static let maxBatchBytes = 900 * 1024
        package static let batchBytesResetInterval: TimeInterval = 24 * 3600
        package static let requestTimeout: TimeInterval = 30
        package static let backoffBase: TimeInterval = 2
        package static let backoffCap: TimeInterval = 600
        package static let backoffJitter = 0.25
        package static let retryAfterCap: TimeInterval = 3600
        package static let poisonAttempts = 15
        package static let poisonAge: TimeInterval = 24 * 3600
        package static let authPause: TimeInterval = 3600
        package static let maxMute: TimeInterval = 24 * 3600
        package static let memoryBufferLimit = 500
        package static let insertTransactionMax = 100
        package static let pathDebounce: TimeInterval = 2
        package static let mediaDownloadTimeout: TimeInterval = 15
        package static let carouselMaxItems = 10
        package static let diskFullTrimFraction = 0.10
    }

    package enum Storage {
        package static let directoryName = "Comify"
        package static let databaseFileName = "comify.sqlite"
        package static let keychainService = "com.comify.sdk"
        package static let keychainDeviceIdAccount = "device_id"
        /// Keychain item of the retired server-assigned comify_id; deleted on launch.
        package static let legacyKeychainComifyIdAccount = "comify_id"
    }

    package enum DefaultsKey {
        /// Every SDK key starts with this (used to erase them all on opt-out).
        package static let prefix = "com.comify."
        package static let isLoggedIn = prefix + "isLoggedIn"
        package static let userId = prefix + "userId"
        package static let optedOut = prefix + "optedOut"
        package static let installed = prefix + "installed"
        package static let firstSeenAt = prefix + "firstSeenAt"
        package static let deviceIdFallback = prefix + "deviceIdFallback"
        /// Retired comify_id keys; removed on launch.
        package static let legacyComifyId = prefix + "comifyId"
        package static let legacyComifyIdDeviceId = prefix + "comifyIdDeviceId"
        /// Server-issued anonymous ID, and the write key it was issued under (IDs are bound to one workspace).
        package static let anonymousId = prefix + "anonymousId"
        package static let anonymousIdWriteKey = prefix + "anonymousIdWriteKey"
        /// Set by logout: the next ID is fetched when the next event is tracked, not at launch.
        package static let anonymousIdRotationPending = prefix + "anonymousIdRotationPending"
        /// Active profile within the signed-in account (`Comify.setProfile`).
        package static let profileId = prefix + "profileId"
        package static let profileRole = prefix + "profileRole"
        package static let profileUserId = prefix + "profileUserId"
        /// Current anonymous session number; increases at each logout.
        package static let anonymousEpoch = prefix + "anonymousEpoch"
        /// Last push token, and the last push registration recorded (all its fields), to send only changes.
        package static let pushToken = prefix + "pushToken"
        package static let pushRegistration = prefix + "pushRegistration"
        /// Retired boot-session keys (boot data is no longer sent); removed on launch.
        package static let legacyBootId = prefix + "bootId"
        package static let legacyLastUptime = prefix + "lastUptime"
    }

    package enum Push {
        /// Payload v1, the only push structure the SDK reads:
        /// `comify: {v, id, campaign, link?, media?: {type, url}, carousel?: [...], buttons?: [...]}`.
        package static let payloadKey = "comify"
        package static let version = "v"
        package static let id = "id"
        package static let campaign = "campaign"
        package static let link = "link"
        /// `media`: one attachment `{"type": "image|gif|video|audio", "url"}`.
        package static let media = "media"
        package static let mediaKind = "type"
        package static let mediaURL = "url"
        /// Action buttons: `[{"id", "title", "link"?}]`, at most `maxButtons` (iOS shows up to 4).
        package static let buttons = "buttons"
        package static let buttonId = "id"
        package static let buttonTitle = "title"
        package static let buttonLink = "link"
        package static let maxButtons = 4
        /// Notification category registered by the Notification Service Extension for a push with
        /// buttons: `comify_actions.<message id>`, so each message keeps its own buttons.
        package static let actionCategoryPrefix = "comify_actions"
        /// Carousel (payload v1): `carousel: [{"image", "title"?, "link"?}]`, sent with
        /// `aps.category = "comify_carousel"`. Up to `Defaults.carouselMaxItems` items are shown.
        package static let carousel = "carousel"
        package static let carouselImage = "image"
        package static let carouselTitle = "title"
        package static let carouselLink = "link"
        /// Category of a carousel push; the content extension declares it in
        /// `UNNotificationExtensionCategory`. Identifiers are case sensitive.
        package static let carouselCategory = "comify_carousel"
        /// App Group defaults key where the content extension leaves the tapped carousel image.
        package static let carouselTapKey = "com.comify.carouselTap"
        /// A tap record older than this is ignored (the app should open within seconds).
        package static let carouselTapMaxAge: TimeInterval = 600
        /// Attachment identifiers set by the Notification Service Extension: prefix + item position.
        package static let attachmentPrefix = "comify-media-"
        /// `push_opened` event properties (collector field names, not payload keys).
        package static let actionId = "action_id"
        package static let openedCampaignId = "campaign_id"
        package static let openedMessageId = "message_id"
        /// `push` object of the push-registration identify.
        package static let registration = "push"
        package static let token = "token"
        package static let provider = "provider"
        package static let environment = "environment"
        package static let appId = "appId"
        package static let enabled = "enabled"
    }

    package enum Meta {
        package static let schemaVersion = "schema_version"
        package static let batchAttempts = "batch_attempts"
        package static let backoffUntil = "backoff_until"
        package static let authPausedUntil = "auth_paused_until"
        package static let muteUntil = "mute_until"
        package static let maxBatchBytes = "max_batch_bytes"
        package static let maxBatchBytesSetAt = "max_batch_bytes_set_at"
        package static let droppedEvents = "dropped_events"
        package static let dbReset = "db_reset"
        package static let lastErrorWasNetwork = "last_error_was_network"
    }
}

/// What the SDK recorded. Sent to the collector as `track`, except login which is `identify`.
package enum EventType: String {
    case custom, lifecycle, identity, push, screen
}

/// Collector event types used by the SDK (CDP event API: track, screen, page, identify, group, alias).
package enum CollectorType {
    package static let track = "track"
    package static let identify = "identify"
    package static let screen = "screen"
}

/// Canonical SDK-generated event names.
package enum EventName {
    package static let appInstalled = "app_installed"
    package static let appLaunched = "app_launched"
    package static let appForeground = "app_foreground"
    package static let appBackground = "app_background"
    package static let userLogin = "user_login"
    /// Identify recorded by `Comify.setProfile` (the profile's traits).
    package static let identify = "identify"
    /// Identify recorded by `Comify.setPreferences` (communication preferences, no traits).
    package static let preferences = "preferences"
    package static let userLogout = "user_logout"
    /// Push registration: sent as an `identify` carrying a `push` object (internal name only).
    package static let pushToken = "push_token"
    package static let pushOpened = "push_opened"
}
