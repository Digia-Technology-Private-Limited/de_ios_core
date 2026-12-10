import Foundation

/// The still a video shows before its first frame: the poster the dashboard cut (ADR-009).
///
/// Wire shape `{ url, placeholder: { type: "blurhash", blurHash }, videoUrl, frameMs }`; only
/// `url` and `placeholder` are read. Anything malformed is no poster, never an error.
struct VideoPoster: Equatable {
    let url: String
    /// Shown while the poster JPEG loads; only a `blurhash` placeholder with a hash carries one.
    let blurHash: String?

    /// Returns `nil` for a non-object value or a missing, blank or non-`http(s)` `url`. A `file:` URL
    /// inside the splash store folder is also taken: a cached splash rewrites its poster to one.
    static func from(_ raw: Any?) -> VideoPoster? {
        guard let json = raw as? [String: Any],
              let url = (json["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let parsed = URL(string: url),
              isRemote(parsed) || SplashStore.isInStore(parsed)
        else { return nil }
        let blurHash = ImagePlaceholder.from(json["placeholder"] as? [String: Any])?.stillBlurHash
        return VideoPoster(url: url, blurHash: blurHash)
    }

    private static func isRemote(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }
}
