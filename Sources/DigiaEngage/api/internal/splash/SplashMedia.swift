internal import DigiaVideoEngine
import Foundation

/// Finds and rewrites the media URLs in a splash's raw canvas JSON.
///
/// A media source is an object with `url` and optionally `darkUrl`, held under a `source` key (an
/// image, Lottie or video widget, an image fill, a background), or a video's `poster`; a story page's
/// `thumbnailUrl` is a bare URL string. A `source` may be wrapped as
/// `{ "value": … }`. Walking the raw JSON, not the parsed model, means the same walk covers nested
/// content (carousel slides, story pages) and the rewritten JSON goes through the normal parser.
/// A video with no `props.poster` takes the poster the backend sent in the campaign's sibling `videoPosters`
/// map, found by `mediaCacheIdentity(of: video url)`, so it is downloaded and rewritten like `props.poster`.
/// Only `http` and `https` URLs count: anything else is not downloaded and is left alone.
enum SplashMedia {
    /// Every remote media URL, once, in first-seen order.
    static func urls(in json: Any) -> [String] {
        var seen = Set<String>(), ordered: [String] = []
        _ = rewrite(json) { url in
            if seen.insert(url).inserted { ordered.append(url) }
            return nil
        }
        return ordered
    }

    /// Returns a copy with each media URL replaced by `replacement(url)` when it returns non-nil.
    static func rewrite(_ json: Any, _ replacement: (String) -> String?) -> Any {
        let posters = (json as? [String: Any])?["videoPosters"] as? [String: Any] ?? [:]
        return walk(json, posters, replacement)
    }

    private static func walk(_ node: Any, _ posters: [String: Any], _ replacement: (String) -> String?) -> Any {
        if var dict = node as? [String: Any] {
            if !posters.isEmpty { dict = withVideoPoster(dict, posters) }
            var out: [String: Any] = [:]
            for (key, value) in dict {
                switch key {
                case "source", "poster": out[key] = walkSource(value, replacement)
                case "thumbnailUrl": out[key] = walkUrl(value, replacement)
                default: out[key] = walk(value, posters, replacement)
                }
            }
            return out
        }
        if let array = node as? [Any] { return array.map { walk($0, posters, replacement) } }
        return node
    }

    /// A video widget with no `props.poster`, given its entry from `videoPosters` when there is one.
    private static func withVideoPoster(_ widget: [String: Any], _ posters: [String: Any]) -> [String: Any] {
        guard let type = widget["type"] as? String, type == "video" || type.hasSuffix("/videoPlayer"),
              var props = widget["props"] as? [String: Any], props["poster"] == nil,
              let url = videoUrl(in: props["source"]),
              let poster = posters[mediaCacheIdentity(of: url)] else { return widget }
        props["poster"] = poster
        var out = widget
        out["props"] = props
        return out
    }

    private static func videoUrl(in source: Any?) -> String? {
        guard let dict = source as? [String: Any] else { return nil }
        if dict.count == 1, let inner = dict["value"] { return videoUrl(in: inner) }
        return dict["url"] as? String
    }

    private static func walkSource(_ node: Any, _ replacement: (String) -> String?) -> Any {
        guard var dict = node as? [String: Any] else { return walk(node, [:], replacement) }
        if dict.count == 1, let inner = dict["value"] { return ["value": walkSource(inner, replacement)] }
        for key in ["url", "darkUrl"] {
            if let url = dict[key] as? String, isRemote(url), let new = replacement(url) { dict[key] = new }
        }
        return dict
    }

    /// A story page's `thumbnailUrl`: a bare URL string, not a `source` object.
    private static func walkUrl(_ node: Any, _ replacement: (String) -> String?) -> Any {
        guard let url = node as? String, isRemote(url), let new = replacement(url) else { return node }
        return new
    }

    private static func isRemote(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }
}

extension SplashMedia {
    /// Whether the canvas has a video widget, so the splash sets an ambient audio session.
    static func containsVideo(in json: Any) -> Bool {
        if let dict = json as? [String: Any] {
            if let type = dict["type"] as? String, type == "video" || type.hasSuffix("/videoPlayer") { return true }
            return dict.values.contains { containsVideo(in: $0) }
        }
        if let array = json as? [Any] { return array.contains { containsVideo(in: $0) } }
        return false
    }
}
