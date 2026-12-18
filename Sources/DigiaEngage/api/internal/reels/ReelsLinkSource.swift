import Foundation
import Network
internal import DigiaVideoEngine

extension ReelsWindow {
    /// Whether the link is slow enough to give the neighbours' players back (D21 P2): the OS signals vote (Low Data Mode), the
    /// last warm's measured throughput does not. That 512 KiB warm runs while the current reel and the neighbour download too,
    /// so it reads far below the link's rate (a 3 Mbit link reads under 1.5 Mbit) and used to flip the plan to "first bytes only",
    /// after which every swipe landed on a poster. Reels only: the story viewer keeps the engine's rule with the measured vote.
    ///
    /// The trade-off (D21c): a link that is really slow but not flagged (3G, a weak Wi-Fi, 400 kbps) is not slow for reels, so the
    /// neighbours keep their players and buffer whole clips while the current reel's own download competes with them. Only the OS's own
    /// signal gives the players back (Low Data Mode). The engine's comment that "a measured slow link is caught by the measurement instead" holds for stories, not for reels.
    static func playerSlow(isExpensive: Bool, isConstrained: Bool) -> Bool {
        slowNetworkFor(isExpensive: isExpensive, isConstrained: isConstrained, measuredKbps: nil)
    }
}

/// The reels' own view of the link: the same OS path flags the engine's ``PathSlowNetworkSource`` reads, with the measured warm
/// throughput left out (``ReelsWindow/playerSlow(isExpensive:isConstrained:)``). A source of its own, because the shared one
/// also holds the samples the stories' warms note. Warms noted here are ignored.
private final class LinkFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var value = (expensive: false, constrained: false)
    func get() -> (expensive: Bool, constrained: Bool) { lock.withLock { value } }
    func set(_ new: (expensive: Bool, constrained: Bool)) { lock.withLock { value = new } }
}

final class ReelsLinkSource: SlowNetworkSource, @unchecked Sendable {
    static let shared = ReelsLinkSource()

    /// Creates the shared source, so its path monitor has its first path by the time a slot asks (a monitor answers a few
    /// milliseconds after it starts, and before that every link reads "not metered"). Called when a reels campaign is parsed.
    static func start() { _ = shared }

    private let flags: @Sendable () -> (expensive: Bool, constrained: Bool)
    private let monitor: NWPathMonitor?

    /// Production: follows the device's path.
    private convenience init() {
        let monitor = NWPathMonitor()
        let latest = LinkFlags()
        monitor.pathUpdateHandler = { path in latest.set((path.isExpensive, path.isConstrained)) }
        monitor.start(queue: DispatchQueue(label: "tech.digia.engage.reels-link", qos: .utility))
        self.init(flags: { latest.get() }, monitor: monitor)
    }

    /// Tests: a fixed answer.
    init(flags: @escaping @Sendable () -> (expensive: Bool, constrained: Bool), monitor: NWPathMonitor? = nil) {
        self.flags = flags
        self.monitor = monitor
    }

    var isSlow: Bool {
        let now = flags()
        return ReelsWindow.playerSlow(isExpensive: now.expensive, isConstrained: now.constrained)
    }

    var isMetered: Bool { flags().expensive }

    func noteWarm(bytes: Int, elapsed: TimeInterval) {}

    deinit { monitor?.cancel() }
}

/// The link source a reels surface plans with: the surface's override (the stories' test hook, tests) or ``ReelsLinkSource/shared``.
/// Never the engine's ``PathSlowNetworkSource``, whose measured throughput would flip `isSlow` for reels (D21 P2).
func reelsSlowSource(override: (any SlowNetworkSource)?) -> any SlowNetworkSource { override ?? ReelsLinkSource.shared }
