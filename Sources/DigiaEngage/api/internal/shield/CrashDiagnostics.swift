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
    ///
    /// No recursion in our code: a stack-overflow crash nests hundreds of
    /// `subFrames`. `JSONSerialization` refuses a tree past its own depth limit
    /// (512 levels, about 250 frames) by throwing, which reads as "not ours".
    static func ourCrashFrames(callStackTree json: Data) -> [String]? {
        guard let top = (try? JSONSerialization.jsonObject(with: json)) as? NSDictionary else { return nil }
        // Apple documents the tree under a `callStackTree` key; accept it bare too.
        // https://developer.apple.com/documentation/metrickit/mxcallstacktree/jsonrepresentation()
        let tree = top["callStackTree"] as? NSDictionary ?? top
        // Only the thread the system blames: with none, it is not known to be ours.
        guard let stacks = tree["callStacks"] as? [Any],
            let stack = stacks.lazy.compactMap({ $0 as? NSDictionary })
                .first(where: { $0["threadAttributed"] as? Bool == true })
        else { return nil }
        var frames: [(binaryName: String?, offset: UInt64)] = []
        var next = (stack["callStackRootFrames"] as? NSArray)?.firstObject as? NSDictionary
        // A crash stack is one chain; the depth cap is for hostile input.
        while let frame = next, frames.count < 512 {
            // Parsed from its text, so a negative, fractional or oversized
            // number (or a string) reads as 0 instead of trapping.
            // trap-safe: `UInt64(String)` is the failable initialiser.
            let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber).flatMap { UInt64($0.stringValue) }
            frames.append((frame["binaryName"] as? String, offset ?? 0))
            next = (frame["subFrames"] as? NSArray)?.firstObject as? NSDictionary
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
                .map { "\(ShieldFrames.sdkImage)+0x\(String($0.offset, radix: 16))" }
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

#if canImport(MetricKit)
    @available(iOS 14, *)
    private final class Subscriber: NSObject, MXMetricManagerSubscriber {
        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            let crashes = payloads.flatMap { $0.crashDiagnostics ?? [] }.map {
                (tree: $0.callStackTree.jsonRepresentation(), type: "MXCrash.signal\($0.signal?.intValue ?? 0)")
            }
            guard !crashes.isEmpty else { return }
            // `JSONSerialization` recurses once per nesting level: a deep crash
            // stack needs more than the 384 KB that overflowed in testing, too
            // close to a background thread's 512 KB. Read on our own stack.
            let reader = Thread {
                for crash in crashes {
                    CrashDiagnostics.record(callStackTree: crash.tree, type: crash.type)
                }
            }
            reader.stackSize = 2 * 1_024 * 1_024
            reader.start()
        }
    }
#endif
}
