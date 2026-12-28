import Foundation

/// Names the campaigns a crash most plausibly came from.
///
/// A direct port of Android's `CrashAttribution.implicated`: a crash carries no
/// campaign, so the only evidence is the stack and what is on screen. One
/// occupant is the answer by itself. With several, an SDK frame whose symbol
/// name mentions an occupant's surface (`NudgeOrchestrator` → nudge) narrows it
/// down. With no such hint every occupant is implicated — dismissing a campaign
/// that did nothing wrong beats leaving the crashing one up to throw again on
/// the next frame, and nothing is blocklisted: a later trigger of any campaign
/// renders normally.
///
/// Pure: the caller reads the occupants and the frames. Never throws (any
/// failure → empty); every lookup below is total by construction (no force
/// unwraps, no unguarded indexing).
enum CampaignAttribution {
    /// The occupants implicated by `sdkFrames`, in occupant order.
    ///
    /// - `campaignHint` (a `cepCampaignId` known at the call site, e.g. the
    ///   routing payload) short-circuits to exactly that campaign, or to empty
    ///   when nothing on screen carries it.
    /// - Shield frames (`EngageShield`, `CrashShield`, `CampaignAttribution`,
    ///   `ObjCGuard`, `DigiaTry`) never count as hints: the shield's own
    ///   stack must not fool the SDK-vs-host check.
    /// - `source` joins the haystack as its raw token; it carries no kind
    ///   signal today (no source token names a surface), so narrowing rests on
    ///   the frames. It is matched anyway so a future source that does name
    ///   one narrows without a signature change.
    static func implicated(
        occupants: [SurfaceOccupant],
        sdkFrames: [String],
        source: ShieldSource,
        campaignHint: String? = nil
    ) -> [SurfaceOccupant] {
        if let hint = campaignHint {
            var seen = Set<String>()
            var matched: [SurfaceOccupant] = []
            for occupant in occupants where occupant.cepCampaignId == hint {
                if seen.insert(hint).inserted {
                    matched.append(occupant)
                }
            }
            return matched
        }
        var seenIds = Set<String>()
        var candidates: [SurfaceOccupant] = []
        for occupant in occupants {
            if seenIds.insert(occupant.cepCampaignId).inserted {
                candidates.append(occupant)
            }
        }
        guard candidates.count > 1 else { return candidates }
        let haystack = sdkFrames.filter { !ShieldFrames.isShieldSymbol($0) } + [source.rawValue]
        let narrowed = candidates.filter { occupant in
            let hints = hintsFor(occupant.kind)
            return haystack.contains { frame in
                hints.contains { hint in frame.contains(hint) }
            }
        }
        return narrowed.isEmpty ? candidates : narrowed
    }

    // These substrings match the SDK's own type names (verified against the
    // source: `NudgeCampaignSurface`, `SurveyReporter`, `GuideOrchestrator`,
    // `GamificationOrchestrator`/`GamePresenter`, `FloaterOrchestrator`,
    // `PipSurface`/`PipReporter`, `InlineCampaignController`, `DigiaSlot`,
    // `*Story*`, `*Carousel*`, `*Banner*`). Unlike Android no R8 rule pins
    // them — Swift symbols are not obfuscated — but a rename must still keep
    // matching the surface classes' simple names.
    //
    // Divergence from Android (`CrashAttribution.hintsFor`): the floater arm
    // also matches "Pip". Android's PiP surface classes all contain "Floater";
    // iOS's PiP surface is `PipSurface`/`PipReporter`, which contain no
    // "Floater", so without "Pip" a PiP crash would never narrow and would
    // always dismiss every occupant.
    private static func hintsFor(_ kind: SurfaceKind) -> [String] {
        switch kind {
        case .nudge: return ["Nudge"]
        case .survey: return ["Survey"]
        case .guide: return ["Guide", "Spotlight", "Tooltip"]
        case .gamification: return ["Game"]
        case .reels: return ["Reels"]
        case .floaterExpanded, .floaterCollapsed: return ["Floater", "Pip"]
        case .inline: return ["Inline", "Slot", "Story", "Carousel", "Banner"]
        }
    }
}

/// Reduces raw stack lines (`Thread.callStackSymbols`, `NSException`
/// `callStackSymbols`) to the SDK symbol names the shield reasons about.
///
/// One line looks like `4   DigiaEngage   0x0000000100abcdef $s11DigiaEngage... + 1234`
/// (index, image, address, symbol). Only the symbol crosses the boundary — no
/// addresses, no offsets, and never an exception reason: those can embed
/// server or host strings. Pure and total.
enum ShieldFrames {
    /// The module whose frames count as SDK evidence. Compared against the
    /// line's *image* column for equality (not `contains`): the test bundle
    /// image is `DigiaEngageTests`, which merely contains this token.
    static let sdkModuleToken = "DigiaEngage"

    /// At most this many SDK frames are kept per failure (mirrors Android's
    /// `MAX_FRAMES`, keeping a future record under 4 KB for any input).
    static let maxFrames = 10

    /// Symbols of the shield itself: matching them would attribute every
    /// failure to whatever the shield was doing, not to the crashing SDK
    /// code. Excluded both when collecting (`sdkSymbols`) and when matching
    /// (`CampaignAttribution.implicated` re-checks, so unfiltered input from
    /// a new call site degrades the same way).
    static let shieldSymbols = ["EngageShield", "CrashShield", "CampaignAttribution", "ObjCGuard", "DigiaTry"]

    /// Whether `symbol` is the shield's own (never SDK-vs-host evidence).
    static func isShieldSymbol(_ symbol: String) -> Bool {
        shieldSymbols.contains { symbol.contains($0) }
    }

    /// The SDK symbol names in `lines`, in stack order, capped at
    /// ``maxFrames``. Lines that do not parse, are not from the SDK module,
    /// or name the shield itself are dropped. Never traps.
    static func sdkSymbols(from lines: [String]) -> [String] {
        var out: [String] = []
        for line in lines {
            guard let symbol = symbolName(from: line), !isShieldSymbol(symbol) else { continue }
            out.append(symbol)
            if out.count >= maxFrames { break }
        }
        return out
    }

    /// The calling thread's SDK frames (``Thread/callStackSymbols`` filtered
    /// through ``sdkSymbols(from:)``). For a Swift error caught at the
    /// boundary: the boundary's own frames, not the throw site's — the throw
    /// site is above the boundary on this same stack, and its SDK frames are
    /// what attribution reads.
    static func current() -> [String] {
        sdkSymbols(from: Thread.callStackSymbols)
    }

    /// The symbol name on one `callStackSymbols` line, or nil when the line
    /// does not come from the SDK module. Truncates to 200 characters
    /// (mirrors Android's `MAX_FRAME_LENGTH`).
    static func symbolName(from line: String) -> String? {
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.count >= 4, tokens[1] == sdkModuleToken else { return nil }
        var symbolTokens = Array(tokens[3...])
        if symbolTokens.count >= 2, symbolTokens[symbolTokens.count - 2] == "+" {
            symbolTokens.removeLast(2)
        }
        let symbol = symbolTokens.joined(separator: " ")
        guard !symbol.isEmpty else { return nil }
        return symbol.count > 200 ? String(symbol.prefix(200)) : symbol
    }
}
