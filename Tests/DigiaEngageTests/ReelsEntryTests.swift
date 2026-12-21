import AVFoundation
import Foundation
import Testing

@testable import DigiaEngage
@testable import DigiaVideoEngine

// What the reels entries do (reels plan I7; port of Android `ReelsEntryTest`), driven through the real routing paths
// (`handleLiveTestCampaign`, `deliver`) on an SDK instance of the test's own: which reel list the player opens (the
// entry's snapshot, never the published campaign for a live test), how a tap is refused, and when the player and its
// entry end.
extension DigiaEngageTests {
    @MainActor
    @Suite("Reels entries", .serialized, .tags(.unit))
    struct ReelsEntryTests {
        private static let key = "reels_k"

        private func makeSdk(
            published: [[String: Any]] = [], network: MockNetworkClient = MockNetworkClient()
        ) async throws -> SDKInstance {
            let suite = { UserDefaults(suiteName: "digia.test.\(UUID().uuidString)")! }
            let sdk = SDKInstance(
                defaults: suite(), legacyDefaults: suite(), makeNetworkClient: { _ in network })
            sdk.onHostMounted(SDKInstance.testHostId)
            try await sdk.initialize(DigiaConfig(apiKey: "test_key"))
            sdk.setCampaignsForTesting(try published.map { try #require(try CampaignModel.fromJson($0)) })
            return sdk
        }

        private func reelsJson(_ entry: String, count: Int, key: String = ReelsEntryTests.key) -> [String: Any] {
            var template: [String: Any] = [
                "templateType": "reels",
                "entry": ["kind": entry],
                "reels": (0..<count).map { ["id": "r\($0)", "videoUrl": "https://cdn.test/\($0).mp4"] },
            ]
            if entry == "floating" {
                template["teaser"] = [
                    "designWidth": 360,
                    "canvas": ["version": 2, "canvasWidth": 360, "canvasHeight": 500, "children": [Any]()] as [String: Any],
                ] as [String: Any]
            }
            return ["id": "id-\(key)", "campaignKey": key, "campaignType": "reels", "status": "active", "templateConfig": template]
        }

        private func liveTest(_ sdk: SDKInstance, _ draft: [String: Any], _ invocationId: String = "inv-1") {
            sdk.handleLiveTestCampaign(
                LiveTestInvocation(testInvocationId: invocationId, campaignId: "id", campaign: draft, variables: [:]))
        }

        private var livePayload: CEPTriggerPayload {
            CEPTriggerPayload(cepCampaignId: liveTestCepId("inv-1"), campaignKey: Self.key, cepMetadata: [:])
        }

        /// What the floater's view does once its window is on screen: it reports the first paint.
        private func showFloater(_ sdk: SDKInstance) throws -> CEPTriggerPayload {
            let active = try #require(sdk.floaterStoryOrchestrator.state)
            sdk.floaterStoryOrchestrator.markVisible(token: active.token)
            return active.payload
        }

        private func deliver(_ sdk: SDKInstance, _ key: String = ReelsEntryTests.key, _ cepId: String = "cep-1")
            -> PresentationRecorder
        {
            PresentationRecorder(
                sdk.deliver(CEPTriggerPayload(cepCampaignId: cepId, campaignKey: key, cepMetadata: [:])))
        }

        // Fails if `openPlayer` reads `findCampaign` before the entry's snapshot, or lets a live-test payload reach the
        // store: once the test reports shown it leaves `liveTestCampaigns`, so the tap would open the PUBLISHED list (3
        // reels, index 2) instead of the draft's (5 reels, index 4). Also fails if `entryKey` keys a live test by
        // campaign key: the organic tap below would then open the draft's snapshot.
        @Test("a live-test tap opens the draft's reels and an organic tap still opens the published ones")
        func liveTestTapOpensTheDraft() async throws {
            let sdk = try await makeSdk(published: [reelsJson("floating", count: 3)])
            liveTest(sdk, reelsJson("floating", count: 5))
            let live = try showFloater(sdk)
            // The real flow removed the draft from `liveTestCampaigns` when it reported shown; a tap before that
            // passes with the bug.
            #expect(sdk.liveTestCampaigns[live.cepCampaignId] == nil)

            #expect(sdk.openReelsFromEntry(live, index: 99))
            #expect(sdk.reelsSurface.player?.config.reels.count == 5)
            #expect(sdk.reelsSurface.player?.startIndex == 4)
            let first = try #require(sdk.reelsSurface.player)
            sdk.reelsSurface.closePlayer(token: first.token, reason: .userClose)

            // The published campaign has no entry on screen: its tap finds no snapshot and falls back to the store.
            #expect(sdk.openReelsFromEntry(CEPTriggerPayload(cepCampaignId: "cep-1", campaignKey: Self.key, cepMetadata: [:]), index: 99))
            #expect(sdk.reelsSurface.player?.config.reels.count == 3)
            #expect(sdk.reelsSurface.player?.startIndex == 2)
        }

        // Fails if the snapshot outlives its entry (the `onFloaterEnded` call in the floater's `onDismissed`): a
        // live-test payload would still open the draft after its floater was closed, with no entry on screen.
        @Test("the snapshot ends with its floater, and the floater ends its player")
        func snapshotEndsWithTheFloater() async throws {
            FloaterStoryOrchestrator.disableExitAnimationForTesting = true
            defer { FloaterStoryOrchestrator.disableExitAnimationForTesting = false }
            let sdk = try await makeSdk()
            liveTest(sdk, reelsJson("floating", count: 2))
            let live = try showFloater(sdk)
            #expect(sdk.openReelsFromEntry(live, index: 0))

            sdk.floaterStoryOrchestrator.dismiss(.userClose)

            #expect(sdk.floaterStoryOrchestrator.state == nil)
            #expect(sdk.reelsSurface.player == nil, "the floater's end ends its player")
            #expect(sdk.reelsSurface.entryCampaign(live) == nil, "no snapshot, and a live test never reaches the store")
            #expect(!sdk.openReelsFromEntry(live, index: 0))
        }

        // Fails if `closePlayer` stops matching the open's token: back plus an overlay `Action.dismiss` arrive for the
        // same open, and the second must not close the player the entry opened next.
        @Test("a late close of an earlier open leaves the next open alone")
        func lateCloseLeavesTheNextOpen() async throws {
            let sdk = try await makeSdk()
            liveTest(sdk, reelsJson("floating", count: 2))
            let live = try showFloater(sdk)
            #expect(sdk.openReelsFromEntry(live, index: 0))
            let first = try #require(sdk.reelsSurface.player).token
            sdk.reelsSurface.closePlayer(token: first, reason: .userClose)
            #expect(sdk.reelsSurface.player == nil)
            #expect(sdk.openReelsFromEntry(live, index: 1))

            sdk.reelsSurface.closePlayer(token: first, reason: .userClose)

            #expect(sdk.reelsSurface.player?.startIndex == 1)
        }

        // Fails if the floater stops being untouched by the player: closing the player (or superseding it) leaves the
        // floating entry on screen, as it was.
        @Test("closing or superseding the player leaves the floater on screen")
        func supersedingThePlayerLeavesTheFloater() async throws {
            let sdk = try await makeSdk()
            liveTest(sdk, reelsJson("floating", count: 2))
            let live = try showFloater(sdk)
            #expect(sdk.openReelsFromEntry(live, index: 0))
            #expect(sdk.reelsSurface.occupants.map(\.kind) == [.reels])

            sdk.reelsSurface.supersede(try #require(sdk.reelsSurface.occupants.first))

            #expect(sdk.reelsSurface.player == nil)
            #expect(sdk.floaterStoryOrchestrator.state?.payload == live)
            #expect(sdk.reelsSurface.entryCampaign(live) != nil, "the floater keeps its entry")
        }

        // Fails if a tap is refused by the entry's own occupant, or lets another entry's open through a blocking one.
        @Test("a tap is refused by every blocking occupant except the entry's own")
        func blockingOccupantExcludesTheEntrysOwn() {
            let own = CEPTriggerPayload(cepCampaignId: "cep-1", campaignKey: Self.key, cepMetadata: [:])
            func occupant(_ kind: SurfaceKind, _ id: String) -> SurfaceOccupant {
                SurfaceOccupant(
                    kind: kind, campaignKey: id, cepCampaignId: id, isLiveTest: false, hasDisplayed: true)
            }
            let ownExpandedFloater = occupant(.floaterExpanded, "cep-1")
            let ownPlayer = occupant(.reels, "cep-1")
            let otherNudge = occupant(.nudge, "cep-2")
            let otherCollapsedFloater = occupant(.floaterCollapsed, "cep-2")

            #expect(ReelsSurface.blockingOccupant([ownExpandedFloater, ownPlayer, otherCollapsedFloater], for: own) == nil)
            #expect(ReelsSurface.blockingOccupant([ownExpandedFloater, otherNudge], for: own) == otherNudge)
            let other = CEPTriggerPayload(cepCampaignId: "cep-2", campaignKey: "other", cepMetadata: [:])
            #expect(ReelsSurface.blockingOccupant([ownPlayer], for: other) == ownPlayer)
        }

        // Fails if a tap under another entry's blocking surface stops being refused, or reports an open for it: the
        // host would send a generic click for it (and the surface a reels click).
        @Test("a tap under another entry's blocking surface is refused and reports not opened")
        func refusedTapReportsNotOpened() async throws {
            let sdk = try await makeSdk(published: [nudgeJson("n")])
            liveTest(sdk, reelsJson("floating", count: 2))
            let live = try showFloater(sdk)
            let nudge = deliver(sdk, "n", "cep-n")
            try #require(sdk.controller.activeNudge != nil)

            #expect(sdk.reelsEntryTap([.openReels(0)], payload: live) == .refused)
            #expect(sdk.reelsSurface.player == nil)

            sdk.nudgeOrchestrator.markNudgeDismissed()
            #expect(sdk.reelsEntryTap([.openReels(0)], payload: live) == .opened)
            withExtendedLifetime(nudge) {}
        }

        // Fails if the click suppression stops being limited to a reels entry (P4r1-03): a plain floater whose tap lists
        // `openReels` must keep its own click, and a reels tap without `openReels` is an ordinary tap.
        @Test("only an openReels tap in a reels entry is a reels tap")
        func onlyAReelsEntrysOpenReelsTapIsReels() async throws {
            let sdk = try await makeSdk(published: [floaterJson("pip")])
            liveTest(sdk, reelsJson("floating", count: 2))
            let live = try showFloater(sdk)
            let plain = CEPTriggerPayload(cepCampaignId: "cep-p", campaignKey: "pip", cepMetadata: [:])

            #expect(sdk.reelsEntryTap([.openReels(0)], payload: plain) == .notReels)
            #expect(sdk.reelsEntryTap([.dismiss], payload: live) == .notReels)
            #expect(sdk.reelsEntryTap([.dismiss, .openReels(1)], payload: live) == .opened)
            #expect(sdk.reelsSurface.player?.startIndex == 1)
        }

        // Fails if a direct live test's acceptance watchdog stops reaching the reels surface (`dismiss`): a player that
        // never drew would stay for ever.
        @Test("a direct live test whose player never drew is taken off by the watchdog")
        func neverDrewIsTakenOff() async throws {
            let sdk = try await makeSdk()
            liveTest(sdk, reelsJson("direct", count: 2))
            let showing = try #require(sdk.reelsSurface.player)
            #expect(showing.startIndex == 0, "a direct campaign opens at reel 0")
            #expect(sdk.reelsSurface.occupants.map(\.kind) == [.reels])

            for _ in 0..<700 where sdk.reelsSurface.player != nil { try await Task.sleep(nanoseconds: 10_000_000) }

            #expect(sdk.reelsSurface.player == nil)
            #expect(sdk.reelsSurface.entryCampaign(livePayload) == nil)
        }

        // Fails if `dismiss` matches by CEP id alone: a newer delivery of the same campaign would lose its player to
        // the older delivery's late teardown. The matching delivery's own teardown (a watchdog's, unseen) is silent.
        @Test("the teardown takes off the exact delivery only")
        func teardownTakesTheExactDeliveryOnly() async throws {
            let sdk = try await makeSdk(published: [reelsJson("direct", count: 2)])
            let delivery = deliver(sdk)
            let payload = try #require(sdk.reelsSurface.player).payload

            sdk.reelsSurface.dismiss(payload.stamped(presentationId: "another-delivery"))
            #expect(sdk.reelsSurface.player != nil)
            sdk.reelsSurface.dismiss(payload)
            #expect(sdk.reelsSurface.player == nil)
            #expect(sdk.reelsSurface.entryCampaign(payload)?.campaignKey == Self.key, "falls back to the store only")
            withExtendedLifetime(delivery) {}
        }

        // Fails if the acceptance watchdog stops reaching the reels surface (`dismiss`), or the reels entries stop
        // naming their surface (`healthSurfaceKind`): a player nobody drew would stay for ever, and the health report
        // would not say where. A floating entry is held by its floater.
        @Test(
            "the acceptance watchdog takes a never-drawn entry off the screen and names its surface",
            arguments: [("direct", "reels"), ("floating", "story_floater")])
        func acceptanceWatchdogNamesTheSurface(entry: String, surfaceKind: String) async throws {
            FloaterStoryOrchestrator.disableExitAnimationForTesting = true
            defer { FloaterStoryOrchestrator.disableExitAnimationForTesting = false }
            let sdk = try await makeSdk(published: [reelsJson(entry, count: 2)])
            let release = Task { try? await Task.sleep(nanoseconds: 60_000_000_000) }
            PresentationCoordinator.acceptanceSleepForTesting = { _ in await release.value }
            defer { PresentationCoordinator.acceptanceSleepForTesting = nil; release.cancel() }
            let delivery = deliver(sdk)
            let controller = try #require(sdk.coordinator.ownerOf(delivery.payload))
            if entry == "direct" { try #require(sdk.reelsSurface.player != nil) }

            release.cancel()
            try await Task.sleep(nanoseconds: 100_000_000)

            #expect(controller.dropExtras == ["surface_kind": surfaceKind])
            #expect(sdk.reelsSurface.player == nil)
            #expect(sdk.floaterStoryOrchestrator.state == nil)
        }

        // Fails if a CEP cancel stops reaching a displayed player: the plugin cancelled the experience and it would stay
        // on screen. Also pins that the displayed one tells the CEP, which the watchdog's silent teardown does not.
        @Test("a cancel closes the player of that delivery and the CEP hears cancelled")
        func cancelClosesThePlayer() async throws {
            let sdk = try await makeSdk(published: [reelsJson("direct", count: 2)])
            let delivery = deliver(sdk)
            let showing = try #require(sdk.reelsSurface.player)
            sdk.reelsSurface.markPlayerShown(token: showing.token)
            #expect(delivery.displayed)
            #expect(sdk.dwellTracker.elapsedMs(showing.payload.cepCampaignId) != nil)

            delivery.presentation.cancel()

            #expect(sdk.reelsSurface.player == nil)
            #expect(sdk.dwellTracker.elapsedMs(showing.payload.cepCampaignId) == nil, "the close consumed the dwell")
            #expect(delivery.outcome == .dismissed(reason: .cancelled, completed: false))
        }

        // Fails if the snapshots survive a user change (the listener `initialize` registers).
        @Test("a user change drops the snapshots")
        func userChangeDropsTheSnapshots() async throws {
            let sdk = try await makeSdk()
            sdk.setUserId("u1")
            liveTest(sdk, reelsJson("floating", count: 2))
            let live = try showFloater(sdk)
            #expect(sdk.reelsSurface.entryCampaign(live) != nil)

            sdk.setUserId("u2")

            #expect(sdk.reelsSurface.entryCampaign(live) == nil)
        }

        // Fails if host teardown (the JS reload) stops ending a direct player: the new JS session knows nothing of it.
        @Test("a host teardown ends a direct player")
        func hostTeardownEndsThePlayer() async throws {
            let sdk = try await makeSdk(published: [reelsJson("direct", count: 2)])
            let delivery = deliver(sdk)
            let showing = try #require(sdk.reelsSurface.player)
            sdk.reelsSurface.markPlayerShown(token: showing.token)

            sdk.endCampaignsForHostTeardown()

            #expect(sdk.reelsSurface.player == nil)
            withExtendedLifetime(delivery) {}
        }

        // Fails if `supportsLiveTest` stops covering an unrenderable reels campaign: its test would answer
        // `campaign_unsupported` (a type this build cannot test) instead of the drop's own reason.
        @Test("a live test of an unrenderable reels campaign answers invalid_config, not campaign_unsupported")
        func invalidReelsLiveTestAnswersItsOwnReason() async throws {
            let network = MockNetworkClient()
            let sdk = try await makeSdk(network: network)
            sdk.liveTestService.ackReporter.configure(config: DigiaConfig(apiKey: "test-api-key"))
            var bad = reelsJson("direct", count: 1)
            var template = try #require(bad["templateConfig"] as? [String: Any])
            template["reels"] = [Any]()
            bad["templateConfig"] = template

            liveTest(sdk, bad)
            try? await Task.sleep(nanoseconds: 300_000_000)

            let codes = network.recordedRequests
                .filter { $0.url.absoluteString == DigiaEndpoints.liveTestAck }
                .compactMap { $0.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
                .compactMap { ($0["reason"] as? [String: Any])?["code"] as? String }
            #expect(codes == ["invalid_config"])
        }

        // MARK: - Inline entries (I8)

        /// An inline reels campaign (`inSlot` or `canvas`) for the slot `home_slot`; the card holds the reels rail.
        private func inlineJson(_ style: String, count: Int = 3) -> [String: Any] {
            var json = reelsJson("inline", count: count)
            var template = json["templateConfig"] as! [String: Any]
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
            json["templateConfig"] = template
            return json
        }

        // Fails if an inline entry does not take its slot through the inline machinery (the slot controller, which is what
        // makes it the inline occupant with the slot key the surface rule routed) with its own content, or its open does
        // not follow the style: a `canvas` entry opens the player at the clamped reel of the snapshot, an `inSlot` entry is
        // its own player and never opens a full-screen one (`openPlayer`'s refusal, D16). The campaign model itself stays
        // out of the rule picker's slot grouping (`inlineSlotKey`).
        @Test("an inline entry occupies its slot; a canvas tap opens its reels, an inSlot entry never opens a player", arguments: ["inSlot", "canvas"])
        func inlineEntryOccupiesItsSlot(style: String) async throws {
            let sdk = try await makeSdk()
            liveTest(sdk, inlineJson(style, count: 3))
            let payload = try #require(sdk.inlineController.getCampaign("home_slot"))

            #expect((sdk.inlineController.getReelsSlotConfig("home_slot") != nil) == (style == "inSlot"))
            #expect((sdk.inlineController.getCanvasConfig("home_slot") != nil) == (style == "canvas"))
            #expect(sdk.reelsSurface.inlineReels(payload)?.count == 3)
            if style == "inSlot" {
                #expect(!sdk.openReelsFromEntry(payload, index: 99), "refused: the slot is the player")
                #expect(sdk.reelsSurface.player == nil)
            } else {
                #expect(sdk.openReelsFromEntry(payload, index: 99))
                #expect(sdk.reelsSurface.player?.startIndex == 2)
            }
            #expect(sdk.campaignStore.find(Self.key)?.inlineSlotKey == nil, "reels stay out of the picker's slot grouping")
        }

        // Fails if an inline reels entry never reports its slot shown to the CEP (the reels branch of
        // `reportSlotFirstRender`): a live test's acceptance watchdog then takes the slot off after 5 s.
        @Test("a rendered inline entry is shown to the CEP and survives the watchdog", arguments: ["inSlot", "canvas"])
        func renderedInlineEntrySurvivesTheWatchdog(style: String) async throws {
            let sdk = try await makeSdk()
            liveTest(sdk, inlineJson(style))
            let payload = try #require(sdk.inlineController.getCampaign("home_slot"))

            sdk.inlineReporter.reportSlotFirstRender(payload)
            #expect(sdk.liveTestCampaigns[payload.cepCampaignId] == nil, "the live test heard shown")
            try await Task.sleep(nanoseconds: 5_600_000_000)

            #expect(sdk.inlineController.getCampaign("home_slot") == payload, "not taken off by the watchdog")
        }

        // Fails if an inline reels entry gets the 5 s window of the other kinds instead of the inline 10 s one
        // (`isInlineKind`, P4i-r1-03): a slot that first renders at 6 s (its screen opened late) would already have been
        // taken off by the watchdog, and the test would never hear shown.
        @Test("a live-test inline entry that renders at 6 s is still there and shown", arguments: ["inSlot", "canvas"])
        func inlineEntryRenderedLateGetsTheInlineWindow(style: String) async throws {
            let sdk = try await makeSdk()
            liveTest(sdk, inlineJson(style))
            let payload = try #require(sdk.inlineController.getCampaign("home_slot"))
            try await Task.sleep(nanoseconds: 6_000_000_000)
            #expect(sdk.inlineController.getCampaign("home_slot") == payload, "not taken off at 5 s")

            sdk.inlineReporter.reportSlotFirstRender(payload)

            #expect(sdk.liveTestCampaigns[payload.cepCampaignId] == nil, "the live test heard shown")
        }

        // Fails if clearing the slot leaves the entry's snapshot or its open player behind (the `onInlineEnded` call in
        // the controller's removal hook): a live-test payload would still open the draft after its slot was cleared.
        @Test("clearing the slot ends the entry and its player", arguments: ["inSlot", "canvas"])
        func clearingTheSlotEndsTheEntry(style: String) async throws {
            let sdk = try await makeSdk()
            liveTest(sdk, inlineJson(style))
            let payload = try #require(sdk.inlineController.getCampaign("home_slot"))
            // As the real flow, once the slot reported shown: the draft leaves `liveTestCampaigns`, so only the snapshot is left.
            sdk.liveTestCampaigns.removeValue(forKey: payload.cepCampaignId)
            // An `inSlot` entry has no player to open: only its snapshot ends with the slot.
            #expect(sdk.openReelsFromEntry(payload, index: 0) == (style == "canvas"))

            sdk.inlineController.dismissCampaign("home_slot")

            #expect(sdk.reelsSurface.player == nil)
            #expect(sdk.reelsSurface.entryCampaign(payload) == nil)
        }

        // MARK: - The handover (I8, P11)

        /// A rail tile that holds the player of reel 0: the pool, the player, the preview's own hold and the engine's
        /// handover of it. Nothing loads (the item is a dummy file): only who holds the player is under test.
        private struct HeldPreview {
            let pool: VideoPlayerPool
            let key: String
            let player: DigiaVideoPlayer
            let handover: StoryHandover

            @MainActor
            init(index: Int = 0) throws {
                pool = VideoPlayerPool(maxPlayers: 4, makeItem: { AVPlayerItem(url: $0) })
                key = reelsPoolKey(namespace: ReelsEntryTests.key, index: index)
                let url = URL(fileURLWithPath: "/nonexistent/reel.mp4")
                player = pool.borrow(key: key, url: url, priority: .onScreen)
                handover = try #require(storyRailHandover(url: url, playing: true, key: key, pool: pool))
            }

            /// The preview unmounts: its own hold goes.
            @MainActor func unmount() { pool.giveBack(key: key, player: player, priority: .onScreen) }

            /// Who still holds the player.
            @MainActor var held: Bool { pool.heldPlayer(for: key) === player }
        }

        private func inlineSdk() async throws -> (SDKInstance, CEPTriggerPayload) {
            let sdk = try await makeSdk(published: [inlineJson("canvas")])
            _ = deliver(sdk)
            return (sdk, try #require(sdk.inlineController.getCampaign("home_slot")))
        }

        // Fails if the handover is let go before the player's page has joined it (`handoverJoined`'s release is the only
        // one): once the preview has unmounted, the player would be freed and parked between the preview and the page, and
        // paused and re-attached. After the join the preview's hold is the page's to keep, so nothing holds it here.
        @Test("a handed-over player stays held through the preview's unmount until the page has joined it")
        func handoverHeldUntilJoined() async throws {
            let (sdk, payload) = try await inlineSdk()
            let preview = try HeldPreview()
            #expect(sdk.openReelsFromEntry(payload, index: 0, handedOver: ReelsHandedOver(index: 0, handover: preview.handover)))
            let showing = try #require(sdk.reelsSurface.player)
            #expect(showing.handedOverIndex == 0)
            #expect(sdk.reelsSurface.handoverPending)

            preview.unmount()
            #expect(preview.held, "the handover keeps the player alive with no preview")
            sdk.reelsSurface.handoverJoined(token: showing.token)

            #expect(!preview.held, "joined: the hold is let go")
            #expect(sdk.reelsSurface.handoverPending, "the entry keeps its look while the player fades in over it")
            try await Task.sleep(nanoseconds: 800_000_000)
            #expect(!sdk.reelsSurface.handoverPending)
        }

        // Fails if a handover of another reel than the one the open starts at is kept (the `index == index` rule in
        // `openPlayer`): the page starting at reel 2 would wait on a player it never joins.
        @Test("a handover for another reel than the start is given back at once")
        func handoverOfAnotherReelIsGivenBack() async throws {
            let (sdk, payload) = try await inlineSdk()
            let preview = try HeldPreview(index: 0)
            #expect(sdk.openReelsFromEntry(payload, index: 2, handedOver: ReelsHandedOver(index: 0, handover: preview.handover)))

            preview.unmount()

            #expect(sdk.reelsSurface.player?.handedOverIndex == nil)
            #expect(!sdk.reelsSurface.handoverPending)
            #expect(!preview.held)
        }

        // Fails if an open that does not happen keeps the handover it was given: a tap while a player is open (or under a
        // blocking surface) would hold the preview's player for ever.
        @Test("a refused open gives the handover back")
        func refusedOpenGivesTheHandoverBack() async throws {
            let (sdk, payload) = try await inlineSdk()
            #expect(sdk.openReelsFromEntry(payload, index: 1))
            let preview = try HeldPreview()

            #expect(sdk.openReelsFromEntry(payload, index: 0, handedOver: ReelsHandedOver(index: 0, handover: preview.handover)) == false)
            preview.unmount()

            #expect(!preview.held, "refused by the open player")
        }

        @Test("an open under another entry's blocking player gives the handover back")
        func blockedOpenGivesTheHandoverBack() async throws {
            let sdk = try await makeSdk(published: [reelsJson("direct", count: 2, key: "other_k"), inlineJson("canvas")])
            _ = deliver(sdk, "other_k", "cep-direct")
            _ = deliver(sdk)
            let payload = try #require(sdk.inlineController.getCampaign("home_slot"))
            let preview = try HeldPreview()

            #expect(sdk.openReelsFromEntry(payload, index: 0, handedOver: ReelsHandedOver(index: 0, handover: preview.handover)) == false)
            preview.unmount()

            #expect(!preview.held, "refused under the blocking surface")
        }

        // Fails if the open's end does not give its handover back (`player`'s `didSet`): a player closed, superseded or
        // ended with its slot before the page joined would leave the preview's player held for good.
        @Test("a player that ends before its page joined gives the handover back")
        func endedBeforeJoinGivesTheHandoverBack() async throws {
            let (sdk, payload) = try await inlineSdk()
            let preview = try HeldPreview()
            #expect(sdk.openReelsFromEntry(payload, index: 0, handedOver: ReelsHandedOver(index: 0, handover: preview.handover)))
            preview.unmount()
            #expect(preview.held)

            sdk.inlineController.dismissCampaign("home_slot")

            #expect(sdk.reelsSurface.player == nil)
            #expect(!sdk.reelsSurface.handoverPending)
            #expect(!preview.held)
        }

        // Fails if a handover whose page never joins is kept (the give-up timer in `open`): a page that never mounted would
        // hold the preview's player for as long as the player is open.
        @Test("a handover that is never joined is given up after the timeout")
        func neverJoinedHandoverIsGivenUp() async throws {
            let (sdk, payload) = try await inlineSdk()
            let saved = ReelsSurface.handoverJoinTimeoutNanoseconds
            ReelsSurface.handoverJoinTimeoutNanoseconds = 50_000_000
            defer { ReelsSurface.handoverJoinTimeoutNanoseconds = saved }
            let preview = try HeldPreview()
            #expect(sdk.openReelsFromEntry(payload, index: 0, handedOver: ReelsHandedOver(index: 0, handover: preview.handover)))
            preview.unmount()
            #expect(preview.held)

            try await Task.sleep(nanoseconds: 1_000_000_000)

            #expect(!sdk.reelsSurface.handoverPending)
            #expect(!preview.held)
            #expect(sdk.reelsSurface.player != nil, "the player itself stays open")
        }
    }
}
