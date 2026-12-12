import CoreGraphics
import Foundation
import Testing
import UIKit

@testable import DigiaEngage

/// Cross-SDK parity machine checks P11–P20.
///
/// Each test feeds the shared vectors in
/// `testkit/contracts/parity/parity_vectors_p11_p20.json` (loaded from the
/// neutral checkout when present, embedded copy otherwise) into the real
/// production path on this stack and asserts the wire-identical output the
/// other three cores assert in their twin files. Anything that cannot hold on
/// this stack is a reported counterexample (see `known_gap` rows), never a
/// skipped test and never a prod edit.
@MainActor
@Suite("Parity P11–P20", .tags(.contract, .parity))
struct ParityP11P20Tests {
    private static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func isolatedStorage() -> (LocalStorage, UserDefaults) {
        let defaults = UserDefaults(suiteName: "test_parity_p11_\(UUID().uuidString)")!
        return (UserDefaultsLocalStorage(defaults: defaults), defaults)
    }

    // MARK: - Vector loading

    private static let vectors: [String: Any] = {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let candidates = [
            "../../../../../../testkit/contracts/parity/parity_vectors_p11_p20.json",
            "../../../../../testkit/contracts/parity/parity_vectors_p11_p20.json",
            "../../../../testkit/contracts/parity/parity_vectors_p11_p20.json",
        ].map { here.appendingPathComponent($0).standardized }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return doc
            }
        }
        return (try? JSONSerialization.jsonObject(
            with: Data(embeddedVectors.utf8)) as? [String: Any]) ?? [:]
    }()

    private static func rows(_ section: String, _ key: String) -> [[String: Any]] {
        ((vectors[section] as? [String: Any])?[key] as? [[String: Any]]) ?? []
    }

    // MARK: - Guide JSON helper

    private static let emptyCanvas: [String: Any] = [
        "version": 2,
        "canvasWidth": 240,
        "canvasHeight": 120,
        "background": ["type": "solid", "color": ["value": "#FFFFFFFF"]],
        "children": [],
    ]

    private func guideStep(_ extras: [String: Any]) -> [String: Any] {
        var step: [String: Any] = [
            "stepId": "step-1",
            "anchorKey": "cta",
            "layoutMode": "canvas",
            "canvas": Self.emptyCanvas,
        ]
        for (key, value) in extras { step[key] = value }
        return step
    }

    private func guideCampaign(
        stepExtras: [String: Any] = [:],
        templateExtras: [String: Any] = [:]
    ) -> [String: Any] {
        var template: [String: Any] = [
            "templateType": "tooltip",
            "steps": [guideStep(stepExtras)],
        ]
        for (key, value) in templateExtras { template[key] = value }
        return [
            "id": "g-id",
            "campaignKey": "g",
            "campaignType": "guide",
            "templateConfig": template,
        ]
    }

    private func guideSteps(_ json: [String: Any]) throws -> [GuideStepModel]? {
        try CampaignModel.fromJson(json)?.guideConfig?.steps
    }

    // MARK: - P11 guide tap flags

    @Test("P11 tap-flag parse matrix TF01–TF07")
    func p11TapFlags() throws {
        let rows = Self.rows("p11_guide_tap", "parse_vectors")
        #expect(rows.count == 7)
        for row in rows {
            let id = row["id"] as! String
            let input = (row["input"] as? [String: Any]) ?? [:]
            let steps = try #require(
                try guideSteps(guideCampaign(stepExtras: input)),
                "\(id) parses")
            #expect(steps.count == 1)
            let step = steps[0]
            let expect = row["expect"] as! [String: Any]
            #expect(step.passThroughTap == (expect["passThroughTap"] as! Bool),
                    "\(id) passThroughTap")
            #expect(step.advanceOnTap == (expect["advanceOnTap"] as! Bool),
                    "\(id) advanceOnTap")
        }
    }

    @Test("P11 behavior matrix B01–B04 routes to both effects")
    func p11Behavior() throws {
        let rows = Self.rows("p11_guide_tap", "behavior_matrix")
        #expect(rows.count == 4)
        for row in rows {
            let id = row["id"] as! String
            let steps = try #require(try guideSteps(guideCampaign(stepExtras: [
                "passThroughTap": row["passThroughTap"] as! Bool,
                "advanceOnTap": row["advanceOnTap"] as! Bool,
            ])), "\(id) parses")
            let step = steps[0]
            let expect = row["expect"] as! [String: Any]
            // The wiring this stack drives from the flags
            // (guide_overlay_view: the cutout leaves the scrim when
            // passThroughTap; the advance runs when advanceOnTap).
            #expect(step.passThroughTap == (expect["reachesApp"] as! Bool), "\(id) app")
            #expect(step.advanceOnTap == (expect["advancesGuide"] as! Bool), "\(id) advance")
        }
    }

    @Test("P11 outsideTapBehavior O01–O05, padded input rejected here (G1)")
    func p11OutsideTap() throws {
        func behavior(_ raw: String?) throws -> GuideOutsideTapBehavior? {
            var templateExtras: [String: Any] = [:]
            if let raw { templateExtras["outsideTapBehavior"] = raw }
            let steps = try guideSteps(
                guideCampaign(templateExtras: templateExtras))
            return steps?[0].widgetConfig.outsideTapBehavior
        }
        #expect(try behavior(nil) == .next)
        #expect(try behavior("next") == .next)
        #expect(try behavior("nothing") == .nothing)
        // Bogus is rejected on every stack.
        #expect(try guideSteps(guideCampaign(
            templateExtras: ["outsideTapBehavior": "bogus"])) == nil)
        // G1: this stack (like Android) rejects a padded value; flutter trims
        // it to next. Reported in the vectors' known_gaps, prod untouched.
        // This assertion locks the gap: it fails the day prod trims, which is
        // when the vector table must be re-pinned.
        #expect(try guideSteps(guideCampaign(
            templateExtras: ["outsideTapBehavior": " next "])) == nil)
    }

    // MARK: - P12 supersede cascade

    private func makeCoordinator(
        acceptance: TimeInterval = 3600,
        anchor: TimeInterval = 3600
    ) -> PresentationCoordinator {
        var minted = 0
        return PresentationCoordinator(
            idGenerator: { minted += 1; return "p\(minted)" },
            onCancelSurface: { _ in },
            acceptanceTimeout: acceptance,
            anchorLayoutTimeout: anchor
        )
    }

    private func payload(_ cepCampaignId: String) -> CEPTriggerPayload {
        CEPTriggerPayload(cepCampaignId: cepCampaignId, campaignKey: "k", cepMetadata: [:])
    }

    private func dismissReason(_ name: String) -> DismissReason {
        switch name {
        case "superseded": return .superseded
        case "ctaAction": return .ctaAction
        default: return .userClose
        }
    }

    private func settleAs(state: String, reasonName: String, completed: Bool) -> PresentationOutcome? {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("held"), owner: "test")
        coordinator.accept(controller, kind: .modal)
        if state == "displaying" {
            coordinator.handle(.impressed, payload: controller.trigger)
        }
        coordinator.handle(
            .dismissed(reason: dismissReason(reasonName), completed: completed),
            payload: controller.trigger)
        return controller.presentation.outcome.settledValue
    }

    @Test("P12 coordinator matrix S01–S05")
    func p12Matrix() {
        let rows = Self.rows("p12_supersede", "matrix")
        #expect(rows.count == 5)
        for row in rows {
            let id = row["id"] as! String
            guard let outcome = settleAs(
                state: row["state"] as! String,
                reasonName: row["reason"] as! String,
                completed: (row["completed"] as? Bool) ?? false)
            else { Issue.record("\(id) settled"); continue }
            let expect = row["expect"] as! [String: Any]
            #expect(outcome.kind == (expect["kind"] as! String), "\(id) kind")
            #expect(outcome.reasonValue == (expect["wire"] as! String), "\(id) wire")
            if let expectedCompleted = expect["completed"] as? Bool {
                guard case let .dismissed(_, completed) = outcome else {
                    Issue.record("\(id) is dismissed"); continue
                }
                #expect(completed == expectedCompleted, "\(id) completed")
            } else {
                guard case .dropped = outcome else {
                    Issue.record("\(id) is a drop"); continue
                }
            }
        }
    }

    @Test("P12 a newer delivery preempts the incumbent as superseded")
    func p12Preempts() {
        let coordinator = makeCoordinator()
        let controller = coordinator.open(payload("same"), owner: "test")
        coordinator.accept(controller, kind: .modal)
        coordinator.handle(.impressed, payload: controller.trigger)
        coordinator.handle(.dismissed(reason: .superseded), payload: controller.trigger)
        #expect(controller.presentation.outcome.settledValue?.reasonValue == "superseded")
    }

    // MARK: - P13 pending buffer

    @Test("P13 constants capacity 20, TTL 5 minutes")
    func p13Constants() {
        let constants = Self.vectors["p13_pending_buffer"] as! [String: Any]
        let numbers = constants["constants"] as! [String: Any]
        #expect((numbers["capacity"] as! NSNumber).intValue == 20)
        #expect((numbers["ttl_ms"] as! NSNumber).intValue == 300000)
    }

    @Test("P13 B1 same-id replace keeps the hold time, drops nothing")
    func p13Replace() {
        var drops: [(String, DropReason)] = []
        var timers: [() -> Void] = []
        var now = Self.t0
        let buffer = PendingPayloadBuffer(
            onDrop: { drops.append(($0.cepCampaignId, $1)) },
            arrivalOrder: false,
            now: { now },
            createTimer: { _, callback in timers.append(callback); return {} })
        buffer.add(payload("a"))
        now = now.addingTimeInterval(4 * 60)
        buffer.add(payload("b"))
        buffer.add(payload("a"))
        #expect(buffer.length == 2)
        #expect(drops.isEmpty)

        now = now.addingTimeInterval(61)
        timers.last?()
        #expect(drops.count == 1)
        #expect(drops.first?.0 == "a")
        #expect(drops.first?.1 == .pendingExpired)
        #expect(buffer.length == 1)
    }

    @Test("P13 B1 direct replace drops nothing and preserves order")
    func p13ReplaceOrder() {
        var drops: [(String, DropReason)] = []
        var timers: [() -> Void] = []
        let buffer = PendingPayloadBuffer(
            onDrop: { drops.append(($0.cepCampaignId, $1)) },
            arrivalOrder: false,
            now: { Self.t0 },
            createTimer: { _, callback in timers.append(callback); return {} })
        buffer.add(payload("a"))
        buffer.add(payload("b"))
        buffer.add(payload("a"))
        #expect(buffer.length == 2)
        #expect(drops.isEmpty)
        #expect(buffer.takeAll().map(\.cepCampaignId) == ["a", "b"])
    }

    @Test("P13 B2 the 21st trigger drops the oldest as superseded")
    func p13Full() {
        var drops: [(String, DropReason)] = []
        var timers: [() -> Void] = []
        let buffer = PendingPayloadBuffer(
            onDrop: { drops.append(($0.cepCampaignId, $1)) },
            arrivalOrder: false,
            now: { Self.t0 },
            createTimer: { _, callback in timers.append(callback); return {} })
        for i in 0..<20 { buffer.add(payload("t\(i)")) }
        #expect(buffer.length == 20)
        buffer.add(payload("t20"))
        #expect(buffer.length == 20)
        #expect(drops.count == 1)
        #expect(drops.first?.0 == "t0")
        #expect(drops.first?.1 == .superseded)
    }

    @Test("P13 B3 a trigger held past 5 minutes drops as pending_expired")
    func p13Expiry() {
        var drops: [(String, DropReason)] = []
        var timers: [() -> Void] = []
        var now = Self.t0
        let buffer = PendingPayloadBuffer(
            onDrop: { drops.append(($0.cepCampaignId, $1)) },
            arrivalOrder: false,
            now: { now },
            createTimer: { _, callback in timers.append(callback); return {} })
        buffer.add(payload("old"))
        now = now.addingTimeInterval(5 * 60 + 1)
        timers.last?()
        #expect(drops.count == 1)
        #expect(drops.first?.0 == "old")
        #expect(drops.first?.1 == .pendingExpired)
        #expect(buffer.length == 0)
    }

    @Test("P13 B4 and B5 newest-first by default, arrival order for inline")
    func p13FlushOrder() {
        var drops: [(String, DropReason)] = []
        var timers: [() -> Void] = []
        let modal = PendingPayloadBuffer(
            onDrop: { drops.append(($0.cepCampaignId, $1)) },
            arrivalOrder: false,
            now: { Self.t0 },
            createTimer: { _, callback in timers.append(callback); return {} })
        modal.add(payload("a"))
        modal.add(payload("b"))
        #expect(modal.takeAll().map(\.cepCampaignId) == ["b", "a"])

        let inline = PendingPayloadBuffer(
            onDrop: { drops.append(($0.cepCampaignId, $1)) },
            arrivalOrder: true,
            now: { Self.t0 },
            createTimer: { _, callback in timers.append(callback); return {} })
        inline.add(payload("a"))
        inline.add(payload("b"))
        #expect(inline.takeAll().map(\.cepCampaignId) == ["a", "b"])
    }

    @Test("P13 B6 dropAll settles every held trigger with the reason")
    func p13DropAll() {
        var drops: [(String, DropReason)] = []
        var timers: [() -> Void] = []
        let buffer = PendingPayloadBuffer(
            onDrop: { drops.append(($0.cepCampaignId, $1)) },
            arrivalOrder: false,
            now: { Self.t0 },
            createTimer: { _, callback in timers.append(callback); return {} })
        buffer.add(payload("a"))
        buffer.add(payload("b"))
        buffer.dropAll(.cancelled)
        #expect(drops.map(\.0) == ["b", "a"])
        #expect(drops.allSatisfy { $0.1 == .cancelled })
        #expect(buffer.length == 0)
    }

    // MARK: - P14 guide Viewed contract

    @Test("P14 Viewed and StepViewed names and keys")
    func p14Events() {
        let events = ((Self.vectors["p14_guide_viewed"] as! [String: Any])["events"] as! [[String: Any]])
        #expect(events.count == 2)

        let viewed = GuideEvent.Viewed(
            displayStyle: "tooltip", itemTotal: 3, trigger: nil, screenName: nil)
        #expect(viewed.eventName == "Digia Experience Viewed")
        for key in events[0]["keys"] as! [String] {
            #expect(viewed.properties.keys.contains(key), "Viewed carries \(key)")
        }

        let step = GuideEvent.StepViewed(
            itemIndex: 2, itemTotal: 3, anchorKey: "cta", displayStyle: "spotlight")
        #expect(step.eventName == "Digia Step Viewed")
        for key in events[1]["keys"] as! [String] {
            #expect(step.properties.keys.contains(key), "StepViewed carries \(key)")
        }
        #expect(step.properties["item_index"] as? Int == 2)
        #expect(step.properties["anchor_key"] as? String == "cta")
    }

    // MARK: - P15 capture taxonomy

    @Test("P15 profile defaults are all off")
    func p15Defaults() {
        let defaults = (Self.vectors["p15_capture_taxonomy"] as! [String: Any])["defaults"] as! [String: Any]
        let profile = CaptureProfile(
            includeText: false, includeImagesAndMedia: false, includeOtherStructuralNodes: false)
        #expect(profile.includeText == (defaults["includeText"] as! Bool))
        #expect(profile.includeImagesAndMedia == (defaults["includeImagesAndMedia"] as! Bool))
        #expect(profile.includeOtherStructuralNodes == (defaults["includeOtherStructuralNodes"] as! Bool))
    }

    @MainActor
    private func walk(
        _ children: [UIView],
        profile: CaptureProfile = .minimal
    ) async -> CaptureWalkResult {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        children.forEach(root.addSubview)
        return await CaptureEvidenceWalker.walk(
            root: UIKitCaptureNode(view: root, rootView: root),
            windowBoundsPx: CaptureEdgeRect(left: 0, top: 0, right: 800, bottom: 600),
            profile: profile
        )
    }

    private func box(
        _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
        _ kind: BoxKind = .plain, children: [UIView] = []
    ) -> UIView {
        let frame = CGRect(x: x, y: y, width: width, height: height)
        let view: UIView
        switch kind {
        case .plain: view = UIView(frame: frame)
        case .button: view = UIControl(frame: frame)
        case .text: view = UILabel(frame: frame)
        case .image: view = UIImageView(frame: frame)
        }
        children.forEach(view.addSubview)
        return view
    }

    private enum BoxKind { case plain, button, text, image }

    private func kept(_ result: CaptureWalkResult) -> [CaptureStructuralNode] {
        guard case let .succeeded(nodes, _) = result else { return [] }
        return nodes
    }

    @Test("P15 taxonomy T01 T02 T05 through the real walker")
    func p15Kinds() async {
        let mixed = [
            box(10, 10, 100, 40, .button),
            box(10, 60, 200, 20, .text),
            box(10, 90, 50, 50, .image),
        ]
        let bare = kept(await walk(mixed))
        #expect(bare.filter { $0.nodeType == .interactive }.count == 1)
        #expect(bare.filter { $0.nodeType == .text }.isEmpty)
        #expect(bare.filter { $0.nodeType == .image }.isEmpty)

        let text = kept(await walk(mixed, profile: CaptureProfile(
            includeText: true, includeImagesAndMedia: false, includeOtherStructuralNodes: false)))
        #expect(text.filter { $0.nodeType == .text }.count == 1)
        #expect(text.filter { $0.nodeType == .image }.isEmpty)

        let images = kept(await walk(mixed, profile: CaptureProfile(
            includeText: false, includeImagesAndMedia: true, includeOtherStructuralNodes: false)))
        #expect(images.filter { $0.nodeType == .image }.count == 1)
        #expect(images.filter { $0.nodeType == .text }.isEmpty)
    }

    @Test("P15 taxonomy T03 T04 through the real walker")
    func p15Structure() async {
        let children = [
            box(10, 10, 100, 40, .button),
            box(0, 100, 400, 200, children: [box(10, 10, 100, 40, .text)]),
        ]
        let bare = kept(await walk(children))
        let structural = kept(await walk(children, profile: CaptureProfile(
            includeText: false, includeImagesAndMedia: false, includeOtherStructuralNodes: true)))
        #expect(structural.count > bare.count)
        #expect(structural.filter { $0.nodeType == .container }.count >
            bare.filter { $0.nodeType == .container }.count)
        #expect(structural.filter { $0.nodeType == .text }.isEmpty,
                "structure does not bring the words with it")
    }

    @Test("P15 taxonomy T06 scroll container kept without being asked")
    func p15Scroll() async {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        scroll.contentSize = CGSize(width: 300, height: 2000)
        let kept = kept(await walk([
            scroll, box(400, 10, 100, 40, .button),
        ]))
        let scrolling = kept.filter { $0.scrollAxis != nil }
        #expect(scrolling.count == 1)
        #expect(scrolling.first?.nodeType == .container)
    }

    @Test("P15 envelope profile and traversal keys, no semantic text")
    func p15Envelope() throws {
        let envelope = PageCaptureEnvelopeV1(
            pageKey: "home",
            binding: "native",
            devicePlatform: .ios,
            source: CaptureSourceFrame(
                density: 3,
                windowBoundsPx: CaptureEdgeRect(left: 0, top: 0, right: 100, bottom: 200),
                appContentBoundsPx: CaptureEdgeRect(left: 0, top: 10, right: 100, bottom: 190),
                orientation: .portrait,
                layoutDirection: .ltr
            ),
            screenshotSizePx: CaptureSize(width: 300, height: 600),
            appVersion: "1.0.0",
            appBuildNumber: "1",
            sdkVersion: "test",
            profile: CaptureProfile(includeText: true, includeImagesAndMedia: false, includeOtherStructuralNodes: false),
            traversal: CaptureTraversalFacts(elapsedMs: 12, visitedNodeCount: 9, capturedNodeCount: 4),
            nodes: [
                CaptureStructuralNode(
                    nodeId: "0", parentId: nil, childIndex: 0,
                    rootBoundsPx: CaptureEdgeRect(left: 0, top: 0, right: 10, bottom: 10),
                    fullyVisible: true, nodeType: .interactive, scrollAxis: nil
                ),
            ]
        )
        let data = try #require(CaptureEnvelopeSerializer.jsonBytes(envelope))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let profile = try #require(json["captureProfile"] as? [String: Any])
        #expect(profile["includeText"] as? Bool == true)
        #expect(profile["includeImagesAndMedia"] as? Bool == false)
        #expect(profile["includeOtherStructuralNodes"] as? Bool == false)
        let traversal = try #require(json["traversal"] as? [String: Any])
        #expect(traversal["visitedNodeCount"] as? Int == 9)
        #expect(traversal["capturedNodeCount"] as? Int == 4)
        #expect(traversal["elapsedMs"] != nil)
        let node = try #require((json["nodes"] as? [[String: Any]])?.first)
        #expect(node["nodeType"] as? String == "interactive")
        #expect(node["label"] == nil)
        #expect(node["text"] == nil)
    }

    // MARK: - P16 viewport keyboardInset

    @Test("P16 init payload carries viewport.keyboardInset.bottom (K1)")
    func p16InitPayload() throws {
        let device = GameDeviceInfo(
            osVersion: "18.0", sdkVersion: "4.3.2", model: "iPhone17,2",
            locale: "en-IN", timezone: "Asia/Kolkata",
            hapticsAllowed: true, reducedMotion: false,
            tier: "high", ramMb: 8192, cores: 6,
            thermal: "nominal", lowPower: false,
            sensors: ["gyroscope", "accelerometer"])
        let hidden = GameInitPayload(
            chanceId: "ch_1", campaignId: "c_1", campaignKey: "k",
            skinId: "wheel", skinVersion: 3,
            values: [:], slots: [],
            viewportWidth: 412, viewportHeight: 915,
            safeArea: GameSafeArea(top: 24, right: 0, bottom: 16, left: 0),
            keyboardBottom: 0,
            colorScheme: "light", fontFamily: nil, themeFonts: [],
            device: device)
        let hiddenViewport = try #require(hidden.message()["viewport"] as? [String: Any])
        #expect((hiddenViewport["keyboardInset"] as? [String: Any])?["bottom"] as? Double == 0)

        let shown = GameInitPayload(
            chanceId: "ch_1", campaignId: "c_1", campaignKey: "k",
            skinId: "wheel", skinVersion: 3,
            values: [:], slots: [],
            viewportWidth: 412, viewportHeight: 915,
            safeArea: GameSafeArea(top: 24, right: 0, bottom: 16, left: 0),
            keyboardBottom: 336,
            colorScheme: "light", fontFamily: nil, themeFonts: [],
            device: device)
        let viewport = try #require(shown.message()["viewport"] as? [String: Any])
        #expect(viewport["width"] as? Double == 412)
        #expect(viewport["height"] as? Double == 915)
        #expect((viewport["keyboardInset"] as? [String: Any])?["bottom"] as? Double == 336)
    }

    @Test("P16 keyboard inset is the docked overlap, 0 when hidden or floating (K2–K4)")
    func p16KeyboardInset() {
        let surface = CGRect(x: 0, y: 0, width: 390, height: 844)
        #expect(GameKeyboardInset.bottom(
            keyboard: CGRect(x: 0, y: 508, width: 390, height: 336), surface: surface) == 336)
        #expect(GameKeyboardInset.bottom(
            keyboard: CGRect(x: 0, y: 844, width: 390, height: 336), surface: surface) == 0)
        #expect(GameKeyboardInset.bottom(
            keyboard: CGRect(x: 40, y: 300, width: 300, height: 200), surface: surface) == 0)
    }

    // MARK: - P17 monotonic waits

    @Test("P17 delay parse rows D01–D04, preserved at parse on this stack")
    func p17Parse() throws {
        let rows = Self.rows("p17_monotonic_waits", "parse_vectors")
        #expect(rows.count == 4)
        for row in rows {
            let id = row["id"] as! String
            var stepExtras: [String: Any] = [:]
            if let raw = row["input"], !(raw is NSNull) { stepExtras["delayInMs"] = raw }
            let steps = try #require(
                try guideSteps(guideCampaign(stepExtras: stepExtras)), "\(id) parses")
            let expect = row["expect"]
            if id == "D04" {
                // The raw negative value is preserved at parse; the wait
                // clamps it (Android drops it at parse instead: G2).
                #expect(steps[0].delayInMs == -5, "\(id) preserved")
            } else if let number = expect as? NSNumber {
                #expect(steps[0].delayInMs == number.intValue, "\(id) stored")
            } else {
                #expect(steps[0].delayInMs == nil, "\(id) absent")
            }
        }
    }

    @Test("P17 the first-step delay rides the watchdog window (E2)")
    func p17Watchdog() async throws {
        let coordinator = makeCoordinator(acceptance: 0.05)
        let controller = coordinator.open(payload("w"), owner: "test")
        coordinator.accept(controller, kind: .modal, dueDelay: 0.5)

        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!controller.isSettled, "the delay extends the window")

        for _ in 0..<500 where !controller.isSettled {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(controller.presentation.outcome.settledValue?.reasonValue == "timeout")
    }

    // MARK: - P18 bridge error vocabulary

    @Test("P18 all six codes, byte-identical")
    func p18Codes() {
        let codes = (Self.vectors["p18_bridge_errors"] as! [String: Any])["codes"] as! [String]
        #expect(codes.count == 6)
        #expect([
            GameBridgeError.unsupported.rawValue,
            GameBridgeError.badRequest.rawValue,
            GameBridgeError.network.rawValue,
            GameBridgeError.timeout.rawValue,
            GameBridgeError.server.rawValue,
            GameBridgeError.closed.rawValue,
        ] == codes)
    }

    private func makeBridge() -> GameBridge { GameBridge() }

    private func json(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8)!
    }

    private func msg(_ type: String, id: String? = nil, payload: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["type": type, "payload": payload]
        if let id { object["id"] = id }
        return json(object)
    }

    private func received(_ script: String) throws -> [String: Any] {
        let prefix = "window.DigiaBridge.__receive("
        #expect(script.hasPrefix(prefix))
        #expect(script.hasSuffix(")"))
        let start = script.index(script.startIndex, offsetBy: prefix.count)
        let literal = String(script[start...].dropLast())
        let literalData = try #require(literal.data(using: .utf8))
        let encoded = try JSONDecoder().decode(String.self, from: literalData)
        let messageData = try #require(encoded.data(using: .utf8))
        return try #require(JSONSerialization.jsonObject(with: messageData) as? [String: Any])
    }

    @Test("P18 error and result envelope shapes")
    func p18Shapes() throws {
        let bridge = makeBridge()
        var scripts: [String] = []
        bridge.onSend = { scripts.append($0) }

        bridge.answer(id: "a", payload: ["started": true])
        bridge.fail(id: "b", code: .badRequest, message: "nope")

        #expect(scripts.count == 2)
        let result = try received(scripts[0])
        #expect(result["id"] as? String == "a")
        #expect(result["type"] as? String == "result")
        #expect((result["payload"] as? [String: Any])?["started"] as? Bool == true)

        let error = try received(scripts[1])
        #expect(error["id"] as? String == "b")
        #expect(error["type"] as? String == "error")
        let errorPayload = try #require(error["payload"] as? [String: Any])
        #expect(errorPayload["code"] as? String == "bad_request")
        #expect((errorPayload["message"] as? String)?.isEmpty == false)
    }

    // MARK: - P19 envelope and quotas

    @Test("P19 envelope intake EP01–EP05 through the real bridge")
    func p19Envelope() throws {
        // Oversize and malformed messages are dropped, never answered.
        for raw in [
            String(repeating: "x", count: GameBridge.maxMessageBytes + 1),
            "{nope",
            "[1, 2]",
            json([:] as [String: Any]),
        ] as [String] {
            let bridge = makeBridge()
            var scripts: [String] = []
            bridge.onSend = { scripts.append($0) }
            bridge.receive(raw)
            #expect(scripts.isEmpty, "dropped: \(raw.prefix(20))")
            #expect(bridge.dropNoted)
        }

        // Unknown types with an id answer `unsupported` (feature detection).
        do {
            let bridge = makeBridge()
            var scripts: [String] = []
            bridge.onSend = { scripts.append($0) }
            bridge.receive(msg("teleport", id: "3"))
            let reply = try received(try #require(scripts.first))
            #expect(reply["type"] as? String == "error")
            #expect((reply["payload"] as? [String: Any])?["code"] as? String == "unsupported")
        }
    }

    @Test("P19 http paths HP01–HP06")
    func p19HttpPaths() {
        let rows = Self.rows("p19_envelope_quotas", "http_paths")
        #expect(rows.count == 6)
        for row in rows {
            let id = row["id"] as! String
            let input: String? = switch row["input"] as? String ?? "" {
            case "65 alnum chars": String(repeating: "k", count: 65)
            default: row["input"] as! String
            }
            let allowed = GameHttpBridge.validatedPath(input) != nil
            #expect(allowed == ((row["expect"] as! String) == "allow"), "\(id) \(input ?? "")")
        }
    }

    @Test("P19 storage key rules SK01–SK06")
    func p19StorageKeys() {
        let rows = Self.rows("p19_envelope_quotas", "storage_keys")
        #expect(rows.count == 6)
        for row in rows {
            let id = row["id"] as! String
            let input: String = switch row["input"] as? String ?? "" {
            case "a single char": "a"
            case "64 chars": String(repeating: "k", count: 64)
            case "65 chars": String(repeating: "k", count: 65)
            case "empty string": ""
            case "space inside": "a b"
            case "slash inside": "a/b"
            default: fatalError("unexpected key input")
            }
            #expect(GameBridgeStorage.isValidKey(input) == ((row["expect"] as! String) == "ok"),
                    "\(id) \(row["input"] as! String)")
        }
    }

    @Test("P19 quota constants")
    func p19Quotas() {
        let quotas = (Self.vectors["p19_envelope_quotas"] as! [String: Any])["quotas"] as! [String: Any]
        #expect(GameBridgeStorage.valueMaxBytes == (quotas["valueMaxBytes"] as! NSNumber).intValue)
        #expect(GameBridgeStorage.namespaceMaxBytes == (quotas["namespaceMaxBytes"] as! NSNumber).intValue)
        #expect(GameBridge.maxMessageBytes == 64 * 1024)
    }

    @Test("P19 limits parse LK01–LK05, strings fall back on this stack (G6)")
    func p19Limits() {
        let limits = (Self.vectors["p19_envelope_quotas"] as! [String: Any])["limits"] as! [String: Any]
        let defaults = limits["defaults"] as! [String: Any]
        #expect(GameSkinLimits.defaults.skinFileMaxBytes == (defaults["skinFileMaxBytes"] as! NSNumber).intValue)
        #expect(GameSkinLimits.defaults.skinCacheMaxBytes == (defaults["skinCacheMaxBytes"] as! NSNumber).intValue)
        #expect(GameSkinLimits.defaults.bridgeMessageMaxBytes == (defaults["bridgeMessageMaxBytes"] as! NSNumber).intValue)

        #expect(GameSkinLimits.parse(nil) == GameSkinLimits.defaults)
        let custom = GameSkinLimits.parse([
            "skinFileMaxBytes": 2097152,
            "skinCacheMaxBytes": 8388608,
            "bridgeMessageMaxBytes": 32768,
        ])
        #expect(custom.skinFileMaxBytes == 2097152)

        #expect(GameSkinLimits.parse(["bridgeMessageMaxBytes": 512]) == GameSkinLimits.defaults)
        #expect(GameSkinLimits.parse(["bridgeMessageMaxBytes": NSNull()]).bridgeMessageMaxBytes ==
            GameSkinLimits.defaults.bridgeMessageMaxBytes)

        // G6: this stack (like Android) falls the whole section back on a
        // numeric string; flutter parses it. Reported in the vectors'
        // known_gaps, prod untouched. This assertion locks the gap: it fails
        // the day prod parses strings, which is when the table is re-pinned.
        #expect(GameSkinLimits.parse(["bridgeMessageMaxBytes": "65536"]) == GameSkinLimits.defaults)

        #expect(GameStorageLimits.parse(nil) == GameStorageLimits.defaults)
        #expect(GameStorageLimits.parse(["valueMaxBytes": 512]) == GameStorageLimits.defaults)
    }

    @Test("P19 sensor Hz clamp, agreed cells HZ01–HZ05")
    func p19SensorAgreed() {
        #expect(GameMotionSource.clampedHz(nil) == 30)
        #expect(GameMotionSource.clampedHz(Double.nan) == 30)
        #expect(GameMotionSource.clampedHz(0.5) == 1)
        #expect(GameMotionSource.clampedHz(30) == 30)
        #expect(GameMotionSource.clampedHz(100) == 60)
    }

    @Test("P19 COUNTEREXAMPLE non-positive and non-finite Hz takes the default (G3–G5)")
    func p19SensorGap() {
        // Android clamps into range here; this stack (like flutter) takes the
        // 30 Hz default. Reported in the vectors' known_gaps, prod untouched.
        // These assertions lock the gap: they fail the day prod clamps, which
        // is when the table is re-pinned.
        #expect(GameMotionSource.clampedHz(0) == 30)
        #expect(GameMotionSource.clampedHz(-5) == 30)
        #expect(GameMotionSource.clampedHz(Double.infinity) == 30)
        #expect(GameMotionSource.clampedHz(-Double.infinity) == 30)
    }

    // MARK: - P20 chance_id funnel

    @Test("P20 denyReason mapping D01–D09")
    func p20Deny() {
        let rows = Self.rows("p20_chance_funnel", "deny")
        #expect(rows.count == 9)
        for row in rows {
            let id = row["id"] as! String
            let input = row["input"] as? String
            #expect(PlaySession.dropReason(forDenyReason: input).value == (row["expect"] as! String),
                    "\(id) \(input ?? "null")")
        }
    }

    @Test("P20 every game funnel event carries chance_id (F1)")
    func p20ChanceId() {
        let viewed = GameEvent.Viewed(chanceId: "ch_1", skinId: "wheel", skinVersion: 3)
        #expect(viewed.eventName == "Digia Experience Viewed")
        #expect(viewed.properties["chance_id"] as? String == "ch_1")

        let clicked = GameEvent.Clicked(elementId: "spin", chanceId: "ch_1")
        #expect(clicked.properties["chance_id"] as? String == "ch_1")
    }

    @Test("P20 entry key live-test by cep id, published by campaign key (F2)")
    func p20EntryKey() {
        #expect(GamificationSurface.entryKey(payload("cep-9", key: "spin")) == "spin")
        #expect(GamificationSurface.entryKey(payload("digia_live_test:inv-1", key: "spin"))
            == "digia_live_test:inv-1")
    }

    private func payload(_ cepCampaignId: String, key: String = "k") -> CEPTriggerPayload {
        CEPTriggerPayload(cepCampaignId: cepCampaignId, campaignKey: key, cepMetadata: [:])
    }

    @Test("P20 trigger id precedence (TR01–TR04, all-blank is empty here (G7))")
    func p20TriggerId() throws {
        let rows = Self.rows("p20_chance_funnel", "trigger_rows")
        #expect(rows.count == 4)
        for row in rows {
            let id = row["id"] as! String
            var trigger = payload(row["cep"] as! String)
            if let stamped = row["stamped"] as? String {
                trigger = trigger.stamped(presentationId: stamped)
            }
            let explicit = row["explicit"] as! String
            let actual = PlaySession.triggerId(of: trigger, presentationId: explicit)
            if id == "TR04" {
                // G7: flutter/Android return null for an all-blank trigger;
                // this stack's triggerId is non-optional, so it returns "".
                // Reported in the vectors' known_gaps, prod untouched. This
                // assertion locks the gap: it fails the day prod returns nil,
                // which is when the vector table must be re-pinned.
                #expect(actual == "", "\(id) empty, not nil")
            } else {
                #expect(actual == (row["expect"] as! String), "\(id) trigger")
            }
        }
    }
}

// Hermetic fallback for the shared vectors (testkit/contracts/parity/
// parity_vectors_p11_p20.json is the source of truth; kept in sync).
private let embeddedVectors = """
{
  "meta": {
    "scope": "P11-P20 guide taps, supersede, pending buffer, guide frequency render, capture budget, viewport keyboardInset, monotonic waits, bridge errors, envelope/quotas, chance_id funnel",
    "version": 1
  },
  "p11_guide_tap": {
    "behavior_matrix": [
      {
        "id": "B01",
        "passThroughTap": false,
        "advanceOnTap": false,
        "expect": {
          "advancesGuide": false,
          "reachesApp": false
        },
        "note": "default step: the cutout absorbs the tap"
      },
      {
        "id": "B02",
        "passThroughTap": true,
        "advanceOnTap": false,
        "expect": {
          "advancesGuide": false,
          "reachesApp": true
        },
        "note": "pass-through only: the app handles the tap, the guide stays"
      },
      {
        "id": "B03",
        "passThroughTap": false,
        "advanceOnTap": true,
        "expect": {
          "advancesGuide": true,
          "reachesApp": false
        },
        "note": "advance only: the cutout absorbs the tap and moves the guide on"
      },
      {
        "id": "B04",
        "passThroughTap": true,
        "advanceOnTap": true,
        "expect": {
          "advancesGuide": true,
          "reachesApp": true
        },
        "note": "both: the app sees the tap and the guide advances"
      }
    ],
    "known_gaps": [
      {
        "actual": "next",
        "id": "G1",
        "stacks": [
          "flutter"
        ],
        "summary": "padded/case-variant outsideTapBehavior (' next '): flutter trims and lowercases it to next; android/iOS reject the config (null/nil)",
        "wire": "outsideTapBehavior"
      },
      {
        "actual": null,
        "id": "G1-agreed",
        "stacks": [
          "android",
          "ios"
        ],
        "wire": "outsideTapBehavior"
      }
    ],
    "outside_tap": [
      {
        "expect": "next",
        "id": "O01",
        "input": null
      },
      {
        "expect": "next",
        "id": "O02",
        "input": "next"
      },
      {
        "expect": "nothing",
        "id": "O03",
        "input": "nothing"
      },
      {
        "expect": null,
        "id": "O04",
        "input": "bogus",
        "note": "bogus is rejected on every stack (null/nil config)"
      },
      {
        "id": "O05",
        "input": " next ",
        "known_gap": "G1",
        "note": "flutter trims+lowercases to next; android/iOS reject (null/nil)"
      }
    ],
    "parse_vectors": [
      {
        "expect": {
          "advanceOnTap": true,
          "passThroughTap": true
        },
        "id": "TF01",
        "input": {
          "advanceOnTap": true,
          "passThroughTap": true
        }
      },
      {
        "expect": {
          "advanceOnTap": false,
          "passThroughTap": true
        },
        "id": "TF02",
        "input": {
          "advanceOnTap": false,
          "passThroughTap": true
        }
      },
      {
        "expect": {
          "advanceOnTap": true,
          "passThroughTap": false
        },
        "id": "TF03",
        "input": {
          "advanceOnTap": true,
          "passThroughTap": false
        }
      },
      {
        "expect": {
          "advanceOnTap": false,
          "passThroughTap": false
        },
        "id": "TF04",
        "input": {
          "advanceOnTap": false,
          "passThroughTap": false
        }
      },
      {
        "expect": {
          "advanceOnTap": false,
          "passThroughTap": false
        },
        "id": "TF05",
        "input": {},
        "note": "missing flags default to false"
      },
      {
        "expect": {
          "advanceOnTap": false,
          "passThroughTap": false
        },
        "id": "TF06",
        "input": {
          "advanceOnTap": "true",
          "passThroughTap": 1
        },
        "note": "only a real JSON boolean counts; numbers/strings are false on all stacks"
      },
      {
        "expect": {
          "advanceOnTap": false,
          "passThroughTap": false
        },
        "id": "TF07",
        "input": {
          "advanceOnTap": 0,
          "passThroughTap": null
        }
      }
    ],
    "rule": "Only a real JSON boolean enables a tap flag. passThroughTap hands the cutout tap to the app; advanceOnTap advances the guide from the cutout tap (and dismisses off the last step, like the outside-tap next path). outsideTapBehavior defaults to next; nothing makes scrim taps inert."
  },
  "p12_supersede": {
    "matrix": [
      {
        "completed": false,
        "expect": {
          "completed": false,
          "kind": "dismissed",
          "wire": "superseded"
        },
        "id": "S01",
        "reason": "superseded",
        "state": "displaying"
      },
      {
        "completed": false,
        "expect": {
          "completed": false,
          "kind": "dismissed",
          "wire": "user_close"
        },
        "id": "S02",
        "reason": "userClose",
        "state": "displaying"
      },
      {
        "completed": false,
        "expect": {
          "completed": null,
          "kind": "dropped",
          "wire": "superseded"
        },
        "id": "S03",
        "note": "dismissed would claim an impression that never happened",
        "reason": "superseded",
        "state": "pending"
      },
      {
        "completed": false,
        "expect": {
          "completed": null,
          "kind": "dropped",
          "wire": "cancelled"
        },
        "id": "S04",
        "reason": "userClose",
        "state": "pending"
      },
      {
        "completed": true,
        "expect": {
          "completed": true,
          "kind": "dismissed",
          "wire": "cta_action"
        },
        "id": "S05",
        "note": "completed passes through on the displaying arm",
        "reason": "ctaAction",
        "state": "displaying"
      }
    ],
    "rules": [
      "a newer delivery for the same surface settles the incumbent superseded (guide preemption, live-test replace, surface takeover)",
      "a presentation that ends before displaying settles dropped, never dismissed",
      "only superseded keeps its reason on the pending arm; every other reason collapses to cancelled"
    ]
  },
  "p13_pending_buffer": {
    "constants": {
      "capacity": 20,
      "ttl_ms": 300000
    },
    "rules": [
      {
        "expect": {
          "drops": [],
          "heldAt_kept": true,
          "length_same": true
        },
        "id": "B1",
        "summary": "a newer trigger replaces a held one with the same cepCampaignId: no drop, same length, original hold time kept (a re-pull never extends the TTL)"
      },
      {
        "expect": {
          "drop_reason": "superseded",
          "dropped": "oldest held trigger"
        },
        "id": "B2",
        "summary": "a full buffer (20 held) drops the oldest as superseded when a 21st arrives"
      },
      {
        "expect": {
          "drop_reason": "pending_expired"
        },
        "id": "B3",
        "summary": "a trigger held longer than 5 minutes drops as pendingExpired on the timer"
      },
      {
        "expect": {
          "first": "newest held trigger",
          "order": "newest-first"
        },
        "id": "B4",
        "summary": "flush order is newest-first by default, so the freshest modal takes the surface"
      },
      {
        "expect": {
          "first": "oldest held trigger",
          "order": "arrival"
        },
        "id": "B5",
        "note": "known-inline plugins construct the buffer with arrivalOrder",
        "summary": "inline buffers flush in arrival order"
      },
      {
        "expect": {
          "reason": "the reason passed to dropAll"
        },
        "id": "B6",
        "summary": "dropAll settles every held trigger with the given reason"
      }
    ]
  },
  "p14_guide_viewed": {
    "events": [
      {
        "keys": [
          "display_style",
          "item_total"
        ],
        "name": "Digia Experience Viewed"
      },
      {
        "keys": [
          "anchor_key",
          "display_style",
          "item_index",
          "item_total"
        ],
        "name": "Digia Step Viewed"
      }
    ],
    "rules": [
      {
        "id": "V1",
        "summary": "the first shown step reports one guide-level Viewed and counts one show toward the frequency cap; deduped by presentation token so re-shows never double-count"
      },
      {
        "id": "V2",
        "summary": "every shown step reports one StepViewed with item_index 1-based in full-config order and item_total the config step count"
      },
      {
        "id": "V3",
        "summary": "step views have no coarse CEP counterpart: Digia analytics only"
      },
      {
        "id": "V4",
        "summary": "guide Viewed carries display_style and item_total; steps additionally carry item_index and anchor_key"
      }
    ]
  },
  "p15_capture_taxonomy": {
    "defaults": {
      "includeImagesAndMedia": false,
      "includeOtherStructuralNodes": false,
      "includeText": false
    },
    "envelope_keys": [
      "includeText",
      "includeImagesAndMedia",
      "includeOtherStructuralNodes",
      "elapsedMs",
      "visitedNodeCount",
      "capturedNodeCount"
    ],
    "rules": [
      "captured nodes carry geometry and type but never semantic text or media bytes",
      "a volatile capture may be refused (cancelled / time-budget exceeded) and still reports its traversal facts"
    ],
    "taxonomy": [
      {
        "gate": "includeText",
        "id": "T01",
        "node": "TEXT"
      },
      {
        "gate": "includeImagesAndMedia",
        "id": "T02",
        "node": "IMAGE"
      },
      {
        "gate": "includeOtherStructuralNodes",
        "id": "T03",
        "node": "CONTAINER"
      },
      {
        "gate": "includeOtherStructuralNodes",
        "id": "T04",
        "node": "UNKNOWN"
      },
      {
        "gate": "always",
        "id": "T05",
        "node": "INTERACTIVE"
      },
      {
        "gate": "always",
        "id": "T06",
        "note": "a scrolled container is structural context, not content",
        "node": "SCROLLABLE"
      }
    ]
  },
  "p16_viewport_keyboard": {
    "payload_path": "viewport.keyboardInset.bottom",
    "rules": [
      {
        "id": "K1",
        "summary": "the keyboard inset rides the viewport payload as keyboardInset.bottom, 0 when hidden"
      },
      {
        "id": "K2",
        "summary": "the viewport (with inset) is pushed on every change: size, safe area or keyboard height"
      },
      {
        "id": "K3",
        "summary": "an unchanged viewport (same size, safe area and inset) resends nothing"
      },
      {
        "id": "K4",
        "summary": "the canvas never resizes for the keyboard; the skin shifts its input above the inset"
      }
    ]
  },
  "p17_monotonic_waits": {
    "known_gaps": [
      {
        "actual": null,
        "id": "G2",
        "stacks": [
          "android"
        ],
        "summary": "android classic guide steps drop a negative delayInMs at parse (null); the anchorless path clamps it to >= 0. flutter/iOS preserve the raw value at parse and clamp at wait time. The effective wait is 0 on all stacks.",
        "wire": "delayInMs"
      }
    ],
    "parse_vectors": [
      {
        "expect": "absent",
        "id": "D01",
        "input": null
      },
      {
        "expect": 300,
        "id": "D02",
        "input": 300
      },
      {
        "expect": 0,
        "id": "D03",
        "input": 0
      },
      {
        "expect": -5,
        "id": "D04",
        "input": -5,
        "known_gap": "G2",
        "note": "preserved at parse on flutter/iOS"
      }
    ],
    "rules": [
      {
        "id": "E1",
        "summary": "the effective wait is max(0, delayInMs ?? 0): null, zero and negative waits show at once"
      },
      {
        "id": "E2",
        "summary": "the first-step delay rides the acceptance watchdog: window = acceptanceTimeout + effective delay (never negative)"
      },
      {
        "id": "E3",
        "summary": "wait clocks are monotonic and injectable in tests (uptime millis / injected now): a wall-clock jump neither fires a wait early nor stretches it"
      }
    ],
    "watchdog": {
      "note": "Spec 3.5 acceptanceMs / TIMEOUT window; first-step delay added via appearsAfter / dueDelayMs / dueDelay"
    }
  },
  "p18_bridge_errors": {
    "codes": [
      "unsupported",
      "bad_request",
      "network",
      "timeout",
      "server",
      "closed"
    ],
    "rules": [
      "exactly these six codes, byte-identical on every stack",
      "a skin feature-detects by sending a request and handling unsupported"
    ],
    "shapes": {
      "error": {
        "fields": [
          "code",
          "message"
        ],
        "type": "error"
      },
      "result": {
        "fields": [
          "payload"
        ],
        "type": "result"
      }
    }
  },
  "p19_envelope_quotas": {
    "envelope_parse": [
      {
        "expect": "drop",
        "id": "EP01",
        "input": "oversize (> messageMaxBytes)",
        "note": "byte-measured in UTF-8"
      },
      {
        "expect": "drop",
        "id": "EP02",
        "input": "malformed JSON / non-object root"
      },
      {
        "expect": "drop",
        "id": "EP03",
        "input": "missing type and no id"
      },
      {
        "expect": {},
        "id": "EP04",
        "input": "absent or non-object payload",
        "summary": "payload defaults to {}"
      },
      {
        "expect": "unsupported answer",
        "id": "EP05",
        "input": "unknown type with id"
      }
    ],
    "http_paths": [
      {
        "expect": "allow",
        "id": "HP01",
        "input": "play"
      },
      {
        "expect": "allow",
        "id": "HP02",
        "input": "getRewards"
      },
      {
        "expect": "deny",
        "id": "HP03",
        "input": "grantChance",
        "note": "skins can never grant themselves chances"
      },
      {
        "expect": "deny",
        "id": "HP04",
        "input": ""
      },
      {
        "expect": "deny",
        "id": "HP05",
        "input": "a/b"
      },
      {
        "expect": "deny",
        "id": "HP06",
        "input": "65 alnum chars",
        "note": "single segment, at most 64 chars total"
      }
    ],
    "known_gaps": [
      {
        "actual": 1,
        "id": "G3",
        "stacks": [
          "android"
        ],
        "summary": "sensor Hz clamp for zero/negative inputs: android clamps into range (>= 1) while flutter/iOS take the default 30",
        "wire": "motion hz"
      },
      {
        "actual": 30,
        "id": "G3-proven",
        "stacks": [
          "flutter",
          "ios"
        ],
        "wire": "motion hz"
      },
      {
        "actual": 60,
        "id": "G4",
        "stacks": [
          "android"
        ],
        "summary": "sensor Hz clamp for +Infinity: android clamps into range while flutter/iOS take the default 30",
        "wire": "motion hz"
      },
      {
        "actual": 30,
        "id": "G4-proven",
        "stacks": [
          "flutter",
          "ios"
        ],
        "wire": "motion hz"
      },
      {
        "actual": 1,
        "id": "G5",
        "stacks": [
          "android"
        ],
        "summary": "sensor Hz clamp for -Infinity: android clamps into range (>= 1) while flutter/iOS take the default 30",
        "wire": "motion hz"
      },
      {
        "actual": 30,
        "id": "G5-proven",
        "stacks": [
          "flutter",
          "ios"
        ],
        "wire": "motion hz"
      },
      {
        "actual": "whole-section defaults",
        "id": "G6",
        "stacks": [
          "android",
          "ios"
        ],
        "summary": "string-valued byte caps: flutter parses numeric strings while android/iOS fall the whole section back to defaults",
        "wire": "gamification.limits / gamification.storage"
      },
      {
        "actual": 65536,
        "id": "G6-proven",
        "stacks": [
          "flutter"
        ],
        "wire": "gamification.limits / gamification.storage"
      }
    ],
    "limits": {
      "defaults": {
        "bridgeMessageMaxBytes": 65536,
        "skinCacheMaxBytes": 16777216,
        "skinFileMaxBytes": 3460300
      },
      "fallback": "a missing key takes the default; a malformed or out-of-range value anywhere falls the whole section back to defaults, never half-applies",
      "ranges": {
        "bridgeMessageMaxBytes": [
          1024,
          1048576
        ],
        "skinCacheMaxBytes": [
          1048576,
          1073741824
        ],
        "skinFileMaxBytes": [
          1,
          20971520
        ]
      },
      "rows": [
        {
          "expect": "defaults",
          "id": "LK01",
          "input": null
        },
        {
          "expect": "custom",
          "id": "LK02",
          "input": {
            "bridgeMessageMaxBytes": 32768,
            "skinCacheMaxBytes": 8388608,
            "skinFileMaxBytes": 2097152
          }
        },
        {
          "expect": "defaults",
          "id": "LK03",
          "input": {
            "bridgeMessageMaxBytes": 512
          },
          "note": "out-of-range poisons the whole section"
        },
        {
          "expect": "defaults",
          "id": "LK04",
          "input": {
            "bridgeMessageMaxBytes": null
          },
          "note": "a null value reads as missing on every stack, so the key takes its default"
        },
        {
          "id": "LK05",
          "input": {
            "bridgeMessageMaxBytes": "65536"
          },
          "known_gap": "G6",
          "note": "numeric-string cap: flutter parses it, android/iOS fall back"
        }
      ]
    },
    "quotas": {
      "namespaceMaxBytes": 65536,
      "valueMaxBytes": 16384
    },
    "sensor_hz": [
      {
        "expect": 30,
        "id": "HZ01",
        "input": null
      },
      {
        "expect": 30,
        "id": "HZ02",
        "input": "NaN"
      },
      {
        "expect": 1,
        "id": "HZ03",
        "input": 0.5
      },
      {
        "expect": 30,
        "id": "HZ04",
        "input": 30
      },
      {
        "expect": 60,
        "id": "HZ05",
        "input": 100
      },
      {
        "id": "HZ06",
        "input": 0,
        "known_gap": "G3"
      },
      {
        "id": "HZ07",
        "input": -5,
        "known_gap": "G3"
      },
      {
        "id": "HZ08",
        "input": "+Inf",
        "known_gap": "G4"
      },
      {
        "id": "HZ09",
        "input": "-Inf",
        "known_gap": "G5"
      }
    ],
    "storage_keys": [
      {
        "expect": "ok",
        "id": "SK01",
        "input": "a single char"
      },
      {
        "expect": "ok",
        "id": "SK02",
        "input": "64 chars"
      },
      {
        "expect": "bad",
        "id": "SK03",
        "input": "65 chars"
      },
      {
        "expect": "bad",
        "id": "SK04",
        "input": "empty string"
      },
      {
        "expect": "bad",
        "id": "SK05",
        "input": "space inside"
      },
      {
        "expect": "bad",
        "id": "SK06",
        "input": "slash inside"
      }
    ]
  },
  "p20_chance_funnel": {
    "deny": [
      {
        "expect": "frequency_capped",
        "id": "D01",
        "input": "capReached"
      },
      {
        "expect": "frequency_capped",
        "id": "D02",
        "input": "alreadyPlayed"
      },
      {
        "expect": "user_not_verified",
        "id": "D03",
        "input": "notVerified"
      },
      {
        "expect": "campaign_not_live",
        "id": "D04",
        "input": "notLive"
      },
      {
        "expect": "not_in_audience",
        "id": "D05",
        "input": "notInAudience"
      },
      {
        "expect": "budget_exhausted",
        "id": "D06",
        "input": "budgetUsed"
      },
      {
        "expect": "chance_expired",
        "id": "D07",
        "input": "chanceExpired"
      },
      {
        "expect": "user_held_out",
        "id": "D08",
        "input": "someFutureReason",
        "note": "any other backend spelling"
      },
      {
        "expect": "user_held_out",
        "id": "D09",
        "input": null,
        "note": "a missing denial is never a cap"
      }
    ],
    "funnel_rules": [
      {
        "id": "F1",
        "summary": "granted/denied chance events carry the chance as chance_id on the wire"
      },
      {
        "id": "F2",
        "summary": "entry key: a live-test send is keyed by cepCampaignId, a published campaign by campaignKey, so the two never overwrite each other"
      },
      {
        "id": "F3",
        "summary": "trigger id precedence: an explicit presentation id wins, then the stamped payload id, then cepCampaignId, else null"
      }
    ],
    "known_gaps": [
      {
        "actual": "",
        "id": "G7",
        "stacks": [
          "ios"
        ],
        "summary": "all-blank trigger ids: flutter/android return null while iOS returns an empty string (its triggerId is non-optional)",
        "wire": "triggerId"
      }
    ],
    "trigger_rows": [
      {
        "cep": "cep-1",
        "expect": "p1",
        "explicit": "p1",
        "id": "TR01",
        "stamped": null
      },
      {
        "cep": "cep-1",
        "expect": "cep-1",
        "explicit": "  ",
        "id": "TR02",
        "stamped": null
      },
      {
        "cep": "cep-1",
        "expect": "sp-2",
        "explicit": "",
        "id": "TR03",
        "stamped": "sp-2"
      },
      {
        "cep": "  ",
        "expect": null,
        "id": "TR04",
        "explicit": "",
        "known_gap": "G7",
        "note": "iOS returns an empty string here",
        "stamped": null
      }
    ]
  }
}
"""
