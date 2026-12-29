import Foundation
import UniformTypeIdentifiers
import UserNotifications

/// Rich push for the Notification Service Extension: downloads the payload's media
/// (image, GIF, video, audio, or a carousel of images) and attaches it, and registers the
/// notification category for the payload's action buttons. Records no events.
///
/// ```swift
/// import ComifySDK
/// class NotificationService: ComifyNotificationService {}
/// ```
open class ComifyNotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?
    private var originalContent: UNNotificationContent?
    private var tasks: [URLSessionTask] = []
    private var finished = false
    /// Downloaded attachments by position in the payload, applied in order in `finish()`.
    private var downloaded: [Int: UNNotificationAttachment] = [:]

    private static let mediaSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Constants.Defaults.mediaDownloadTimeout
        configuration.timeoutIntervalForResource = Constants.Defaults.mediaDownloadTimeout
        return URLSession(configuration: configuration)
    }()

    open override func didReceive(_ request: UNNotificationRequest,
                                  withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        originalContent = request.content
        bestAttempt = request.content.mutableCopy() as? UNMutableNotificationContent

        guard let payload = request.content.userInfo[Constants.Push.payloadKey] as? [String: Any] else {
            return finish()
        }

        let group = DispatchGroup()
        // All items download in parallel; finish() attaches whatever arrived, in payload order.
        for (index, item) in RichMedia.items(in: payload).enumerated() {
            group.enter()
            downloadAttachment(url: item.url, mediaType: item.type, identifier: "\(Constants.Push.attachmentPrefix)\(index)") { [weak self] attachment in
                if let attachment, let self {
                    self.lock.lock()
                    self.downloaded[index] = attachment
                    self.lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .global(qos: .userInitiated)) { [weak self] in self?.finish() }
    }

    open override func serviceExtensionTimeWillExpire() {
        lock.lock()
        let running = tasks
        lock.unlock()
        running.forEach { $0.cancel() }
        finish(quick: true)
    }

    // MARK: Rich media

    private func downloadAttachment(url: URL, mediaType: String?, identifier: String,
                                    completion: @escaping (UNNotificationAttachment?) -> Void) {
        let task = Self.mediaSession.downloadTask(with: url) { location, response, error in
            guard let location, error == nil else {
                Logger.warn(.nse, "Media download failed: \(error?.localizedDescription ?? "no file")")
                return completion(nil)
            }
            // An error page (404, 500…) is not media.
            if let status = (response as? HTTPURLResponse)?.statusCode, !(200...299).contains(status) {
                Logger.warn(.nse, "Media download failed: HTTP \(status)")
                return completion(nil)
            }
            // iOS infers the attachment type from the file extension: rename before the temp file is removed.
            let ext = RichMedia.fileExtension(mediaType: RichMedia.resolvedType(payload: mediaType, response: response?.mimeType), url: url)
            let size = ((try? FileManager.default.attributesOfItem(atPath: location.path))?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0, size <= RichMedia.maxBytes(forExtension: ext) else {
                Logger.warn(.nse, "Media skipped: \(size) bytes is empty or over the iOS limit for .\(ext)")
                return completion(nil)
            }
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            do {
                try FileManager.default.moveItem(at: location, to: destination)
                var options: [AnyHashable: Any] = [:]
                if let type = UTType(filenameExtension: ext) {
                    options[UNNotificationAttachmentOptionsTypeHintKey] = type.identifier
                }
                completion(try UNNotificationAttachment(identifier: identifier, url: destination, options: options))
            } catch {
                // iOS moves the file away only when the attachment is created; otherwise remove it.
                try? FileManager.default.removeItem(at: destination)
                Logger.warn(.nse, "Attachment failed: \(error)")
                completion(nil)
            }
        }
        lock.lock()
        tasks.append(task)
        lock.unlock()
        task.resume()
    }

    /// Delivers the notification once. `quick` (time is running out) skips the button-category
    /// registration so the text and any attachments still show.
    private func finish(quick: Bool = false) {
        lock.lock()
        guard !finished else { return lock.unlock() }
        finished = true
        let attachments = downloaded.keys.sorted().compactMap { downloaded[$0] }
        let payload = originalContent?.userInfo[Constants.Push.payloadKey] as? [String: Any]
        let buttons = payload.map(PushPayload.buttons) ?? []
        let actionCategory = quick ? nil : payload.flatMap(PushPayload.actionCategoryIdentifier)
        if let bestAttempt {
            if !attachments.isEmpty { bestAttempt.attachments = attachments }
            if let actionCategory {
                // Buttons need their own category; they take precedence over the carousel.
                bestAttempt.categoryIdentifier = actionCategory
            } else if attachments.count >= 2 {
                // Two or more images: show them in the carousel (Notification Content Extension),
                // unless the server chose another category of its own.
                let category = bestAttempt.categoryIdentifier
                if category.isEmpty || category == Constants.Push.carouselCategory {
                    bestAttempt.categoryIdentifier = Constants.Push.carouselCategory
                }
            } else if bestAttempt.categoryIdentifier == Constants.Push.carouselCategory {
                // A carousel whose images mostly failed: the standard look (one image or text) beats
                // an empty carousel.
                bestAttempt.categoryIdentifier = ""
            }
        }
        let handler = contentHandler
        let content: UNNotificationContent? = bestAttempt ?? originalContent
        lock.unlock()
        guard let handler, let content else { return }
        if let actionCategory {
            Self.registerActionCategory(actionCategory, buttons: buttons) { handler(content) }
        } else {
            handler(content)
        }
    }

    // MARK: Action buttons

    /// Registers the category for this message's buttons before the notification is shown, keeping
    /// the app's own categories and the newest few Comify button categories (ids embed a
    /// time-ordered message id, so sorting by id keeps the most recent).
    private static func registerActionCategory(_ identifier: String, buttons: [PushPayload.Button],
                                               completion: @escaping () -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            let actions = buttons.map { button in
                UNNotificationAction(identifier: button.id, title: button.title,
                                     options: button.link != nil ? [.foreground] : [])
            }
            let category = UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: [], options: [])
            let prefix = Constants.Push.actionCategoryPrefix + "."
            var categories = existing.filter { !$0.identifier.hasPrefix(prefix) }
            let recent = existing
                .filter { $0.identifier.hasPrefix(prefix) && $0.identifier != identifier }
                .sorted { $0.identifier > $1.identifier }
                .prefix(9)
            categories.formUnion(recent)
            categories.insert(category)
            center.setNotificationCategories(categories)
            completion()
        }
    }
}
