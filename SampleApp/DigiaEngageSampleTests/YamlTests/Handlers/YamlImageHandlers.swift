import Foundation

/// `assertImages`: which image URLs the SDK's image loader was asked for since the most recent
/// `launchApp`. Added for the video poster tests (de_workspace#388): the commands that assert on
/// pixels cannot tell which still a video asked for, but the request log can.
let yamlImageHandlers: [String: YamlHandler] = [
    "assertImages": assertImages,
]

@MainActor private func assertImages(_ world: YamlWorld, _ args: [String: Any]) async throws {
    _ = try world.sdk
    func urls(_ key: String) throws -> [String] {
        guard let raw = args[key] else { return [] }
        guard let list = raw as? [String] else {
            throw YamlTestFailure(
                "assertImages: \(key) must be a list of URLs",
                expected: "\(key): [url, ...]",
                actual: "\(raw)",
                line: world.step.line)
        }
        // The same replacement a fixture file gets, so `{{TESTKIT_ASSET_ORIGIN}}` means the
        // origin the campaign's own URLs were given.
        guard let workspace = FixtureLoader.workspaceURL() else { return list }
        return list.map { FixtureLoader.resolveAssetOrigin(in: $0, workspaceUrl: workspace) }
    }
    let requested = try urls("requested")
    let notRequested = try urls("notRequested")
    if requested.isEmpty && notRequested.isEmpty {
        throw YamlTestFailure(
            "assertImages: nothing to check",
            expected: "requested and/or notRequested",
            line: world.step.line)
    }
    // Loads start off the main thread: poll like assertMedia (600 rounds of 10 ms).
    var seen = YamlImageStubLoader.requestedURLs()
    var rounds = 0
    while !requested.allSatisfy(seen.contains), rounds < 600 {
        try? await Task.sleep(nanoseconds: 10_000_000)
        seen = YamlImageStubLoader.requestedURLs()
        rounds += 1
    }
    let missing = requested.filter { !seen.contains($0) }
    if !missing.isEmpty {
        throw YamlTestFailure(
            "the SDK never asked for image \(missing.joined(separator: ", "))",
            expected: "requested: \(requested)",
            actual: "asked for \(seen)",
            line: world.step.line)
    }
    let unwanted = notRequested.filter(seen.contains)
    if !unwanted.isEmpty {
        throw YamlTestFailure(
            "the SDK asked for image \(unwanted.joined(separator: ", "))",
            expected: "notRequested: \(notRequested)",
            actual: "asked for \(seen)",
            line: world.step.line)
    }
}
