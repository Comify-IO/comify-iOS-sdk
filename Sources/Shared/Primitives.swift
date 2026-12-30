import Foundation

/// Injectable time source so tests can move the clock.
package struct Clock {
    package var now: () -> Date = { Date() }
    /// Monotonic seconds since boot (required-reason API 35F9.1: elapsed time between events).
    package var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    package static let system = Clock()

    package init(now: @escaping () -> Date = { Date() },
                 uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
        self.uptime = uptime
    }

    package var nowMillis: Int64 { now().epochMillis }
    package var uptimeMillis: Int64 { Int64(uptime() * 1000) }
}

extension Date {
    package var epochMillis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}

extension Comparable {
    package func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

/// Time-sortable UUID (RFC 9562 v7). Used for `event_id`, so sorting by id sorts by
/// creation time.
package enum UUIDv7 {
    package static func make(now: Date = Date()) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let millis = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        for index in 0..<6 {
            bytes[index] = UInt8((millis >> (8 * UInt64(5 - index))) & 0xFF)
        }
        var generator = SystemRandomNumberGenerator()
        for index in 6..<16 {
            bytes[index] = UInt8.random(in: 0...255, using: &generator)
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x70
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                               bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return uuid.uuidString.lowercased()
    }
}


/// Moment an event was recorded; captured on the caller's thread.
package struct EventStamp {
    package let eventId: String
    package let timestamp: Int64
    package let uptimeMs: Int64

    package init(eventId: String, timestamp: Int64, uptimeMs: Int64) {
        self.eventId = eventId
        self.timestamp = timestamp
        self.uptimeMs = uptimeMs
    }

    package static func capture(_ clock: Clock) -> EventStamp {
        let now = clock.now()
        return EventStamp(eventId: UUIDv7.make(now: now), timestamp: now.epochMillis, uptimeMs: clock.uptimeMillis)
    }
}
