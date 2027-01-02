import Foundation

internal import DigiaVideoEngine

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

/// A video item's `railPosterUrl` (D20): the poster drawn on its rail card only, never in the full-screen player.
/// Nil unless it is a non-blank `https` string, so a missing, non-string or unusable value just drops out of the rail
/// card's poster chain. The scheme is lowercased for one cache key and stable URLs in tests, and to match Android, whose
/// image loader (Coil) compares it case-sensitively; iOS would load `HTTPS://` too. A plain URL: it has no BlurHash.
/// Never throws.
func railPosterUrlOf(_ value: Any?) -> String? {
    guard let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          trimmed.prefix(8).lowercased() == "https://",
          !trimmed.dropFirst(8).isEmpty
    else { return nil }
    return "https://" + trimmed.dropFirst("https://".count)
}

/// The posters the backend generated for the videos in one campaign: its `videoPosters` map, a
/// sibling of `templateConfig`, keyed by the video URL with its signing and expiry query
/// parameters removed (`mediaCacheIdentity(of:)`, the engine's cache identity).
///
/// The map belongs to the campaign: `CampaignModel.fromJson` reads it and hands it to the config
/// that renders the campaign, which puts it in the environment (`digiaVideoPosters`) for the
/// views that show a video. A video shows, in this order: the creator's own image at that place,
/// else `poster(forVideoUrl:)`, else the BlurHash, backdrop and spinner.
struct VideoPosters: Equatable {
    private let byKey: [String: VideoPoster]

    static let empty = VideoPosters(byKey: [:])

    var isEmpty: Bool { byKey.isEmpty }

    /// Reads the `videoPosters` value. A value that is not an object is an empty map, and an entry
    /// that does not read as a `VideoPoster` is dropped on its own, without touching the others.
    static func from(_ raw: Any?) -> VideoPosters {
        guard let json = raw as? [String: Any] else { return .empty }
        return VideoPosters(byKey: json.compactMapValues(VideoPoster.from))
    }

    /// The generated poster for the video at `url`, or `nil` for a campaign without one.
    ///
    /// `url` is the video as it will play, so a variable already filled in. It is trimmed and then
    /// keyed as text: going through `URL(string:)` first would rewrite spaces and non-ASCII
    /// characters, and the key would stop matching the one the backend stored. An unresolved
    /// `{{ variable }}` or a blank URL has no key, so no poster.
    func poster(forVideoUrl url: String) -> VideoPoster? {
        guard !byKey.isEmpty else { return nil }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("{{") else { return nil }
        return byKey[mediaCacheIdentity(of: trimmed)]
    }

    /// The still of one video: the creator's own image if it has one, else the generated poster.
    func still(own: VideoPoster?, forVideoUrl url: String) -> VideoPoster? {
        own ?? poster(forVideoUrl: url)
    }
}
