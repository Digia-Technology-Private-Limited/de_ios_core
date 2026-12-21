import Testing

@testable import DigiaEngage

/// The idle-timer holder (D24 6): the host's `isIdleTimerDisabled` is saved at the first hold and put back at the last, over a
/// fake flag, so no real application state is touched.
@MainActor
@Suite("Screen awake", .tags(.unit))
struct ScreenAwakeTests {
    private final class Flag {
        var value: Bool
        init(_ value: Bool) { self.value = value }
    }

    private func make(host: Bool) -> (ScreenAwake, Flag) {
        let flag = Flag(host)
        return (ScreenAwake(read: { flag.value }, write: { flag.value = $0 }), flag)
    }

    // Fails if `acquire` does not set the flag, or `releaseOne` does not put the saved value back (`holds == 0` branch).
    @Test("awake while held, the host's false comes back after")
    func setsAndRestores() {
        let (awake, flag) = make(host: false)
        let hold = awake.acquire()
        #expect(flag.value)
        hold.release()
        #expect(!flag.value)
    }

    // Fails if the saved value is overwritten by our own `true` (saving after the write, or saving on every acquire): a host that
    // had it on would lose it when we leave.
    @Test("a host that had it on keeps it on after the last release")
    func keepsHostTrue() {
        let (awake, flag) = make(host: true)
        let first = awake.acquire()
        let second = awake.acquire()
        first.release()
        second.release()
        #expect(flag.value)
    }

    // Fails if the count is a bool (the first release would let the screen sleep under the other surface), or the second acquire
    // saves again (it would save our own `true` and never restore the host's false).
    @Test("two overlapping surfaces: the first to leave keeps it awake, the last restores")
    func overlapping() {
        let (awake, flag) = make(host: false)
        let first = awake.acquire()
        let second = awake.acquire()
        first.release()
        #expect(flag.value, "still held by the second")
        second.release()
        #expect(!flag.value)
    }

    // Fails if a release is not idempotent per token: the double `onDisappear` of one surface would release the other's hold.
    @Test("a token releases once")
    func idempotentRelease() {
        let (awake, flag) = make(host: false)
        let first = awake.acquire()
        let second = awake.acquire()
        first.release()
        first.release()
        #expect(flag.value, "the second's hold survives the first's repeated release")
        second.release()
        #expect(!flag.value)
    }

    // Fails if a token's `deinit` does not let go (a surface torn down with no `onDisappear` would keep the screen awake for good).
    @Test("a token dropped without a release lets go by itself")
    func deinitSafetyNet() async {
        let (awake, flag) = make(host: false)
        var hold: ScreenAwake.Hold? = awake.acquire()
        #expect(flag.value)
        hold = nil
        for _ in 0 ..< 100 where flag.value { await Task.yield() }
        #expect(!flag.value)
        #expect(!awake.isHeld)
        _ = hold
    }

    // Fails if the restore does not check the flag is still the `true` we set: a host that turned it off while we held it would have
    // the saved `true` forced back on.
    @Test("a host that changed the flag while we held it keeps its choice")
    func hostChangeWins() {
        let (awake, flag) = make(host: true)
        let hold = awake.acquire()
        flag.value = false
        hold.release()
        #expect(!flag.value)
    }
}
