import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

/// This Mac as probed: the built-in display (main, notch, 39 pt menu bar, auto-hidden Dock) with the ED320QR to its
/// left, bottom-aligned, with its own 30 pt menu bar (separate Spaces ON). Universal Control links the built-in's top
/// edge to the other Mac.
private enum Setup {
    static let builtin = DisplayDescriptor(
        key: DisplayKey("37D8832A-2D66-02CA-B9F7-8F30A301B230"), displayID: 1, name: "Built-in Retina Display",
        frame: CGRect(x: 0, y: 0, width: 1800, height: 1169), visibleFrame: CGRect(x: 0, y: 39, width: 1800, height: 1130),
        scale: 2, isBuiltin: true, isMain: true)
    static let external = DisplayDescriptor(
        key: DisplayKey("8F9DB6D1-CAD1-4897-A536-E8B1B5BF570C"), displayID: 2, name: "External Display",
        frame: CGRect(x: -1920, y: 89, width: 1920, height: 1080), visibleFrame: CGRect(x: -1920, y: 119, width: 1920, height: 1050))
    static let layout = DisplayLayout(displays: [builtin, external], separateSpaces: true)
    static let ucTop: [(DisplayKey, SharedEdge.Side)] = [(builtin.key, .top)]
    static let ownPID: Int32 = 999

    static func window(_ id: UInt32, pid: Int32 = 100, bundle: String? = "com.apple.Terminal", _ frame: CGRect,
                       on display: DisplayKey? = nil) -> WindowRef {
        WindowRef(pid: pid, windowID: id, bundleID: bundle, frame: frame, display: display)
    }
}

@Suite("Focus platform: window list")
struct WindowListTests {
    let filter = WindowListFilter()

    @Test func candidateRulesMatchTheResearchProbe() {
        // Full-screen window below the menu bar/notch area on the built-in: kept.
        #expect(filter.isCandidate(RawWindowInfo(windowID: 1, pid: 10, bounds: CGRect(x: 0, y: 39, width: 1800, height: 1130))))
        // Alpha-0 layer-0 helpers seen on this Mac: dropped.
        #expect(!filter.isCandidate(RawWindowInfo(windowID: 2, pid: 10, bounds: CGRect(x: 0, y: 39, width: 1800, height: 44), alpha: 0)))
        #expect(!filter.isCandidate(RawWindowInfo(windowID: 3, pid: 10, bounds: CGRect(x: -1920, y: 57, width: 1920, height: 32))))
        // Panels and menus above the normal level, tiny windows, off-screen entries, id 0: dropped.
        #expect(!filter.isCandidate(RawWindowInfo(windowID: 4, pid: 10, bounds: CGRect(x: 0, y: 0, width: 500, height: 500), layer: 1000)))
        #expect(!filter.isCandidate(RawWindowInfo(windowID: 5, pid: 10, bounds: CGRect(x: 0, y: 0, width: 39, height: 500))))
        #expect(!filter.isCandidate(RawWindowInfo(windowID: 6, pid: 10, bounds: CGRect(x: 0, y: 0, width: 500, height: 500), isOnScreen: false)))
        #expect(!filter.isCandidate(RawWindowInfo(windowID: 0, pid: 10, bounds: CGRect(x: 0, y: 0, width: 500, height: 500))))
        #expect(filter.isCandidate(RawWindowInfo(windowID: 7, pid: 10, bounds: CGRect(x: 0, y: 0, width: 40, height: 40))))
    }

    @Test func keepsFrontToBackOrderAssignsDisplaysAndDropsExcludedAndOffscreen() {
        let infos = [
            RawWindowInfo(windowID: 10, pid: 1, bounds: CGRect(x: -300, y: 200, width: 1000, height: 500)),  // mostly built-in
            RawWindowInfo(windowID: 11, pid: Setup.ownPID, bounds: CGRect(x: 100, y: 100, width: 400, height: 400)),
            RawWindowInfo(windowID: 12, pid: 2, bounds: CGRect(x: -1800, y: 200, width: 800, height: 600)),
            RawWindowInfo(windowID: 13, pid: 3, bounds: CGRect(x: -1900, y: 0, width: 300, height: 80)),  // above the external display: no display
            RawWindowInfo(windowID: 14, pid: 4, bounds: CGRect(x: 200, y: 300, width: 600, height: 400)),
        ]
        let windows = filter.windows(from: infos, excludedPIDs: [Setup.ownPID], layout: Setup.layout) { pid in
            pid == 2 ? "com.google.Chrome" : nil
        }
        #expect(windows.map(\.windowID) == [10, 12, 14])
        #expect(windows.map(\.display) == [Setup.builtin.key, Setup.external.key, Setup.builtin.key])
        #expect(windows[1].bundleID == "com.google.Chrome")
        #expect(windows[0].bundleID == nil)
    }

    @Test func emptyLayoutKeepsWindowsWithoutDisplay() {
        let infos = [RawWindowInfo(windowID: 1, pid: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100))]
        let windows = filter.windows(from: infos, excludedPIDs: [], layout: .empty) { _ in nil }
        #expect(windows.count == 1 && windows[0].display == nil)
    }

    @Test func systemAppsAreExcluded() {
        #expect(FocusExclusions.isExcluded(bundleID: "com.apple.universalcontrol"))
        #expect(FocusExclusions.isExcluded(bundleID: "com.apple.WindowManager"))
        #expect(FocusExclusions.isExcluded(bundleID: "com.apple.dock"))
        #expect(!FocusExclusions.isExcluded(bundleID: "com.microsoft.VSCode"))
        #expect(!FocusExclusions.isExcluded(bundleID: nil))
        #expect(FocusExclusions.processNames.contains("WindowServer"))
    }
}

@Suite("Focus platform: per-display MRU")
struct DisplayWindowMRUTests {
    @Test func mostRecentFirstAndMovesBetweenDisplays() {
        var mru = DisplayWindowMRU()
        mru.touch(windowID: 1, pid: 10, display: Setup.builtin.key)
        mru.touch(windowID: 2, pid: 11, display: Setup.builtin.key)
        mru.touch(windowID: 3, pid: 10, display: Setup.external.key)
        mru.touch(windowID: 1, pid: 10, display: Setup.builtin.key)
        #expect(mru.windowIDs(on: Setup.builtin.key) == [1, 2])
        #expect(mru.windowIDs(on: Setup.external.key) == [3])
        // Window 2 was dragged to the external display and used there.
        mru.touch(windowID: 2, pid: 11, display: Setup.external.key)
        #expect(mru.windowIDs(on: Setup.builtin.key) == [1])
        #expect(mru.windowIDs(on: Setup.external.key) == [2, 3])
        #expect(Set(mru.allWindowIDs) == [1, 2, 3])
    }

    @Test func forgetsClosedWindowsAndQuitAppsAndCapsLength() {
        var mru = DisplayWindowMRU(capacityPerDisplay: 3)
        for id in UInt32(1)...5 { mru.touch(windowID: id, pid: id % 2 == 0 ? 20 : 21, display: Setup.builtin.key) }
        #expect(mru.windowIDs(on: Setup.builtin.key) == [5, 4, 3])
        mru.remove(windowID: 4)
        #expect(mru.windowIDs(on: Setup.builtin.key) == [5, 3])
        mru.removeAll(pid: 21)
        #expect(mru.windowIDs(on: Setup.builtin.key).isEmpty)
        #expect(mru.lists.isEmpty)
        mru.touch(windowID: 0, pid: 1, display: Setup.external.key)  // unknown ids are never remembered
        #expect(mru.lists.isEmpty)
    }
}

@Suite("Focus platform: planning and verification")
struct FocusPlanningTests {
    // Front to back: a Chrome window on the built-in, Terminal on the external display, a hidden app's window, Chrome on the external display.
    static let chromeBuiltin = Setup.window(20, pid: 200, bundle: "com.google.Chrome", CGRect(x: 100, y: 100, width: 900, height: 700), on: Setup.builtin.key)
    static let terminalExternal = Setup.window(30, pid: 300, CGRect(x: -1800, y: 200, width: 800, height: 600), on: Setup.external.key)
    static let hiddenExternal = Setup.window(40, pid: 400, bundle: "com.hidden.App", CGRect(x: -1500, y: 300, width: 800, height: 600), on: Setup.external.key)
    static let chromeExternal = Setup.window(21, pid: 200, bundle: "com.google.Chrome", CGRect(x: -1900, y: 150, width: 1000, height: 900), on: Setup.external.key)
    static let env = FocusEnvironment(onScreen: [chromeBuiltin, terminalExternal, hiddenExternal, chromeExternal], hiddenPIDs: [400],
                                      ownPID: Setup.ownPID, stripWindowIDs: [])

    @Test func eligibilityRules() {
        let env = Self.env
        #expect(FocusPlanner.eligibility(of: Self.terminalExternal, in: env).0 == .eligible)
        #expect(FocusPlanner.eligibility(of: Self.terminalExternal, on: Setup.builtin.key, in: env).0 == .otherDisplay)
        #expect(FocusPlanner.eligibility(of: Self.hiddenExternal, in: env).0 == .appHidden)
        let minimized = Setup.window(50, pid: 300, CGRect(x: -1000, y: 200, width: 400, height: 400))
        #expect(FocusPlanner.eligibility(of: minimized, in: env).0 == .notOnScreen)
        let own = Setup.window(60, pid: Setup.ownPID, CGRect(x: 0, y: 0, width: 400, height: 400))
        #expect(FocusPlanner.eligibility(of: own, in: env).0 == .ownProcess)
        let uc = Setup.window(70, pid: 700, bundle: "com.apple.universalcontrol", CGRect(x: 0, y: 0, width: 400, height: 400))
        #expect(FocusPlanner.eligibility(of: uc, in: env).0 == .excludedApp)
        var strip = env
        strip.stripWindowIDs = [30]
        #expect(FocusPlanner.eligibility(of: Self.terminalExternal, in: strip).0 == .stageManagerStrip)
    }

    @Test func liveLookupRefreshesStaleFramesAndRefusesAmbiguousFrameMatches() throws {
        var stale = Self.terminalExternal
        stale.frame = CGRect(x: 0, y: 0, width: 10, height: 10)
        stale.display = nil
        let live = try #require(FocusPlanner.live(stale, in: Self.env))
        #expect(live.frame == Self.terminalExternal.frame && live.display == Setup.external.key)
        // Without a window id, a unique pid + frame match (±2 pt) is accepted...
        var noID = Self.terminalExternal
        noID.windowID = 0
        noID.frame = noID.frame.offsetBy(dx: 1.5, dy: -1)
        #expect(FocusPlanner.live(noID, in: Self.env)?.windowID == 30)
        // ...but two same-app windows with the same frame (native tabs) are never guessed.
        let tab = Setup.window(31, pid: 300, Self.terminalExternal.frame, on: Setup.external.key)
        let tabs = FocusEnvironment(onScreen: [Self.terminalExternal, tab], ownPID: Setup.ownPID)
        #expect(FocusPlanner.live(noID, in: tabs) == nil)
    }

    @Test func displayTargetPrefersGazeThenRecentThenTopmost() {
        let env = Self.env
        // Preferred window eligible on the display wins.
        #expect(FocusPlanner.target(forDisplay: Setup.external.key, preferred: Self.chromeExternal, recentWindowIDs: [30], in: env)
                == .window(Self.chromeExternal, .preferred))
        // Preferred window on another display: recent list instead, skipping the hidden app and a closed window.
        #expect(FocusPlanner.target(forDisplay: Setup.external.key, preferred: Self.chromeBuiltin, recentWindowIDs: [99, 40, 21, 30], in: env)
                == .window(Self.chromeExternal, .recent))
        // Nothing recent: frontmost eligible window on that display.
        #expect(FocusPlanner.target(forDisplay: Setup.external.key, preferred: nil, recentWindowIDs: [], in: env)
                == .window(Self.terminalExternal, .topmost))
        // A recent window that moved to the other display is not used for this one.
        #expect(FocusPlanner.target(forDisplay: Setup.builtin.key, preferred: nil, recentWindowIDs: [30], in: env)
                == .window(Self.chromeBuiltin, .topmost))
        // Only a hidden app's window on the display: pointer only.
        let onlyHidden = FocusEnvironment(onScreen: [Self.hiddenExternal], hiddenPIDs: [400], ownPID: Setup.ownPID)
        #expect(FocusPlanner.target(forDisplay: Setup.external.key, preferred: nil, recentWindowIDs: [40], in: onlyHidden) == .pointerOnly)
    }

    @Test func verifierNeedsFrontmostAppAndTheTargetWindow() {
        let target = Self.chromeExternal
        #expect(FocusVerifier.verdict(FocusObservation(frontmostPID: 300, focusedWindowID: 21), target: target) == .notFrontmost)
        #expect(FocusVerifier.verdict(FocusObservation(frontmostPID: 200, focusedWindowID: 21), target: target) == .verified)
        // Same app, its other window kept focus (AeroSpace #101).
        #expect(FocusVerifier.verdict(FocusObservation(frontmostPID: 200, focusedWindowID: 20), target: target) == .wrongWindow)
        // No window id available: fall back to the frame.
        #expect(FocusVerifier.verdict(FocusObservation(frontmostPID: 200, focusedWindowFrame: target.frame.offsetBy(dx: 1, dy: 0)),
                                      target: target) == .verified)
        #expect(FocusVerifier.verdict(FocusObservation(frontmostPID: 200, focusedWindowFrame: Self.chromeBuiltin.frame),
                                      target: target) == .wrongWindow)
        #expect(FocusVerifier.verdict(FocusObservation(frontmostPID: 200), target: target) == .noFocusedWindow)
    }

    @Test func failureReasonsAreStableStrings() {
        #expect(FocusFailureReason.gatedRemoteInput == "gatedRemoteInput")
        #expect(FocusFailureReason.wrongWindow == "wrongWindow")
        #expect(FocusFailureReason.ineligible(.appHidden) == "ineligible.appHidden")
        let tuning = FocusTuning()
        #expect(tuning.activationTimeout == 0.3 && tuning.maxReasserts == 3)
        #expect(tuning.firstVerifyDelay < tuning.settleVerifyDelay)
    }
}

@Suite("Focus platform: pointer placement")
struct PointerPlacementTests {
    @Test func builtinSafeRectKeepsClearOfMenuBarNotchAndTheUniversalControlEdge() {
        let r = PointerPlacement.safeRect(on: Setup.builtin, linkedEdges: [])
        #expect(r == CGRect(x: 24, y: 63, width: 1752, height: 1082))
        let linked = PointerPlacement.safeRect(on: Setup.builtin, linkedEdges: Setup.ucTop)
        #expect(linked.minY == 64)  // 64 pt from the linked top edge beats menu bar + 24
        // A remembered point right under the notch, where Universal Control re-enters the cursor.
        #expect(PointerPlacement.clamp(CGPoint(x: 900, y: 11), on: Setup.builtin, linkedEdges: Setup.ucTop) == CGPoint(x: 900, y: 64))
        // Hot corners: bottom-right Quick Note.
        #expect(PointerPlacement.clamp(CGPoint(x: 1799, y: 1168), on: Setup.builtin, linkedEdges: Setup.ucTop) == CGPoint(x: 1776, y: 1145))
    }

    @Test func externalCornersAndLinkedEdgesOnlyApplyToTheirDisplay() {
        let p = PointerPlacement.clamp(CGPoint(x: -1920, y: 89), on: Setup.external, linkedEdges: Setup.ucTop)
        #expect(p == CGPoint(x: -1896, y: 143))  // 30 pt menu bar + 24
        let inside = CGPoint(x: -1000, y: 600)
        #expect(PointerPlacement.clamp(inside, on: Setup.external, linkedEdges: Setup.ucTop) == inside)
        let rightLinked: [(DisplayKey, SharedEdge.Side)] = [(Setup.external.key, .right)]
        #expect(PointerPlacement.clamp(CGPoint(x: -5, y: 600), on: Setup.external, linkedEdges: rightLinked).x == -64)
    }

    @Test func tinyDisplayCollapsesInsteadOfInverting() {
        let tiny = DisplayDescriptor(key: DisplayKey("tiny"), displayID: 9, name: "Tiny", frame: CGRect(x: 0, y: 0, width: 100, height: 60))
        let edges: [(DisplayKey, SharedEdge.Side)] = [(tiny.key, .top), (tiny.key, .left)]
        let r = PointerPlacement.safeRect(on: tiny, linkedEdges: edges)
        #expect(r.width >= 0 && r.height >= 0)
        let p = PointerPlacement.clamp(CGPoint(x: 0, y: 0), on: tiny, linkedEdges: edges)
        #expect(tiny.frame.contains(p))
        #expect(PointerPlacement.clamp(CGPoint(x: Double.nan, y: 5), on: Setup.builtin, linkedEdges: []) == CGPoint(x: 900, y: 604))
    }

    @Test func targetUsesRememberedPositionOnlyInsideTheWindow() {
        let window = Setup.window(1, CGRect(x: -1800, y: 200, width: 800, height: 600), on: Setup.external.key)
        let inside = CGPoint(x: -1500, y: 400)
        let outside = CGPoint(x: -500, y: 900)
        #expect(PointerPlacement.target(on: Setup.external, window: window, remembered: inside) == inside)
        #expect(PointerPlacement.target(on: Setup.external, window: window, remembered: outside) == CGPoint(x: -1400, y: 500))
        #expect(PointerPlacement.target(on: Setup.external, window: nil, remembered: outside) == outside)
        #expect(PointerPlacement.target(on: Setup.external, window: nil, remembered: nil) == CGPoint(x: -960, y: 644))
        // A window straddling both displays: centre of its part on the target display.
        let straddling = Setup.window(2, CGRect(x: -400, y: 300, width: 1000, height: 400), on: Setup.builtin.key)
        #expect(PointerPlacement.target(on: Setup.builtin, window: straddling, remembered: nil) == CGPoint(x: 300, y: 500))
        // The warp target is clamped: a window hugging the top edge under the Universal Control link.
        let top = Setup.window(3, CGRect(x: 800, y: 0, width: 200, height: 60), on: Setup.builtin.key)
        #expect(PointerPlacement.warpTarget(on: Setup.builtin, window: top, remembered: nil, linkedEdges: Setup.ucTop) == CGPoint(x: 900, y: 64))
    }

    @Test func memoryIsNormalizedAndSkipsLinkedEdgeParkingPoints() throws {
        var memory = PointerMemory()
        let stored = [
            CGPoint(x: 450, y: 584.5),  // built-in, clear of the linked edge
            CGPoint(x: 1396, y: 0),     // Universal Control exit point
            CGPoint(x: 1083, y: 20),    // Universal Control re-entry point
            CGPoint(x: -500, y: 20),    // on no display
            CGPoint(x: -960, y: 100),   // the external display's top edge is not linked
        ].map { memory.record($0, layout: Setup.layout, linkedEdges: Setup.ucTop) }
        #expect(stored == [true, false, false, false, true])
        #expect(memory.remembered(on: Setup.builtin.key, layout: Setup.layout) == CGPoint(x: 450, y: 584.5))
        // The built-in switches to a larger scaled resolution: the remembered spot scales with it.
        var bigger = Setup.builtin
        bigger.frame = CGRect(x: 0, y: 0, width: 3600, height: 2338)
        let relayout = DisplayLayout(displays: [bigger, Setup.external], separateSpaces: true)
        #expect(memory.remembered(on: Setup.builtin.key, layout: relayout) == CGPoint(x: 900, y: 1169))
        memory.forget(Setup.builtin.key)
        #expect(memory.remembered(on: Setup.builtin.key, layout: Setup.layout) == nil)
        #expect(try #require(memory.positions[Setup.external.key]).x == 0.5)
    }

    @Test func ownWarpsAreRecognizedBrieflyAndOnlyNearTheirPoint() {
        let warps = [WarpRecord(point: CGPoint(x: 900, y: 500), t: 100)]
        #expect(WarpMatcher.isOwnWarp(location: CGPoint(x: 901, y: 501), at: 100.05, warps: warps))
        #expect(!WarpMatcher.isOwnWarp(location: CGPoint(x: 950, y: 500), at: 100.05, warps: warps))
        #expect(!WarpMatcher.isOwnWarp(location: CGPoint(x: 900, y: 500), at: 100.5, warps: warps))
        #expect(!WarpMatcher.isOwnWarp(location: CGPoint(x: 900, y: 500), at: 99.5, warps: warps))
    }
}

@Suite("Focus platform: pane rules")
struct PaneRulesTests {
    static let window = CGRect(x: 0, y: 39, width: 1800, height: 1130)

    @Test func terminalSplitGroupIsFoundAboveTheTextArea() {
        let chain = [
            AXNodeInfo(role: "AXTextArea", frame: CGRect(x: 0, y: 100, width: 1800, height: 500), canFocus: true),
            AXNodeInfo(role: "AXScrollArea", frame: CGRect(x: 0, y: 100, width: 1800, height: 500)),
            AXNodeInfo(role: "AXSplitGroup", frame: CGRect(x: 0, y: 100, width: 1800, height: 1069)),
            AXNodeInfo(role: "AXWindow", frame: Self.window),
        ]
        var asked = false
        let index = PaneRules.splitContainerIndex(in: chain, electron: false) { _ in asked = true; return nil }
        #expect(index == 2)
        #expect(!asked)  // children are only fetched for Electron apps
        #expect(PaneRules.splitContainerIndex(in: Array(chain[0...1]) + [chain[3]], electron: false) { _ in nil } == nil)
        // Nested native splits: the outermost split group holds every pane of the window.
        let nested = [chain[0], chain[1], chain[2], AXNodeInfo(role: "AXSplitGroup", frame: Self.window), chain[3]]
        #expect(PaneRules.outermostSplitGroupIndex(in: nested) == 3)
        #expect(PaneRules.outermostSplitGroupIndex(in: chain) == 2)
        #expect(PaneRules.outermostSplitGroupIndex(in: [chain[3]]) == nil)
        #expect(PaneRules.splitContainerIndex(in: [chain[3]], electron: false) { _ in nil } == nil)
    }

    @Test func electronEditorGroupsAreInferredFromTiling() {
        let editorArea = CGRect(x: 300, y: 80, width: 1500, height: 900)
        let left = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 300, y: 80, width: 750, height: 900))
        let right = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 1050, y: 80, width: 750, height: 900))
        let sash = AXNodeInfo(role: "AXSplitter", frame: CGRect(x: 1048, y: 80, width: 4, height: 900))
        let chain = [
            AXNodeInfo(role: "AXTextArea", frame: CGRect(x: 320, y: 120, width: 700, height: 800), canFocus: true),
            AXNodeInfo(role: "AXGroup", frame: left.frame),
            AXNodeInfo(role: "AXGroup", frame: editorArea),
            AXNodeInfo(role: "AXGroup", frame: Self.window),
            AXNodeInfo(role: "AXWindow", frame: Self.window),
        ]
        let children: (Int) -> [AXNodeInfo]? = { i in
            switch i {
            case 1: return [AXNodeInfo(role: "AXGroup", frame: CGRect(x: 300, y: 80, width: 750, height: 35)), chain[0]]
            case 2: return [left, sash, right]
            default: return []
            }
        }
        #expect(PaneRules.splitContainerIndex(in: chain, electron: true, children: children) == 2)
        #expect(PaneRules.splitContainerIndex(in: chain, electron: false, children: children) == nil)
    }

    @Test func splitLikeNeedsTwoLargeNonOverlappingChildrenCoveringMostOfIt() {
        let container = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let a = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 500, height: 800))
        let b = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 500, y: 0, width: 500, height: 800))
        #expect(PaneRules.isSplitLike(container, children: [a, b], windowFrame: nil))
        let overlapping = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 200, y: 0, width: 500, height: 800))
        #expect(!PaneRules.isSplitLike(container, children: [a, overlapping], windowFrame: nil))
        #expect(!PaneRules.isSplitLike(container, children: [a], windowFrame: nil))
        let strip = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 500, y: 0, width: 60, height: 800))  // gutter
        #expect(!PaneRules.isSplitLike(container, children: [a, strip], windowFrame: nil))
        let small = AXNodeInfo(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        #expect(!PaneRules.isSplitLike(small, children: [a, b], windowFrame: CGRect(x: 0, y: 0, width: 1800, height: 1100)))
    }

    @Test func paneCandidatesAndFocusRanking() {
        #expect(!PaneRules.isPaneCandidate(AXNodeInfo(role: "AXSplitter", frame: CGRect(x: 0, y: 0, width: 400, height: 400)), inferred: false))
        #expect(!PaneRules.isPaneCandidate(AXNodeInfo(role: "AXScrollArea"), inferred: false))
        #expect(PaneRules.isPaneCandidate(AXNodeInfo(role: "AXScrollArea", frame: CGRect(x: 0, y: 0, width: 60, height: 60)), inferred: false))
        #expect(!PaneRules.isPaneCandidate(AXNodeInfo(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 90, height: 400)), inferred: true))
        #expect(PaneRules.focusRank(AXNodeInfo(role: "AXTextArea", canFocus: true)) == 0)
        #expect(PaneRules.focusRank(AXNodeInfo(role: "AXTextArea", canFocus: false)) == nil)
        #expect(PaneRules.focusRank(AXNodeInfo(role: "AXButton", canFocus: true)) == nil)
        #expect(PaneRules.focusRank(AXNodeInfo(role: "AXWebArea", canFocus: true))! < PaneRules.focusRank(AXNodeInfo(role: "AXScrollArea", canFocus: true))!)
    }

    @Test func paneIDsRoundTrip() {
        #expect(PaneRules.paneID(path: [0, 2, 1]) == "ax:0.2.1")
        #expect(PaneRules.path(fromPaneID: "ax:0.2.1") == [0, 2, 1])
        #expect(PaneRules.path(fromPaneID: PaneRules.paneID(path: [])) == [])
        #expect(PaneRules.path(fromPaneID: "ax:0..1") == nil)
        #expect(PaneRules.path(fromPaneID: "ax:-1") == nil)
        #expect(PaneRules.path(fromPaneID: "wezterm:3") == nil)
    }

    @Test func clickPointAvoidsCoveredAreasAndGivesUpWhenFullyCovered() throws {
        let pane = CGRect(x: 0, y: 100, width: 800, height: 600)
        let window = CGRect(x: 0, y: 39, width: 1800, height: 1130)
        #expect(PaneClickPoint.choose(pane: pane, window: window, occluders: []) == CGPoint(x: 400, y: 400))
        let overCentre = CGRect(x: 300, y: 300, width: 200, height: 200)
        let p = try #require(PaneClickPoint.choose(pane: pane, window: window, occluders: [overCentre]))
        #expect(pane.contains(p) && !overCentre.contains(p))
        #expect(PaneClickPoint.choose(pane: pane, window: window, occluders: [pane.insetBy(dx: -1, dy: -1)]) == nil)
        #expect(PaneClickPoint.choose(pane: pane, window: CGRect(x: 1000, y: 0, width: 500, height: 500), occluders: []) == nil)
    }

    @Test func cacheExpiresAndInvalidatesOnMoveOrClose() {
        let window = Setup.window(5, CGRect(x: 0, y: 39, width: 1800, height: 1130), on: Setup.builtin.key)
        let pane = PaneRef(window: window, paneID: "ax:0.1", frame: CGRect(x: 0, y: 100, width: 900, height: 1000))
        var cache = PaneLayoutCache(lifetime: 1)
        cache.store(PaneLayout(window: window, panes: [pane], focusedPaneID: "ax:0.1", resolvedAt: 10, method: "ax"))
        #expect(cache.layout(for: window, now: 10.5)?.panes == [pane])
        #expect(cache.layout(for: window, now: 11.2) == nil)
        var moved = window
        moved.frame = moved.frame.offsetBy(dx: 30, dy: 0)
        #expect(cache.layout(for: moved, now: 10.5) == nil)
        cache.invalidate(pid: window.pid, windowID: 5)
        #expect(cache.layout(for: window, now: 10.5) == nil)
        cache.store(PaneLayout(window: window, panes: [], focusedPaneID: nil, resolvedAt: 10, method: "ax"))
        cache.invalidateAll(pid: window.pid)
        #expect(cache.entries.isEmpty)
        cache.store(PaneLayout(window: window, panes: [], focusedPaneID: nil, resolvedAt: 10, method: "ax"))
        cache.prune(now: 20)
        #expect(cache.entries.isEmpty)
        #expect(ElectronApps.contains("com.microsoft.VSCode") && !ElectronApps.contains("com.apple.Terminal"))
    }
}

@Suite("Focus platform: private recipe and display values")
struct PrivateRecipeTests {
    @Test func skyLightRecordMatchesTheAltTabLayout() {
        let bytes = SkyLightEventRecord.mouseDownRecord(windowID: 0x0102_0304)
        #expect(bytes.count == 0x100)
        #expect(bytes[0x04] == 0xf8)
        #expect(bytes[0x08] == 0x01)
        #expect(bytes[0x3a] == 0x10)
        #expect(Array(bytes[0x3c..<0x40]) == [0x04, 0x03, 0x02, 0x01])
        let x = bytes[0x20..<0x28].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        let y = bytes[0x28..<0x30].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        #expect(Double(bitPattern: x) == 300_000 && Double(bitPattern: y) == 300_000)
        let touched: Set<Int> = Set([0x04, 0x08, 0x3a]).union(0x20..<0x30).union(0x3c..<0x40)
        #expect(bytes.indices.allSatisfy { touched.contains($0) || bytes[$0] == 0 })
        #expect(SkyLightEventRecord.userGeneratedMode == 0x200)
    }

    @Test func coreGraphicsSentinelsMeanDisplayGone() {
        #expect(CGDisplayValue.flag(1) == true)
        #expect(CGDisplayValue.flag(0) == false)
        #expect(CGDisplayValue.flag(-1) == nil)
        #expect(CGDisplayValue.number(1138) == 1138)
        #expect(CGDisplayValue.number(0xFFFF_FFFF) == nil)
        #expect(CGDisplayValue.mirrorSource(0) == .some(nil))
        #expect(CGDisplayValue.mirrorSource(2) == .some(2))
        #expect(CGDisplayValue.mirrorSource(0xFFFF_FFFF) == nil)
    }
}
