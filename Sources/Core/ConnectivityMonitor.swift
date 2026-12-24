import Foundation
import Network

/// Wraps NWPathMonitor. A hint only, never a gate on recording.
final class ConnectivityMonitor {
    enum Status: Equatable { case unknown, satisfied, unsatisfied }

    struct Snapshot: Equatable {
        var status: Status = .unknown
        var networkType = "unknown"
        var isConstrained = false
        var isExpensive = false
    }

    private let queue: DispatchQueue
    private var monitor: NWPathMonitor?
    private var debounce: DispatchWorkItem?
    /// Read and written on `queue` only.
    private(set) var snapshot = Snapshot()
    /// Called on `queue`, debounced, when the path becomes satisfied.
    var onRestored: (() -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handle(path)
        }
        monitor.start(queue: queue)
        self.monitor = monitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }

    private func handle(_ path: NWPath) {
        let previous = snapshot.status
        snapshot = Snapshot(
            status: path.status == .satisfied ? .satisfied : .unsatisfied,
            networkType: Self.networkType(path),
            isConstrained: path.isConstrained,
            isExpensive: path.isExpensive
        )
        Logger.debug(.network, "Network path: \(snapshot.networkType) \(snapshot.status)")
        guard previous != .satisfied, snapshot.status == .satisfied else { return }
        debounce?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.onRestored?() }
        debounce = item
        queue.asyncAfter(deadline: .now() + Constants.Defaults.pathDebounce, execute: item)
    }

    private static func networkType(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "none" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "wired" }
        return "other"
    }
}
