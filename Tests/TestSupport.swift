import XCTest
@testable import ComifySDK
#if canImport(ComifyShared) // Swift Package Manager: one module per folder
@testable import ComifyShared
@testable import ComifyNotificationService
@testable import ComifyNotificationContent
#endif

/// Scripted HTTP server: every request goes through `handler`.
final class MockURLProtocol: URLProtocol {
    struct Reply {
        var status: Int
        var body: Data
        var headers: [String: String] = [:]
        var error: Error?

        /// Collector ack: `{"success":true,"accepted":n}`.
        static func ok(accepted: Int = 1) -> Reply {
            Reply(status: 200, body: Data("{\"success\":true,\"accepted\":\(accepted)}".utf8))
        }
        static func status(_ code: Int, _ body: String = "{}") -> Reply {
            Reply(status: code, body: Data(body.utf8))
        }
    }

    /// Anonymous ID the default `/v1/anonymous-id` reply hands out (44 chars, opaque).
    static let testAnonymousId = "anon_AaKec5q9d-CGo0D3hHvU2w.Ty2t6CAsXrcQuA8A"
    static func anonymousIdReply(_ id: String = testAnonymousId) -> Reply {
        Reply(status: 200, body: Data("{\"success\":true,\"anonymousId\":\"\(id)\"}".utf8))
    }

    /// Header every SDK instance of the current test sends (set by `makeCore`). Requests from
    /// instances left over from earlier tests (a delayed retry, say) are answered but not recorded,
    /// so they can never show up in another test's counts.
    static let testIdHeader = "X-Test-Id"
    private static var _currentTestId = ""
    static var currentTestId: String {
        get { lock.lock(); defer { lock.unlock() }; return _currentTestId }
        set { lock.lock(); _currentTestId = newValue; lock.unlock() }
    }

    private static let lock = NSLock()
    private static var _handler: (URLRequest, Data) -> Reply = { _, _ in .ok() }
    private static var _requests: [(request: URLRequest, body: Data)] = []
    private static var _anonymousIdHandler: (URLRequest, Data) -> Reply = { _, _ in anonymousIdReply() }
    private static var _anonymousIdRequests: [(request: URLRequest, body: Data)] = []

    /// Scripts `POST /v1/batch` (and anything else). Anonymous-ID requests are scripted
    /// separately so batch-level tests never see them.
    static var handler: (URLRequest, Data) -> Reply {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }

    /// Scripts `POST /v1/anonymous-id`; by default answers with `testAnonymousId`.
    static var anonymousIdHandler: (URLRequest, Data) -> Reply {
        get { lock.lock(); defer { lock.unlock() }; return _anonymousIdHandler }
        set { lock.lock(); _anonymousIdHandler = newValue; lock.unlock() }
    }

    static var anonymousIdRequests: [(request: URLRequest, body: Data)] {
        lock.lock(); defer { lock.unlock() }; return _anonymousIdRequests
    }

    /// Batch requests only.
    static var requests: [(request: URLRequest, body: Data)] {
        lock.lock(); defer { lock.unlock() }; return _requests
    }

    static func reset() {
        lock.lock()
        _requests = []
        _anonymousIdRequests = []
        _anonymousIdHandler = { _, _ in anonymousIdReply() }
        _handler = { _, _ in .ok() }
        lock.unlock()
    }

    /// Decoded JSON bodies of every request so far.
    static var bodies: [[String: Any]] {
        requests.compactMap { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] }
    }

    static var sentEvents: [[String: Any]] {
        bodies.flatMap { ($0["batch"] as? [[String: Any]]) ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.readBody(request)
        let path = request.url?.path ?? ""
        let isAnonymousId = path.hasSuffix("/" + Constants.anonymousIdPath)
        Self.lock.lock()
        let isCurrentTest = request.value(forHTTPHeaderField: Self.testIdHeader) == Self._currentTestId
        let handler: (URLRequest, Data) -> Reply
        if isAnonymousId {
            if isCurrentTest { Self._anonymousIdRequests.append((request, body)) }
            handler = Self._anonymousIdHandler
        } else {
            if isCurrentTest { Self._requests.append((request, body)) }
            handler = Self._handler
        }
        Self.lock.unlock()

        let reply = handler(request, body)
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

final class InMemoryKeychain: DeviceIdStorage {
    var value: String?
    var failure: OSStatus?

    func read() -> KeychainReadResult {
        if let failure { return .failure(failure) }
        return value.map { .found($0) } ?? .notFound
    }

    func save(_ value: String) -> OSStatus {
        self.value = value
        return errSecSuccess
    }

    func delete() -> OSStatus {
        value = nil
        return errSecSuccess
    }
}

final class TestClock {
    var now = Date(timeIntervalSince1970: 1_765_280_000)
    var uptime: TimeInterval = 10_000

    var clock: Clock {
        Clock(now: { [unowned self] in now }, uptime: { [unowned self] in uptime })
    }
}

class ComifyTestCase: XCTestCase {
    var directory: URL!
    var defaults: UserDefaults!
    var keychain: InMemoryKeychain!
    var legacyComifyKeychain: InMemoryKeychain!
    var testClock: TestClock!

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        MockURLProtocol.currentTestId = UUID().uuidString
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("comify-tests-\(UUID().uuidString)")
        let suite = "comify-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        keychain = InMemoryKeychain()
        legacyComifyKeychain = InMemoryKeychain()
        testClock = TestClock()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func makeCore() -> ComifyCore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        configuration.httpAdditionalHeaders = [MockURLProtocol.testIdHeader: MockURLProtocol.currentTestId]
        return ComifyCore(environment: .init(
            storageDirectory: directory.appendingPathComponent("db"),
            defaults: defaults,
            keychain: keychain,
            legacyComifyIdKeychain: legacyComifyKeychain,
            session: URLSession(configuration: configuration),
            clock: testClock.clock,
            observeSystem: false
        ))
    }

    /// Simulates a later launch: an anonymous ID was already issued for the test write key, so
    /// `initialize` makes no anonymous-ID request.
    func preIssueAnonymousId(_ id: String = MockURLProtocol.testAnonymousId, writeKey: String = "wk_test") {
        defaults.set(id, forKey: Constants.DefaultsKey.anonymousId)
        defaults.set(writeKey, forKey: Constants.DefaultsKey.anonymousIdWriteKey)
    }

    func makeConfig(_ configure: (ComifyConfig) -> Void = { _ in }) -> ComifyConfig {
        let config = ComifyConfig(writeKey: "wk_test")
        config.logLevel = .off
        configure(config)
        return config
    }

    /// Spins the run loop until `condition` holds (all SDK work is async).
    func waitUntil(_ description: String = "condition",
                   timeout: TimeInterval = 5,
                   file: StaticString = #filePath,
                   line: UInt = #line,
                   _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(condition(), "Timed out waiting for \(description)", file: file, line: line)
    }

    /// Waits for every block already queued on the core queue (and the ones they schedule).
    func drain(_ core: ComifyCore) {
        for _ in 0..<3 { core.queue.sync {} }
    }

    func rowCount(_ core: ComifyCore) -> Int {
        core.queue.sync { core.storage.perform("test") { try $0.stats().count } ?? -1 }
    }

    func meta(_ core: ComifyCore, _ key: String) -> String? {
        core.queue.sync { core.storage.perform("test") { try $0.meta(key) } ?? nil }
    }
}
