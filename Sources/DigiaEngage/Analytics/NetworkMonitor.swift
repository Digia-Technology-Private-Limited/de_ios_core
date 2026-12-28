import Foundation
import Network

/// Whether the device has a network, so analytics can pause while offline
/// instead of spending retries, and send as soon as the network returns.
protocol NetworkMonitor: AnyObject, Sendable {
    /// False only when the OS reports no usable network.
    var isOnline: Bool { get }
    /// Starts reporting changes to [onChange], from any thread.
    func start(_ onChange: @escaping @Sendable (_ online: Bool) -> Void)
    func stop()
}

/// Never pauses delivery. For tests, and for containers built without one.
final class AlwaysOnlineNetworkMonitor: NetworkMonitor, @unchecked Sendable {
    var isOnline: Bool { true }
    func start(_ onChange: @escaping @Sendable (Bool) -> Void) {}
    func stop() {}
}

/// Follows the device's network through `NWPathMonitor`. Needs no permission.
/// Reports online until its first update, so a slow first report never holds
/// back delivery.
final class PathNetworkMonitor: NetworkMonitor, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "tech.digia.engage.network-monitor", qos: .utility)
    private let lock = NSLock()
    private var online = true
    private var started = false
    private var onChange: (@Sendable (Bool) -> Void)?

    var isOnline: Bool {
        if let simulated = Self.simulatedOnline { return simulated }
        return lock.withLock { online }
    }

    func start(_ onChange: @escaping @Sendable (Bool) -> Void) {
        let shouldStart = lock.withLock {
            defer { started = true }
            return !started
        }
        guard shouldStart else { return }
        lock.withLock { self.onChange = onChange }
        Self.register(self)
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let now = path.status == .satisfied
            let changed = self.lock.withLock {
                defer { self.online = now }
                return self.online != now
            }
            // While a test pins the network, the device's own reports change nothing.
            if changed, Self.simulatedOnline == nil { onChange(now) }
        }
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.cancel()
    }

    // MARK: - Test-only network override

    // Test-only: pins what every monitor reports, as Flutter's
    // `PlatformNetworkMonitor.setSimulatedOnline` does. nil (the default, and
    // what production always has) follows the device. Never set outside tests.
    private static let overrideLock = NSLock()
    nonisolated(unsafe) private static var simulated: Bool?
    nonisolated(unsafe) private static let live = NSHashTable<PathNetworkMonitor>.weakObjects()

    private static var simulatedOnline: Bool? { overrideLock.withLock { simulated } }

    private static func register(_ monitor: PathNetworkMonitor) {
        overrideLock.withLock { live.add(monitor) }
    }

    /// Test-only. Pins the network every monitor reports (nil follows the device again) and tells
    /// each started monitor's listener when what it reports changes.
    static func setSimulatedOnlineForTesting(_ value: Bool?) {
        let (monitors, before) = overrideLock.withLock { () -> ([PathNetworkMonitor], Bool?) in
            let previous = simulated
            simulated = value
            return (live.allObjects, previous)
        }
        for monitor in monitors {
            let device = monitor.lock.withLock { monitor.online }
            let was = before ?? device
            let now = value ?? device
            if was != now, let onChange = monitor.lock.withLock({ monitor.onChange }) { onChange(now) }
        }
    }
}
