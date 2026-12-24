import Foundation

// Ported 1:1 from Android `internal/event/EngageAnalyticsEvent.kt`. The rich,
// campaign-grouped first-party (Digia analytics) event matrix. These are
// Digia-only: CEP forwarding uses the coarse `DigiaExperienceEvent` on a
// separate channel — the two concerns are deliberately not unified.

/// How a host-app surfaced a campaign. Serialized as lower_snake_case.
enum TriggerType: String {
    case event
    case screenView = "screen_view"
    case manual
    case appOpen = "app_open"

    var wire: String { rawValue }
}

/// Trigger attribution shared by every campaign's "Viewed" event.
struct TriggerContext: Equatable {
    let type: TriggerType
    let event: String?

    init(type: TriggerType, event: String? = nil) {
        self.type = type
        self.event = event
    }

    func asProperties() -> [String: Any] {
        nonNull([
            ("trigger_type", type.wire),
            ("trigger_event", event),
        ])
    }
}

/// A first-party (Digia analytics) event, modelled 1:1 on the Engage event matrix.
///
/// Events are grouped by campaign type — `NudgeEvent`, `GuideEvent`,
/// `SurveyEvent`, `CarouselEvent`, `StoriesEvent` — so each subtype exposes
/// *exactly* the fields its matrix row defines. Each leaf owns its wire
/// `eventName` and its `properties` payload (the analytics service flattens
/// `properties` under the wire `properties` key).
protocol EngageAnalyticsEvent {
    var eventName: String { get }
    var properties: [String: Any] { get }
}

extension EngageAnalyticsEvent {
    var properties: [String: Any] { [:] }
}

struct TimerEventContext: Equatable {
    let state: String
    let secondsRemaining: Int64
    let deadlineSource: String

    var properties: [String: Any] {
        nonNull([
            ("state", state),
            ("seconds_remaining", remainingBucket),
            ("deadline_source", deadlineSource),
        ])
    }

    private var remainingBucket: String {
        if secondsRemaining <= 0 { return "expired" }
        if secondsRemaining > 86_400 { return ">24h" }
        if secondsRemaining >= 21_600 { return "24-6h" }
        if secondsRemaining >= 3_600 { return "6-1h" }
        if secondsRemaining >= 900 { return "60-15m" }
        if secondsRemaining >= 300 { return "15-5m" }
        return "<5m"
    }
}

struct TimerAnalyticsEvent: EngageAnalyticsEvent {
    let event: EngageAnalyticsEvent
    let timer: TimerEventContext

    var eventName: String { event.eventName }
    var properties: [String: Any] {
        event.properties.merging(timer.properties) { current, _ in current }
    }
}

/// The end of a showing, with whether it converted.
struct ShowingEndedEvent: EngageAnalyticsEvent {
    let event: EngageAnalyticsEvent
    let converted: Bool

    var eventName: String { event.eventName }
    var properties: [String: Any] { event.properties.merging(["converted": converted]) { current, _ in current } }
}

// ── Nudge (bottom_sheet / dialog; distinguished by displayStyle) ─────────────

enum NudgeEvent {
    struct Viewed: EngageAnalyticsEvent {
        let displayStyle: String
        var trigger: TriggerContext?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle),
                ("screen_name", screenName),
            ]).merging(trigger.orEmpty()) { current, _ in current }
        }
    }

    struct Clicked: EngageAnalyticsEvent {
        var elementId: String?
        var ctaLabel: String?
        var actionType: String?
        var actionUrl: String?
        var ctaRole: String?
        var timeToActionMs: Int64?

        var eventName: String { "Digia Experience Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("element_id", elementId),
                ("cta_label", ctaLabel),
                ("action_type", actionType),
                ("action_url", actionUrl),
                ("cta_role", ctaRole),
                ("time_to_action_ms", timeToActionMs),
            ])
        }
    }

    struct Dismissed: EngageAnalyticsEvent {
        /// The `DismissReason` wire value the CEP got for this close (R3-D13).
        /// Nil only for an inline canvas's Hide, which reuses this event.
        var dismissReason: String?
        var dwellMs: Int64?

        var eventName: String { "Digia Experience Dismissed" }
        var properties: [String: Any] {
            nonNull([
                ("dismiss_reason", dismissReason),
                ("dwell_ms", dwellMs),
            ])
        }
    }
}

// ── Splash (the launch splash; Digia sink only, never the CEP channel) ──────

enum SplashEvent {
    struct Viewed: EngageAnalyticsEvent {
        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] { ["display_style": "splash"] }
    }

    struct Dismissed: EngageAnalyticsEvent {
        /// `duration`, `app_finished` or `cap`.
        let dismissReason: String
        let dwellMs: Int64

        var eventName: String { "Digia Experience Dismissed" }
        var properties: [String: Any] { ["dismiss_reason": dismissReason, "dwell_ms": dwellMs, "converted": false] }
    }
}

// ── Guide (tooltip / spotlight; distinguished by displayStyle) ───────────────

enum GuideEvent {
    struct Viewed: EngageAnalyticsEvent {
        let displayStyle: String
        let itemTotal: Int
        var trigger: TriggerContext?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle),
                ("item_total", itemTotal),
                ("screen_name", screenName),
            ]).merging(trigger.orEmpty()) { current, _ in current }
        }
    }

    struct StepViewed: EngageAnalyticsEvent {
        let itemIndex: Int
        let itemTotal: Int
        var anchorKey: String?
        var displayStyle: String?

        var eventName: String { "Digia Step Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("item_index", itemIndex),
                ("item_total", itemTotal),
                ("anchor_key", anchorKey),
                ("display_style", displayStyle),
            ])
        }
    }

    struct StepClicked: EngageAnalyticsEvent {
        let itemIndex: Int
        var elementId: String?
        var ctaLabel: String?
        var actionType: String?
        var actionUrl: String?

        var eventName: String { "Digia Step Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("item_index", itemIndex),
                ("element_id", elementId),
                ("cta_label", ctaLabel),
                ("action_type", actionType),
                ("action_url", actionUrl),
            ])
        }
    }

    struct StepDismissed: EngageAnalyticsEvent {
        let itemIndex: Int

        var eventName: String { "Digia Step Dismissed" }
        var properties: [String: Any] { nonNull([("item_index", itemIndex)]) }
    }

    /// Guide abandoned (rolls up step-level dismiss).
    struct Dismissed: EngageAnalyticsEvent {
        let dismissReason: String
        var abandonedAtItem: Int?
        var itemTotal: Int?
        var dwellMs: Int64?

        var eventName: String { "Digia Experience Dismissed" }
        var properties: [String: Any] {
            nonNull([
                ("dismiss_reason", dismissReason),
                ("abandoned_at_item", abandonedAtItem),
                ("item_total", itemTotal),
                ("dwell_ms", dwellMs),
            ])
        }
    }

    struct Completed: EngageAnalyticsEvent {
        var itemTotal: Int?
        var timeToCompleteMs: Int64?

        var eventName: String { "Digia Experience Completed" }
        var properties: [String: Any] {
            nonNull([
                ("item_total", itemTotal),
                ("time_to_complete_ms", timeToCompleteMs),
            ])
        }
    }
}

// ── Survey ──────────────────────────────────────────────────────────────────

enum SurveyEvent {
    struct Viewed: EngageAnalyticsEvent {
        var itemTotal: Int?
        var hasWelcome: Bool?
        var hasThanks: Bool?
        var hasBranching: Bool?
        var trigger: TriggerContext?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("item_total", itemTotal),
                ("has_welcome", hasWelcome),
                ("has_thanks", hasThanks),
                ("has_branching", hasBranching),
                ("screen_name", screenName),
            ]).merging(trigger.orEmpty()) { current, _ in current }
        }
    }

    /// Start tapped on the welcome screen, or first-answer engagement.
    struct Clicked: EngageAnalyticsEvent {
        var elementId: String?

        var eventName: String { "Digia Experience Clicked" }
        var properties: [String: Any] { nonNull([("element_id", elementId)]) }
    }

    struct QuestionViewed: EngageAnalyticsEvent {
        let questionId: String
        var questionTitle: String?
        var questionType: String?
        var itemIndex: Int?
        var itemTotal: Int?
        var blockType: String?
        var blockId: String?
        var isRequired: Bool?

        var eventName: String { "Digia Question Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("question_id", questionId),
                ("question_title", questionTitle),
                ("question_type", questionType),
                ("item_index", itemIndex),
                ("item_total", itemTotal),
                ("block_type", blockType),
                ("block_id", blockId),
                ("is_required", isRequired),
            ])
        }
    }

    struct QuestionAnswered: EngageAnalyticsEvent {
        let questionId: String
        var questionTitle: String?
        var questionType: String?
        var answerValue: String?
        var answerText: String?
        var blockType: String?
        var blockId: String?
        var answerLabel: String?
        var answerOptions: [String]?
        var scaleMin: Int?
        var scaleMax: Int?
        var timeToAnswerMs: Int64?
        var answer: [String: Any] = [:]

        var eventName: String { "Digia Question Answered" }
        var properties: [String: Any] {
            nonNull([
                ("question_id", questionId),
                ("question_title", questionTitle),
                ("question_type", questionType),
                ("answer_value", answerValue),
                ("answer_text", answerText),
                ("block_type", blockType),
                ("block_id", blockId),
                ("answer_label", answerLabel),
                ("answer_options", answerOptions),
                ("scale_min", scaleMin),
                ("scale_max", scaleMax),
                ("time_to_answer_ms", timeToAnswerMs),
                ("answer", answer.isEmpty ? nil : answer),
            ])
        }
    }

    struct QuestionSkipped: EngageAnalyticsEvent {
        let questionId: String
        var questionTitle: String?
        var itemIndex: Int?
        var blockType: String?
        var blockId: String?

        var eventName: String { "Digia Question Skipped" }
        var properties: [String: Any] {
            nonNull([
                ("question_id", questionId),
                ("question_title", questionTitle),
                ("item_index", itemIndex),
                ("block_type", blockType),
                ("block_id", blockId),
            ])
        }
    }

    struct Dismissed: EngageAnalyticsEvent {
        /// The `DismissReason` wire value the CEP got for this close (R3-D13).
        var dismissReason: String?
        var abandonedAtItem: Int?
        var itemTotal: Int?
        var answeredCount: Int?
        var dwellMs: Int64?

        var eventName: String { "Digia Experience Dismissed" }
        var properties: [String: Any] {
            nonNull([
                ("dismiss_reason", dismissReason),
                ("abandoned_at_item", abandonedAtItem),
                ("item_total", itemTotal),
                ("answered_count", answeredCount),
                ("dwell_ms", dwellMs),
            ])
        }
    }

    struct Completed: EngageAnalyticsEvent {
        var itemTotal: Int?
        var answeredCount: Int?
        var submissionId: String?
        var timeToCompleteMs: Int64?
        var response: [String: Any] = [:]

        var eventName: String { "Digia Experience Completed" }
        var properties: [String: Any] {
            nonNull([
                ("item_total", itemTotal),
                ("answered_count", answeredCount),
                ("submission_id", submissionId),
                ("time_to_complete_ms", timeToCompleteMs),
                ("response", response.isEmpty ? nil : response),
            ])
        }
    }
}

// ── Inline: carousel ────────────────────────────────────────────────────────

enum CarouselEvent {
    struct Viewed: EngageAnalyticsEvent {
        var itemTotal: Int?
        var slotKey: String?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", "carousel"),
                ("item_total", itemTotal),
                ("slot_key", slotKey),
                ("screen_name", screenName),
            ])
        }
    }

    struct StepViewed: EngageAnalyticsEvent {
        let itemIndex: Int
        var itemTotal: Int?
        var itemId: String?
        /// True when the carousel auto-advanced to this item; false on a manual swipe.
        var auto: Bool?

        var eventName: String { "Digia Step Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("item_index", itemIndex),
                ("item_total", itemTotal),
                ("item_id", itemId),
                ("auto", auto),
            ])
        }
    }

    struct StepClicked: EngageAnalyticsEvent {
        let itemIndex: Int
        var elementId: String?
        var ctaLabel: String?
        var actionType: String?
        var actionUrl: String?
        var itemId: String?

        var eventName: String { "Digia Step Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("item_index", itemIndex),
                ("element_id", elementId),
                ("cta_label", ctaLabel),
                ("action_type", actionType),
                ("action_url", actionUrl),
                ("item_id", itemId),
            ])
        }
    }

    /// Carousel container tapped (non-item region).
    struct Clicked: EngageAnalyticsEvent {
        var elementId: String?
        var ctaLabel: String?
        var actionType: String?
        var actionUrl: String?

        var eventName: String { "Digia Experience Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("element_id", elementId),
                ("cta_label", ctaLabel),
                ("action_type", actionType),
                ("action_url", actionUrl),
            ])
        }
    }
}

// ── Inline: banner ──────────────────────────────────────────────────────────

/// An inline canvas painted in its slot.
///
/// Only the impression is canvas-specific, because only it carries a `slot_key`.
/// Clicks and dismissals go through the nudge events: a canvas converts on a
/// widget's action exactly as a nudge does, and has no items to walk.
enum InlineCanvasEvent {
    struct Viewed: EngageAnalyticsEvent {
        var slotKey: String?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", "canvas"),
                ("slot_key", slotKey),
                ("screen_name", screenName),
            ])
        }
    }

    /// A countdown card changed state after its `Viewed`; the same details under a step name.
    struct StepViewed: EngageAnalyticsEvent {
        let viewed: EngageAnalyticsEvent
        var eventName: String { "Digia Step Viewed" }
        var properties: [String: Any] { viewed.properties }
    }
}

enum BannerEvent {
    struct Viewed: EngageAnalyticsEvent {
        var slotKey: String?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", "banner"),
                ("slot_key", slotKey),
                ("screen_name", screenName),
            ])
        }
    }

    struct Clicked: EngageAnalyticsEvent {
        var actionType: String?
        var actionUrl: String?

        var eventName: String { "Digia Experience Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("element_id", "banner"),
                ("action_type", actionType),
                ("action_url", actionUrl),
            ])
        }
    }
}

// ── Inline: stories ─────────────────────────────────────────────────────────

enum StoriesEvent {
    struct Viewed: EngageAnalyticsEvent {
        var itemTotal: Int?
        var slotKey: String?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", "stories"),
                ("item_total", itemTotal),
                ("slot_key", slotKey),
                ("screen_name", screenName),
            ])
        }
    }

    /// A story is opened (ring/thumbnail tapped).
    struct Opened: EngageAnalyticsEvent {
        var storyId: String?

        var eventName: String { "Digia Experience Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("element_id", "story_open"),
                ("story_id", storyId),
            ])
        }
    }

    struct StepViewed: EngageAnalyticsEvent {
        let itemIndex: Int
        var itemTotal: Int?
        var storyId: String?
        var frameId: String?

        var eventName: String { "Digia Step Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("item_index", itemIndex),
                ("item_total", itemTotal),
                ("story_id", storyId),
                ("frame_id", frameId),
            ])
        }
    }

    struct StepClicked: EngageAnalyticsEvent {
        let itemIndex: Int
        var ctaLabel: String?
        var actionType: String?
        var actionUrl: String?
        var frameId: String?

        var eventName: String { "Digia Step Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("item_index", itemIndex),
                ("cta_label", ctaLabel),
                ("action_type", actionType),
                ("action_url", actionUrl),
                ("frame_id", frameId),
            ])
        }
    }

    struct StepDismissed: EngageAnalyticsEvent {
        let itemIndex: Int
        /// Foreground ms spent on the page the user quit on.
        var watchMs: Int64?

        var eventName: String { "Digia Step Dismissed" }
        var properties: [String: Any] { nonNull([("item_index", itemIndex), ("watch_ms", watchMs)]) }
    }

    struct Completed: EngageAnalyticsEvent {
        var itemTotal: Int?
        var timeToCompleteMs: Int64?
        /// Foreground ms the story was open, from its first display to the completion.
        var engagedMs: Int64?

        var eventName: String { "Digia Experience Completed" }
        var properties: [String: Any] {
            nonNull([
                ("item_total", itemTotal),
                ("time_to_complete_ms", timeToCompleteMs),
                ("engaged_ms", engagedMs),
            ])
        }
    }
}

// ── Floater (PiP: a small draggable window that expands to full screen) ─────
//
// Reuses the same five event names every other campaign type uses — no new event
// names, matching the shipped Flutter/Android parity source (`pip_orchestrator.dart`
// / `FloaterOrchestrator.kt`). `trigger_type`/`trigger_event` are deliberately
// absent from Viewed: nothing on the floater path populates them, and the backend
// does not carry them as columns for exactly that reason (ai_docs/pip-campaign-design.md §5.2).

enum FloaterEvent {
    struct Viewed: EngageAnalyticsEvent {
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            // display_style is unconditional, unlike screen_name: a floater has one
            // style, so it is a constant, and the backend column is non-nullable.
            var result = nonNull([("screen_name", screenName)])
            result["display_style"] = "pip"
            return result
        }
    }

    /// Full screen opened. Fires on every expansion, not just the first — the step
    /// is genuinely shown each time. No properties.
    struct StepViewed: EngageAnalyticsEvent {
        var eventName: String { "Digia Step Viewed" }
    }

    /// Full screen left back to the small window, without the showing ending. Not
    /// fired when the showing ends *from* full screen — that path emits `Dismissed`
    /// instead, so an exit is never counted twice.
    struct StepDismissed: EngageAnalyticsEvent {
        var eventName: String { "Digia Step Dismissed" }
    }

    /// SDK chrome: expand, collapse, mute/unmute, play/pause. **Never** the × — a
    /// close always routes straight to `Dismissed` with no Clicked report, or
    /// dismissal rate silently floors at 0% for any campaign closed instantly (a bug
    /// already hit and fixed once in the Flutter build; see `ai_docs/pip-properties.md`).
    /// `ctaRole` is required, not optional, unlike `NudgeEvent.Clicked` — `"primary"`
    /// for the one chrome action that is a real click-through (opening full screen),
    /// `"secondary"` for everything else — so the backend's click-through predicate
    /// (which defaults a *missing* value to `"primary"`) never silently counts a
    /// mute/pause/collapse tap as a conversion.
    struct Clicked: EngageAnalyticsEvent {
        let elementId: String
        let actionType: String
        let pipState: String
        let ctaRole: String
        var timeToActionMs: Int64?
        var ctaLabel: String?
        var actionUrl: String?

        var eventName: String { "Digia Experience Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("element_id", elementId),
                ("action_type", actionType),
                ("pip_state", pipState),
                ("cta_role", ctaRole),
                ("cta_label", ctaLabel),
                ("action_url", actionUrl),
                ("time_to_action_ms", timeToActionMs),
            ])
        }
    }

    /// The authored CTA inside the expanded content — the real conversion. `ctaRole`
    /// is always `"primary"` here (every authored CTA is a genuine conversion; there
    /// is no chrome/content ambiguity the way there is on `Clicked`), but still
    /// passed explicitly rather than defaulted, so a future secondary in-content
    /// action has somewhere to diverge without a breaking change.
    struct StepClicked: EngageAnalyticsEvent {
        let elementId: String
        let ctaLabel: String
        var actionType: String?
        var actionUrl: String?
        var ctaRole: String = "primary"
        var timeToActionMs: Int64?

        var eventName: String { "Digia Step Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("element_id", elementId),
                ("cta_label", ctaLabel),
                ("action_type", actionType),
                ("action_url", actionUrl),
                ("cta_role", ctaRole),
                ("time_to_action_ms", timeToActionMs),
            ])
        }
    }

    /// The terminal event for **every** ending: close, screen exit, timeout, media
    /// end. The wire key for `engagedMs` is `engaged_ms`, not `expanded_ms` — named
    /// for the general concept ("time in the format's primary engaged state") rather
    /// than the PiP-specific one, so a future campaign type can report its own
    /// version into the same backend column.
    struct Dismissed: EngageAnalyticsEvent {
        let dismissReason: String
        var dwellMs: Int64?
        let moves: Int
        let expands: Int
        let engagedMs: Int64
        let lastPosition: String

        var eventName: String { "Digia Experience Dismissed" }
        var properties: [String: Any] {
            nonNull([
                ("dismiss_reason", dismissReason),
                ("dwell_ms", dwellMs),
                ("engaged_ms", engagedMs),
                ("moves", moves),
                ("expands", expands),
                ("last_position", lastPosition),
            ])
        }
    }

    /// Serving signal only — a campaign with `stopOn: experienceCompleted` retires
    /// on this event. No properties by design: it fires only for the showings that
    /// got that far, so any counter measured on it would describe that slice alone.
    /// The interaction counters live on `Dismissed`, which fires for every showing.
    struct Completed: EngageAnalyticsEvent {
        var eventName: String { "Digia Experience Completed" }
    }
}

// ── Gamification (chances) ───────────────────────────────────────────────────
// Built by the SDK from the facts the gamification server returns in its `grantChance`
// and `play` answers, and sent to Digia analytics only, never the CEP. Each gets a fresh
// event id and time on the normal capture path. Never sent for a test invocation.
// Mirrors Android's `GamificationAssigned`, `ChanceGranted`, `ChanceDenied`, `GamePlayed`.

/// A JSON number kept as the server sent it (an integer stays an integer), as
/// Android keeps a `Number`.
enum ChanceNumber: Equatable, Sendable {
    case int(Int64)
    case double(Double)

    /// A JSON number, or nil for anything else — a boolean included, though
    /// JSONSerialization hands booleans as `NSNumber` too.
    init?(_ raw: Any?) {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        self = CFNumberIsFloatType(n) ? .double(n.doubleValue) : .int(n.int64Value)
    }

    var value: Any {
        switch self {
        case .int(let i): return i
        case .double(let d): return d
        }
    }
}

/// A non-test trigger was put in an experiment group; `group` is `shown`,
/// `campaignHoldout` or `globalHoldout`.
struct GamificationAssigned: EngageAnalyticsEvent, Equatable, Sendable {
    let group: String
    let period: ChanceNumber

    var eventName: String { "Digia Gamification Assigned" }
    var properties: [String: Any] { ["group": group, "period": period.value] }
}

/// A new chance was created: `source` is `trigger` (grant) or `extraPlay` (a
/// play's extra chance).
struct ChanceGranted: EngageAnalyticsEvent, Equatable, Sendable {
    static let sourceTrigger = "trigger"
    static let sourceExtraPlay = "extraPlay"

    let chanceId: String
    let source: String
    let expiresAt: String?

    var eventName: String { "Digia Chance Granted" }
    var properties: [String: Any] {
        nonNull([("chance_id", chanceId), ("source", source), ("expires_at", expiresAt)])
    }
}

/// The server refused a new grant after finding the campaign; `cap` is `day`
/// or `total` for `capReached`.
struct ChanceDenied: EngageAnalyticsEvent, Equatable, Sendable {
    let reason: String
    let cap: String?

    var eventName: String { "Digia Chance Denied" }
    var properties: [String: Any] { nonNull([("reason", reason), ("cap", cap)]) }
}

/// The server committed a new play. `playNumber` is 1-based within the game
/// window, so `isReplay` is every play after the first.
struct GamePlayed: EngageAnalyticsEvent, Equatable, Sendable {
    let chanceId: String?
    let outcomeKey: String?
    let outcomeKind: String?
    let rewardId: String?
    let grantId: String?
    let valueMinor: ChanceNumber?
    let currency: String?
    let fallback: Bool
    let playNumber: Int
    /// Where the window opened, as on `GameEvent`; left off the wire when nil.
    var entry: String? = nil

    var isReplay: Bool { playNumber > 1 }

    var eventName: String { "Digia Game Played" }
    var properties: [String: Any] {
        nonNull([
            ("chance_id", chanceId),
            ("outcome_key", outcomeKey),
            ("outcome_kind", outcomeKind),
            ("reward_id", rewardId),
            ("grant_id", grantId),
            ("value_minor", valueMinor?.value),
            ("currency", currency),
            ("fallback", fallback),
            ("play_number", playNumber),
            ("is_replay", isReplay),
            ("entry", entry),
        ])
    }
}

/// One chance event. A closed set, so the grant results and play decisions that
/// carry these stay `Equatable`.
enum ChanceEvent: EngageAnalyticsEvent, Equatable, Sendable {
    case assigned(GamificationAssigned)
    case granted(ChanceGranted)
    case denied(ChanceDenied)
    case played(GamePlayed)

    private var event: EngageAnalyticsEvent {
        switch self {
        case .assigned(let e): return e
        case .granted(let e): return e
        case .denied(let e): return e
        case .played(let e): return e
        }
    }

    var eventName: String { event.eventName }
    var properties: [String: Any] { event.properties }
}

// ── Delivery (every campaign type; ai_docs/campaign-delivery-events.md) ──────

enum DeliveryEvent {
    /// An organic trigger resolved to a campaign in the bundle. Paired with
    /// ``Dropped`` by `impression_id`.
    struct Triggered: EngageAnalyticsEvent {
        /// The CEP plugin id that delivered the trigger, or `host` for
        /// `Digia.triggerCampaign`.
        let triggerSource: String
        var screenName: String?

        var eventName: String { "Digia Experience Triggered" }
        var properties: [String: Any] {
            nonNull([("trigger_source", triggerSource), ("screen_name", screenName)])
        }
    }

    /// A triggered campaign settled `dropped` without displaying.
    struct Dropped: EngageAnalyticsEvent {
        /// The ``DropReason`` wire value.
        let dropReason: String
        let triggerSource: String
        /// The screen at the drop, not at the trigger.
        var screenName: String?
        /// The closed per-reason properties ("Drop detail" in the spec). Keys
        /// never collide with the three above.
        var detail: [String: Any] = [:]

        var eventName: String { "Digia Experience Dropped" }
        var properties: [String: Any] {
            nonNull([
                ("drop_reason", dropReason),
                ("trigger_source", triggerSource),
                ("screen_name", screenName),
            ]).merging(detail) { base, _ in base }
        }
    }
}

// MARK: - Reels

/// The reels player's events (reels plan §2.4; Android `ReelsEvent`): the same five names as stories, `campaign_type = reels`.
/// Every property rides in the nested `properties` map, and every event of a showing carries its `display_style`
/// (`reels_direct`, `reels_floating`, `reels_in_slot`, `reels_canvas`). `item_index` is 1-based, as for stories and guides.
enum ReelsEvent {
    /// The entry is shown (`direct`: the player drew; `floating` and inline: the entry did).
    struct Viewed: EngageAnalyticsEvent {
        let displayStyle: String
        var itemTotal: Int?
        var slotKey: String?
        var screenName: String?

        var eventName: String { "Digia Experience Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("screen_name", screenName), ("display_style", displayStyle), ("item_total", itemTotal), ("slot_key", slotKey),
            ])
        }
    }

    /// An entry opened the player (`element_id` is always `reels_open`).
    struct Opened: EngageAnalyticsEvent {
        let displayStyle: String
        var reelId: String?
        var itemIndex: Int?

        var eventName: String { "Digia Experience Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle), ("element_id", "reels_open"), ("reel_id", reelId), ("item_index", itemIndex),
            ])
        }
    }

    /// One visit to a reel, when its first frame is drawn (an image: its first draw), once per visit (D19: no 1 s rule).
    struct StepViewed: EngageAnalyticsEvent {
        let displayStyle: String
        let itemIndex: Int
        let itemTotal: Int
        let reelId: String?

        var eventName: String { "Digia Step Viewed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle), ("item_index", itemIndex), ("item_total", itemTotal), ("reel_id", reelId),
            ])
        }
    }

    /// A tap on an overlay or chrome element that is not navigation only.
    struct StepClicked: EngageAnalyticsEvent {
        let displayStyle: String
        let itemIndex: Int
        let reelId: String?
        let elementId: String?
        let ctaLabel: String?
        let actionType: String?
        let actionUrl: String?
        let ctaRole: String

        var eventName: String { "Digia Step Clicked" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle), ("item_index", itemIndex), ("reel_id", reelId), ("element_id", elementId),
                ("cta_label", ctaLabel), ("action_type", actionType), ("action_url", actionUrl), ("cta_role", ctaRole),
            ])
        }
    }

    /// The end of one visit to a reel (D19). Every counter is that visit's own (the per-visit rule); `maxPercent` is nil when
    /// the length is unknown. A reel that never drew still sends it, with no watch time.
    struct StepDismissed: EngageAnalyticsEvent {
        let displayStyle: String
        let itemIndex: Int
        let reelId: String?
        let watchMs: Int64
        let maxPercent: Int?
        let loops: Int
        let muted: Bool

        var eventName: String { "Digia Step Dismissed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle), ("item_index", itemIndex), ("reel_id", reelId), ("watch_ms", watchMs),
                ("max_percent", maxPercent), ("loops", loops), ("muted", muted),
            ])
        }
    }

    /// Every reel of the campaign has had a `Step Viewed` in this showing (D19): once per showing, in any order. As stories'
    /// `Completed` it carries `display_style`, `item_total` and `time_to_complete_ms` (from the later of the player's first use and the showing's `Experience Viewed`).
    struct Completed: EngageAnalyticsEvent {
        let displayStyle: String
        let itemTotal: Int
        var timeToCompleteMs: Int64?

        var eventName: String { "Digia Experience Completed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle), ("time_to_complete_ms", timeToCompleteMs), ("item_total", itemTotal),
            ])
        }
    }

    /// The showing ends: the player closes (`direct`), or the entry is removed (`floating`, inline). `engagedMs` is the sum of
    /// the visits' `watch_ms` over the showing (D19).
    struct Dismissed: EngageAnalyticsEvent {
        let displayStyle: String
        let dismissReason: String
        var dwellMs: Int64?
        let engagedMs: Int64

        var eventName: String { "Digia Experience Dismissed" }
        var properties: [String: Any] {
            nonNull([
                ("display_style", displayStyle), ("dismiss_reason", dismissReason), ("dwell_ms", dwellMs),
                ("engaged_ms", engagedMs),
            ])
        }
    }
}

// MARK: - Helpers

/// Builds a wire map from named fields, dropping any whose value is nil.
///
/// Passing a typed optional (e.g. `Int?`) into an `Any?` slot yields a *nested*
/// optional (`.some(.none)`) that a plain `if let` would not treat as nil, so we
/// deep-unwrap each value first — the standard Swift workaround.
func nonNull(_ pairs: [(String, Any?)]) -> [String: Any] {
    var result: [String: Any] = [:]
    for (key, value) in pairs {
        if let unwrapped = deepUnwrap(value) { result[key] = unwrapped }
    }
    return result
}

/// Recursively unwraps nested optionals, returning nil for any `.none` at any
/// depth and the underlying value otherwise.
private func deepUnwrap(_ value: Any?) -> Any? {
    guard let value else { return nil }
    let mirror = Mirror(reflecting: value)
    guard mirror.displayStyle == .optional else { return value }
    guard let child = mirror.children.first else { return nil }
    return deepUnwrap(child.value)
}

extension Optional where Wrapped == TriggerContext {
    fileprivate func orEmpty() -> [String: Any] { self?.asProperties() ?? [:] }
}
