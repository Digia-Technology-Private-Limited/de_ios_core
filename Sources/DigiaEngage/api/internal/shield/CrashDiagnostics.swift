import Foundation
#if canImport(MetricKit)
import MetricKit
#endif

/// Contract §7 on iOS: Swift traps, signals and uncaught exceptions that nothing
/// in the process can catch, read from MetricKit on a later launch and recorded
/// when the crashed thread is ours. MetricKit hands diagnostics to every
/// subscriber, so the host's own reporters are untouched.
enum CrashDiagnostics {
#if canImport(MetricKit)
    nonisolated(unsafe) private static var subscriber: AnyObject?
#endif

    /// Idempotent. The subscriber is kept for the life of the process:
    /// `MXMetricManager` does not retain it.
    @MainActor
    static func install() {
#if canImport(MetricKit)
        guard #available(iOS 14, *), subscriber == nil else { return }
        let added = Subscriber()
        subscriber = added
        MXMetricManager.shared.add(added)
#endif
    }

    /// Our frames (`DigiaEngage+0x<offset>`) on the crashed thread of one
    /// `MXCallStackTree` JSON, or nil when the crash is not ours.
    static func ourCrashFrames(callStackTree json: Data) -> [String]? {
        guard let tree = try? JSONDecoder().decode(Tree.self, from: json),
            let stack = tree.callStacks.first(where: { $0.threadAttributed == true }) ?? tree.callStacks.first,
            var frame = stack.callStackRootFrames.first
        else { return nil }
        var frames = [frame]
        // A crash stack is one chain; the depth cap is for hostile input.
        while let next = frame.subFrames?.first, frames.count < 512 {
            frames.append(next)
            frame = next
        }
        // The chain may run either way. Put the thread's entry point last.
        if let first = frames.first?.binaryName, isThreadStart(first) || (first == "libsystem_pthread.dylib"
            && frames.last?.binaryName == "libsystem_kernel.dylib")
        {
            frames.reverse()
        }
        for frame in frames {
            guard let image = frame.binaryName, !ShieldFrames.isPlatform(image) else { continue }
            guard image == ShieldFrames.sdkImage else { return nil }
            return frames
                .filter { $0.binaryName == ShieldFrames.sdkImage }
                .prefix(ShieldFrames.maxFrames)
                .map { "\(ShieldFrames.sdkImage)+0x\(String($0.offsetIntoBinaryTextSegment ?? 0, radix: 16))" }
        }
        return nil
    }

    private static func isThreadStart(_ image: String) -> Bool {
        image == "dyld" || image == "libdyld.dylib"
    }

    static func record(callStackTree json: Data, type: String, into directory: URL? = nil) {
        guard let frames = ourCrashFrames(callStackTree: json) else { return }
        CrashRecordStore.persist(
            ShieldFailure(source: .osDiagnostic, errorName: type, sdkFrames: frames), in: directory)
    }

    private struct Tree: Decodable {
        struct Stack: Decodable {
            let threadAttributed: Bool?
            let callStackRootFrames: [Frame]
        }

        final class Frame: Decodable {
            let binaryName: String?
            let offsetIntoBinaryTextSegment: Int?
            let subFrames: [Frame]?
        }

        let callStacks: [Stack]
    }

#if canImport(MetricKit)
    @available(iOS 14, *)
    private final class Subscriber: NSObject, MXMetricManagerSubscriber {
        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            for payload in payloads {
                for crash in payload.crashDiagnostics ?? [] {
                    let type = "MXCrash.signal\(crash.signal?.intValue ?? 0)"
                    CrashDiagnostics.record(callStackTree: crash.callStackTree.jsonRepresentation(), type: type)
                }
            }
        }
    }
#endif
}
