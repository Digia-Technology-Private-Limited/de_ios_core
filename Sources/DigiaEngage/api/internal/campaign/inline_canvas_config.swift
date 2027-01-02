import Foundation

struct TrustedTimeAnchor: Equatable {
    /// Test-only seam: when set, replaces `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)`
    /// so tests can advance the monotonic clock deterministically. Defaults to nil (real clock).
    nonisolated(unsafe) static var monotonicNsecForTesting: (() -> UInt64)? = nil

    private static func currentMonotonicNsec() -> UInt64 {
        monotonicNsecForTesting?() ?? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    }

    let serverEpochMs: Int64
    let continuousNanoseconds: UInt64

    static func capture(_ serverEpochMs: Int64?) -> TrustedTimeAnchor? {
        // Match the four-digit years supported by timer instants.
        guard let serverEpochMs, (1...253_402_300_799_999).contains(serverEpochMs) else { return nil }
        return TrustedTimeAnchor(
            serverEpochMs: serverEpochMs,
            // Includes device sleep without following wall-clock changes.
            continuousNanoseconds: currentMonotonicNsec()
        )
    }

    func nowMs() -> Int64 {
        let now = Self.currentMonotonicNsec()
        let elapsed = (max(now, continuousNanoseconds) - continuousNanoseconds) / 1_000_000
        // trap-safe: server epoch is range-checked at capture, elapsed is a monotonic difference
        return serverEpochMs + Int64(elapsed)
    }
}

enum TimerCampaignState: String, Equatable { case teaser, running, urgent, ended }

enum TimerInstantSource: Equatable {
    case fixed(Int64)
    case fromVariable(String)

    var sourceName: String {
        switch self { case .fixed: "fixed"; case .fromVariable: "fromVariable" }
    }

    func resolve(_ variables: [String: String]?) -> Int64? {
        switch self {
        case .fixed(let value): value
        case .fromVariable(let token): variables?[token].flatMap(parseOffsetInstantMs)
        }
    }
}

struct StatefulTimerRule: Equatable {
    let id: String
    let state: TimerCampaignState?
    let canvas: CampaignCanvas?
    var cornerRadius: Double? = nil
    var margin: InlineCanvasMargin? = nil
}

struct ResolvedTimerCanvas: Equatable {
    let stateID: String
    let state: TimerCampaignState
    let canvas: CampaignCanvas?
    let remainingSeconds: Int64
    let deadlineSource: String
    var cornerRadius: Double? = nil
    var margin: InlineCanvasMargin? = nil

    var analyticsContext: TimerEventContext {
        TimerEventContext(
            state: stateID,
            secondsRemaining: remainingSeconds,
            deadlineSource: deadlineSource
        )
    }
}

struct StatefulTimerConfig: Equatable {
    let timeAnchor: TrustedTimeAnchor
    let startsAt: TimerInstantSource?
    let deadline: TimerInstantSource
    let urgentBelowSeconds: Int64?
    let rules: [StatefulTimerRule]
    /// The dashboard's `fallbackValue` of each variable, used when the trigger sends no value for it.
    var variableDefaults: [String: String] = [:]

    /// Resolves against the trigger's variables with each schema's fallback filling an empty one.
    func resolve(schemas: [VariableSchema], cepVars: [String: String]?) -> ResolvedTimerCanvas? {
        resolve(buildVariableContext(schemas: schemas, cepVars: cepVars).values)
    }

    func resolve(_ triggerVariables: [String: String]?) -> ResolvedTimerCanvas? {
        let variables = variableDefaults.merging(
            (triggerVariables ?? [:]).filter { !$0.value.isEmpty }
        ) { _, trigger in trigger }
        guard let deadlineMs = deadline.resolve(variables) else { return nil }
        let startsAtMs = startsAt?.resolve(variables)
        // A start without a deadline is a teaser; a deadline already passed is
        // over. `startsAtMs.map` keeps the "no start" case total: nil means no
        // constraint to violate, so only a start at/after the deadline degrades.
        let startsAfterDeadline = startsAtMs.map { $0 >= deadlineMs } ?? true
        if startsAt != nil, startsAfterDeadline { return nil }
        let now = timeAnchor.nowMs()
        let remainingMs = deadlineMs - now
        let remainingSeconds = (max(0, remainingMs) + 999) / 1_000
        let state: TimerCampaignState
        if let startsAtMs, now < startsAtMs { state = .teaser }
        else if now >= deadlineMs { state = .ended }
        else if let urgentBelowSeconds, remainingSeconds <= urgentBelowSeconds { state = .urgent }
        else { state = .running }
        guard let rule = rules.first(where: { $0.state == nil || $0.state == state })
        else { return nil }
        return ResolvedTimerCanvas(
            stateID: rule.id,
            state: state,
            canvas: rule.canvas,
            remainingSeconds: remainingSeconds,
            deadlineSource: deadline.sourceName,
            cornerRadius: rule.cornerRadius,
            margin: rule.margin
        )
    }

    /// The `stateful.version`: 1 when absent, -1 when not a number.
    static func version(_ stateful: [String: Any]) -> Int {
        stateful.isAbsent("version") ? 1 : stateful.int("version", default: -1)
    }

    static func fromJson(
        _ json: [String: Any],
        designTokens: DesignTokenCatalog,
        timeAnchor: TrustedTimeAnchor?,
        variableDefaults: [String: String] = [:]
    ) throws -> StatefulTimerConfig? {
        guard let timeAnchor,
              let stateful = json.object("stateful"),
              version(stateful) == 1,
              let sources = stateful["sources"] as? [[String: Any]], sources.count == 1,
              let source = sources.first,
              source["kind"] as? String == "timer",
              source["mode"] as? String == "countdown",
              let deadline = parseSource(source.object("deadline"))
        else { return nil }

        let startsAt: TimerInstantSource?
        if source["startsAt"] == nil || source["startsAt"] is NSNull { startsAt = nil }
        else {
            guard let parsed = parseSource(source.object("startsAt")) else { return nil }
            startsAt = parsed
        }
        let urgent: Int64?
        if source["urgentBelowSeconds"] == nil || source["urgentBelowSeconds"] is NSNull {
            urgent = nil
        } else {
            guard let number = source["urgentBelowSeconds"] as? NSNumber else { return nil }
            let value = number.int64Value
            guard number.doubleValue == Double(value), value >= 0 else { return nil }
            urgent = value > 0 ? value : nil
        }

        guard let rawRules = stateful["rules"] as? [[String: Any]], !rawRules.isEmpty else { return nil }
        var rules: [StatefulTimerRule] = []
        for raw in rawRules {
            let whenJSON = raw.object("when")
            let state: TimerCampaignState?
            if let whenJSON {
                guard let rawState = whenJSON["is"] as? String,
                      let parsed = TimerCampaignState(rawValue: rawState)
                else { continue }
                state = parsed
            } else { state = nil }
            let canvas: CampaignCanvas?
            if raw["canvas"] == nil || raw["canvas"] is NSNull { canvas = nil }
            else {
                guard let rawCanvas = raw.object("canvas"),
                      let parsed = try parseOrNil({ try CampaignCanvasParser(designTokens: designTokens).parse(rawCanvas) })
                else { return nil }
                canvas = parsed
            }
            guard let id = raw.nonBlankString("id") else { return nil }
            let cornerRadius: Double? = raw["cornerRadius"] == nil || raw["cornerRadius"] is NSNull
                ? nil : raw.double("cornerRadius", default: 0).finiteOrZero
            let margin = raw.object("layout")?.object("margin").map { margin in
                InlineCanvasMargin(
                    top: margin.double("top", default: 0).finiteOrZero,
                    right: margin.double("right", default: 0).finiteOrZero,
                    bottom: margin.double("bottom", default: 0).finiteOrZero,
                    left: margin.double("left", default: 0).finiteOrZero
                )
            }
            rules.append(StatefulTimerRule(
                id: id, state: state, canvas: canvas, cornerRadius: cornerRadius, margin: margin
            ))
        }
        guard rules.contains(where: { $0.state == nil }) else { return nil }
        return StatefulTimerConfig(
            timeAnchor: timeAnchor,
            startsAt: startsAt,
            deadline: deadline,
            urgentBelowSeconds: urgent,
            rules: rules,
            variableDefaults: variableDefaults
        )
    }

    private static func parseSource(_ json: [String: Any]?) -> TimerInstantSource? {
        guard let json, let source = json["source"] as? String else { return nil }
        switch source {
        case "fixed":
            guard let at = json["at"] as? String, let value = parseOffsetInstantMs(at) else { return nil }
            return .fixed(value)
        case "fromVariable":
            guard let token = (json["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else { return nil }
            return .fromVariable(token)
        default: return nil
        }
    }
}

private func parseOffsetInstantMs(_ raw: String) -> Int64? {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let javaScriptDate = #"^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{1,2} [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT[+-][0-9]{4}(?: \([^()\r\n]+\))?$"#
    if value.range(of: javaScriptDate, options: .regularExpression) != nil {
        let parts = value.components(separatedBy: " ")
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        // trap-safe: `parts.count >= 6`, so indices 1...5 below are in bounds.
        guard parts.count >= 6, let month = months.firstIndex(of: parts[1]) else { return nil }
        let monthText = String(format: "%02d", month + 1)
        let day = String(("0" + parts[2]).suffix(2))
        value = "\(parts[3])-\(monthText)-\(day)T\(parts[4])\(parts[5].dropFirst(3))"
    }
    if value.range(of: #"^(?:\$D_)?[0-9]{10}$"#, options: .regularExpression) != nil {
        let seconds = value.hasPrefix("$D_") ? String(value.dropFirst(3)) : value
        return Int64(seconds).map { $0 * 1_000 }  // trap-safe: regex allows 10 or 13 digits only
    }
    // trap-safe: regex allows 10 or 13 digits only
    if value.range(of: #"^[0-9]{13}$"#, options: .regularExpression) != nil { return Int64(value) }
    let pattern = #"^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:?\d{2})?$"#
    guard value.range(of: pattern, options: .regularExpression) != nil,
          !value.hasPrefix("0000") else { return nil }
    let local = String(value.prefix(19)).replacingOccurrences(of: " ", with: "T")
    var suffix = String(value.dropFirst(19))
    var fraction = "000"
    if suffix.hasPrefix(".") {
        let digits = suffix.dropFirst().prefix(while: { $0.isNumber })
        fraction = String((String(digits) + "000").prefix(3))
        suffix = String(suffix.dropFirst(digits.count + 1))
    }
    let offset = suffix.isEmpty || suffix == "Z" ? "+0000" : suffix.replacingOccurrences(of: ":", with: "")
    guard let hours = Int(offset.dropFirst().prefix(2)), hours <= 23,  // trap-safe: failable parse of a string
          let minutes = Int(offset.suffix(2)), minutes <= 59 else { return nil }  // trap-safe: failable parse of a string
    let offsetSeconds = (hours * 3_600 + minutes * 60) * (offset.first == "-" ? -1 : 1)
    let normalized = "\(local).\(fraction)"
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.gregorianStartDate = .distantPast
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"
    formatter.isLenient = false
    guard let date = formatter.date(from: normalized),
          formatter.string(from: date) == normalized else { return nil }
    let milliseconds = (date.timeIntervalSince1970 - Double(offsetSeconds)) * 1_000
    guard (-62_135_596_800_000...253_402_300_799_999).contains(milliseconds) else { return nil }
    return Int64(milliseconds.rounded())  // trap-safe: range-checked above
}

/// Space between an inline card and the edges of its slot, in logical pixels.
struct InlineCanvasMargin: Equatable {
    var top: Double = 0
    var right: Double = 0
    var bottom: Double = 0
    var left: Double = 0

    var horizontal: Double { left + right }
    var vertical: Double { top + bottom }
}

/// A free-form inline campaign: an authored Canvas rendered inside a slot.
///
/// The `canvas` block is byte-identical to the one a canvas nudge carries, so it
/// goes through the shared `CampaignCanvasParser` with no inline-specific branch.
/// What is inline-specific is everything around it: which slot it lands in, and
/// the card chrome the host draws.
struct InlineCanvasConfig: Equatable {
    let slotKey: String
    /// The logical width the canvas was authored against. Runtime scale is
    /// `slotWidth / designWidth`, so this is the only number relating authored
    /// coordinates to real ones.
    let designWidth: Double
    var cornerRadius: Double = 0
    var margin: InlineCanvasMargin = .init()
    var canvas: CampaignCanvas
    var statefulTimer: StatefulTimerConfig? = nil
    var variableSchemas: [VariableSchema] = []
    /// The posters the backend generated for this campaign's videos (`videoPosters`), set by
    /// `CampaignModel.fromJson`; a video with no image of the creator's own shows its entry.
    var videoPosters: VideoPosters = .empty

    /// Returns nil when the payload is not a usable inline canvas, so the
    /// campaign parser can skip it rather than render a broken card.
    static func fromJson(
        _ json: [String: Any],
        designTokens: DesignTokenCatalog = .empty,
        allowReelsRail: Bool = false
    ) throws -> InlineCanvasConfig? {
        guard let slotKey = json.nonBlankString("slotKey")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !slotKey.isEmpty,
              let canvasJson = json.object("canvas")
        else { return nil }

        // A canvas version this build cannot read. Collapsing the slot is the
        // right failure: the app shows its own content instead of a
        // half-understood card.
        guard let canvas = try parseOrNil({
            try CampaignCanvasParser(designTokens: designTokens, allowReelsRail: allowReelsRail).parse(canvasJson)
        })
        else { return nil }

        let marginJson = json.object("layout")?.object("margin") ?? [:]
        let authoredDesignWidth = json.double("designWidth", default: 0).finiteOrZero

        return InlineCanvasConfig(
            slotKey: slotKey,
            // The authored canvas spans the design frame, so its own width is the
            // right fallback when an older payload omits `designWidth`.
            designWidth: authoredDesignWidth > 0 ? authoredDesignWidth : Double(canvas.width),
            cornerRadius: json.double("cornerRadius", default: 0).finiteOrZero,
            margin: InlineCanvasMargin(
                top: marginJson.double("top", default: 0).finiteOrZero,
                right: marginJson.double("right", default: 0).finiteOrZero,
                bottom: marginJson.double("bottom", default: 0).finiteOrZero,
                left: marginJson.double("left", default: 0).finiteOrZero
            ),
            canvas: canvas
        )
    }

    static func fromStatefulJson(
        _ json: [String: Any],
        stateful: StatefulTimerConfig
    ) -> InlineCanvasConfig? {
        guard let slotKey = json.nonBlankString("slotKey")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !slotKey.isEmpty,
              let representative = stateful.rules.compactMap(\.canvas).first
        else { return nil }
        let marginJSON = json.object("layout")?.object("margin") ?? [:]
        let authoredWidth = json.double("designWidth", default: 0).finiteOrZero
        return InlineCanvasConfig(
            slotKey: slotKey,
            designWidth: authoredWidth > 0 ? authoredWidth : Double(representative.width),
            cornerRadius: json.double("cornerRadius", default: 0).finiteOrZero,
            margin: InlineCanvasMargin(
                top: marginJSON.double("top", default: 0).finiteOrZero,
                right: marginJSON.double("right", default: 0).finiteOrZero,
                bottom: marginJSON.double("bottom", default: 0).finiteOrZero,
                left: marginJSON.double("left", default: 0).finiteOrZero
            ),
            canvas: representative,
            statefulTimer: stateful
        )
    }
}

private extension Double {
    var finiteOrZero: Double { isFinite ? self : 0 }
}
