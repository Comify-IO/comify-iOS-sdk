import Foundation

/// Platform guard, not validation: turns any value into something
/// `JSONSerialization` accepts, so client data can never crash the host app.
/// Meaningful values pass through untouched; dates become Unix timestamps.
package enum SafeJSON {
    /// A `Date` is sent as a Unix timestamp in whole seconds (e.g. `1798021151`), the same unit
    /// as the collector's `timestamp` and `sentAt`.
    /// nil for a date that is not a real point in time (NaN, infinite or beyond Int64).
    package static func timestamp(_ date: Date) -> Int64? {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        guard seconds.isFinite, abs(seconds) < 9.0e18 else { return nil }
        return Int64(seconds)
    }

    package static func sanitize(_ value: Any?) -> Any {
        guard let value else { return NSNull() }

        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first?.value else { return NSNull() }
            return sanitize(wrapped)
        }

        switch value {
        case is NSNull: return value
        case let v as String: return v
        // Native Swift types first: an Int boxed in Any is never cast to Bool and vice versa.
        case let v as Bool: return v
        case let v as Int: return v
        case let v as Int8: return v
        case let v as Int16: return v
        case let v as Int32: return v
        case let v as Int64: return v
        case let v as UInt: return v
        case let v as UInt8: return v
        case let v as UInt16: return v
        case let v as UInt32: return v
        case let v as UInt64: return v
        case let v as Double: return v.isFinite ? v : NSNull()
        case let v as Float: return v.isFinite ? v : NSNull()
        case let v as Decimal: return v.isNaN ? NSNull() : NSDecimalNumber(decimal: v)
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() { return v }
            return v.doubleValue.isFinite ? v : NSNull()
        case let v as Date: return timestamp(v).map { $0 as Any } ?? NSNull()
        case let v as URL: return v.absoluteString
        case let v as UUID: return v.uuidString
        case let v as Data: return v.base64EncodedString()
        case let v as [String: Any]:
            return v.mapValues { sanitize($0) }
        case let v as [AnyHashable: Any]:
            var out: [String: Any] = [:]
            for (key, element) in v {
                out[(key.base as? String) ?? String(describing: key.base)] = sanitize(element)
            }
            return out
        case let v as [Any]: return v.map { sanitize($0) }
        case let v as Set<AnyHashable>: return v.map { sanitize($0.base) }
        default: return String(describing: value)
        }
    }

    package static func sanitizeDictionary(_ dictionary: [String: Any]?) -> [String: Any]? {
        guard let dictionary else { return nil }
        return sanitize(dictionary) as? [String: Any]
    }

    package static func data(_ object: Any) -> Data? {
        let clean = sanitize(object)
        guard JSONSerialization.isValidJSONObject(clean) else { return nil }
        return try? JSONSerialization.data(withJSONObject: clean, options: [.withoutEscapingSlashes])
    }
}
