import Foundation

/// One recorded event, in the collector's event format (CDP event API). Login state is
/// snapshotted when recorded, never when sent. IDs (userId, anonymousId, deviceId) and `context`
/// are not in the payload: they are sent once at the batch root.
struct Event {
    let stamp: EventStamp
    let type: EventType
    let name: String
    /// Already passed through `SafeJSON.sanitize`.
    let properties: [String: Any]?
    /// Communication preferences (`email`, `sms`, … → true/false), identify only. Sent as the
    /// event's `preferences`, beside `traits`, never inside them.
    var preferences: [String: Bool]? = nil
    /// Push registration (`token`, `provider`, `environment`, `appId`, `enabled`), identify only.
    var push: [String: Any]? = nil

    var eventId: String { stamp.eventId }

    /// Login, `Comify.setProfile`, `Comify.setPreferences` and push registration are an `identify`
    /// (properties become traits); `Comify.screen` is a `screen` (the name goes in `name`). Everything else, including
    /// logout, lifecycle and push events, is a `track`.
    var collectorType: String {
        switch type {
        case .identity where name != EventName.userLogout: return CollectorType.identify
        case .screen: return CollectorType.screen
        default: return CollectorType.track
        }
    }

    /// Every field except `timestamp`, which `encoded()` writes as exact text.
    func jsonObject() -> [String: Any] {
        var object: [String: Any] = [
            "type": collectorType,
            "messageId": stamp.eventId,
        ]
        switch collectorType {
        case CollectorType.identify:
            if let properties { object["traits"] = properties }
            if let preferences, !preferences.isEmpty { object["preferences"] = preferences }
            if let push { object[Constants.Push.registration] = push }
        case CollectorType.screen:
            object["name"] = name
            if let properties { object["properties"] = properties }
        default:
            object["event"] = name
            if let properties { object["properties"] = properties }
        }
        return object
    }

    func encoded() -> Data? {
        CollectorTime.appending("timestamp", millis: stamp.timestamp, to: SafeJSON.data(jsonObject()))
    }
}

/// Every time the SDK sends (`timestamp`, `sentAt`, dates in properties) is a Unix timestamp in
/// whole seconds, e.g. `1797949841`. Events within the same second keep their order through
/// their time-sortable `messageId` (UUIDv7) and their position in the batch.
enum CollectorTime {
    /// `1797949841512` → `"1797949841"` (rounded down, never into the next second).
    static func literal(fromMillis millis: Int64) -> String {
        String(max(millis, 0) / 1000)
    }

    /// Adds `"key":<seconds>` to a serialized JSON object (`{...}`), as exact text.
    static func appending(_ key: String, millis: Int64, to json: Data?) -> Data? {
        guard var json, json.last == UInt8(ascii: "}") else { return nil }
        json.removeLast()
        if json.count > 1 { json.append(UInt8(ascii: ",")) }
        json.append(contentsOf: Array("\"\(key)\":\(literal(fromMillis: millis))}".utf8))
        return json
    }
}

/// Profile fields as sent to the collector: `profileId`, `profileRole` ("primary" or
/// "secondary") and, for a secondary profile when known, `profileUserId`.
struct StoredProfile: Equatable {
    let id: String
    let role: String
    let userId: String?
}

/// Identity shared by every event of one batch, sent at the batch root. A root value can't be
/// blanked by an event, so events of different users or anonymous IDs go in separate batches.
struct BatchIdentity: Equatable {
    let userId: String?
    let anonymousId: String?
    /// Active profile when the events were tracked; sent as profileId/profileRole/profileUserId.
    var profile: StoredProfile? = nil
}

/// Root fields shared by `/v1/batch` and `/v1/track`: device, identity, profile, context, sentAt.
enum Envelope {
    /// The root object as serialized JSON (`{...}`), with `sentAt` written as exact text.
    static func make(sentAtMillis: Int64,
                     identity: BatchIdentity,
                     deviceId: String,
                     context: [String: Any]) -> Data? {
        var envelope: [String: Any] = [
            "deviceId": deviceId,
            "context": context,
        ]
        if let userId = identity.userId { envelope["userId"] = userId }
        if let anonymousId = identity.anonymousId { envelope["anonymousId"] = anonymousId }
        if let profile = identity.profile {
            envelope["profileId"] = profile.id
            envelope["profileRole"] = profile.role
            if let profileUserId = profile.userId { envelope["profileUserId"] = profileUserId }
        }
        return CollectorTime.appending("sentAt", millis: sentAtMillis, to: SafeJSON.data(envelope))
    }
}

/// Builds the `/v1/batch` body. Event payloads are spliced in as stored, without re-parsing,
/// so a batch costs one small serialization.
enum BatchBody {
    static func make(sentAtMillis: Int64,
                     identity: BatchIdentity,
                     deviceId: String,
                     context: [String: Any],
                     events: [Data]) -> Data? {
        guard var body = Envelope.make(sentAtMillis: sentAtMillis, identity: identity, deviceId: deviceId, context: context),
              body.last == UInt8(ascii: "}") else { return nil }
        body.removeLast()
        body.append(contentsOf: Array(",\"batch\":[".utf8))
        for (index, event) in events.enumerated() {
            if index > 0 { body.append(UInt8(ascii: ",")) }
            body.append(event)
        }
        body.append(contentsOf: Array("]}".utf8))
        return body
    }
}

/// Builds the `/v1/track` body: the root fields and the stored event's fields in one object. The
/// event is spliced in as stored (its keys never overlap the root's), so its timestamp stays exact.
enum TrackBody {
    static func make(sentAtMillis: Int64,
                     identity: BatchIdentity,
                     deviceId: String,
                     context: [String: Any],
                     event: Data) -> Data? {
        guard var body = Envelope.make(sentAtMillis: sentAtMillis, identity: identity, deviceId: deviceId, context: context),
              body.last == UInt8(ascii: "}"),
              event.first == UInt8(ascii: "{"), event.count > 2 else { return nil }
        body.removeLast()
        body.append(UInt8(ascii: ","))
        body.append(event.dropFirst())
        return body
    }
}
