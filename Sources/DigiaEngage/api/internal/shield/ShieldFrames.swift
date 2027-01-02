import Foundation

/// Reads `callStackSymbols` lines (`index image address symbol + offset`) and
/// answers "is it ours?" (contract §2). The binary image decides, never a
/// symbol name: when the SDK is linked statically into the app's binary (SwiftPM
/// source, static CocoaPods), its frames carry the app's image and are not ours.
enum ShieldFrames {
    /// The image of the shipped (fat or shared) `DigiaEngage.framework`.
    static let sdkImage = "DigiaEngage"

    static let maxFrames = 10

    /// The shield's own type names. Used only to skip our plumbing frames.
    private static let shieldSymbols = ["CrashShield", "ObjCGuard", "DigiaTry", "DigiaFault", "ShieldPoint"]

    /// System libraries, and the libraries the SDK depends on when they are
    /// separate images. An image not listed here decides "not ours".
    private static let platformImages: Set<String> = [
        "AVFCore", "AVFoundation", "AttributeGraph", "CFNetwork", "Combine", "CoreAutoLayout",
        "CoreFoundation", "CoreGraphics", "CoreImage", "CoreMedia", "CoreText", "DigiaVideoEngine",
        "Foundation", "GraphicsServices", "ImageIO", "Lottie", "QuartzCore", "SDWebImage",
        "SDWebImageSVGCoder", "SDWebImageSwiftUI", "SwiftUI", "SwiftUICore", "UIKit", "UIKitCore",
        "WebKit", "dyld",
    ]

    static func isPlatform(_ image: String) -> Bool {
        // System dylibs are `lib….dylib`. A debug build keeps the app's own code
        // in `<App>.debug.dylib`, which is the host's.
        platformImages.contains(image)
            || (image.hasPrefix("lib") && image.hasSuffix(".dylib") && !image.hasSuffix(".debug.dylib"))
    }

    /// The deciding frame rule: walking out from the throw site, the first frame
    /// that is neither platform, library nor shield is ours or it is not.
    static func isOurs(_ lines: [String]) -> Bool {
        for line in lines {
            guard let frame = parse(line), !isPlatform(frame.image) else { continue }
            guard frame.image == sdkImage else { return false }
            if isShieldSymbol(frame.symbol) { continue }
            return true
        }
        return false
    }

    /// Our symbols in `lines`, in stack order, at most ``maxFrames``.
    static func sdkSymbols(from lines: [String]) -> [String] {
        var out: [String] = []
        for line in lines {
            guard let frame = parse(line), frame.image == sdkImage, !isShieldSymbol(frame.symbol)
            else { continue }
            out.append(String(frame.symbol.prefix(200)))
            if out.count >= maxFrames { break }
        }
        return out
    }

    private static func isShieldSymbol(_ symbol: String) -> Bool {
        shieldSymbols.contains { symbol.contains($0) }
    }

    private static func parse(_ line: String) -> (image: String, symbol: String)? {
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 4 else { return nil }
        var symbol = Array(tokens[3...])
        if symbol.count >= 2, symbol[symbol.count - 2] == "+" { symbol.removeLast(2) }
        return (tokens[1], symbol.joined(separator: " "))
    }
}
