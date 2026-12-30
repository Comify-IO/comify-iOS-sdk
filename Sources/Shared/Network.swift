import Foundation

/// Typed outcome of one batch request (CDP event API, "Responses and errors"). Policy decisions
/// live in BatchDispatcher.
enum SendResult: Equatable {
    /// 200 with `{"success":true,"accepted":n}`.
    case success(accepted: Int, mute: TimeInterval?)
    /// 400 `invalid_event`: nothing was stored; `indices` are the bad events' positions in `batch`.
    case invalidEvents(indices: [Int])
    case retryable(retryAfter: TimeInterval?, isNetworkError: Bool)
    case tooLarge
    /// 401 (key, signature, user token) or 403 (blocked, user mismatch): stop and fix.
    case authFailure(status: Int, code: String?)
    case permanentFailure(status: Int, code: String?)
    case cancelled
}

/// Outcome of `POST /v1/anonymous-id`. Retry policy lives in ComifyCore.
enum AnonymousIdResult: Equatable {
    case success(String)
    case retryable(retryAfter: TimeInterval?)
    case authFailure(status: Int)
    /// 501 `id_issuing_disabled`: stop asking until the next launch.
    case disabled
    case cancelled
}

/// Follows a redirect only to the same https host and port, so event data and `X-Write-Key` are
/// never re-sent to another server. A refused redirect reaches the caller as the 3xx response
/// (retried with backoff).
final class SameHostRedirects: NSObject, URLSessionTaskDelegate {
    static func allows(from original: URL?, to target: URL?) -> Bool {
        guard let original, let target, target.scheme?.lowercased() == "https" else { return false }
        return target.host?.lowercased() == original.host?.lowercased() && target.port == original.port
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let allowed = Self.allows(from: task.originalRequest?.url, to: request.url)
        if !allowed { Logger.error(.network, "Refused redirect to another server (\(request.url?.host ?? "?"))") }
        completionHandler(allowed ? request : nil)
    }
}

/// All HTTP integration. No retry logic here.
final class Network {
    let session: URLSession

    init(session: URLSession? = nil, timeout: TimeInterval = Constants.Defaults.requestTimeout) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            configuration.waitsForConnectivity = false
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: configuration, delegate: SameHostRedirects(), delegateQueue: nil)
        }
    }

    private static func makeRequest(path: String, body: Data, baseURL: URL, writeKey: String, timeout: TimeInterval?) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = body
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: Constants.Header.contentType)
        request.setValue(writeKey, forHTTPHeaderField: Constants.Header.writeKey)
        request.setValue("\(Constants.platform)/\(Constants.sdkVersion)", forHTTPHeaderField: Constants.Header.sdk)
        return request
    }

    /// `POST /v1/anonymous-id`: no body, authenticated by `X-Write-Key`. The ID is opaque and
    /// server-signed; it is never parsed or built on the device.
    @discardableResult
    func fetchAnonymousId(baseURL: URL,
                          writeKey: String,
                          completion: @escaping (AnonymousIdResult) -> Void) -> URLSessionTask {
        var request = URLRequest(url: baseURL.appendingPathComponent(Constants.anonymousIdPath))
        request.httpMethod = "POST"
        request.setValue(writeKey, forHTTPHeaderField: Constants.Header.writeKey)
        request.setValue("\(Constants.platform)/\(Constants.sdkVersion)", forHTTPHeaderField: Constants.Header.sdk)
        Logger.debug(.network, "POST \(request.url?.absoluteString ?? "")")
        let task = session.dataTask(with: request) { data, response, error in
            let http = response as? HTTPURLResponse
            let result = Network.classifyAnonymousId(data: data, response: http, error: error)
            Logger.debug(.network, "Response anonymous-id status=\(http?.statusCode ?? -1) result=\(result)")
            completion(result)
        }
        task.resume()
        return task
    }

    /// Decided by status code only, so a change in error bodies can't break it. A 2xx must
    /// carry a non-empty `anonymousId`; anything else (captive portal, proxy page) is retried.
    static func classifyAnonymousId(data: Data?, response: HTTPURLResponse?, error: Error?, now: Date = Date()) -> AnonymousIdResult {
        if let error {
            return (error as? URLError)?.code == .cancelled ? .cancelled : .retryable(retryAfter: nil)
        }
        guard let response else { return .retryable(retryAfter: nil) }
        let retryAfter = parseRetryAfter(response.value(forHTTPHeaderField: Constants.Header.retryAfter), now: now)
        switch response.statusCode {
        case 200...299:
            guard let data,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let id = object["anonymousId"] as? String, !id.isEmpty else {
                return .retryable(retryAfter: retryAfter)
            }
            return .success(id)
        case 401, 403:
            return .authFailure(status: response.statusCode)
        case 501:
            return .disabled
        default:
            // 429 and 503 honour Retry-After; 500 and any other 4xx back off (capped by Backoff).
            return .retryable(retryAfter: retryAfter)
        }
    }

    /// `POST /v1/batch`. `requestId` goes in `X-Request-Id`.
    @discardableResult
    func send(body: Data,
              requestId batchId: String,
              baseURL: URL,
              writeKey: String,
              timeout: TimeInterval? = nil,
              completion: @escaping (SendResult) -> Void) -> URLSessionTask {
        var request = Self.makeRequest(path: Constants.batchPath, body: body, baseURL: baseURL, writeKey: writeKey, timeout: timeout)
        request.setValue(batchId, forHTTPHeaderField: Constants.Header.requestId)

        Logger.debug(.network, "POST \(request.url?.absoluteString ?? "") batch=\(batchId) bytes=\(body.count)")
        if Logger.isEnabled(.verbose) {
            Logger.verbose(.network, "Request body: \(Logger.redactBody(String(decoding: body, as: UTF8.self)))")
        }

        let task = session.dataTask(with: request) { data, response, error in
            let http = response as? HTTPURLResponse
            let result = Network.classify(data: data, response: http, error: error)
            Logger.debug(.network, "Response batch=\(batchId) status=\(http?.statusCode ?? -1) result=\(result)")
            if Logger.isEnabled(.verbose), let data {
                Logger.verbose(.network, "Response body: \(Logger.redactBody(String(decoding: data, as: UTF8.self)))")
            }
            completion(result)
        }
        task.resume()
        return task
    }

    /// `POST /v1/track`: one event with the batch's root fields. Same responses as a batch (the
    /// event is `index` 0 in a 400 `invalid_event`). `requestId` goes in `X-Request-Id`.
    @discardableResult
    func track(body: Data,
               requestId: String,
               baseURL: URL,
               writeKey: String,
               completion: @escaping (SendResult) -> Void) -> URLSessionTask {
        var request = Self.makeRequest(path: Constants.trackPath, body: body, baseURL: baseURL, writeKey: writeKey, timeout: nil)
        request.setValue(requestId, forHTTPHeaderField: Constants.Header.requestId)
        Logger.debug(.network, "POST \(request.url?.absoluteString ?? "") request=\(requestId) bytes=\(body.count)")
        if Logger.isEnabled(.verbose) {
            Logger.verbose(.network, "Request body: \(Logger.redactBody(String(decoding: body, as: UTF8.self)))")
        }
        let task = session.dataTask(with: request) { data, response, error in
            let http = response as? HTTPURLResponse
            let result = Network.classify(data: data, response: http, error: error)
            Logger.debug(.network, "Response track=\(requestId) status=\(http?.statusCode ?? -1) result=\(result)")
            if Logger.isEnabled(.verbose), let data {
                Logger.verbose(.network, "Response body: \(Logger.redactBody(String(decoding: data, as: UTF8.self)))")
            }
            completion(result)
        }
        task.resume()
        return task
    }

    /// `POST /v1/geofences/nearby` with `{"latitude", "longitude"}`. Hands back the raw 200 body
    /// (parsed by the Geofence pod); anything else is `nil`.
    @discardableResult
    func nearbyGeofences(latitude: Double,
                         longitude: Double,
                         baseURL: URL,
                         writeKey: String,
                         completion: @escaping (Data?) -> Void) -> URLSessionTask? {
        guard let body = SafeJSON.data(["latitude": latitude, "longitude": longitude]) else {
            completion(nil)
            return nil
        }
        let request = Self.makeRequest(path: Constants.nearbyGeofencesPath, body: body, baseURL: baseURL,
                                       writeKey: writeKey, timeout: Constants.Geofence.requestTimeout)
        Logger.debug(.network, "POST \(request.url?.absoluteString ?? "")")
        if Logger.isEnabled(.verbose) {
            Logger.verbose(.network, "Request body: \(Logger.redactBody(String(decoding: body, as: UTF8.self)))")
        }
        let task = session.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            Logger.debug(.network, "Response geofences/nearby status=\(status)\(error.map { " error=\($0.localizedDescription)" } ?? "")")
            if Logger.isEnabled(.verbose), let data {
                Logger.verbose(.network, "Response body: \(Logger.redactBody(String(decoding: data, as: UTF8.self)))")
            }
            completion(status == 200 && error == nil ? data : nil)
        }
        task.resume()
        return task
    }

    /// Maps a response to the collector's status table. Branches on status and `code`, never on
    /// the error text (which can change).
    static func classify(data: Data?, response: HTTPURLResponse?, error: Error?, now: Date = Date()) -> SendResult {
        if let error {
            if (error as? URLError)?.code == .cancelled { return .cancelled }
            return .retryable(retryAfter: nil, isNetworkError: true)
        }
        guard let response else { return .retryable(retryAfter: nil, isNetworkError: true) }

        let status = response.statusCode
        let retryAfter = parseRetryAfter(response.value(forHTTPHeaderField: Constants.Header.retryAfter), now: now)
        let object = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        let code = object?["code"] as? String

        switch status {
        case 200:
            // A 200 without our JSON ack is a captive portal or proxy page: not a success.
            guard let object, object["success"] as? Bool == true else {
                return .retryable(retryAfter: retryAfter, isNetworkError: false)
            }
            var mute: TimeInterval?
            if let raw = response.value(forHTTPHeaderField: Constants.Header.mute),
               let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)), seconds > 0 {
                mute = min(seconds, Constants.Defaults.maxMute)
            }
            return .success(accepted: (object["accepted"] as? Int) ?? 0, mute: mute)
        case 400:
            if code == "invalid_event", let details = object?["details"] as? [[String: Any]] {
                let indices = details.compactMap { $0["index"] as? Int }
                if !indices.isEmpty { return .invalidEvents(indices: indices) }
            }
            return .permanentFailure(status: status, code: code)
        case 401, 403:
            return .authFailure(status: status, code: code)
        case 413:
            return .tooLarge
        case 408, 429, 503:
            return .retryable(retryAfter: retryAfter, isNetworkError: false)
        case 200...299:
            // Only 200 means accepted; treat other 2xx like a proxy answer.
            return .retryable(retryAfter: retryAfter, isNetworkError: false)
        case 501, 505:
            return .permanentFailure(status: status, code: code)
        case 500...599:
            return .retryable(retryAfter: retryAfter, isNetworkError: false)
        case 400...499:
            return .permanentFailure(status: status, code: code)
        default:
            return .retryable(retryAfter: retryAfter, isNetworkError: false)
        }
    }

    /// `Retry-After` as seconds or HTTP-date, capped at one hour.
    static func parseRetryAfter(_ value: String?, now: Date) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) {
            return min(max(0, seconds), Constants.Defaults.retryAfterCap)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return min(max(0, date.timeIntervalSince(now)), Constants.Defaults.retryAfterCap)
    }
}
