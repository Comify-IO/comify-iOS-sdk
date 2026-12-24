import ImageIO
import UIKit
import UserNotifications
import UserNotificationsUI

/// Carousel UI for the Notification Content Extension. Shows every image the
/// Notification Service Extension attached, as swipeable pages that also advance on their own.
///
/// ```swift
/// import ComifySDK
/// class NotificationViewController: ComifyNotificationContentViewController {}
/// ```
/// The extension's Info.plist `NSExtensionAttributes` need:
/// `UNNotificationExtensionCategory` = `COMIFY_CAROUSEL`,
/// `UNNotificationExtensionUserInteractionEnabled` = `YES` (swipe and tap),
/// `UNNotificationExtensionInitialContentSizeRatio` = `0.66`, and
/// `NSExtensionPrincipalClass` = `$(PRODUCT_MODULE_NAME).NotificationViewController` (no storyboard).
open class ComifyNotificationContentViewController: UIViewController, UNNotificationContentExtension {
    /// Seconds between automatic page changes; 0 turns auto-advance off.
    open var autoAdvanceInterval: TimeInterval { 3 }
    /// Height as a fraction of the width.
    open var aspectRatio: CGFloat { 0.66 }

    private let scrollView = UIScrollView()
    private let pageControl = UIPageControl()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var imageViews: [UIImageView] = []
    private var timer: Timer?
    private var isVisible = false
    private var userTookOver = false
    /// Width the pages were last laid out for; layout only repositions when it changes.
    private var laidOutWidth: CGFloat = 0
    private let loadQueue = DispatchQueue(label: "com.comify.carousel.load", qos: .userInitiated)

    /// The page actually on screen, derived from the scroll position.
    private var currentPage: Int {
        let width = scrollView.bounds.width
        guard width > 0, !imageViews.isEmpty else { return 0 }
        return min(max(Int((scrollView.contentOffset.x / width).rounded()), 0), imageViews.count - 1)
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        scrollView.isPagingEnabled = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.delegate = self
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        pageControl.hidesForSinglePage = true
        pageControl.isUserInteractionEnabled = false
        pageControl.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pageControl)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            pageControl.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pageControl.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        // A tap on the images opens the app like a tap on the notification (records push_opened).
        let tap = UITapGestureRecognizer(target: self, action: #selector(openApp))
        scrollView.addGestureRecognizer(tap)
    }

    open func didReceive(_ notification: UNNotification) {
        let attachments = notification.request.content.attachments
        spinner.startAnimating()
        // Decoding several full-size images (and GIF frames) is slow: keep it off the main thread.
        loadQueue.async { [weak self] in
            var budget = Self.decodeBudgetBytes
            let images = attachments.compactMap { Self.loadImage($0, budget: &budget) }
            DispatchQueue.main.async { self?.show(images) }
        }
    }

    private func show(_ images: [UIImage]) {
        spinner.stopAnimating()
        imageViews.forEach { $0.removeFromSuperview() }
        imageViews = images.map { image in
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            scrollView.addSubview(imageView)
            return imageView
        }
        pageControl.numberOfPages = imageViews.count
        pageControl.currentPage = 0
        laidOutWidth = 0  // force a layout pass for the new pages
        scrollView.contentOffset = .zero
        view.setNeedsLayout()
        view.layoutIfNeeded()
        startTimerIfVisible()
    }

    open override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        let height = (width * aspectRatio).rounded()
        if preferredContentSize.height != height {
            preferredContentSize = CGSize(width: width, height: height)
        }
        guard width > 0 else { return }
        // Re-lay out only when the size changes, keeping the page the user is on.
        let page = laidOutWidth > 0 ? Int((scrollView.contentOffset.x / laidOutWidth).rounded()) : 0
        for (index, imageView) in imageViews.enumerated() {
            imageView.frame = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: view.bounds.height)
        }
        scrollView.contentSize = CGSize(width: width * CGFloat(imageViews.count), height: view.bounds.height)
        if width != laidOutWidth {
            laidOutWidth = width
            scrollView.contentOffset = CGPoint(x: CGFloat(min(page, max(imageViews.count - 1, 0))) * width, y: 0)
        }
    }

    open override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        startTimerIfVisible()
    }

    open override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
        timer?.invalidate()
        timer = nil
    }

    // MARK: Paging

    /// Auto-advance runs only while the carousel is on screen and has a real width, and stops
    /// for good once the user swipes.
    private func startTimerIfVisible() {
        timer?.invalidate()
        timer = nil
        guard isVisible, !userTookOver, autoAdvanceInterval > 0, imageViews.count > 1 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: autoAdvanceInterval, repeats: true) { [weak self] _ in
            self?.advance()
        }
    }

    private func advance() {
        let width = scrollView.bounds.width
        guard imageViews.count > 1, width > 0, !scrollView.isDragging else { return }
        let next = (currentPage + 1) % imageViews.count
        scrollView.setContentOffset(CGPoint(x: CGFloat(next) * width, y: 0), animated: true)
    }

    @objc private func openApp() {
        extensionContext?.performNotificationDefaultAction()
    }

    // MARK: Attachments

    /// Longest side, in pixels, stills are decoded at (GIF frames at half). Decoding up to 10
    /// photos or long GIFs at full size can exceed the extension's memory limit, and the system
    /// then kills it.
    private static let maxPixelSize = 1200
    private static let maxGifFrames = 60
    /// Decoded bitmap memory for the whole carousel. A GIF gets only the frames that still fit
    /// (at least its first), so many large GIFs can't add up past the limit.
    private static let decodeBudgetBytes = 60 * 1_048_576

    /// Attachment files live outside the extension's sandbox: access must be requested.
    /// Animated GIFs keep their animation. Images are downsampled while decoding, and
    /// `budget` (bytes still allowed) is reduced by what was decoded.
    private static func loadImage(_ attachment: UNNotificationAttachment, budget: inout Int) -> UIImage? {
        let url = attachment.url
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        if CGImageSourceGetCount(source) > 1, let animated = animatedImage(from: source, budget: &budget) { return animated }
        guard let image = downsampled(source, index: 0, maxPixelSize: maxPixelSize) else { return nil }
        budget -= image.bytesPerRow * image.height
        return UIImage(cgImage: image)
    }

    private static func downsampled(_ source: CGImageSource, index: Int, maxPixelSize: Int) -> CGImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, index, options)
    }

    private static func animatedImage(from source: CGImageSource, budget: inout Int) -> UIImage? {
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        var frames: [UIImage] = []
        var duration: TimeInterval = 0
        // Animation frames are smaller than stills: many of them stay in memory at once.
        for index in 0..<min(count, maxGifFrames) {
            guard let cgImage = downsampled(source, index: index, maxPixelSize: maxPixelSize / 2) else { continue }
            let bytes = cgImage.bytesPerRow * cgImage.height
            if !frames.isEmpty && bytes > budget { break } // out of budget: keep the frames so far
            budget -= bytes
            frames.append(UIImage(cgImage: cgImage))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            duration += max(delay, 0.02)
        }
        return frames.isEmpty ? nil : UIImage.animatedImage(with: frames, duration: duration)
    }
}

extension ComifyNotificationContentViewController: UIScrollViewDelegate {
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        userTookOver = true
        timer?.invalidate()
        timer = nil
    }

    /// The dots always follow what is actually on screen (swipes and auto-advance alike).
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if pageControl.currentPage != currentPage { pageControl.currentPage = currentPage }
    }
}
