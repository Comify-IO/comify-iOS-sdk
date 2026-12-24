import Foundation

enum Backoff {
    /// `min(2^attempts × 2 s, 10 min)` ± 25% jitter, never shorter than `Retry-After`.
    static func delay(attempts: Int, retryAfter: TimeInterval?, jitter: Double) -> TimeInterval {
        let exponent = Double(min(max(attempts, 0), 30))
        let base = min(Constants.Defaults.backoffBase * pow(2, exponent), Constants.Defaults.backoffCap)
        let jittered = base * (1 + Constants.Defaults.backoffJitter * jitter.clamped(to: -1...1))
        return max(jittered, retryAfter ?? 0)
    }

    /// Longest deadline that can legitimately be stored; anything later means the clock moved.
    static let maxWindow = max(Constants.Defaults.backoffCap * (1 + Constants.Defaults.backoffJitter),
                               Constants.Defaults.retryAfterCap)
}

/// Reads batches from the DB and sends them to the server; applies the response policy,
/// backoff and poison-batch rules. Runs only on the core queue.
@available(iOSApplicationExtension, unavailable)
final class BatchDispatcher {
    enum Trigger: String {
        case count, timer, background, foreground, connectivity, manual, initialize, retry, identity
    }

    struct Dependencies {
        let queue: DispatchQueue
        let storage: StorageController
        let network: Network
        let clock: Clock
        let config: () -> ResolvedConfig?
        let isOptedOut: () -> Bool
        /// nil while device_id is unavailable (Keychain locked): sending waits.
        let deviceInfo: () -> DeviceInfo?
        /// Called when events are queued but none can be sent yet (no anonymous ID).
        let requestAnonymousId: () -> Void
        /// True when the collector doesn't issue anonymous IDs (501): signed-in events are then
        /// sent with their userId alone instead of waiting for an anonymous ID.
        let allowUserOnly: () -> Bool
        let connectivity: () -> ConnectivityMonitor.Status
    }

    private let deps: Dependencies
    private var inFlight: URLSessionTask?
    private var retryWork: DispatchWorkItem?
    private var timer: DispatchSourceTimer?
    private var idleWaiters: [() -> Void] = []
    private(set) var isForeground = true
    /// Injectable for tests; returns a value in -1...1.
    var jitter: () -> Double = { Double.random(in: -1...1) }

    private var queue: DispatchQueue { deps.queue }
    private var db: EventDatabase { deps.storage.database }

    init(_ dependencies: Dependencies) {
        self.deps = dependencies
    }

    var hasRequestInFlight: Bool { inFlight != nil }

    // MARK: Triggers

    func flush(_ trigger: Trigger) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard inFlight == nil else { return } // the in-flight completion continues the loop
        guard let config = deps.config(), !deps.isOptedOut(), deps.storage.ensureOpen() else { return finishIdle() }

        let now = deps.clock.now().timeIntervalSince1970
        guard passesGates(trigger: trigger, now: now) else { return finishIdle() }
        guard let device = deps.deviceInfo() else {
            Logger.debug(.dispatcher, "device_id unavailable; flush deferred")
            return finishIdle()
        }

        let maxBytes = currentMaxBatchBytes(now: now)
        guard let next = deps.storage.perform("fetch", {
            try $0.fetchNextBatch(limit: config.batchSize, maxBytes: maxBytes, allowUserOnly: deps.allowUserOnly())
        }) else { return finishIdle() }
        guard let (identity, fetched) = next, !fetched.isEmpty else {
            // Nothing sendable: either the queue is empty, or its events still wait for an
            // anonymous ID.
            let pending = deps.storage.perform("count") { try $0.pendingCount() } ?? 0
            if pending == 0 {
                stopTimer()
            } else {
                Logger.debug(.dispatcher, "\(pending) event(s) wait for an anonymous ID")
                deps.requestAnonymousId()
            }
            return finishIdle()
        }
        var rows = fetched

        // Quarantine rows that are not valid JSON so they never block the queue.
        let invalid = rows.filter { (try? JSONSerialization.jsonObject(with: $0.payload)) == nil }
        if !invalid.isEmpty {
            Logger.error(.dispatcher, "Quarantining \(invalid.count) unreadable row(s)")
            let removed: Void? = deps.storage.perform("quarantine") { db in
                try db.delete(ids: invalid.map(\.id))
                try db.addDropped(invalid.count)
            }
            let bad = Set(invalid.map(\.id))
            rows.removeAll { bad.contains($0.id) }
            if rows.isEmpty {
                // Look again only if the bad rows are gone; otherwise the same rows would come back forever.
                return removed != nil ? flush(trigger) : finishIdle()
            }
        }

        send(rows, identity: identity, device: device, config: config, trigger: trigger)
    }

    /// Flushes and calls `completion` once the dispatcher is idle (used by background tasks).
    func flushThenNotify(_ trigger: Trigger, completion: @escaping () -> Void) {
        idleWaiters.append(completion)
        flush(trigger)
    }

    func connectivityRestored() {
        if (try? db.metaBool(Constants.Meta.lastErrorWasNetwork)) == true {
            _ = deps.storage.perform("clear backoff") { try $0.setMeta(Constants.Meta.backoffUntil, nil) }
            retryWork?.cancel()
        }
        flush(.connectivity)
    }

    func cancelInFlight() {
        inFlight?.cancel()
    }

    // MARK: Timer (foreground only, only while events are pending)

    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        if !foreground { stopTimer() }
    }

    func notePending() {
        guard isForeground, timer == nil, let config = deps.config() else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        // Leeway lets iOS batch wakeups; 10% of the interval (max 1 s) so a short interval stays short.
        let leeway = DispatchTimeInterval.milliseconds(Int(min(config.flushInterval * 100, 1000)))
        source.schedule(deadline: .now() + config.flushInterval, repeating: config.flushInterval, leeway: leeway)
        source.setEventHandler { [weak self] in self?.flush(.timer) }
        source.resume()
        timer = source
    }

    func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    // MARK: Sending

    private func send(_ rows: [StoredRow], identity: BatchIdentity, device: DeviceInfo, config: ResolvedConfig, trigger: Trigger) {
        let ids = rows.map(\.id)
        let batchId = UUID().uuidString.lowercased()
        let dropped = (try? db.metaInt(Constants.Meta.droppedEvents)) ?? 0
        let dbReset = (try? db.metaBool(Constants.Meta.dbReset)) ?? false
        // Batch-level SDK fields, under root context.raw next to the device fields.
        let batchFields: [String: Any] = [
            "batchId": batchId,
            "droppedEvents": dropped,
            "dbReset": dbReset,
            "payloadV": Constants.payloadVersion,
        ]

        guard deps.storage.perform("mark in flight", { try $0.markInFlight(ids: ids, batchId: batchId) }) != nil,
              let body = BatchBody.make(
                sentAtMillis: deps.clock.nowMillis,
                identity: identity,
                deviceId: device.deviceId,
                context: device.collectorContext(batchFields: batchFields),
                events: rows.map(\.payload)
              ) else {
            _ = deps.storage.perform("revert") { try $0.markPending(ids: ids) }
            return finishIdle()
        }

        let context = BatchContext(batchId: batchId,
                                   ids: ids,
                                   identity: identity,
                                   oldestCreatedAt: rows.map(\.createdAt).min() ?? deps.clock.nowMillis,
                                   payloadBytes: rows.reduce(0) { $0 + $1.sizeBytes },
                                   droppedSent: dropped,
                                   dbResetSent: dbReset,
                                   trigger: trigger)
        Logger.info(.dispatcher, "Sending batch \(batchId): \(rows.count) event(s), \(body.count) bytes (\(trigger.rawValue))")
        inFlight = deps.network.send(body: body, requestId: batchId, baseURL: config.baseURL,
                                     writeKey: config.writeKey) { [weak self] result in
            self?.queue.async { self?.handle(result, context) }
        }
    }

    private struct BatchContext {
        let batchId: String
        /// Row ids in the order the events appear in `batch` (so `details[].index` maps back).
        let ids: [Int64]
        let identity: BatchIdentity
        let oldestCreatedAt: Int64
        /// Sum of event payload sizes (what `fetchNextBatch(maxBytes:)` limits), excluding the envelope.
        let payloadBytes: Int
        let droppedSent: Int
        let dbResetSent: Bool
        let trigger: Trigger
    }

    private func handle(_ result: SendResult, _ batch: BatchContext) {
        inFlight = nil
        if deps.isOptedOut() {
            _ = deps.storage.perform("opt-out purge") { try $0.deleteAll() }
            return finishIdle()
        }
        let now = deps.clock.now().timeIntervalSince1970

        switch result {
        case .success(let accepted, let mute):
            _ = deps.storage.perform("ack") { db in
                try db.delete(ids: batch.ids)
                try db.setMeta(Constants.Meta.batchAttempts, nil)
                try db.setMeta(Constants.Meta.backoffUntil, nil)
                try db.setMeta(Constants.Meta.lastErrorWasNetwork, nil)
                // Clear only what this batch reported, so retries never double-count.
                let current = try db.metaInt(Constants.Meta.droppedEvents) ?? 0
                try db.setMeta(Constants.Meta.droppedEvents, int: current > batch.droppedSent ? current - batch.droppedSent : nil)
                if batch.dbResetSent { try db.setMeta(Constants.Meta.dbReset, bool: false) }
                if let mute { try db.setMeta(Constants.Meta.muteUntil, double: now + mute) }
            }
            let userInfo: [String: Any] = [Comify.BatchDeliveredKey.batchId: batch.batchId,
                                           Comify.BatchDeliveredKey.eventCount: batch.ids.count,
                                           Comify.BatchDeliveredKey.acceptedCount: accepted]
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Comify.batchDeliveredNotification, object: nil, userInfo: userInfo)
            }
            if let mute {
                Logger.warn(.dispatcher, "Server muted sending for \(Int(mute))s")
                return finishIdle()
            }
            flush(batch.trigger)

        case .invalidEvents(let indices):
            // All or nothing: nothing was stored. Drop only the events the server named and send
            // the rest again; retrying the bad ones unchanged would fail the same way.
            let bad = Set(indices.filter { batch.ids.indices.contains($0) }.map { batch.ids[$0] })
            let doomed = bad.isEmpty ? batch.ids : batch.ids.filter { bad.contains($0) }
            Logger.error(.dispatcher, "Server rejected \(doomed.count) invalid event(s) (indices \(indices)); dropped, resending the rest")
            _ = deps.storage.perform("invalid events") { db in
                try db.delete(ids: doomed)
                try db.addDropped(doomed.count)
                try db.markPending(ids: batch.ids.filter { !bad.contains($0) && !bad.isEmpty })
            }
            flush(batch.trigger)

        case .tooLarge:
            _ = deps.storage.perform("413") { db in
                if batch.ids.count == 1 {
                    Logger.error(.dispatcher, "Single event too large for server (413); dropped")
                    try db.delete(ids: batch.ids)
                    try db.addDropped(1)
                } else {
                    try db.markPending(ids: batch.ids)
                    // Strictly below this batch's payload bytes, so the next fetch returns fewer
                    // rows; repeated 413s shrink to a single row, which is then dropped.
                    let halved = max(1, (batch.payloadBytes - 1) / 2)
                    try db.setMeta(Constants.Meta.maxBatchBytes, int: halved)
                    try db.setMeta(Constants.Meta.maxBatchBytesSetAt, double: now)
                    Logger.warn(.dispatcher, "413: batch byte limit lowered to \(halved)")
                }
            }
            flush(batch.trigger)

        case .permanentFailure(let status, let code):
            Logger.error(.dispatcher, "Server rejected batch (HTTP \(status) \(code ?? "")); dropping \(batch.ids.count) event(s)")
            _ = deps.storage.perform("drop") { db in
                try db.delete(ids: batch.ids)
                try db.addDropped(batch.ids.count)
            }
            flush(batch.trigger)

        case .authFailure(let status, let code):
            pauseForAuth(batch, status: status, code: code, now: now)
            finishIdle()

        case .retryable(let retryAfter, let isNetworkError):
            handleRetryable(batch, retryAfter: retryAfter, isNetworkError: isNetworkError, now: now)

        case .cancelled:
            _ = deps.storage.perform("cancel") { try $0.markPending(ids: batch.ids) }
            finishIdle()
        }
    }

    private func pauseForAuth(_ batch: BatchContext, status: Int, code: String?, now: TimeInterval) {
        Logger.error(.dispatcher, "Request refused (HTTP \(status) \(code ?? "")); pausing for 1h or until foreground. Check the write key and the source's verify mode.")
        _ = deps.storage.perform("auth pause") { db in
            try db.markPending(ids: batch.ids)
            try db.setMeta(Constants.Meta.authPausedUntil, double: now + Constants.Defaults.authPause)
        }
    }

    private func handleRetryable(_ batch: BatchContext, retryAfter: TimeInterval?, isNetworkError: Bool, now: TimeInterval) {
        let outcome: (poisoned: Bool, delay: TimeInterval)? = deps.storage.perform("retryable") { db in
            try db.markPending(ids: batch.ids)
            let attempts = (try db.metaInt(Constants.Meta.batchAttempts) ?? 0) + 1
            try db.setMeta(Constants.Meta.lastErrorWasNetwork, bool: isNetworkError)

            let ageSeconds = now - Double(batch.oldestCreatedAt) / 1000
            if attempts >= Constants.Defaults.poisonAttempts && ageSeconds > Constants.Defaults.poisonAge {
                try db.delete(ids: batch.ids)
                try db.addDropped(batch.ids.count)
                try db.setMeta(Constants.Meta.batchAttempts, nil)
                try db.setMeta(Constants.Meta.backoffUntil, nil)
                return (true, 0)
            }
            try db.setMeta(Constants.Meta.batchAttempts, int: attempts)
            let delay = Backoff.delay(attempts: attempts, retryAfter: retryAfter, jitter: jitter())
            try db.setMeta(Constants.Meta.backoffUntil, double: now + delay)
            return (false, delay)
        }
        guard let outcome else { return finishIdle() }
        if outcome.poisoned {
            Logger.error(.dispatcher, "Poison batch: \(batch.ids.count) event(s) dropped after \(Constants.Defaults.poisonAttempts) attempts / 24h")
            return flush(batch.trigger)
        }
        Logger.info(.dispatcher, "Send failed (\(isNetworkError ? "network" : "server")); retrying in \(Int(outcome.delay))s")
        scheduleRetry(after: outcome.delay)
        finishIdle()
    }

    // MARK: Gates

    /// Mute, auth pause, backoff and the connectivity hint. Deadlines further out than their
    /// maximum mean the device clock moved, so they are discarded.
    private func passesGates(trigger: Trigger, now: TimeInterval) -> Bool {
        let gates = deps.storage.perform("gates") { db -> Bool in
            if let mute = try db.metaDouble(Constants.Meta.muteUntil) {
                if mute - now > Constants.Defaults.maxMute || mute <= now {
                    try db.setMeta(Constants.Meta.muteUntil, nil)
                } else {
                    return false
                }
            }
            if trigger == .foreground { try db.setMeta(Constants.Meta.authPausedUntil, nil) }
            if let paused = try db.metaDouble(Constants.Meta.authPausedUntil) {
                if paused - now > Constants.Defaults.authPause || paused <= now {
                    try db.setMeta(Constants.Meta.authPausedUntil, nil)
                } else {
                    return false
                }
            }
            if let backoff = try db.metaDouble(Constants.Meta.backoffUntil) {
                if backoff - now > Backoff.maxWindow || backoff <= now {
                    try db.setMeta(Constants.Meta.backoffUntil, nil)
                } else {
                    scheduleRetry(after: backoff - now)
                    return false
                }
            }
            return true
        }
        guard gates == true else { return false }
        if trigger == .timer && deps.connectivity() == .unsatisfied { return false }
        return true
    }

    private func currentMaxBatchBytes(now: TimeInterval) -> Int {
        deps.storage.perform("max bytes") { db -> Int in
            guard let stored = try db.metaInt(Constants.Meta.maxBatchBytes) else { return Constants.Defaults.maxBatchBytes }
            let setAt = try db.metaDouble(Constants.Meta.maxBatchBytesSetAt) ?? 0
            if now - setAt > Constants.Defaults.batchBytesResetInterval || setAt > now {
                try db.setMeta(Constants.Meta.maxBatchBytes, nil)
                try db.setMeta(Constants.Meta.maxBatchBytesSetAt, nil)
                return Constants.Defaults.maxBatchBytes
            }
            return stored
        } ?? Constants.Defaults.maxBatchBytes
    }

    private func scheduleRetry(after delay: TimeInterval) {
        retryWork?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.flush(.retry) }
        retryWork = item
        queue.asyncAfter(deadline: .now() + max(delay, 0.05), execute: item)
    }

    private func finishIdle() {
        let waiters = idleWaiters
        idleWaiters.removeAll()
        waiters.forEach { $0() }
    }
}
