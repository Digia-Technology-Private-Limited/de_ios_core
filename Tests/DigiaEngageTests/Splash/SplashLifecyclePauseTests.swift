import Foundation
import Testing
import UIKit

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// AV-12b: the launch splash video pauses on willResignActive and resumes on didBecomeActive, only
/// when that pause stopped it and the clip has not ended, failed or closed since.
@Suite("Splash lifecycle pause", .tags(.splash))
@MainActor
struct SplashLifecyclePauseTests {
    final class FakePlayer: SplashLifecyclePlayable {
        var isPlaying = true
        var plays = 0
        var pauses = 0
        func play() { plays += 1; isPlaying = true }
        func pause() { pauses += 1; isPlaying = false }
    }

    private func post(_ name: Notification.Name, _ center: NotificationCenter) {
        center.post(name: name, object: nil)
    }

    @Test("willResignActive pauses a playing splash")
    func pausesOnResign() {
        let center = NotificationCenter()
        let player = FakePlayer()
        let sut = SplashLifecyclePause(player: player, center: center)
        post(UIApplication.willResignActiveNotification, center)
        #expect(player.pauses == 1)
        #expect(!player.isPlaying)
        #expect(sut.pausedByResign)
    }

    @Test("didBecomeActive resumes a splash paused by resign")
    func resumesOnActive() {
        let center = NotificationCenter()
        let player = FakePlayer()
        let sut = SplashLifecyclePause(player: player, center: center)
        post(UIApplication.willResignActiveNotification, center)
        post(UIApplication.didBecomeActiveNotification, center)
        #expect(player.plays == 1)
        #expect(player.isPlaying)
        #expect(!sut.pausedByResign)
    }

    @Test("no resume after the clip ended while inactive")
    func noResumeAfterEnd() {
        let center = NotificationCenter()
        let player = FakePlayer()
        let sut = SplashLifecyclePause(player: player, center: center)
        post(UIApplication.willResignActiveNotification, center)
        sut.markFinished()
        post(UIApplication.didBecomeActiveNotification, center)
        #expect(player.plays == 0)
    }

    @Test("no pause or resume once finished")
    func ignoredAfterFinish() {
        let center = NotificationCenter()
        let player = FakePlayer()
        let sut = SplashLifecyclePause(player: player, center: center)
        sut.markFinished()
        post(UIApplication.willResignActiveNotification, center)
        post(UIApplication.didBecomeActiveNotification, center)
        #expect(player.pauses == 0 && player.plays == 0)
    }

    @Test("didBecomeActive does not start a splash that was not playing at resign")
    func noResumeIfAlreadyPaused() {
        let center = NotificationCenter()
        let player = FakePlayer()
        player.isPlaying = false
        _ = SplashLifecyclePause(player: player, center: center)
        post(UIApplication.willResignActiveNotification, center)
        post(UIApplication.didBecomeActiveNotification, center)
        #expect(player.pauses == 0 && player.plays == 0)
    }

    @Test("stop removes the observers (closed splash)")
    func stopDetaches() {
        let center = NotificationCenter()
        let player = FakePlayer()
        let sut = SplashLifecyclePause(player: player, center: center)
        sut.stop()
        post(UIApplication.willResignActiveNotification, center)
        #expect(player.pauses == 0)
    }
}
