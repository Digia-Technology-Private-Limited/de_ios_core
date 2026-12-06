import AVFoundation
import Testing

#if canImport(DigiaEngage)
    @testable import DigiaEngage
#endif

/// Guards that the splash gives the audio session back only if it is still the splash's, so a category
/// the host set while the splash showed is never undone.
@Suite("Splash audio session", .serialized, .tags(.integration, .splash))
@MainActor
struct SplashAudioSessionTests {
    @Test("restore puts back the category from before the splash")
    func restoresItsOwn() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.soloAmbient)
        let audio = SplashAudioSession()
        audio.activateAmbient()
        #expect(session.category == .ambient)
        audio.restore()
        #expect(session.category == .soloAmbient)
    }

    @Test("restore leaves a category the host set during the splash")
    func keepsTheHosts() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.soloAmbient)
        let audio = SplashAudioSession()
        audio.activateAmbient()
        try session.setCategory(.playback)
        audio.restore()
        #expect(session.category == .playback)
    }
}
