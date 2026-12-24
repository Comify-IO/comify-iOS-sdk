import Foundation
import Security

enum KeychainReadResult: Equatable {
    case found(String)
    case notFound
    case failure(OSStatus)
}

protocol DeviceIdStorage {
    func read() -> KeychainReadResult
    func save(_ value: String) -> OSStatus
    func delete() -> OSStatus
}

/// A Keychain item (device_id), accessible after first unlock, never synced or migrated.
struct KeychainStore: DeviceIdStorage {
    var service = Constants.Storage.keychainService
    var account = Constants.Storage.keychainDeviceIdAccount

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func read() -> KeychainReadResult {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                return .failure(errSecDecode)
            }
            return .found(value)
        case errSecItemNotFound:
            return .notFound
        default:
            return .failure(status)
        }
    }

    func save(_ value: String) -> OSStatus {
        let data = Data(value.utf8)
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            return SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        return status
    }

    func delete() -> OSStatus {
        let status = SecItemDelete(baseQuery as CFDictionary)
        return status == errSecItemNotFound ? errSecSuccess : status
    }
}

/// device_id, anonymous ID, login state, profile and opt-out. Used only from the core queue.
final class IdentityStore {
    private let defaults: UserDefaults
    private let keychain: DeviceIdStorage
    private var cachedDeviceId: String?

    init(defaults: UserDefaults, keychain: DeviceIdStorage) {
        self.defaults = defaults
        self.keychain = keychain
    }

    /// Stable device id, or nil while the Keychain is locked. Generated on the device
    /// and sent as `deviceId`; mobile apps do not use the collector's `/v1/device-id`.
    /// A new id is generated only when the Keychain says the item does not exist.
    func deviceId() -> String? {
        if let cachedDeviceId { return cachedDeviceId }
        switch keychain.read() {
        case .found(let id):
            cachedDeviceId = id
            defaults.set(id, forKey: Constants.DefaultsKey.deviceIdFallback)
        case .notFound:
            // Reuse an id we generated earlier while the Keychain was unusable, else make one.
            let id = defaults.string(forKey: Constants.DefaultsKey.deviceIdFallback) ?? UUID().uuidString.lowercased()
            let status = keychain.save(id)
            if status != errSecSuccess {
                Logger.warn(.identity, "Keychain save failed (\(status)); using UserDefaults copy of device_id")
            }
            defaults.set(id, forKey: Constants.DefaultsKey.deviceIdFallback)
            cachedDeviceId = id
        case .failure(let status):
            // Typically errSecInteractionNotAllowed before first unlock: never regenerate.
            Logger.warn(.identity, "Keychain unavailable (\(status)); device_id deferred")
            return nil
        }
        return cachedDeviceId
    }

    /// Removes the retired server-assigned comify_id (Keychain item and UserDefaults copies).
    static func removeLegacyComifyId(defaults: UserDefaults, keychain: DeviceIdStorage) {
        _ = keychain.delete()
        defaults.removeObject(forKey: Constants.DefaultsKey.legacyComifyId)
        defaults.removeObject(forKey: Constants.DefaultsKey.legacyComifyIdDeviceId)
    }

    // MARK: Anonymous ID (server-issued)

    /// The stored anonymous ID, but only if it was issued under `writeKey`: an ID from another
    /// workspace is rejected by the collector, so a mismatch discards it. Kept in UserDefaults,
    /// so a reinstall starts a new anonymous user.
    func anonymousId(writeKey: String) -> String? {
        guard let id = defaults.string(forKey: Constants.DefaultsKey.anonymousId), !id.isEmpty else { return nil }
        if defaults.string(forKey: Constants.DefaultsKey.anonymousIdWriteKey) == writeKey { return id }
        Logger.info(.identity, "Write key changed; discarding anonymous ID")
        clearAnonymousId()
        return nil
    }

    func setAnonymousId(_ id: String, writeKey: String) {
        // Key first: a stored ID is never seen without the workspace it belongs to.
        defaults.set(writeKey, forKey: Constants.DefaultsKey.anonymousIdWriteKey)
        defaults.set(id, forKey: Constants.DefaultsKey.anonymousId)
        defaults.set(false, forKey: Constants.DefaultsKey.anonymousIdRotationPending)
    }

    func clearAnonymousId() {
        defaults.removeObject(forKey: Constants.DefaultsKey.anonymousId)
        defaults.removeObject(forKey: Constants.DefaultsKey.anonymousIdWriteKey)
    }

    /// Logout: forget the current ID and start a new anonymous session; its ID is fetched when
    /// the next event is tracked.
    func rotateAnonymousId() {
        clearAnonymousId()
        defaults.set(anonymousEpoch + 1, forKey: Constants.DefaultsKey.anonymousEpoch)
        defaults.set(true, forKey: Constants.DefaultsKey.anonymousIdRotationPending)
    }

    /// Current anonymous session number (see `NewRow.anonymousEpoch`).
    var anonymousEpoch: Int { defaults.integer(forKey: Constants.DefaultsKey.anonymousEpoch) }

    var anonymousIdRotationPending: Bool { defaults.bool(forKey: Constants.DefaultsKey.anonymousIdRotationPending) }

    func setAnonymousIdRotationPending(_ pending: Bool) {
        defaults.set(pending, forKey: Constants.DefaultsKey.anonymousIdRotationPending)
    }

    // MARK: Profile (one account, several people)

    /// The active profile, persisted like the login state.
    var profile: StoredProfile? {
        guard let id = defaults.string(forKey: Constants.DefaultsKey.profileId),
              let role = defaults.string(forKey: Constants.DefaultsKey.profileRole) else { return nil }
        return StoredProfile(id: id, role: role, userId: defaults.string(forKey: Constants.DefaultsKey.profileUserId))
    }

    func setProfile(_ profile: StoredProfile?) {
        defaults.set(profile?.id, forKey: Constants.DefaultsKey.profileId)
        defaults.set(profile?.role, forKey: Constants.DefaultsKey.profileRole)
        defaults.set(profile?.userId, forKey: Constants.DefaultsKey.profileUserId)
    }

    var isLoggedIn: Bool { defaults.bool(forKey: Constants.DefaultsKey.isLoggedIn) }
    var userId: String? { defaults.string(forKey: Constants.DefaultsKey.userId) }

    func setLoggedIn(userId: String?) {
        defaults.set(userId != nil, forKey: Constants.DefaultsKey.isLoggedIn)
        defaults.set(userId, forKey: Constants.DefaultsKey.userId)
    }

    func isOptedOut(default defaultValue: Bool) -> Bool {
        defaults.object(forKey: Constants.DefaultsKey.optedOut) as? Bool ?? defaultValue
    }

    func setOptedOut(_ value: Bool) {
        defaults.set(value, forKey: Constants.DefaultsKey.optedOut)
    }

    /// Opt-out: forgets everything the SDK stored about this install (device ID in the Keychain,
    /// login, anonymous ID, profile, push token, first-seen date…) except the opt-out choice
    /// itself. Opting back in starts as a new anonymous device.
    func eraseAll() {
        if keychain.delete() != errSecSuccess { Logger.warn(.identity, "Keychain device_id could not be deleted") }
        cachedDeviceId = nil
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(Constants.DefaultsKey.prefix) && key != Constants.DefaultsKey.optedOut {
            defaults.removeObject(forKey: key)
        }
    }
}
