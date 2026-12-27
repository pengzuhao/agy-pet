import XCTest
import AppKit
@testable import AgyPetApp

final class SpaceOverlayVisibilityTests: XCTestCase {

    // MARK: - 1. Pure Space Visibility Policy

    func testShouldReassertOverlayOnActiveSpaceChangeGating() {
        XCTAssertTrue(
            SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                isVisible: true,
                isSuppressed: false
            )
        )
        XCTAssertFalse(
            SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                isVisible: false,
                isSuppressed: false
            )
        )
        XCTAssertFalse(
            SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                isVisible: true,
                isSuppressed: true
            )
        )
        XCTAssertFalse(
            SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                isVisible: false,
                isSuppressed: true
            )
        )
    }

    func testReassertDelaysIncludeImmediateAndSingleSettlePass() {
        let delays = SpaceOverlayVisibilityPolicy.reassertDelaysSec
        XCTAssertEqual(delays.count, 2)
        XCTAssertEqual(delays[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(delays[1], SpaceOverlayVisibilityPolicy.settleDelaySec, accuracy: 0.0001)
        XCTAssertGreaterThan(delays[1], 0.05)
        XCTAssertLessThan(delays[1], 0.5)
    }

    func testEnsureAllSpacesCollectionBehaviorRestoresMissingFlagsAndPreservesExtras() {
        let stripped: NSWindow.CollectionBehavior = [.transient]
        let merged = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(stripped)
        XCTAssertTrue(merged.contains(.canJoinAllSpaces))
        XCTAssertTrue(merged.contains(.fullScreenAuxiliary))
        XCTAssertTrue(merged.contains(.stationary))
        XCTAssertTrue(merged.contains(.ignoresCycle))
        XCTAssertTrue(merged.contains(.transient))
    }

    // MARK: - 2. SpaceReassertScheduler Cancellation & Settle Behavior

    @MainActor
    private final class MutableBox<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @MainActor
    private func waitUntil(timeoutSec: TimeInterval = 1.0, condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    func testSchedulerRunsImmediateAndSingleSettleWhenVisibleAndUnsuppressed() async {
        let scheduler = SpaceReassertScheduler()
        let runs = MutableBox(0)

        scheduler.trigger(
            shouldReassert: { true },
            perform: { runs.value += 1 },
            scheduleSettlePass: true,
            settleDelaySec: 0.03
        )

        XCTAssertEqual(runs.value, 1)
        XCTAssertEqual(scheduler.executedCount, 1)
        XCTAssertTrue(scheduler.hasPendingSettle)

        await waitUntil { !scheduler.hasPendingSettle && runs.value == 2 }

        XCTAssertEqual(runs.value, 2)
        XCTAssertEqual(scheduler.executedCount, 2)
        XCTAssertFalse(scheduler.hasPendingSettle)
    }

    @MainActor
    func testSchedulerSkipsWhenHiddenOrSuppressed() async {
        let scheduler = SpaceReassertScheduler()
        var runs = 0

        scheduler.trigger(
            shouldReassert: {
                SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                    isVisible: false,
                    isSuppressed: false
                )
            },
            perform: { runs += 1 },
            scheduleSettlePass: true,
            settleDelaySec: 0.02
        )
        XCTAssertEqual(runs, 0)
        XCTAssertFalse(scheduler.hasPendingSettle)

        scheduler.trigger(
            shouldReassert: {
                SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                    isVisible: true,
                    isSuppressed: true
                )
            },
            perform: { runs += 1 },
            scheduleSettlePass: true,
            settleDelaySec: 0.02
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(runs, 0)
        XCTAssertFalse(scheduler.hasPendingSettle)
    }

    @MainActor
    func testSchedulerCancelPreventsPendingSettlePass() async {
        let scheduler = SpaceReassertScheduler()
        var runs = 0

        scheduler.trigger(
            shouldReassert: { true },
            perform: { runs += 1 },
            scheduleSettlePass: true,
            settleDelaySec: 0.04
        )
        XCTAssertEqual(runs, 1)
        XCTAssertTrue(scheduler.hasPendingSettle)

        scheduler.cancel()
        XCTAssertFalse(scheduler.hasPendingSettle)

        try? await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(scheduler.executedCount, 1)
    }

    @MainActor
    func testSchedulerStateFlipBeforeSettleIsNoOp() async {
        let scheduler = SpaceReassertScheduler()
        let visible = MutableBox(true)
        let runs = MutableBox(0)

        scheduler.trigger(
            shouldReassert: { visible.value },
            perform: { runs.value += 1 },
            scheduleSettlePass: true,
            settleDelaySec: 0.03
        )
        XCTAssertEqual(runs.value, 1)

        visible.value = false
        await waitUntil { !scheduler.hasPendingSettle }
        XCTAssertEqual(runs.value, 1)
        XCTAssertFalse(scheduler.hasPendingSettle)
    }

    @MainActor
    func testSchedulerRapidRetriggerReplacesPreviousSettlePass() async {
        let scheduler = SpaceReassertScheduler()
        let runs = MutableBox(0)

        scheduler.trigger(
            shouldReassert: { true },
            perform: { runs.value += 1 },
            scheduleSettlePass: true,
            settleDelaySec: 0.05
        )
        scheduler.trigger(
            shouldReassert: { true },
            perform: { runs.value += 1 },
            scheduleSettlePass: true,
            settleDelaySec: 0.05
        )
        XCTAssertEqual(runs.value, 2)

        await waitUntil { !scheduler.hasPendingSettle }
        XCTAssertEqual(runs.value, 3)
        XCTAssertFalse(scheduler.hasPendingSettle)
    }

    // MARK: - 3. BubblePanelController Cross-Space Reassertion & Animation Race

    @MainActor
    func testBubblePanelReassertsVoiceChatStageWhenVisibleAndUnsuppressed() async {
        let bubble = BubblePanelController()
        bubble.updateAnchor(petFrame: NSRect(x: 400, y: 120, width: 220, height: 220), bubbleOffsetY: -10)
        bubble.showVoiceChatStage(.listening(transcript: "测试跨桌面"))
        bubble.panel.collectionBehavior = []
        bubble.panel.alphaValue = 0.25

        bubble.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.03)

        XCTAssertTrue(bubble.isVisible)
        XCTAssertTrue(bubble.hasPendingSpaceReassert)
        XCTAssertTrue(bubble.panel.collectionBehavior.isSuperset(of: SpaceOverlayVisibilityPolicy.requiredCollectionBehavior))
        XCTAssertEqual(bubble.panel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 1)

        await waitUntil { !bubble.hasPendingSpaceReassert && bubble.spaceReassertScheduler.executedCount == 2 }
        XCTAssertFalse(bubble.hasPendingSpaceReassert)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 2)
        XCTAssertEqual(bubble.panel.alphaValue, 1.0, accuracy: 0.001)

        bubble.hidePanel()
    }

    @MainActor
    func testBubblePanelSkipsWhenHiddenOrSuppressedAndCancelsPendingSettle() async {
        let bubble = BubblePanelController()
        bubble.updateAnchor(petFrame: NSRect(x: 400, y: 120, width: 220, height: 220), bubbleOffsetY: -10)

        // Hidden -> skip
        bubble.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.03)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 0)
        XCTAssertFalse(bubble.hasPendingSpaceReassert)

        // Visible + suppressed -> skip
        bubble.showVoiceChatStage(.listening(transcript: ""))
        bubble.setSuppressed(true)
        bubble.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.03)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 0)
        XCTAssertFalse(bubble.hasPendingSpaceReassert)

        // Unsuppress -> reassert schedules settle, then hidePanel() cancels settle
        bubble.setSuppressed(false)
        bubble.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.04)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 1)
        XCTAssertTrue(bubble.hasPendingSpaceReassert)

        bubble.hidePanel()
        XCTAssertFalse(bubble.hasPendingSpaceReassert)
        XCTAssertFalse(bubble.isVisible)

        try? await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 1)

        // Show again -> reassert schedules settle, then setSuppressed(true) cancels settle
        bubble.showVoiceChatStage(.listening(transcript: ""))
        bubble.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.04)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 2)
        XCTAssertTrue(bubble.hasPendingSpaceReassert)

        bubble.setSuppressed(true)
        XCTAssertFalse(bubble.hasPendingSpaceReassert)

        try? await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(bubble.spaceReassertScheduler.executedCount, 2)

        bubble.hidePanel()
    }

    @MainActor
    func testBubblePanelPresentShortlyAfterHideDoesNotLeaveAlphaZero() async {
        let bubble = BubblePanelController()
        bubble.updateAnchor(petFrame: NSRect(x: 400, y: 120, width: 220, height: 220), bubbleOffsetY: -10)
        bubble.showVoiceChatStage(.listening(transcript: "第一轮"))
        bubble.panel.alphaValue = 1.0

        bubble.hidePanel()
        XCTAssertFalse(bubble.isVisible)

        // Re-present well within the 0.16s fade-out window
        try? await Task.sleep(nanoseconds: 25_000_000)
        bubble.showVoiceChatStage(.listening(transcript: "第二轮"))
        XCTAssertTrue(bubble.isVisible)

        // Wait past both hide (0.16s) and present (0.18s) animation durations
        try? await Task.sleep(nanoseconds: 260_000_000)
        XCTAssertTrue(bubble.isVisible)
        XCTAssertEqual(bubble.panel.alphaValue, 1.0, accuracy: 0.01)

        bubble.hidePanel()
    }

    // MARK: - 4. PetPanelController & NativeMetalPetView Chat Halo Restoration

    @MainActor
    func testPetPanelReassertsVisibilityEmitsFrameAndCancelsOnHide() async {
        let pet = PetPanelController()
        defer { pet.stopMouseTracking() }

        var frameCallbacks = 0
        pet.onFrameChanged = { _ in frameCallbacks += 1 }
        pet.panel.collectionBehavior = []
        pet.setChatModeState(.listening)

        pet.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.04)
        XCTAssertTrue(pet.hasPendingSpaceReassert)
        XCTAssertEqual(pet.spaceReassertScheduler.executedCount, 1)
        XCTAssertEqual(frameCallbacks, 1)
        XCTAssertTrue(pet.panel.collectionBehavior.isSuperset(of: SpaceOverlayVisibilityPolicy.requiredCollectionBehavior))
        XCTAssertTrue(pet.metalView.hasActiveChatHaloAnimation)

        // Hiding pet before settle fires cancels the pending settle pass
        pet.setManuallyHidden(true)
        XCTAssertFalse(pet.isVisible)
        XCTAssertFalse(pet.hasPendingSpaceReassert)

        try? await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(pet.spaceReassertScheduler.executedCount, 1)
        XCTAssertEqual(frameCallbacks, 1)

        // Space change while hidden skips completely
        pet.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.03)
        XCTAssertEqual(pet.spaceReassertScheduler.executedCount, 1)
        XCTAssertFalse(pet.hasPendingSpaceReassert)
    }

    @MainActor
    func testNativeMetalPetViewRestoresChatHaloAfterRenderPauseResume() {
        let view = NativeMetalPetView(frame: NSRect(x: 0, y: 0, width: 220, height: 220))
        defer { view.shutdown() }

        view.setFxLevel("minimal")
        view.setChatMode(.listening)
        XCTAssertTrue(view.hasActiveChatHaloAnimation)

        view.setRenderPaused(true)
        view.setRenderPaused(false)
        XCTAssertTrue(view.hasActiveChatHaloAnimation)

        view.refreshChatHaloIfNeeded()
        XCTAssertTrue(view.hasActiveChatHaloAnimation)

        view.setChatMode(.off)
        view.refreshChatHaloIfNeeded()
        XCTAssertFalse(view.hasActiveChatHaloAnimation)
    }

    // MARK: - 5. Detail Card & Transcript Drawer Cross-Space Reassertion

    @MainActor
    func testDetailCardAndTranscriptDrawerSpaceReassertGatingAndCancel() async {
        let detail = VoiceDetailCardPanelController()
        let sampleCard = VoiceDetailCard(
            id: "card-space-1",
            level: "L3",
            title: "跨工作区测试卡片",
            voiceSummary: "摘要",
            markdownBody: "内容"
        )

        // Hidden -> skip
        detail.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.03)
        XCTAssertEqual(detail.spaceReassertScheduler.executedCount, 0)

        // Visible + unsuppressed -> reassert + settle
        detail.show(card: sampleCard)
        detail.panel.collectionBehavior = []
        detail.panel.alphaValue = 0.2
        detail.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.04)
        XCTAssertEqual(detail.spaceReassertScheduler.executedCount, 1)
        XCTAssertTrue(detail.hasPendingSpaceReassert)
        XCTAssertTrue(detail.panel.collectionBehavior.isSuperset(of: SpaceOverlayVisibilityPolicy.requiredCollectionBehavior))
        XCTAssertEqual(detail.panel.alphaValue, 1.0, accuracy: 0.001)

        // Suppress cancels settle
        detail.setSuppressed(true)
        XCTAssertFalse(detail.hasPendingSpaceReassert)
        try? await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(detail.spaceReassertScheduler.executedCount, 1)
        detail.hide()

        let drawer = VoiceTranscriptDrawerPanelController()
        drawer.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.03)
        XCTAssertEqual(drawer.spaceReassertScheduler.executedCount, 0)

        drawer.show()
        drawer.panel.collectionBehavior = []
        drawer.panel.alphaValue = 0.2
        drawer.reassertVisibilityForActiveSpace(scheduleSettlePass: true, settleDelaySec: 0.04)
        XCTAssertEqual(drawer.spaceReassertScheduler.executedCount, 1)
        XCTAssertTrue(drawer.hasPendingSpaceReassert)
        XCTAssertTrue(drawer.panel.collectionBehavior.isSuperset(of: SpaceOverlayVisibilityPolicy.requiredCollectionBehavior))
        XCTAssertEqual(drawer.panel.alphaValue, 1.0, accuracy: 0.001)

        drawer.hide()
        XCTAssertFalse(drawer.hasPendingSpaceReassert)
        try? await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(drawer.spaceReassertScheduler.executedCount, 1)
    }
}
