import Foundation

/// Pure parsing for rich push media. Lives in Shared so it is extension-safe
/// and testable without the Notification Service Extension; `ComifyNotificationService` does
/// the downloading and attaching.
enum RichMedia {
    /// One media item from the `comify` payload.
    struct Item: Equatable {
        let url: URL
        let type: String?
    }

    /// `media` (carousel: list of URL strings or `{"url", "type"}` objects, capped) wins over
    /// the single `media_url` / `media_type`. Entries that are not https URLs are skipped.
    static func items(in payload: [String: Any]) -> [Item] {
        if let list = payload[Constants.Push.mediaList] as? [Any], !list.isEmpty {
            let items: [Item] = list.compactMap { entry in
                if let url = mediaURL(entry as? String) {
                    return Item(url: url, type: nil)
                }
                if let object = entry as? [String: Any], let url = mediaURL(object["url"] as? String) {
                    return Item(url: url, type: object["type"] as? String)
                }
                return nil
            }
            return Array(items.prefix(Constants.Defaults.carouselMaxItems))
        }
        if let url = mediaURL(payload[Constants.Push.mediaURL] as? String) {
            return [Item(url: url, type: payload[Constants.Push.mediaType] as? String)]
        }
        return []
    }

    /// Only https URLs with a host: a push can never make the extension read a local file
    /// (`file:`), inline data or plain http.
    static func mediaURL(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Largest file iOS attaches for this file extension: images 10 MB, audio 5 MB, video 50 MB.
    static func maxBytes(forExtension ext: String) -> Int64 {
        switch ext {
        case "mp3", "m4a", "wav", "aiff": return 5 * 1_048_576
        case "mp4", "mov", "mpg", "avi": return 50 * 1_048_576
        default: return 10 * 1_048_576
        }
    }

    /// Maps `media_type` (or the response MIME type) to a file extension iOS accepts for
    /// notification attachments: JPEG/PNG/GIF (10 MB), MP3/M4A/WAV/AIFF (5 MB), MP4/MPEG/AVI (50 MB).
    /// HEIC and WebP are not supported by iOS; such files fall through to the URL's extension and
    /// the notification is then shown as text only.
    static func fileExtension(mediaType: String?, url: URL) -> String {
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
        default:
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? "jpg" : ext
        }
    }
}
