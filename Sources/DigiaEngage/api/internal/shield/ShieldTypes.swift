import Foundation

/// The `entry_point` tokens of the crash record (contract §5).
enum ShieldSource: String, Sendable {
    case publicAPI = "public_api"
    case render
    case callback
    case timer
    case network
    case storage
    /// The chained uncaught-exception handler: record only.
    case uncaught
    /// MetricKit, read on a later launch: record only.
    case osDiagnostic = "os_diagnostic"
    /// A wrapper SDK's own layer (the React Native JS boundary).
    case jsBoundary = "js_boundary"
}

/// The surface a piece of failing SDK code belongs to.
enum ShieldSurface: String, Sendable {
    case nudge, survey, guide, gamification, reels, floater
    case floaterStory = "floater_story"
    case inline, story, carousel

    /// The `surface_type` on the record: a story and a carousel are inline campaigns.
    var wire: String { isInline ? ShieldSurface.inline.rawValue : rawValue }

    var isInline: Bool { self == .inline || self == .story || self == .carousel }

    /// Whether an on-screen campaign drawn by `other` is of this surface's kind.
    func matches(_ other: ShieldSurface) -> Bool {
        isInline ? other.isInline : self == other
    }
}

/// A campaign a failing call site knows: the delivery, and its dashboard key.
struct ShieldCampaign: Equatable, Sendable {
    let cepCampaignId: String
    var campaignKey: String? = nil
    var presentationId: String? = nil

    init(cepCampaignId: String, campaignKey: String? = nil, presentationId: String? = nil) {
        self.cepCampaignId = cepCampaignId
        self.campaignKey = campaignKey
        self.presentationId = presentationId
    }

    init(_ payload: CEPTriggerPayload) {
        self.init(
            cepCampaignId: payload.cepCampaignId, campaignKey: payload.campaignKey,
            presentationId: payload.presentationId)
    }
}

/// What the shield keeps about one failure. Type names and our own frames only,
/// never message text.
struct ShieldFailure: Sendable {
    let source: ShieldSource
    let errorName: String
    let sdkFrames: [String]
    var campaignKey: String? = nil
    var surfaceType: String? = nil
    var attribution: String? = nil
}

/// An `NSException` caught around a leaf Objective-C call. Only its name (a
/// framework constant) and our frames cross over: the reason and `userInfo` can
/// hold server or host strings.
struct ObjCExceptionFailure: Error, Sendable {
    let name: String
    let frames: [String]
}

/// A surface that could not draw its campaign at all.
struct DigiaRenderFailure: Error, Sendable {}

/// How an error is named on the record: its type, or `NSException.<name>`.
enum ShieldErrorName {
    static func of(_ error: any Error) -> String {
        if let failure = error as? ObjCExceptionFailure {
            return "NSException.\(failure.name)"
        }
        return String(describing: type(of: error))
    }
}

/// `Class.method:line` of an SDK call site: the failure site of a render failure
/// or an injected fault, where the code itself knows where it failed. A caught
/// Swift error carries no throw-site stack, so it gets no frames.
func shieldSite(file: String = #fileID, function: String = #function, line: Int = #line) -> String {
    let type = file.split(separator: "/").last.map { $0.replacingOccurrences(of: ".swift", with: "") } ?? file
    let method = function.prefix { $0 != "(" }
    return "\(type).\(method):\(line)"
}
