import Foundation
import Testing

@testable import DigiaEngage

// What the reels entries put on the wire and tell the CEP (reels plan I9; port of Android `ReelsAnalyticsEventsTest`,
// `ReelsOpenTapClickTest`): the event order and properties of a `direct`, a `floating`, an inline `canvas` and an `inSlot`
// showing, a failed first reel, a primary tap before the first frame, a close before the player was shown, a refused present
// and the tap sites' clicks. Driven through the real routing (`deliver`), the surface and the accumulators; the renderer's
// two reports (`playerPresented`, `markPlayerShown`) are called by the test where the renderer would, and the real chain
// through `DigiaHost` is `ReelsRendererChainTests`. Organic deliveries only: a live test's events go to its ACK, not the wire.
extension DigiaEngageTests {
    @MainActor
    @Suite("Reels analytics", .serialized, .tags(.unit))
    struct ReelsAnalyticsEventsTests {
        private static let key = "reels_k"

        private struct Wire {
            let name: String
            let props: [String: Any]
            let impressionId: String?
            var style: String? { props["display_style"] as? String }
            func int(_ key: String) -> Int? { (props[key] as? Int64).map(Int.init) ?? props[key] as? Int }
            func string(_ key: String) -> String? { props[key] as? String }
        }

        private func makeSdk(_ published: [[String: Any]]) async throws -> SDKInstance {
            let suite = { UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")! }
            let sdk = SDKInstance(defaults: suite(), legacyDefaults: suite(), makeNetworkClient: { _ in MockNetworkClient() })
            sdk.onHostMounted(SDKInstance.testHostId)
            try await sdk.initialize(DigiaConfig(apiKey: "test_key"))
            sdk.setCampaignsForTesting(try published.map { try #require(try CampaignModel.fromJson($0)) })
            return sdk
        }

        private func reelsJson(_ entry: String, count: Int = 3, style: String? = nil, frequency: [String: Any]? = nil) -> [String: Any] {
            var template: [String: Any] = [
                "templateType": "reels",
                "entry": ["kind": entry],
                "reels": (0 ..< count).map { ["id": "r\($0)", "videoUrl": "https://cdn.test/\($0).mp4"] },
            ]
            let canvas: (String, Double) -> [String: Any] = { id, height in
                [
                    "designWidth": 360,
                    "canvas": ["version": 2, "canvasWidth": 360, "canvasHeight": height, "children": [Any]()] as [String: Any],
                ]
            }
            if entry == "floating" { template["teaser"] = canvas("teaser", 500) }
            if let style {
                template["entry"] = ["kind": "inline", "inlineStyle": style]
                template["slotKey"] = "home_slot"
                template["card"] = [
                    "designWidth": 360,
                    "canvas": [
                        "version": 2, "canvasWidth": 360, "canvasHeight": 200,
                        "children": [
                            [
                                "kind": "widget", "id": "rail", "rect": ["x": 0, "y": 0, "width": 1, "height": 1],
                                "widget": ["type": "digia/reelsRail", "props": [String: Any]()],
                            ]
                        ],
                    ] as [String: Any],
                ] as [String: Any]
            }
            var json: [String: Any] = [
                "id": "id-\(Self.key)", "campaignKey": Self.key, "campaignType": "reels", "status": "active",
                "templateConfig": template,
            ]
            if let frequency { json["frequency"] = frequency }
            return json
        }

        private func deliver(_ sdk: SDKInstance, _ cepId: String = "cep-1") -> PresentationRecorder {
            PresentationRecorder(
                sdk.deliver(CEPTriggerPayload(cepCampaignId: cepId, campaignKey: Self.key, cepMetadata: [:])))
        }

        /// Everything of the showing that reached Digia's analytics queue, in order.
        private func wire(_ sdk: SDKInstance) async throws -> [Wire] {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let analytics = try #require(sdk.services?.analyticsService)
            return await analytics.queue.peek(maxCount: 200).compactMap { entry in
                guard let name = entry.payload["event_name"] as? String, name.hasPrefix("Digia ") else { return nil }
                return Wire(
                    name: name, props: entry.payload["properties"] as? [String: Any] ?? [:],
                    impressionId: entry.payload["impression_id"] as? String)
            }.filter { $0.name != "Digia Experience Triggered" }
        }

        private func names(_ events: [Wire]) -> [String] { events.map(\.name) }

        /// What a page does for the player on reel `page`: it becomes the visit, draws, plays.
        private func play(_ stats: ReelsShowingStats, _ page: Int) {
            stats.onVisit(page)
            stats.onFirstFrame(page)
            stats.onPlayingChanged(page, playing: true)
        }

        private func request(
            _ actions: [EngageAction], primary: Bool = true, label: String = "Shop", element: String = "cta_primary"
        ) -> CampaignCanvasActionRequest {
            CampaignCanvasActionRequest(actions: actions, elementId: element, label: label, isPrimary: primary)
        }

        // Fails if the `direct` showing's events lose their order or properties (D19): Viewed (when the player first draws) then the
        // held first Step Viewed, Step Clicked with the first non-navigation step and the role from `isPrimary`, one Step Dismissed
        // per visit with the visit's own numbers and none of the dropped keys, Completed right after the Step Viewed of the last
        // unseen reel, and the Experience Dismissed last with `engaged_ms` only; all with one `impression_id`, `display_style =
        // reels_direct` and 1-based `item_index`.
        @Test("a direct showing: Viewed, Step Viewed on the first frame, Step Clicked, Completed, Step Dismissed per visit, Dismissed last")
        func directOnTheWire() async throws {
            let sdk = try await makeSdk([reelsJson("direct", count: 3)])
            let delivery = deliver(sdk)
            let showing = try #require(sdk.reelsSurface.player)
            let stats = try #require(showing.stats)
            play(stats, 0)  // the page's first report, before the renderer's first composition: held
            #expect(try await wire(sdk).isEmpty, "nothing of a showing that has not drawn yet")

            sdk.reelsSurface.markPlayerShown(token: showing.token)
            stats.onProgress(0, positionMs: 5_000, durationMs: 10_000)
            sdk.reelsSurface.onPlayerAction(
                showing, page: 0,
                request: request([.dismiss, .openUrl("digia-test://x"), .next]))  // dismiss is navigation: the URL is the click
            sdk.reelsSurface.onPlayerAction(showing, page: 0, request: request([.next], primary: false, element: "next"))  // none
            play(stats, 1)
            play(stats, 2)
            sdk.reelsSurface.closePlayer(token: showing.token, reason: .backGesture)

            let events = try await wire(sdk)
            #expect(
                names(events) == [
                    "Digia Experience Viewed", "Digia Step Viewed", "Digia Step Clicked", "Digia Step Dismissed",
                    "Digia Step Viewed", "Digia Step Dismissed", "Digia Step Viewed", "Digia Experience Completed",
                    "Digia Step Dismissed", "Digia Experience Dismissed",
                ])
            #expect(Set(events.map(\.impressionId)) == [showing.payload.presentationId], "one impression_id for the showing")
            #expect(Set(events.map(\.style)) == ["reels_direct"], "Completed included")
            #expect(events[0].int("item_total") == 3)
            #expect(events[1].int("item_index") == 1 && events[1].string("reel_id") == "r0")
            let click = events[2]
            #expect(click.string("action_type") == "url" && click.string("action_url") == "digia-test://x")
            #expect(click.string("cta_role") == "primary" && click.string("cta_label") == "Shop")
            #expect(click.int("item_index") == 1)
            let first = events[3]
            #expect(first.int("item_index") == 1 && first.int("max_percent") == 50 && first.int("loops") == 0)
            #expect(first.props["muted"] as? Bool == true)
            for dropped in ["first_frame_ms", "rebuffer_count", "failure_kind"] {
                #expect(events.allSatisfy { $0.props[dropped] == nil }, "D19 dropped \(dropped)")
            }
            let completed = events[7]
            #expect(completed.int("item_total") == 3 && completed.props["time_to_complete_ms"] != nil)
            #expect(
                Set(completed.props.keys).subtracting([
                    "app_locale", "app_version", "device_make", "device_model", "device_platform", "os_version",
                    "sdk_platform", "sdk_version",
                ]) == ["display_style", "item_total", "time_to_complete_ms"],
                "as Android: display_style, item_total and time_to_complete_ms")
            let end = events[9]
            #expect(end.string("dismiss_reason") == "back_gesture" && end.props["dwell_ms"] != nil)
            #expect(end.props["display_style"] != nil && end.props["engaged_ms"] != nil)
            for dropped in ["reels_watched", "total_watch_ms", "opens"] {
                #expect(end.props[dropped] == nil, "D19 dropped \(dropped)")
            }
            let watched = events.filter { $0.name == "Digia Step Dismissed" }.compactMap { $0.int("watch_ms") }.reduce(0, +)
            #expect(end.int("engaged_ms") == watched, "engaged_ms is the sum of the visits' watch_ms")
            #expect(delivery.outcome == .dismissed(reason: .backGesture, completed: false))
        }

        // Fails if the CEP's clicked is marked by a non-primary tap, or more than once, or the tap that closes the player
        // leaves the presentation unsettled: shown is the first composition, so a primary tap comes after it, and a
        // back afterwards settles it as Dismissed with the hold released (P5r1-01).
        @Test("a primary tap then back settles Dismissed with the hold released; the CEP is marked clicked once")
        func primaryTapThenBack() async throws {
            let sdk = try await makeSdk([reelsJson("direct")])
            let delivery = deliver(sdk)
            let showing = try #require(sdk.reelsSurface.player)
            let stats = try #require(showing.stats)
            sdk.reelsSurface.markPlayerShown(token: showing.token)
            stats.onVisit(0)  // the reel never drew (a held first frame)

            sdk.reelsSurface.onPlayerAction(showing, page: 0, request: request([.openUrl("u")], primary: false, element: "cta_secondary"))
            #expect(!delivery.signals.contains { if case .clicked = $0 { true } else { false } }, "a secondary tap is no CEP click")
            sdk.reelsSurface.onPlayerAction(showing, page: 0, request: request([.openUrl("u")]))
            sdk.reelsSurface.onPlayerAction(showing, page: 0, request: request([.openUrl("u")]))
            sdk.reelsSurface.closePlayer(token: showing.token, reason: .backGesture)

            let clicks = delivery.signals.filter { if case .clicked = $0 { true } else { false } }
            #expect(clicks.count == 1)
            #expect(delivery.displayed)
            #expect(delivery.outcome == .dismissed(reason: .backGesture, completed: false))
            #expect(delivery.isHoldReleased)
            #expect(try await wire(sdk).filter { $0.name == "Digia Step Clicked" }.count == 3)
        }

        // Fails if a first reel that fails (a 404) the person lands on stops completing the showing (D29), sends a Step Viewed, loses
        // its Step Dismissed, or the dropped `failure_kind` is back on the wire: media failures go to `sdk_health` (D19).
        @Test("a first reel that fails sends Step Dismissed without a failure field, no Step Viewed, and still completes (D29)")
        func failedFirstReel() async throws {
            let sdk = try await makeSdk([reelsJson("direct", count: 1)])
            _ = deliver(sdk)
            let showing = try #require(sdk.reelsSurface.player)
            let stats = try #require(showing.stats)
            sdk.reelsSurface.markPlayerShown(token: showing.token)
            stats.onVisit(0)  // the reel never draws: the page reports the failure to the session, and, landed on, to the stats
            stats.onFailedLanded(0)
            showing.stats?.onPlayingChanged(0, playing: true)
            sdk.reelsSurface.closePlayer(token: showing.token, reason: .userClose)

            let events = try await wire(sdk)
            #expect(
                names(events) == [
                    "Digia Experience Viewed", "Digia Experience Completed", "Digia Step Dismissed", "Digia Experience Dismissed",
                ])
            #expect(events[1].int("item_total") == 1)
            #expect(events[2].int("watch_ms") == 0 && events[2].props["failure_kind"] == nil)
            #expect(events[3].string("dismiss_reason") == "user_close")
        }

        // Fails if a player closed before it drew (a cancel, a supersede, a reload) sends anything: no Viewed, no step events, no
        // Experience Dismissed, the CEP settles as a drop, and the dwell clock never ran (P4r1-05).
        @Test("a close before the player was shown sends nothing and settles as a drop")
        func closeBeforeShown() async throws {
            let sdk = try await makeSdk([reelsJson("direct")])
            let delivery = deliver(sdk)
            let showing = try #require(sdk.reelsSurface.player)
            play(try #require(showing.stats), 0)

            sdk.reelsSurface.closePlayer(token: showing.token, reason: .cancelled)

            #expect(try await wire(sdk).isEmpty)
            #expect(!delivery.displayed)
            #expect(sdk.dwellTracker.elapsedMs(showing.payload.cepCampaignId) == nil)
        }

        // Fails if the layer's refusal still waits for the 15 s acceptance watchdog (a `timeout` drop), or sends the open's
        // click: a `direct` campaign settles as a drop at once; a floating entry's open ends with no `reels_open` (P4i-r1-06).
        @Test("a player the layer refuses sends no click and settles a direct campaign at once")
        func refusedPresent() async throws {
            let direct = try await makeSdk([reelsJson("direct")])
            let delivery = deliver(direct)
            let showing = try #require(direct.reelsSurface.player)
            direct.reelsSurface.playerRefused(token: showing.token, cause: "presenter_transitioning")
            #expect(direct.reelsSurface.player == nil)
            guard case .dropped(let reason, _)? = delivery.outcome else {
                Issue.record("the refused player settled as \(String(describing: delivery.outcome)), not a drop")
                return
            }
            #expect(reason != .timeout)
            let sent = try await wire(direct)
            #expect(sent.allSatisfy { $0.name == "Digia Experience Dropped" }, "no reels event: \(names(sent))")

            let floating = try await makeSdk([reelsJson("floating")])
            _ = deliver(floating)
            let active = try #require(floating.floaterStoryOrchestrator.state)
            floating.floaterStoryOrchestrator.markVisible(token: active.token)
            #expect(floating.openReelsFromEntry(active.payload, index: 0))
            let open = try #require(floating.reelsSurface.player)
            floating.reelsSurface.playerRefused(token: open.token, cause: "no screen to present from")
            floating.floaterStoryOrchestrator.dismiss(.userClose)

            let events = try await wire(floating)
            #expect(names(events) == ["Digia Experience Viewed", "Digia Experience Dismissed"], "no reels_open, no step events")
        }

        // Fails if the surface does not tell the entry's stats the layer refused (`playerRefused` calling `openRefused()`): the
        // refused open's clock then stays, and `time_to_complete_ms` counts the wait before the open that really presented. The
        // surface's stats run on the real clock, so the wait is real time.
        @Test("a refused first open starts no completion clock: time_to_complete_ms counts from the open that presented")
        func refusedOpenStartsNoClock() async throws {
            let sdk = try await makeSdk([reelsJson("floating", count: 3)])
            _ = deliver(sdk)
            let active = try #require(sdk.floaterStoryOrchestrator.state)
            sdk.floaterStoryOrchestrator.markVisible(token: active.token)

            #expect(sdk.openReelsFromEntry(active.payload, index: 0))
            let refused = try #require(sdk.reelsSurface.player)
            sdk.reelsSurface.playerRefused(token: refused.token, cause: "presenter_transitioning")
            try await Task.sleep(nanoseconds: 500_000_000)

            #expect(sdk.openReelsFromEntry(active.payload, index: 0))
            let open = try #require(sdk.reelsSurface.player)
            sdk.reelsSurface.playerPresented(token: open.token)
            let stats = try #require(open.stats)
            for page in 0...2 { play(stats, page) }
            sdk.floaterStoryOrchestrator.dismiss(.userClose)

            let completed = try #require(try await wire(sdk).first { $0.name == "Digia Experience Completed" })
            let elapsed = try #require(completed.int("time_to_complete_ms"))
            #expect(elapsed < 300, "the clock of the refused open was kept: \(elapsed) ms")
        }

        // Fails if a floating entry's events lose `reels_floating`, `reels_open` is sent before the layer presents, a player close
        // sends an Experience Dismissed (only the floater's end does, with the floater's own wire reason), the Step Dismissed of
        // the visit in progress is lost, or Completed is sent with a reel of the three never viewed.
        @Test("a floating showing: Viewed with the floater, reels_open once presented, the floater's end last")
        func floatingOnTheWire() async throws {
            let sdk = try await makeSdk([reelsJson("floating", count: 3)])
            _ = deliver(sdk)
            let active = try #require(sdk.floaterStoryOrchestrator.state)
            sdk.floaterStoryOrchestrator.markVisible(token: active.token)

            #expect(sdk.openReelsFromEntry(active.payload, index: 1))
            let first = try #require(sdk.reelsSurface.player)
            #expect(!(try await wire(sdk)).contains { $0.name == "Digia Experience Clicked" }, "not before the layer presents")
            sdk.reelsSurface.playerPresented(token: first.token)
            sdk.reelsSurface.playerPresented(token: first.token)  // a recreate reports again: still one click
            let stats = try #require(first.stats)
            play(stats, 1)
            sdk.reelsSurface.closePlayer(token: first.token, reason: .userClose)
            #expect(!(try await wire(sdk)).contains { $0.name == "Digia Experience Dismissed" }, "closing the player is not the end of the entry")

            #expect(sdk.openReelsFromEntry(active.payload, index: 0))
            let second = try #require(sdk.reelsSurface.player)
            sdk.reelsSurface.playerPresented(token: second.token)
            play(stats, 0)
            sdk.floaterStoryOrchestrator.dismiss(.userClose)

            let events = try await wire(sdk)
            #expect(
                names(events) == [
                    "Digia Experience Viewed", "Digia Experience Clicked", "Digia Step Viewed", "Digia Step Dismissed",
                    "Digia Experience Clicked", "Digia Step Viewed", "Digia Step Dismissed", "Digia Experience Dismissed",
                ])
            #expect(Set(events.map(\.style)) == ["reels_floating"])
            #expect(Set(events.map(\.impressionId)).count == 1, "one impression_id across both opens")
            #expect(events[1].string("element_id") == "reels_open" && events[1].int("item_index") == 2)
            #expect(events[1].string("reel_id") == "r1")
            #expect(events[4].int("item_index") == 1)
            #expect(events[7].string("dismiss_reason") == "user_close")
            #expect(events[7].props["engaged_ms"] != nil && events[7].props["opens"] == nil)
        }

        // Fails if an inline canvas card's events lose `reels_canvas` and the slot key, the Viewed is sent twice for one slot
        // showing (a remount reports the slot again), the rail tile's open sends no `reels_open`, or the slot's removal sends no
        // Experience Dismissed with the inline vocabulary.
        @Test("an inline canvas showing: Viewed with the slot key once, reels_open, the slot's removal last")
        func canvasOnTheWire() async throws {
            let sdk = try await makeSdk([reelsJson("inline", count: 3, style: "canvas")])
            _ = deliver(sdk)
            let payload = try #require(sdk.inlineController.getCampaign("home_slot"))
            sdk.inlineReporter.reportSlotFirstRender(payload)
            sdk.inlineReporter.reportSlotFirstRender(payload)

            #expect(sdk.openReelsFromEntry(payload, index: 2))
            let open = try #require(sdk.reelsSurface.player)
            sdk.reelsSurface.playerPresented(token: open.token)
            sdk.inlineController.dismissCampaign("home_slot")

            let events = try await wire(sdk)
            #expect(names(events) == ["Digia Experience Viewed", "Digia Experience Clicked", "Digia Experience Dismissed"])
            #expect(Set(events.map(\.style)) == ["reels_canvas"])
            #expect(events[0].string("slot_key") == "home_slot" && events[0].int("item_total") == 3)
            #expect(events[1].int("item_index") == 3)
            #expect(events[2].string("dismiss_reason") == "cancelled")
            #expect(sdk.reelsSurface.player == nil)
        }

        // Fails if the in-slot player sends `reels_open`, loses Completed (every entry type completes, the slot too), or lets the
        // slot's visit start from anything but its own composition: the visit's Step Dismissed comes with the removal, and an
        // overlay tap in the slot is a Step Clicked and marks the CEP.
        @Test("an in-slot showing: Viewed reels_in_slot, the steps of the slot's visits, Completed, no reels_open")
        func inSlotOnTheWire() async throws {
            let sdk = try await makeSdk([reelsJson("inline", count: 3, style: "inSlot")])
            let delivery = deliver(sdk)
            let payload = try #require(sdk.inlineController.getCampaign("home_slot"))
            let slot = try #require(sdk.reelsSurface.slotShowing(payload))
            let stats = try #require(slot.stats)
            stats.slotShown(owner: 1)
            play(stats, 0)
            sdk.inlineReporter.reportSlotFirstRender(payload)
            slot.onAction(0, request([.openUrl("digia-test://s")]))
            play(stats, 1)
            play(stats, 2)
            sdk.inlineController.dismissCampaign("home_slot")

            let events = try await wire(sdk)
            #expect(
                names(events) == [
                    "Digia Experience Viewed", "Digia Step Viewed", "Digia Step Clicked", "Digia Step Dismissed",
                    "Digia Step Viewed", "Digia Step Dismissed", "Digia Step Viewed", "Digia Experience Completed",
                    "Digia Step Dismissed", "Digia Experience Dismissed",
                ])
            #expect(Set(events.map(\.style)) == ["reels_in_slot"], "Completed included")
            #expect(!events.contains { $0.string("element_id") == "reels_open" })
            #expect(delivery.signals.contains { if case .clicked = $0 { true } else { false } })
        }

        // Fails if a recreate, a scene change or a size change (the renderer's second composition of the same open, the page
        // announcing the same visit and frame again) counts as a new showing: no second Viewed, Step Viewed or Completed.
        @Test("the same open reported again is the same showing")
        func redeliveredOpen() async throws {
            let sdk = try await makeSdk([reelsJson("direct", count: 1)])
            _ = deliver(sdk)
            let showing = try #require(sdk.reelsSurface.player)
            let stats = try #require(showing.stats)
            sdk.reelsSurface.markPlayerShown(token: showing.token)
            play(stats, 0)
            sdk.reelsSurface.markPlayerShown(token: showing.token)
            play(stats, 0)
            sdk.reelsSurface.playerPresented(token: showing.token)
            sdk.reelsSurface.closePlayer(token: showing.token, reason: .userClose)

            let events = try await wire(sdk)
            #expect(
                names(events) == [
                    "Digia Experience Viewed", "Digia Step Viewed", "Digia Experience Completed", "Digia Step Dismissed",
                    "Digia Experience Dismissed",
                ])
        }

        // Fails if a delivery of the same campaign after the first showing ended carries the first one's numbers: a redelivered
        // showing starts fresh (its own accumulator, its own Completed, its own impression_id).
        @Test("a redelivered showing starts fresh and completes again")
        func redeliveredShowingIsFresh() async throws {
            let sdk = try await makeSdk([reelsJson("direct", count: 1)])
            var impressions: [String?] = []
            for cep in ["cep-1", "cep-2"] {
                _ = deliver(sdk, cep)
                let showing = try #require(sdk.reelsSurface.player)
                impressions.append(showing.payload.presentationId)
                sdk.reelsSurface.markPlayerShown(token: showing.token)
                play(try #require(showing.stats), 0)
                sdk.reelsSurface.closePlayer(token: showing.token, reason: .userClose)
            }

            let events = try await wire(sdk)
            #expect(events.filter { $0.name == "Digia Experience Completed" }.count == 2)
            #expect(Set(impressions).count == 2)
            #expect(Set(events.map(\.impressionId)) == Set(impressions))
        }

        // Fails if a reels showing's Completed stops feeding the frequency's "stop after completed" (`onCompleted` in
        // `ReelsSurface.rememberEntry`, through `SurfaceContext.recordCompleted`), or a showing that never displayed stops the
        // campaign: three deliveries, the first never shown and the second viewing two of three reels are delivered again, the
        // third viewed all three and the fourth shows nothing.
        @Test("a completed showing stops a campaign that stops after completed; two of three, or one never shown, does not")
        func completedShowingStopsTheCampaign() async throws {
            let sdk = try await makeSdk([reelsJson("direct", count: 3, frequency: ["stopOn": "experienceCompleted"])])
            func open(_ cep: String) throws -> ReelsPlayerShowing? {
                _ = deliver(sdk, cep)
                return sdk.reelsSurface.player
            }

            let neverShown = try #require(try open("cep-1"), "the first delivery shows")
            // All three reels play, but the player never drew (no `markPlayerShown`): its held events are never sent.
            for page in 0 ..< 3 { play(try #require(neverShown.stats), page) }
            sdk.reelsSurface.closePlayer(token: neverShown.token, reason: .cancelled)

            let partial = try #require(try open("cep-2"), "a showing that never displayed does not stop it")
            sdk.reelsSurface.markPlayerShown(token: partial.token)
            play(try #require(partial.stats), 0)
            play(try #require(partial.stats), 1)
            sdk.reelsSurface.closePlayer(token: partial.token, reason: .userClose)

            let full = try #require(try open("cep-3"), "two of three reels: not stopped, it shows again")
            sdk.reelsSurface.markPlayerShown(token: full.token)
            for page in 0 ..< 3 { play(try #require(full.stats), page) }
            sdk.reelsSurface.closePlayer(token: full.token, reason: .userClose)

            #expect(try open("cep-4") == nil, "all three viewed: the campaign is stopped")
        }
    }
}
