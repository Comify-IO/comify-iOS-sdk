import Foundation

/// Pure parsing for rich push media. Lives in Shared so it is extension-safe
/// and testable without the Notification Service Extension; `ComifyNotificationService` does
/// the downloading and attaching.
package enum RichMedia {
    /// One media item from the `comify` payload.
    package struct Item: Equatable {
        package let url: URL
        package let type: String?
    }

    /// `carousel` gives one image per item; otherwise `media` `{"type", "url"}` is one attachment.
    /// URLs that are not https are skipped.
    package static func items(in payload: [String: Any]) -> [Item] {
        let carouselItems = PushPayload.carouselItems(payload)
        if !carouselItems.isEmpty {
            return carouselItems.map { Item(url: $0.image, type: "image") }
        }
        guard let media = payload[Constants.Push.media] as? [String: Any],
              let url = mediaURL(media[Constants.Push.mediaURL] as? String) else { return [] }
        return [Item(url: url, type: media[Constants.Push.mediaKind] as? String)]
    }

    /// The type to map to a file extension: a MIME type from the payload wins; a bare kind
    /// (`image`, `gif`, `video`, `audio`) defers to the server's MIME type when there is one.
    package static func resolvedType(payload: String?, response: String?) -> String? {
        if let payload, payload.contains("/") { return payload }
        return response ?? payload
    }

    /// Only https URLs with a host: a push can never make the extension read a local file
    /// (`file:`), inline data or plain http.
    package static func mediaURL(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Largest file iOS attaches for this file extension: images 10 MB, audio 5 MB, video 50 MB.
    package static func maxBytes(forExtension ext: String) -> Int64 {
        switch ext {
        case "mp3", "m4a", "wav", "aiff": return 5 * 1_048_576
        case "mp4", "mov", "mpg", "avi": return 50 * 1_048_576
        default: return 10 * 1_048_576
        }
    }

    /// Maps the media `type` (or the response MIME type) to a file extension iOS accepts for
    /// notification attachments: JPEG/PNG/GIF (10 MB), MP3/M4A/WAV/AIFF (5 MB), MP4/MPEG/AVI (50 MB).
    /// HEIC and WebP are not supported by iOS; such files fall through to the URL's extension and
    /// the notification is then shown as text only.
    package static func fileExtension(mediaType: String?, url: URL) -> String {
        // Strip parameters such as "; charset=…".
        let type = mediaType?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        switch type {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "video/mp4", "video/mpeg4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/mpeg", "video/mpg": return "mpg"
        case "video/x-msvideo", "video/avi": return "avi"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac": return "m4a"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/aiff", "audio/x-aiff": return "aiff"
        // Payload v1 kinds: the URL's extension when it is one iOS accepts, else the usual one.
        case "image": return extensionIfAllowed(url, in: ["jpg", "jpeg", "png", "gif"]) ?? "jpg"
        case "gif": return "gif"
        case "video": return extensionIfAllowed(url, in: ["mp4", "mov", "mpg", "avi"]) ?? "mp4"
        case "audio": return extensionIfAllowed(url, in: ["mp3", "m4a", "wav", "aiff"]) ?? "mp3"
        default:
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? "jpg" : ext
        }
    }

    private static func extensionIfAllowed(_ url: URL, in allowed: Set<String>) -> String? {
        let ext = url.pathExtension.lowercased()
        return allowed.contains(ext) ? ext : nil
    }
}

/// Reads the `comify` object of a push (payload v1): ids, link, carousel and action buttons.
package enum PushPayload {
    package struct Button: Equatable {
        package let id: String
        package let title: String
        /// Where the button takes the user; nil means "handle in the background, don't open the app".
        package let link: URL?
    }

    package static func messageId(_ payload: [String: Any]) -> String? {
        payload[Constants.Push.id] as? String
    }

    package static func campaignId(_ payload: [String: Any]) -> String? {
        payload[Constants.Push.campaign] as? String
    }

    package static func deepLink(_ payload: [String: Any]) -> URL? {
        (payload[Constants.Push.link] as? String).flatMap(URL.init(string:))
    }

    /// Buttons with an id and a title, in payload order, at most `maxButtons`.
    package static func buttons(_ payload: [String: Any]) -> [Button] {
        guard let list = payload[Constants.Push.buttons] as? [[String: Any]] else { return [] }
        let buttons: [Button] = list.compactMap { entry in
            guard let id = entry[Constants.Push.buttonId] as? String, !id.isEmpty,
                  let title = entry[Constants.Push.buttonTitle] as? String, !title.isEmpty else { return nil }
            return Button(id: id, title: title, link: (entry[Constants.Push.buttonLink] as? String).flatMap(URL.init(string:)))
        }
        return Array(buttons.prefix(Constants.Push.maxButtons))
    }

    package struct CarouselItem: Equatable {
        package let image: URL
        package let title: String?
        package let link: URL?
    }

    /// Carousel items with an https image, in payload order, capped. Positions in this list are the
    /// attachment and action positions used by both extensions and the app.
    package static func carouselItems(_ payload: [String: Any]) -> [CarouselItem] {
        guard let list = payload[Constants.Push.carousel] as? [[String: Any]] else { return [] }
        let items: [CarouselItem] = list.compactMap { entry in
            guard let image = RichMedia.mediaURL(entry[Constants.Push.carouselImage] as? String) else { return nil }
            let title = (entry[Constants.Push.carouselTitle] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return CarouselItem(image: image, title: title,
                                link: (entry[Constants.Push.carouselLink] as? String).flatMap(URL.init(string:)))
        }
        return Array(items.prefix(Constants.Defaults.carouselMaxItems))
    }

    /// Category identifier for a push with buttons; nil without buttons. Includes the message id
    /// so two notifications with different buttons never share one category.
    package static func actionCategoryIdentifier(_ payload: [String: Any]) -> String? {
        guard !buttons(payload).isEmpty else { return nil }
        let suffix = messageId(payload) ?? buttons(payload).map(\.id).joined(separator: "-")
        return "\(Constants.Push.actionCategoryPrefix).\(suffix)"
    }
}

/// Hands a carousel image tap from the Notification Content Extension to the app. The extension
/// can't open URLs, and the default action it triggers carries no data, so it leaves the tapped
/// position in the App Group both share; the app takes it when the tap arrives. Without an App
/// Group (or on any failure) the app falls back to the push's `link`.
package enum CarouselTap {
    private static let notificationKey = "notification"
    private static let positionKey = "position"
    private static let timeKey = "time"

    /// Extension side. Returns false when the App Group isn't available.
    @discardableResult
    package static func save(position: Int, notificationId: String, appGroup: String, now: Date = Date()) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroup) else { return false }
        defaults.set([notificationKey: notificationId, positionKey: position, timeKey: now.timeIntervalSince1970],
                     forKey: Constants.Push.carouselTapKey)
        return true
    }

    /// App side: the position tapped in this notification, if recent. The record is removed, so a
    /// later tap on the same notification without an image falls back to the push's link.
    package static func take(notificationId: String, appGroup: String, now: Date = Date()) -> Int? {
        guard let defaults = UserDefaults(suiteName: appGroup),
              let record = defaults.dictionary(forKey: Constants.Push.carouselTapKey) else { return nil }
        guard record[notificationKey] as? String == notificationId else { return nil }
        defaults.removeObject(forKey: Constants.Push.carouselTapKey)
        guard let position = record[positionKey] as? Int, let time = record[timeKey] as? Double,
              abs(now.timeIntervalSince1970 - time) <= Constants.Push.carouselTapMaxAge else { return nil }
        return position
    }
}
