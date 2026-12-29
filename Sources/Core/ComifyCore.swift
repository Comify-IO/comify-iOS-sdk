import Foundation
import UIKit
import UserNotifications

/// Internal engine behind the `Comify` facade. All state lives on one serial queue.
@available(iOSApplicationExtension, unavailable)
final class ComifyCore {
    struct Environment {
        var storageDirectory: URL
        var defaults: UserDefaults
        var keychain: DeviceIdStorage
        /// Keychain item of the retired comify_id; deleted at initialize.
        var legacyComifyIdKeychain: DeviceIdStorage
        var session: URLSession?
        var clock: Clock
        /// Lifecycle notifications + NWPathMonitor. Off in unit tests.
        var observeSystem: Bool

        static var live: Environment {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return Environment(
                storageDirectory: support.appendingPathComponent(Constants.Storage.directoryName, isDirectory: true),
                defaults: .standard,
                keychain: KeychainStore(),
                legacyComifyIdKeychain: KeychainStore(account: Constants.Storage.legacyKeychainComifyIdAccount),
                session: nil,
                clock: .system,
                observeSystem: true
            )
        }
    }

    static let shared = ComifyCore(environment: .live)

    let queue = DispatchQueue(label: "com.comify.core", qos: .utility)
    let environment: Environment
    let storage: StorageController
    let identity: IdentityStore
    let deviceContext = DeviceContext()
    let connectivity: ConnectivityMonitor
    let network: Network
    private(set) lazy var dispatcher = makeDispatcher()
    /// Created in `init`, not lazily: it is reached from the host's thread (Comify.push) and from
    /// `queue`, and a Swift `lazy` initialised from two threads at once can crash.
    let push = PushHandler()
    private var lifecycle: LifecycleObserver?

    private(set) var config: ResolvedConfig?
    private var pendingInserts: [NewRow] = []
    private var commitScheduled = false
    private var memoryDropped = 0
    /// Set by 501 id_issuing_disabled: no more anonymous ID requests until the next launch.
    private var anonymousIdDisabled = false
    /// Anonymous ID fetch state; all on `queue`. `anonymousIdGeneration` changes on logout so a
    /// response requested before logout is never stored as the post-logout ID.
    private var anonymousIdTask: URLSessionTask?
    private var anonymousIdAttempts = 0
    private var anonymousIdBackoffUntil: TimeInterval = 0
    private var anonymousIdRetry: DispatchWorkItem?
    private var anonymousIdGeneration = 0

    init(environment: Environment) {
        self.environment = environment
        storage = StorageController(directory: environment.storageDirectory)
        identity = IdentityStore(defaults: environment.defaults, keychain: environment.keychain)
        connectivity = ConnectivityMonitor(queue: queue)
        network = Network(session: environment.session)
        push.core = self
    }

    var clock: Clock { environment.clock }

    // MARK: Values for public getters (any thread, never waits for `queue`)
    //
    // Public getters must not `queue.sync`: the SDK writes UserDefaults on `queue`, and that write
    // notifies observers such as SwiftUI's @AppStorage on the same thread. If the main thread is
    // inside a SwiftUI update and waits for `queue`, the two wait for each other (white screen).

    private let publicLock = NSLock()
    private var publicOptOutDefault = false
    private var publicDeviceId: String?

    /// Opt-out state from UserDefaults (thread-safe) and the config default.
    var publicIsOptedOut: Bool {
        publicLock.lock()
        let fallback = publicOptOutDefault
        publicLock.unlock()
        return environment.defaults.object(forKey: Constants.DefaultsKey.optedOut) as? Bool ?? fallback
    }

    /// The device id as stored (Keychain, else its UserDefaults copy). Read-only: a missing id is
    /// created on `queue`, never here.
    var publicDeviceIdValue: String? {
        publicLock.lock()
        let cached = publicDeviceId
        publicLock.unlock()
        if let cached { return cached }
        // The Keychain is a cross-process call: made outside the lock so `isOptedOut` never waits on it.
        if case .found(let id) = environment.keychain.read() {
            publicLock.lock()
            publicDeviceId = id
            publicLock.unlock()
            return id
        }
        return environment.defaults.string(forKey: Constants.DefaultsKey.deviceIdFallback)
    }
    var isOptedOut: Bool { identity.isOptedOut(default: config?.optOutByDefault ?? false) }
    /// Server-issued anonymous ID for the configured write key, or nil. Must be called on `queue`.
    var anonymousId: String? {
        guard let writeKey = config?.writeKey else { return nil }
        return identity.anonymousId(writeKey: writeKey)
    }

    // MARK: Initialize

    func initialize(_ clientConfig: ComifyConfig) {
        let resolved = clientConfig.resolved()
        Logger.level = resolved.logLevel
        publicLock.lock()
        publicOptOutDefault = resolved.optOutByDefault
        publicLock.unlock()
        push.appGroup = resolved.appGroup
        if environment.observeSystem {
            runOnMain { self.deviceContext.captureMainThreadValues() }
        }
        queue.async { [self] in
            guard config == nil else {
                Logger.warn(.core, "Comify.initialize called more than once; ignoring")
                return
            }
            config = resolved
            Logger.info(.core, "Initializing Comify SDK \(Constants.sdkVersion) with write key \(Logger.redact(resolved.writeKey))")
            IdentityStore.removeLegacyComifyId(defaults: environment.defaults, keychain: environment.legacyComifyIdKeychain)
            // Boot data is no longer sent (Apple's 35F9.1: boot time must not leave the device).
            environment.defaults.removeObject(forKey: Constants.DefaultsKey.legacyBootId)
            environment.defaults.removeObject(forKey: Constants.DefaultsKey.legacyLastUptime)

            if storage.ensureOpen() {
                _ = storage.perform("recover in-flight") { try $0.resetInFlight() }
            }
            if isOptedOut {
                purgeAllData()
            }

            loadFirstSeenAt()

            if resolved.trackLifecycleEvents && !isOptedOut {
                let installed = environment.defaults.bool(forKey: Constants.DefaultsKey.installed)
                environment.defaults.set(true, forKey: Constants.DefaultsKey.installed)
                enqueue(.lifecycle, installed ? EventName.appLaunched : EventName.appInstalled, nil, .capture(clock))
            }
            push.loadStoredToken()

            if environment.observeSystem {
                connectivity.onRestored = { [weak self] in
                    self?.fetchAnonymousIdIfNeeded(force: true)
                    self?.dispatcher.connectivityRestored()
                }
                connectivity.start()
                refreshPushPermission()
                deviceContext.resolveInstallSource()
                push.registerCarouselCategory()
                runOnMain { self.startLifecycleObserver() }
            }
            fetchAnonymousIdIfNeeded()
            commitPending()
            dispatcher.flush(.initialize)
        }
    }

    // MARK: Anonymous ID (server-issued)

    /// The anonymous session that needs an ID next: the oldest session with events still waiting
    /// for one (in memory or on disk), else the current session if it has none yet and no logout
    /// is pending (logout makes the next ID wait for the next tracked event). Must be called on `queue`.
    private func epochNeedingAnonymousId() -> Int? {
        let inMemory = pendingInserts.filter { $0.anonymousId == nil }.map(\.anonymousEpoch).min()
        let onDisk = storage.perform("epoch awaiting id") { try $0.oldestEpochAwaitingAnonymousId() } ?? nil
        if let waiting = [inMemory, onDisk].compactMap({ $0 }).min() { return waiting }
        if anonymousId == nil && !identity.anonymousIdRotationPending { return identity.anonymousEpoch }
        return nil
    }

    /// Asks the collector for an anonymous ID: at first launch, for events still waiting for one,
    /// and after a logout once the next event is tracked. The ID belongs to the anonymous session
    /// that asked for it, so a reply arriving after a logout goes to the pre-logout events only.
    /// Skipped while opted out, without a write key, or after a 501. Retries with the batch backoff
    /// curve (honouring Retry-After); 401/403 pauses until the next foreground. Must be called on `queue`.
    func fetchAnonymousIdIfNeeded(force: Bool = false) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let config, !config.writeKey.isEmpty, !isOptedOut, !anonymousIdDisabled, anonymousIdTask == nil,
              let epoch = epochNeedingAnonymousId() else { return }
        let writeKey = config.writeKey
        let now = clock.now().timeIntervalSince1970
        if !force && anonymousIdBackoffUntil > now && anonymousIdBackoffUntil - now <= Backoff.maxWindow { return }
        anonymousIdRetry?.cancel()
        let generation = anonymousIdGeneration
        Logger.info(.core, "Requesting anonymous ID for session \(epoch) (attempt \(anonymousIdAttempts + 1))")
        anonymousIdTask = network.fetchAnonymousId(baseURL: config.baseURL, writeKey: writeKey) { [weak self] result in
            self?.queue.async { self?.handleAnonymousId(result, writeKey: writeKey, generation: generation, epoch: epoch) }
        }
    }

    private func handleAnonymousId(_ result: AnonymousIdResult, writeKey: String, generation: Int, epoch: Int) {
        anonymousIdTask = nil
        guard generation == anonymousIdGeneration, !isOptedOut, config?.writeKey == writeKey else { return }
        switch result {
        case .success(let id):
            // The current session keeps the ID for future events; an older session (logged out
            // since the request) only gets it on its waiting events.
            if epoch == identity.anonymousEpoch { identity.setAnonymousId(id, writeKey: writeKey) }
            anonymousIdAttempts = 0
            anonymousIdBackoffUntil = 0
            for index in pendingInserts.indices
            where pendingInserts[index].anonymousId == nil && pendingInserts[index].anonymousEpoch == epoch {
                pendingInserts[index].anonymousId = id
            }
            let stamped = storage.perform("assign anonymous id") { try $0.assignAnonymousId(id, epoch: epoch) }
            Logger.info(.core, "Anonymous ID issued for session \(epoch): \(id); \(stamped ?? 0) waiting event(s) stamped")
            // Another session may still be waiting. Not after a failed write: the same session
            // would still look unserved and be asked for again at once.
            if stamped != nil { fetchAnonymousIdIfNeeded() }
            dispatcher.flush(.identity)
        case .authFailure(let status):
            // Paused like a rejected batch, so a wrong key can't cause a request per event; the
            // next foreground forces a retry.
            anonymousIdBackoffUntil = clock.now().timeIntervalSince1970 + Constants.Defaults.authPause
            Logger.error(.core, "Anonymous ID request rejected (HTTP \(status)); check writeKey")
        case .disabled:
            // 501: the collector doesn't issue IDs. Signed-out events stay queued; signed-in
            // events go out with their userId alone.
            anonymousIdDisabled = true
            Logger.error(.core, "Collector has ID issuing turned off (501); not asking again until next launch")
            dispatcher.flush(.identity)
        case .cancelled:
            break
        case .retryable(let retryAfter):
            anonymousIdAttempts += 1
            let delay = Backoff.delay(attempts: anonymousIdAttempts, retryAfter: retryAfter, jitter: Double.random(in: -1...1))
            anonymousIdBackoffUntil = clock.now().timeIntervalSince1970 + delay
            Logger.warn(.core, "Anonymous ID request failed; retrying in \(Int(delay))s")
            let item = DispatchWorkItem { [weak self] in self?.fetchAnonymousIdIfNeeded(force: true) }
            anonymousIdRetry = item
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func cancelAnonymousIdFetch() {
        anonymousIdGeneration += 1
        anonymousIdTask?.cancel()
        anonymousIdTask = nil
        anonymousIdRetry?.cancel()
        anonymousIdRetry = nil
        anonymousIdAttempts = 0
        anonymousIdBackoffUntil = 0
    }

    // MARK: Recording

    /// Called on the client's thread; returns immediately.
    func record(_ type: EventType, _ name: String, properties: [String: Any]?) {
        let stamp = EventStamp.capture(clock)
        let clean = SafeJSON.sanitizeDictionary(properties)
        queue.async { self.enqueue(type, name, clean, stamp) }
    }

    /// Sent as an `identify` with userId and the anonymous ID, which links the two.
    func login(userId: String, traits: [String: Any]?, preferences: [String: Bool]? = nil) {
        let stamp = EventStamp.capture(clock)
        let clean = SafeJSON.sanitizeDictionary(traits)
        queue.async { [self] in
            if identity.userId != userId, identity.profile != nil {
                identity.setProfile(nil) // a profile belongs to the account that set it
            }
            identity.setLoggedIn(userId: userId)
            enqueue(.identity, EventName.userLogin, clean, stamp, preferences: preferences)
        }
    }

    /// Communication preferences, as an `identify` that carries `preferences` and no traits.
    /// Allowed while logged out: the collector keeps them with the anonymous visitor and carries
    /// them over at login. An empty set is refused by the collector, so it is dropped here.
    func setPreferences(_ preferences: [String: Bool]) {
        let stamp = EventStamp.capture(clock)
        guard !preferences.isEmpty else {
            return Logger.error(.core, "setPreferences ignored: no setting given (all nil)")
        }
        queue.async { [self] in
            Logger.info(.core, "Preferences: \(preferences)")
            enqueue(.identity, EventName.preferences, nil, stamp, preferences: preferences)
        }
    }

    /// Active profile for every later event, until changed, `clearProfile`, logout or another
    /// user's login. Checked here so the collector never rejects events for profile rules:
    /// a profile needs a signed-in user, and a secondary profile's own account must differ from it.
    /// On success it records an `identify` with the profile's traits, sent with that profile, so
    /// the collector can match it to a person (phone/email).
    func setProfile(id: String, role: ComifyProfileRole, traits: [String: Any]?, preferences: [String: Bool]? = nil) {
        let stamp = EventStamp.capture(clock)
        let clean = SafeJSON.sanitizeDictionary(traits)
        queue.async { [self] in
            let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard identity.isLoggedIn, let userId = identity.userId else {
                return Logger.error(.core, "setProfile ignored: a profile needs a logged-in user (call Comify.login first)")
            }
            guard !id.isEmpty else { return Logger.error(.core, "setProfile ignored: empty profile id") }
            var profileUserId: String?
            if case .secondary(let own) = role, let own {
                let own = own.trimmingCharacters(in: .whitespacesAndNewlines)
                guard own != userId else {
                    return Logger.error(.core, "setProfile ignored: profileUserId must differ from the logged-in userId")
                }
                profileUserId = own.isEmpty ? nil : own
            }
            identity.setProfile(StoredProfile(id: id, role: role.collectorValue, userId: profileUserId))
            Logger.info(.core, "Profile set: \(id) (\(role.collectorValue))")
            enqueue(.identity, EventName.identify, clean, stamp, preferences: preferences)
        }
    }

    func clearProfile() {
        queue.async { self.identity.setProfile(nil) }
    }

    /// The logout event carries the pre-logout user and anonymous ID, so the server knows who
    /// logged out. Everything queued is then flushed with the old ID, and the anonymous ID is
    /// rotated: the next one is fetched when the next event is tracked. Events that can't be
    /// sent now stay queued with the old ID and keep retrying.
    func logout() {
        let stamp = EventStamp.capture(clock)
        queue.async { [self] in
            enqueue(.identity, EventName.userLogout, nil, stamp)
            identity.setLoggedIn(userId: nil)
            identity.setProfile(nil)
            commitPending()
            // An ID request in flight is kept: its reply goes to the pre-logout events.
            identity.rotateAnonymousId()
            dispatcher.flush(.manual)
        }
    }

    /// Must be called on `queue`. `preferences` only apply to identify events (empty → not sent).
    func enqueue(_ type: EventType, _ name: String, _ properties: [String: Any]?, _ stamp: EventStamp,
                 preferences: [String: Bool]? = nil, push: [String: Any]? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isOptedOut else { return }
        let currentAnonymousId = anonymousId
        if currentAnonymousId == nil, identity.anonymousIdRotationPending {
            // First event after a logout: the new session now needs its ID.
            identity.setAnonymousIdRotationPending(false)
        }
        let userId = identity.isLoggedIn ? identity.userId : nil
        let profile = userId == nil ? nil : identity.profile // profileId needs userId
        let event = Event(stamp: stamp,
                          type: type,
                          name: name,
                          properties: properties,
                          preferences: preferences?.isEmpty == false ? preferences : nil,
                          push: push)
        guard let payload = event.encoded() else {
            Logger.error(.core, "Could not encode event \(name); dropped")
            return
        }
        Logger.debug(.core, "Recorded \(type.rawValue)/\(name) \(stamp.eventId)")
        insertRow(NewRow(eventId: stamp.eventId, type: type.rawValue, payload: payload, createdAt: stamp.timestamp,
                         anonymousId: currentAnonymousId, userId: userId, anonymousEpoch: identity.anonymousEpoch,
                         profile: profile))
        if currentAnonymousId == nil && config != nil { fetchAnonymousIdIfNeeded() }
    }

    /// Reads the notification permission; if it switched on or off, records the push registration
    /// again with the new `enabled`.
    private func refreshPushPermission() {
        deviceContext.refreshPushPermission { [weak self] in
            guard let self else { return }
            let enabled = PushHandler.isEnabled(permission: deviceContext.pushPermission)
            queue.async { self.push.permissionChanged(enabled: enabled) }
        }
    }

    /// Removes a recorded event that has not been sent: from the memory buffer, or from the DB
    /// while pending. An event already in flight or delivered is left alone. Must be called on `queue`.
    @discardableResult
    func dropUnsent(eventId: String) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        if let index = pendingInserts.firstIndex(where: { $0.eventId == eventId }) {
            pendingInserts.remove(at: index)
            return true
        }
        return storage.perform("drop unsent") { try $0.deletePending(eventId: eventId) } ?? false
    }

    /// Must be called on `queue`. Rows wait in memory only until the next commit (same queue turn).
    func insertRow(_ row: NewRow) {
        pendingInserts.append(row)
        if pendingInserts.count > Constants.Defaults.memoryBufferLimit {
            pendingInserts.removeFirst()
            memoryDropped += 1
        }
        if pendingInserts.count >= Constants.Defaults.insertTransactionMax {
            commitPending()
        } else if !commitScheduled {
            commitScheduled = true
            queue.async { [self] in
                commitScheduled = false
                commitPending()
            }
        }
    }

    /// Writes buffered rows in one transaction. If the DB is unavailable (before first unlock),
    /// rows stay in the bounded memory buffer and are retried later.
    func commitPending() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !pendingInserts.isEmpty, storage.ensureOpen() else { return }
        let rows = pendingInserts
        let db = storage.database
        do {
            try db.insert(rows)
            pendingInserts.removeAll()
        } catch let error as DBError where error.isFull {
            Logger.error(.db, "Disk full; trimming oldest events")
            let trimmed = (try? db.trimFraction(Constants.Defaults.diskFullTrimFraction)) ?? 0
            try? db.addDropped(trimmed)
            if (try? db.insert(rows)) == nil {
                memoryDropped += rows.count
                Logger.error(.db, "Disk still full; \(rows.count) event(s) dropped")
            }
            pendingInserts.removeAll()
        } catch let error as DBError where error.isCorruption {
            storage.recreate()
            if (try? storage.database.insert(rows)) != nil { pendingInserts.removeAll() }
        } catch {
            Logger.error(.db, "Insert failed: \(error); will retry")
            return
        }

        let config = self.config
        _ = storage.perform("caps") { db in
            if memoryDropped > 0 {
                try db.addDropped(memoryDropped)
                memoryDropped = 0
            }
            let trimmed = try db.trim(maxCount: config?.maxQueueSize ?? Constants.Defaults.maxQueueSize,
                                      maxBytes: Constants.Defaults.maxQueueBytes)
            if trimmed > 0 {
                Logger.warn(.db, "Queue cap reached; dropped \(trimmed) oldest event(s)")
                try db.addDropped(trimmed)
            }
        }

        guard config != nil else { return }
        let pending = storage.perform("count") { try $0.pendingCount() } ?? 0
        if pending >= (config?.batchSize ?? Constants.Defaults.batchSize) {
            dispatcher.flush(.count)
        } else {
            dispatcher.notePending()
        }
    }

    // MARK: Flush / opt-out

    func flush() {
        queue.async { [self] in
            commitPending()
            dispatcher.flush(.manual)
        }
    }

    func setOptOut(_ optedOut: Bool) {
        queue.async { [self] in
            identity.setOptedOut(optedOut)
            if optedOut {
                dispatcher.cancelInFlight()
                cancelAnonymousIdFetch()
                purgeAllData()
                identity.eraseAll()
                publicLock.lock()
                publicDeviceId = nil
                publicLock.unlock()
                deviceContext.pushToken = nil
                Logger.info(.core, "Opted out: collection stopped; queued events and all identifiers deleted")
            } else {
                loadFirstSeenAt() // erased by opt-out: opting back in is a new first sighting
                fetchAnonymousIdIfNeeded(force: true)
            }
        }
    }

    /// First run of the SDK on this install (for existing installs: first run of this SDK version).
    private func loadFirstSeenAt() {
        let defaults = environment.defaults
        if let stored = defaults.object(forKey: Constants.DefaultsKey.firstSeenAt) as? NSNumber {
            deviceContext.firstSeenAt = stored.int64Value
        } else {
            let now = clock.nowMillis
            defaults.set(NSNumber(value: now), forKey: Constants.DefaultsKey.firstSeenAt)
            deviceContext.firstSeenAt = now
        }
    }

    private func purgeAllData() {
        pendingInserts.removeAll()
        memoryDropped = 0
        _ = storage.perform("purge") { db in
            try db.deleteAll()
            try db.setMeta(Constants.Meta.droppedEvents, nil)
        }
    }

    // MARK: Lifecycle

    private func startLifecycleObserver() {
        guard lifecycle == nil else { return }
        let observer = LifecycleObserver()
        observer.onForeground = { [weak self] in self?.appWillEnterForeground() }
        observer.onBackground = { [weak self] in self?.appDidEnterBackground() }
        observer.onProtectedDataAvailable = { [weak self] in
            self?.queue.async {
                self?.commitPending()
                self?.dispatcher.flush(.manual)
            }
        }
        observer.start()
        lifecycle = observer
        deviceContext.startObservingChanges()
    }

    /// Main thread.
    func appWillEnterForeground() {
        deviceContext.captureMainThreadValues()
        queue.async { [self] in
            dispatcher.setForeground(true)
            fetchAnonymousIdIfNeeded(force: true)
//            if config?.trackLifecycleEvents == true {
//                enqueue(.lifecycle, EventName.appForeground, nil, .capture(clock))
//            }
            refreshPushPermission()
            commitPending()
            dispatcher.flush(.foreground)
        }
    }

    /// Main thread. Flushes inside a background task; on expiry the request is cancelled
    /// and its rows return to pending.
    func appDidEnterBackground() {
        let app = UIApplication.shared
        let task = BackgroundTaskToken()
        task.id = app.beginBackgroundTask(withName: "com.comify.flush") { [weak self] in
            self?.queue.async { self?.dispatcher.cancelInFlight() }
            task.end(app)
        }
        queue.async { [self] in
//            if config?.trackLifecycleEvents == true {
//                enqueue(.lifecycle, EventName.appBackground, nil, .capture(clock))
//            }
            commitPending()
            dispatcher.setForeground(false)
            dispatcher.flushThenNotify(.background) { task.end(app) }
        }
    }

    // MARK: Wiring

    private func makeDispatcher() -> BatchDispatcher {
        BatchDispatcher(.init(
            queue: queue,
            storage: storage,
            network: network,
            clock: clock,
            config: { [weak self] in self?.config },
            isOptedOut: { [weak self] in self?.isOptedOut ?? true },
            deviceInfo: { [weak self] in
                guard let self, let deviceId = identity.deviceId() else { return nil }
                return deviceContext.snapshot(deviceId: deviceId, network: connectivity.snapshot)
            },
            requestAnonymousId: { [weak self] in self?.fetchAnonymousIdIfNeeded() },
            allowUserOnly: { [weak self] in self?.anonymousIdDisabled ?? false },
            connectivity: { [weak self] in self?.connectivity.snapshot.status ?? .unknown }
        ))
    }

    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

/// Ends a background task exactly once, from either the expiry handler or flush completion.
@available(iOSApplicationExtension, unavailable)
private final class BackgroundTaskToken {
    private let lock = NSLock()
    var id: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    func end(_ app: UIApplication) {
        lock.lock()
        defer { lock.unlock() }
        guard !ended, id != .invalid else { return }
        ended = true
        app.endBackgroundTask(id)
    }
}
