import Foundation
import UIKit

/// Foreground / background / protected-data notifications. Callbacks run on the main thread.
@available(iOSApplicationExtension, unavailable)
final class LifecycleObserver {
    var onForeground: (() -> Void)?
    var onBackground: (() -> Void)?
    var onProtectedDataAvailable: (() -> Void)?

    private var tokens: [NSObjectProtocol] = []

    func start() {
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.onForeground?()
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.onBackground?()
            },
            center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
                self?.onProtectedDataAvailable?()
            },
        ]
    }

    deinit {
        tokens.forEach(NotificationCenter.default.removeObserver)
    }
}
