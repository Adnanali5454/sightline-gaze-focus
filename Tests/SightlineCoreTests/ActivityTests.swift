import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

// This Mac as probed: built-in 1800×1169 (main) with the ED320QR 1920×1080 to its left, bottom-aligned.
// Universal Control links the built-in's top edge to the other Mac.
private let builtinKey = DisplayKey("37D8832A-2D66-02CA-B9F7-8F30A301B230")
private let externalKey = DisplayKey("8F9DB6D1-CAD1-4897-A536-E8B1B5BF570C")
private let thisMac = DisplayLayout(displays: [
    DisplayDescriptor(key: builtinKey, displayID: 1, name: "Built-in Retina Display",
                      frame: CGRect(x: 0, y: 0, width: 1800, height: 1169), scale: 2, isBuiltin: true, isMain: true),
    DisplayDescriptor(key: externalKey, displayID: 2, name: "External Display", frame: CGRect(x: -1920, y: 89, width: 1920, height: 1080)),
], separateSpaces: true)

private func facing(_ display: DisplayKey, at t: Timestamp) -> GazeSample {
    GazeSample(t: t, faceFound: true, facing: .display(display), zoneConfidence: 0.95)
}

@Suite("Activity recorder")
struct ActivityRecorderTests {
    @Test func userPointerEventsRecordTimeAndLocation() {
        var r = ActivityRecorder()
        let click = r.record(.moved, eventTime: 100, receivedAt: 100.01, location: CGPoint(x: 10, y: 20), synthetic: false)
        #expect(click == nil)
        #expect(r.lastUserMouseActivity == 100)
        #expect(r.lastPointerLocation == CGPoint(x: 10, y: 20))
        #expect(r.lastPointerLocationTime == 100)
        #expect(r.lastUserClick == nil)
        #expect(r.userEventCount == 1)
    }

    @Test func sightlineGeneratedEventsAreIgnored() {
        var r = ActivityRecorder()
        let click = r.record(.buttonDown(0), eventTime: 100, receivedAt: 100, location: CGPoint(x: 5, y: 5), synthetic: true)
        #expect(click == nil)
        #expect(r.lastUserMouseActivity == nil)
        #expect(r.lastUserClick == nil)
        #expect(r.lastPointerLocation == nil)
        #expect(r.syntheticEventCount == 1)
        #expect(r.userEventCount == 0)
    }

    @Test func buttonPressesAreReportedAsClicksButReleasesAreNot() {
        var r = ActivityRecorder()
        let click = r.record(.buttonDown(1), eventTime: 200, receivedAt: 200.02, location: CGPoint(x: -500, y: 600), synthetic: false)
        #expect(click == ClickEvent(t: 200, location: CGPoint(x: -500, y: 600), button: 1))
        #expect(r.lastUserClick == 200)
        #expect(r.lastClick == click)
        let release = r.record(.buttonUp(1), eventTime: 200.1, receivedAt: 200.1, location: CGPoint(x: -500, y: 600), synthetic: false)
        #expect(release == nil)
        #expect(r.lastUserMouseActivity == 200.1)
        #expect(r.lastUserClick == 200)
    }

    @Test func clickWithoutALocationStillCountsAsAClick() {
        var r = ActivityRecorder()
        let unlocated = r.record(.buttonDown(0), eventTime: 50, receivedAt: 50, location: nil, synthetic: false)
        #expect(unlocated == nil)
        #expect(r.lastUserClick == 50)
        #expect(r.lastClick == nil)
        let invalid = r.record(.buttonDown(0), eventTime: 51, receivedAt: 51, location: CGPoint(x: CGFloat.nan, y: 1), synthetic: false)
        #expect(invalid == nil)
        #expect(r.lastUserClick == 51)
        #expect(r.lastPointerLocation == nil)
    }

    @Test func implausibleEventTimesFallBackToTheReceiveTime() {
        #expect(ActivityRecorder.trustedTime(299.5, receivedAt: 300) == 299.5)
        #expect(ActivityRecorder.trustedTime(0, receivedAt: 300) == 300)
        #expect(ActivityRecorder.trustedTime(.nan, receivedAt: 300) == 300)
        #expect(ActivityRecorder.trustedTime(290, receivedAt: 300) == 300)  // older than the 5 s skew
        #expect(ActivityRecorder.trustedTime(310, receivedAt: 300) == 300)  // from the future
    }

    @Test func olderEventsNeverMoveTimesOrThePointerBackwards() {
        var r = ActivityRecorder()
        r.record(.scroll, eventTime: 100, receivedAt: 100, location: CGPoint(x: 1, y: 1), synthetic: false)
        r.record(.moved, eventTime: 99, receivedAt: 100, location: CGPoint(x: 2, y: 2), synthetic: false)
        #expect(r.lastUserMouseActivity == 100)
        #expect(r.lastPointerLocation == CGPoint(x: 1, y: 1))
    }

    @Test func gesturesAreActivityButDoNotMoveThePointer() {
        var r = ActivityRecorder()
        r.record(.moved, eventTime: 10, receivedAt: 10, location: CGPoint(x: 1, y: 1), synthetic: false)
        r.record(.gesture, eventTime: 11, receivedAt: 11, location: CGPoint(x: 999, y: 999), synthetic: false)
        #expect(r.lastUserMouseActivity == 11)
        #expect(r.lastPointerLocation == CGPoint(x: 1, y: 1))
    }

    @Test func snapshotMergesKeyboardHeldButtonAndRemoteRouting() {
        var r = ActivityRecorder()
        r.record(.moved, eventTime: 10, receivedAt: 10, location: CGPoint(x: 1, y: 1), synthetic: false)
        r.record(.buttonDown(0), eventTime: 12, receivedAt: 12, location: CGPoint(x: 1, y: 1), synthetic: false)
        let remote = RemoteInputState(keyboardRemote: true, pointerRemote: false, changedAt: 5)
        #expect(r.snapshot(lastKeyActivity: 11, remote: remote)
            == ActivitySnapshot(lastKeyActivity: 11, lastUserMouseActivity: 12, lastUserClick: 12, remoteInput: remote))
        #expect(r.snapshot(lastKeyActivity: nil, buttonHeldAt: 20, remote: .local).lastUserMouseActivity == 20)
        #expect(ActivityRecorder().snapshot(lastKeyActivity: nil, remote: .local) == ActivitySnapshot())
    }

    @Test func aHeldButtonKeepsMousePriorityAfterEventsStop() {
        var r = ActivityRecorder()
        r.record(.buttonDown(0), eventTime: 1000, receivedAt: 1000, location: CGPoint(x: 400, y: 300), synthetic: false)
        var engine = FocusDecisionEngine()
        // Mid-drag pause: no events for 3 s, but the button is still down.
        let snapshot = r.snapshot(lastKeyActivity: nil, buttonHeldAt: 1003, remote: .local)
        let decision = engine.step(EngineInput(now: 1003, gaze: facing(externalKey, at: 1003), activity: snapshot,
                                               focus: FocusSnapshot(focusedDisplay: builtinKey)))
        #expect(decision.reason.label == "mouseActive")
        #expect(decision.command == nil)
    }
}

@Suite("Idle time")
struct IdleTimeTests {
    @Test func secondsSinceTheLastEventBecomeTimestamps() {
        #expect(IdleTime.lastEventTime(secondsSince: 2.5, now: 1000) == 997.5)
        #expect(IdleTime.lastEventTime(secondsSince: -0.01, now: 1000) == 1000)
        // CoreGraphics reports about the whole uptime when nothing happened since boot.
        #expect(IdleTime.lastEventTime(secondsSince: 999.9, now: 1000) == nil)
        #expect(IdleTime.lastEventTime(secondsSince: .infinity, now: 1000) == nil)
        #expect(IdleTime.lastEventTime(secondsSince: .nan, now: 1000) == nil)
    }

    @Test func mostRecentIgnoresMissingTimes() {
        #expect(IdleTime.mostRecent(nil, 3, 7, nil) == 7)
        #expect(IdleTime.mostRecent(nil, nil) == nil)
    }
}

@Suite("Universal Control routing")
struct RemoteInputTrackerTests {
    @Test func startsUnvalidatedAndLocal() {
        let t = RemoteInputTracker()
        #expect(t.signal == .unvalidated)
        #expect(t.state == .local)
        #expect(!t.awaitsKeyboardContradiction && !t.awaitsPointerContradiction)
    }

    @Test func aNonZeroStateValidatesTheSignalAndDecodesBits() throws {
        var t = RemoteInputTracker()
        let initial = t.observe(bits: 0, at: 10, published: false)
        #expect(initial == nil)
        #expect(t.signal == .unvalidated)
        #expect(t.state.changedAt == nil)
        let crossed = t.observe(bits: 2, at: 11, published: true)
        let left = try #require(crossed)
        #expect(left == RemoteInputTransition(from: 0, to: 2, at: 11))
        #expect(left.pointerLeft && !left.keyboardLeft)
        #expect(t.signal == .validated)
        #expect(t.state == RemoteInputState(keyboardRemote: false, pointerRemote: true, changedAt: 11))
        let clickedThere = t.observe(bits: 3, at: 12, published: true)
        let clicked = try #require(clickedThere)
        #expect(clicked.keyboardLeft && !clicked.pointerLeft)
        #expect(t.state == RemoteInputState(keyboardRemote: true, pointerRemote: true, changedAt: 12))
        let cameBack = t.observe(bits: 1, at: 13, published: true)
        let back = try #require(cameBack)
        #expect(back.pointerReturned && !back.keyboardReturned)
        t.observe(bits: 0, at: 14, published: true)
        #expect(t.state == RemoteInputState(changedAt: 14))
        #expect(t.signal == .validated)  // stays validated once proven
    }

    @Test func readBackOfTheSameStateIsNotATransition() {
        var t = RemoteInputTracker()
        t.observe(bits: 3, at: 1, published: true)
        let readBack = t.observe(bits: 3, at: 2, published: false)
        #expect(readBack == nil)
        #expect(t.state.changedAt == 1)
    }

    @Test func anEdgeGrazeBetweenFramesLeavesTheReturnTime() {
        var t = RemoteInputTracker(signal: .validated)
        t.observe(bits: 2, at: 1000.00, published: true)
        t.observe(bits: 0, at: 1000.15, published: true)
        #expect(t.state == RemoteInputState(changedAt: 1000.15))
        // The engine only sees "local, changed just now" and waits out its grace period.
        var engine = FocusDecisionEngine()
        let decision = engine.step(EngineInput(now: 1000.5, gaze: facing(externalKey, at: 1000.5),
                                               activity: ActivitySnapshot(remoteInput: t.state),
                                               focus: FocusSnapshot(focusedDisplay: builtinKey)))
        #expect(decision.reason == .inputOnOtherComputer)
    }

    @Test func aLocalKeyPressProvesTheKeyboardBitStale() {
        var t = RemoteInputTracker(signal: .validated)
        t.observe(bits: 1, at: 100, published: true)
        #expect(t.awaitsKeyboardContradiction)
        // Typing already in flight when the routing changed is not a contradiction.
        let inFlight = t.noteLocalInput(keyboard: 100.2, pointer: nil, at: 100.3)
        #expect(!inFlight)
        #expect(t.state.keyboardRemote)
        // A key press well after the bit was set cannot happen while another Mac has the keyboard.
        let contradicted = t.noteLocalInput(keyboard: 101, pointer: nil, at: 101.05)
        #expect(contradicted)
        #expect(t.state == RemoteInputState(changedAt: 101.05))
        #expect(t.keyboardStaleSince == 101.05)
        #expect(!t.awaitsKeyboardContradiction)
        #expect(t.rawBits == 1)
    }

    @Test func eachBitIsOnlyContradictedByItsOwnInput() {
        var t = RemoteInputTracker(signal: .validated)
        t.observe(bits: 1, at: 100, published: true)
        // Keyboard on the other Mac, pointer here: local pointer input is normal.
        let pointerHere = t.noteLocalInput(keyboard: nil, pointer: 105, at: 105)
        #expect(!pointerHere)
        #expect(t.state.keyboardRemote)
        t.observe(bits: 3, at: 110, published: true)
        let pointerContradicted = t.noteLocalInput(keyboard: nil, pointer: 112, at: 112)
        #expect(pointerContradicted)
        #expect(t.state == RemoteInputState(keyboardRemote: true, pointerRemote: false, changedAt: 112))
    }

    @Test func aFreshPublishReArmsAStaleBitButAReadBackDoesNot() {
        var t = RemoteInputTracker(signal: .validated)
        t.observe(bits: 1, at: 100, published: true)
        t.noteLocalInput(keyboard: 101, pointer: nil, at: 101)
        #expect(!t.state.keyboardRemote)
        t.observe(bits: 1, at: 102, published: false)
        #expect(!t.state.keyboardRemote)
        // Universal Control asserting the state again counts, until newer local input contradicts it again.
        t.observe(bits: 1, at: 103, published: true)
        #expect(t.state == RemoteInputState(keyboardRemote: true, changedAt: 103))
        let oldKeyPress = t.noteLocalInput(keyboard: 101, pointer: nil, at: 103.5)
        #expect(!oldKeyPress)
        #expect(t.state.keyboardRemote)
        let newKeyPress = t.noteLocalInput(keyboard: 104, pointer: nil, at: 104)
        #expect(newKeyPress)
        #expect(!t.state.keyboardRemote)
    }

    @Test func aChangedBitIsTrustedAfresh() {
        var t = RemoteInputTracker(signal: .validated)
        t.observe(bits: 1, at: 100, published: true)
        t.noteLocalInput(keyboard: 101, pointer: nil, at: 101)
        t.observe(bits: 0, at: 102, published: false)
        #expect(t.keyboardStaleSince == nil)
        t.observe(bits: 1, at: 103, published: false)
        #expect(t.state.keyboardRemote)
        #expect(t.keyboardSetAt == 103)
    }

    @Test func anUnvalidatedSignalFailsClosedOnTheActivityAssertion() {
        var t = RemoteInputTracker()
        t.observe(bits: 0, at: 1, published: false)
        t.noteActivityAssertion(true, at: 2)
        #expect(t.state == RemoteInputState(keyboardRemote: true, pointerRemote: true, changedAt: 2))
        t.noteActivityAssertion(false, at: 30)
        #expect(t.state == RemoteInputState(changedAt: 30))
        t.noteActivityAssertion(nil, at: 31)
        #expect(!t.state.isRemote)
        #expect(t.state.changedAt == 30)
    }

    @Test func aValidatedSignalIgnoresTheLingeringAssertion() {
        var t = RemoteInputTracker()
        t.observe(bits: 2, at: 1, published: true)
        t.observe(bits: 0, at: 2, published: true)
        t.noteActivityAssertion(true, at: 3)  // held for 10–15 s after input returns
        #expect(!t.state.isRemote)
        #expect(t.state.changedAt == 2)
    }

    @Test func anUnavailableSignalStillFailsClosed() {
        var t = RemoteInputTracker()
        t.markUnavailable(at: 1)
        #expect(t.signal == .unavailable)
        #expect(!t.state.isRemote)
        t.noteActivityAssertion(true, at: 2)
        #expect(t.state.keyboardRemote && t.state.pointerRemote)
        // A later successful read makes it usable again.
        t.observe(bits: 0, at: 3, published: false)
        #expect(t.signal == .unvalidated)
    }
}

@Suite("Universal Control linked edges")
struct LinkedEdgeLearnerTests {
    @Test func exitPointsSnapToTheBuiltInTopEdge() throws {
        let snap = try #require(LinkedEdgeLearner.snapToEdge(CGPoint(x: 1396, y: 0), layout: thisMac))
        #expect(snap.display == builtinKey && snap.side == .top)
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 1396, y: 2.5), layout: thisMac)?.side == .top)
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 1396, y: 3.5), layout: thisMac) == nil)
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 900, y: 600), layout: thisMac) == nil)
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 900, y: 0), layout: .empty) == nil)
    }

    @Test func sidesSharedWithAnotherLocalDisplayAreNeverLinked() throws {
        // The built-in's left side meets the external display from y = 89 down: the pointer would enter the external display there.
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 0, y: 500), layout: thisMac) == nil)
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: -0.5, y: 500), layout: thisMac) == nil)
        // Above the external display the built-in's left side is free.
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 0, y: 40), layout: thisMac)?.side == .left)
        let externalTop = try #require(LinkedEdgeLearner.snapToEdge(CGPoint(x: -1000, y: 89), layout: thisMac))
        #expect(externalTop.display == externalKey && externalTop.side == .top)
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: -1920, y: 600), layout: thisMac)?.side == .left)
    }

    @Test func cornersAreAmbiguous() {
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 1799.8, y: 0), layout: thisMac) == nil)
        #expect(LinkedEdgeLearner.snapToEdge(CGPoint(x: 1797, y: 0), layout: thisMac)?.side == .top)
    }

    @Test func oneExitLinksAnEdgeAndExitsElsewhereDecayIt() {
        var learner = LinkedEdgeLearner()
        let edge = learner.recordPointerExit(at: CGPoint(x: 1396, y: 0), layout: thisMac)
        #expect(edge == LinkedEdge(display: builtinKey, side: .top, count: 1, weight: 1))
        #expect(learner.isLinked(display: builtinKey, side: .top))
        #expect(learner.linkedEdges.count == 1)
        // The user moves the Universal Control link to the external display's left side.
        for i in 0..<6 {
            learner.recordPointerExit(at: CGPoint(x: -1920, y: 300 + Double(i)), layout: thisMac)
        }
        #expect(learner.isLinked(display: builtinKey, side: .top))  // 0.9^6 ≈ 0.53
        learner.recordPointerExit(at: CGPoint(x: -1920, y: 400), layout: thisMac)
        #expect(!learner.isLinked(display: builtinKey, side: .top))  // 0.9^7 ≈ 0.48
        #expect(learner.linkedEdges.map { $0.side } == [.left])
        #expect(learner.edges.first?.count == 7)
        #expect(learner.edges.count == 2)  // weakened, not yet forgotten
    }

    @Test func edgesAreForgottenAfterManyExitsElsewhere() {
        var learner = LinkedEdgeLearner()
        learner.recordPointerExit(at: CGPoint(x: 1396, y: 0), layout: thisMac)
        for _ in 0..<28 { learner.recordPointerExit(at: CGPoint(x: -1920, y: 500), layout: thisMac) }
        #expect(learner.edges.count == 2)  // 0.9^28 ≈ 0.052
        learner.recordPointerExit(at: CGPoint(x: -1920, y: 500), layout: thisMac)
        #expect(learner.edges.count == 1)  // 0.9^29 ≈ 0.047
    }

    @Test func evidenceIsCapped() {
        var learner = LinkedEdgeLearner()
        for _ in 0..<50 { learner.recordPointerExit(at: CGPoint(x: 900, y: 0), layout: thisMac) }
        #expect(learner.edges.first?.weight == LinkedEdgeLearner.maximumWeight)
        #expect(learner.edges.first?.count == 50)
    }

    @Test func pointsAwayFromAnyFreeEdgeAreNotRecorded() {
        var learner = LinkedEdgeLearner()
        let midScreen = learner.recordPointerExit(at: CGPoint(x: 900, y: 500), layout: thisMac)
        let sharedSide = learner.recordPointerExit(at: CGPoint(x: 0, y: 500), layout: thisMac)
        #expect(midScreen == nil && sharedSide == nil)
        #expect(learner.edges.isEmpty)
    }

    @Test func warpTargetsKeepClearOfLinkedEdges() {
        var learner = LinkedEdgeLearner()
        #expect(learner.keepingClear(CGPoint(x: 900, y: 10), layout: thisMac) == CGPoint(x: 900, y: 10))
        learner.recordPointerExit(at: CGPoint(x: 1396, y: 0), layout: thisMac)
        #expect(learner.keepingClear(CGPoint(x: 900, y: 10), layout: thisMac) == CGPoint(x: 900, y: 64))
        #expect(learner.keepingClear(CGPoint(x: 900, y: 10), layout: thisMac, margin: 100) == CGPoint(x: 900, y: 100))
        #expect(learner.keepingClear(CGPoint(x: 900, y: 500), layout: thisMac) == CGPoint(x: 900, y: 500))
        // The external display has no linked edge.
        #expect(learner.keepingClear(CGPoint(x: -900, y: 95), layout: thisMac) == CGPoint(x: -900, y: 95))
        #expect(learner.distanceToLinkedEdge(from: CGPoint(x: 900, y: 20), layout: thisMac) == 20)
        #expect(learner.distanceToLinkedEdge(from: CGPoint(x: -900, y: 200), layout: thisMac) == nil)
    }

    @Test func aSmallDisplayLinkedOnOppositeSidesKeepsTheMiddle() {
        let small = DisplayLayout(displays: [
            DisplayDescriptor(key: DisplayKey("small"), displayID: 9, name: "Small",
                              frame: CGRect(x: 0, y: 0, width: 100, height: 100), isMain: true),
        ], separateSpaces: true)
        var learner = LinkedEdgeLearner()
        learner.recordPointerExit(at: CGPoint(x: 50, y: 0), layout: small)
        learner.recordPointerExit(at: CGPoint(x: 50, y: 100), layout: small)
        #expect(learner.keepingClear(CGPoint(x: 50, y: 5), layout: small) == CGPoint(x: 50, y: 50))
        #expect(learner.keepingClear(CGPoint(x: 50, y: 95), layout: small) == CGPoint(x: 50, y: 50))
    }

    @Test func roundTripsThroughJSONAndResets() throws {
        var learner = LinkedEdgeLearner()
        learner.recordPointerExit(at: CGPoint(x: 1396, y: 0), layout: thisMac)
        let data = try JSONEncoder().encode(learner)
        #expect(try JSONDecoder().decode(LinkedEdgeLearner.self, from: data) == learner)
        learner.reset()
        #expect(learner.edges.isEmpty)
    }
}

@Suite("System events")
struct SystemEventTrackerTests {
    @Test func lockAndUnlock() {
        var t = SystemEventTracker()
        #expect(t.state.allowsTracking)
        let locked = t.apply(.screenLocked, at: 10)
        #expect(locked)
        #expect(t.state.screenLocked && !t.state.allowsTracking)
        let duplicate = t.apply(.screenLocked, at: 11)
        #expect(!duplicate)
        let unlocked = t.apply(.screenUnlocked, at: 20)
        #expect(unlocked)
        #expect(t.state.allowsTracking)
    }

    @Test func unlockingMeansAwakeDisplaysAndNoScreensaver() {
        var t = SystemEventTracker()
        t.apply(.screensaverStarted, at: 1)
        t.apply(.displaysSlept, at: 2)
        t.apply(.systemWillSleep, at: 3)
        t.apply(.screenLocked, at: 3)
        #expect(!t.state.allowsTracking)
        t.apply(.screenUnlocked, at: 100)
        #expect(t.state == SystemEventState())
    }

    @Test func sleepWakeAndSessionSwitching() {
        var t = SystemEventTracker()
        t.apply(.systemWillSleep, at: 1)
        #expect(t.state.systemSleeping)
        t.apply(.systemDidWake, at: 50)
        #expect(!t.state.systemSleeping)
        t.apply(.displaysSlept, at: 60)
        #expect(t.state.displaysAsleep && !t.state.allowsTracking)
        t.apply(.displaysWoke, at: 70)
        t.apply(.sessionResigned, at: 80)
        #expect(!t.state.sessionActive && !t.state.allowsTracking)
        t.apply(.sessionBecameActive, at: 90)
        #expect(t.state.allowsTracking)
        t.apply(.screensaverStarted, at: 95)
        #expect(!t.state.allowsTracking)
        t.apply(.screensaverStopped, at: 96)
        #expect(t.state.allowsTracking)
    }

    @Test func displaysWakingMeansTheSystemIsAwake() {
        var t = SystemEventTracker()
        t.apply(.systemWillSleep, at: 1)
        t.apply(.displaysWoke, at: 60)  // didWake was missed
        #expect(!t.state.systemSleeping)
    }

    @Test func theLockFlagsAbsenceCountsOnlyAfterItWasSeenSet() {
        var t = SystemEventTracker()
        t.apply(.screenLocked, at: 10)
        let untrusted = t.reconcile(sessionLocked: false, onConsole: true, at: 15)
        #expect(!untrusted)
        #expect(t.state.screenLocked)
        #expect(!t.lockFlagTrusted)
        t.reconcile(sessionLocked: true, onConsole: true, at: 20)
        #expect(t.lockFlagTrusted)
        // The unlock notification is missed; the next check still unlocks.
        let recovered = t.reconcile(sessionLocked: false, onConsole: true, at: 25)
        #expect(recovered)
        #expect(!t.state.screenLocked)
    }

    @Test func notificationsTakePrecedenceOverTheSessionFlagsBriefly() {
        var t = SystemEventTracker()
        t.reconcile(sessionLocked: true, onConsole: true, at: 5)  // the flag works on this Mac
        t.apply(.screenUnlocked, at: 100)
        // The flag may still read "locked" a moment after the unlock notification.
        let lagging = t.reconcile(sessionLocked: true, onConsole: true, at: 100.5)
        #expect(!lagging)
        #expect(!t.state.screenLocked)
        // Later the flag rules again, e.g. a lock whose notification never arrived.
        let missedLock = t.reconcile(sessionLocked: true, onConsole: true, at: 200)
        #expect(missedLock)
        #expect(t.state.screenLocked)
        t.apply(.sessionResigned, at: 300)
        let early = t.reconcile(sessionLocked: nil, onConsole: true, at: 301)
        #expect(!early && !t.state.sessionActive)
        let settled = t.reconcile(sessionLocked: nil, onConsole: true, at: 304)
        #expect(settled && t.state.sessionActive)
    }

    @Test func theLockFlagLocksEvenWithoutANotification() {
        var t = SystemEventTracker()
        let changed = t.reconcile(sessionLocked: true, onConsole: true, at: 5)
        #expect(changed)
        #expect(t.state.screenLocked)
    }

    @Test func theConsoleFlagDrivesTheSessionState() {
        var t = SystemEventTracker()
        let switchedAway = t.reconcile(sessionLocked: nil, onConsole: false, at: 5)
        #expect(switchedAway)
        #expect(!t.state.sessionActive)
        let unreadable = t.reconcile(sessionLocked: nil, onConsole: nil, at: 6)
        #expect(!unreadable)
        #expect(!t.state.sessionActive)
    }

    @Test func userInputEndsAStuckScreensaverOrSleepButNeverALock() {
        var t = SystemEventTracker()
        t.apply(.screensaverStarted, at: 100)
        t.apply(.displaysSlept, at: 100)
        t.apply(.systemWillSleep, at: 100)
        t.apply(.screenLocked, at: 100)
        let before = t.noteUserInput(at: 50)  // before the conditions began
        let withinGrace = t.noteUserInput(at: 101.5)  // may be the input that triggered them
        #expect(!before && !withinGrace)
        let after = t.noteUserInput(at: 103)
        #expect(after)
        #expect(!t.state.screensaverActive && !t.state.displaysAsleep && !t.state.systemSleeping)
        #expect(t.state.screenLocked)  // the password is typed while locked
    }

    @Test func conditionsCopyIntoTheEngineSnapshot() {
        var snapshot = SystemSnapshot.ready
        snapshot.paused = true
        SystemEventState(screenLocked: true, sessionActive: false).apply(to: &snapshot)
        #expect(snapshot.screenLocked && !snapshot.sessionActive)
        #expect(snapshot.paused)  // fields the runtime owns are untouched
        #expect(!snapshot.screensaverActive && !snapshot.displaysAsleep && !snapshot.systemSleeping)
    }
}
