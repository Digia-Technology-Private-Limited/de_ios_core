import Foundation
#if canImport(UIKit)
import UIKit
#endif

private let log = DigiaLogger("user")

final class IdentityManager: @unchecked Sendable {

    private static let keyDeviceId = "device_id"
    static let keyUserId = "user_id"
    private static let keyUserHash = "user_hash"

    /// Longest user ID or user hash accepted; both are sent as request headers.
    static let maxIdLength = 256

    /// Counted as on Android and Flutter.
    static func fits(_ value: String) -> Bool { value.utf16.count <= maxIdLength }

    private let storage: LocalStorage
    private let lock = NSLock()

    /// Canonical persistent installation identifier.
    /// Eagerly resolved once during init. Immutable, non-nil, zero locks on read.
    let deviceId: String

    private var cachedUserId: String?
    private var cachedUserHash: String?
    private var userChangedListeners: [() -> Void] = []

    init(
        storage: LocalStorage,
        idGenerator: @Sendable () -> String = IdentityManager.systemIdGenerator
    ) {
        self.storage = storage

        if let existing = storage.string(forKey: Self.keyDeviceId)?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            self.deviceId = existing
        } else {
            let newId = idGenerator()
            storage.set(newId, forKey: Self.keyDeviceId)
            self.deviceId = newId
        }

        if let existingUser = storage.string(forKey: Self.keyUserId)?.trimmingCharacters(in: .whitespacesAndNewlines), !existingUser.isEmpty {
            if Self.fits(existingUser) {
                self.cachedUserId = existingUser
                self.cachedUserHash = storage.string(forKey: Self.keyUserHash).flatMap { Self.fits($0) ? $0 : nil }
            } else {
                // Saved by an older SDK with no cap: it would break every request on every launch.
                storage.remove(forKey: Self.keyUserId)
                storage.remove(forKey: Self.keyUserHash)
            }
        } else {
            self.cachedUserId = nil
        }
    }

    /// The production device ID source: the vendor identifier, read on the
    /// main thread, or a random UUID when it is unavailable.
    static func systemIdGenerator() -> String {
        #if canImport(UIKit)
        let idfv: String?
        if Thread.isMainThread {
            idfv = MainActor.assumeIsolated { UIDevice.current.identifierForVendor?.uuidString }
        } else {
            idfv = DispatchQueue.main.sync { UIDevice.current.identifierForVendor?.uuidString }
        }
        return idfv ?? UUID().uuidString
        #else
        return UUID().uuidString
        #endif
    }

    var userId: String? {
        lock.withLock { cachedUserId }
    }

    /// The host-issued proof of `userId`, or nil when none was given.
    var userHash: String? {
        lock.withLock { cachedUserHash }
    }

    /// Ignores blank IDs. For the current user, only a new non-nil `userHash`
    /// is stored. A new user replaces the hash, or clears it. A hash that is
    /// too long is treated as missing.
    func setUserId(_ userId: String, userHash: String? = nil) {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        // Both travel in a request header on every call: an oversized value breaks all SDK
        // network traffic for good, since it is persisted.
        guard !trimmed.isEmpty, Self.fits(trimmed) else { return }
        let usableHash = userHash.flatMap { Self.fits($0) ? $0 : nil }
        if usableHash != userHash {
            log.e("User hash longer than \(Self.maxIdLength) characters is ignored")
        }
        let listeners: [() -> Void] = lock.withLock {
            if cachedUserId == trimmed {
                if let usableHash, usableHash != cachedUserHash {
                    cachedUserHash = usableHash
                    storage.set(usableHash, forKey: Self.keyUserHash)
                }
                return []
            }
            cachedUserId = trimmed
            cachedUserHash = usableHash
            storage.set(trimmed, forKey: Self.keyUserId)
            if let usableHash {
                storage.set(usableHash, forKey: Self.keyUserHash)
            } else {
                storage.remove(forKey: Self.keyUserHash)
            }
            return userChangedListeners
        }
        listeners.forEach { $0() }
    }

    func clearUserId() {
        let listeners: [() -> Void] = lock.withLock {
            guard cachedUserId != nil else { return [] }
            cachedUserId = nil
            cachedUserHash = nil
            storage.remove(forKey: Self.keyUserId)
            storage.remove(forKey: Self.keyUserHash)
            return userChangedListeners
        }
        listeners.forEach { $0() }
    }

    /// Called after the stored user ID actually changes: set to a new value,
    /// or cleared from non-nil. Never for a repeat of the current value.
    func addUserChangedListener(_ listener: @escaping () -> Void) {
        lock.withLock { userChangedListeners.append(listener) }
    }
}
