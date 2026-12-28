import Foundation
import Testing
@testable import DigiaEngage

/// Contract §2 and §7: what counts as our crash. Production:
/// `ShieldFrames.isOurs` and `CrashDiagnostics.ourCrashFrames`.
@Suite("Shield ownership")
struct ShieldOwnershipTests {
    private func line(_ image: String, _ symbol: String = "$s4some6symbolyyF") -> String {
        "3   \(image)   0x0000000100abcdef \(symbol) + 1234"
    }

    @Test("the first frame that is not the system's decides")
    func decidingFrame() {
        #expect(ShieldFrames.isOurs([line("CoreFoundation"), line("libswiftCore.dylib"), line("DigiaEngage")]))
        // A host exception thrown inside our views has our frames below it.
        #expect(!ShieldFrames.isOurs([line("CoreFoundation"), line("HostApp"), line("DigiaEngage")]))
        // Linked statically, the image is the app's whatever the symbol says.
        #expect(!ShieldFrames.isOurs([line("HostApp", "$s11DigiaEngage5NudgeyyF")]))
        // Our own trampoline around a host call does not make the crash ours.
        #expect(!ShieldFrames.isOurs([line("DigiaEngage", "DigiaTry"), line("HostApp"), line("DigiaEngage")]))
    }

    /// The shape of `MXCallStackTree.jsonRepresentation()`: one chain per thread.
    private func tree(_ threads: [(attributed: Bool, images: [String])]) -> Data {
        let stacks: [[String: Any]] = threads.map { thread in
            var chain: [[String: Any]] = []
            for (depth, image) in thread.images.enumerated().reversed() {
                var frame: [String: Any] = [
                    "binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743", "binaryName": image,
                    "offsetIntoBinaryTextSegment": 256 + depth, "address": 4_380_000_000, "sampleCount": 1,
                ]
                if !chain.isEmpty { frame["subFrames"] = chain }
                chain = [frame]
            }
            return ["threadAttributed": thread.attributed, "callStackRootFrames": chain]
        }
        let root: [String: Any] = ["callStacks": stacks, "callStackPerThread": true]
        return (try? JSONSerialization.data(withJSONObject: root)) ?? Data()
    }

    @Test("a MetricKit crash is ours only when the crashed thread's deciding frame is")
    func metricKitDecidingFrame() {
        let ours = tree([
            (false, ["libsystem_kernel.dylib", "HostApp"]),
            (true, ["libswiftCore.dylib", "DigiaEngage", "HostApp", "dyld"]),
        ])
        #expect(CrashDiagnostics.ourCrashFrames(callStackTree: ours) == ["DigiaEngage+0x101"])
        let host = tree([
            (false, ["DigiaEngage"]),
            (true, ["libswiftCore.dylib", "HostApp", "DigiaEngage", "dyld"]),
        ])
        #expect(CrashDiagnostics.ourCrashFrames(callStackTree: host) == nil)
    }

    @Test("a stack listed from the thread's start is read from the other end")
    func metricKitReversedOrder() {
        let rootFirst = tree([(true, ["dyld", "HostApp", "DigiaEngage", "libswiftCore.dylib"])])
        #expect(CrashDiagnostics.ourCrashFrames(callStackTree: rootFirst) == ["DigiaEngage+0x102"])
    }

    @Test("an unreadable call stack is nobody's")
    func metricKitGarbage() {
        #expect(CrashDiagnostics.ourCrashFrames(callStackTree: Data("[1".utf8)) == nil)
        #expect(CrashDiagnostics.ourCrashFrames(callStackTree: tree([])) == nil)
    }
}
