import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Gaze target picker")
struct GazeTargetPickerTests {
    let back = WindowRef(pid: 1, windowID: 10, frame: CGRect(x: 0, y: 0, width: 1800, height: 1100))
    let front = WindowRef(pid: 2, windowID: 20, frame: CGRect(x: 1000, y: 100, width: 700, height: 600))

    @Test func pointDeepInsideAWindowGivesAlmostAllMass() throws {
        let best = try #require(GazeTargetPicker.bestWindow(point: CGPoint(x: 400, y: 500), sigma: 40, windows: [front, back]))
        #expect(best.window == back)
        #expect(best.mass > 0.99)
    }

    @Test func occludingWindowTakesMassWhereItIsFrontmost() throws {
        let masses = GazeTargetPicker.windowMasses(point: CGPoint(x: 1350, y: 400), sigma: 60, windows: [front, back])
        #expect(masses.first?.window == front)
        #expect((masses.first?.mass ?? 0) > 0.99)
        // Same point, but the front window is not in the list (e.g. minimized): the back window gets it.
        #expect(GazeTargetPicker.bestWindow(point: CGPoint(x: 1350, y: 400), sigma: 60, windows: [back])?.window == back)
    }

    @Test func largeErrorNearABoundaryYieldsNoConfidentTarget() throws {
        // Gaze right on the front window's left edge with 80 pt error: mass splits roughly in half.
        let masses = GazeTargetPicker.windowMasses(point: CGPoint(x: 1000, y: 400), sigma: 80, windows: [front, back])
        let top = try #require(masses.first)
        #expect(top.mass < 0.6)
        #expect(abs(masses.map(\.mass).reduce(0, +) - 1) < 1e-9)
    }

    @Test func massOffAllWindowsIsNotAssigned() {
        let masses = GazeTargetPicker.windowMasses(point: CGPoint(x: 1795, y: 1095), sigma: 30, windows: [back])
        let total = masses.map(\.mass).reduce(0, +)
        #expect(total < 0.5 && total > 0.1)
    }

    @Test func paneMassesOnlyCountWhereTheOwningWindowIsFrontmost() throws {
        let left = PaneRef(window: back, paneID: "left", frame: CGRect(x: 0, y: 0, width: 900, height: 1100))
        let right = PaneRef(window: back, paneID: "right", frame: CGRect(x: 900, y: 0, width: 900, height: 1100))
        let inLeft = GazeTargetPicker.paneMasses(point: CGPoint(x: 400, y: 500), sigma: 50, panes: [left, right], windows: [front, back])
        #expect(inLeft.first?.pane == left)
        #expect((inLeft.first?.mass ?? 0) > 0.99)
        // Right pane is mostly covered by the front window: gaze there does not count for the pane.
        let covered = GazeTargetPicker.paneMasses(point: CGPoint(x: 1300, y: 400), sigma: 50, panes: [left, right], windows: [front, back])
        #expect(covered.isEmpty)
    }

    @Test func tinyOrInvalidSigmaIsFloored() throws {
        let best = try #require(GazeTargetPicker.bestWindow(point: CGPoint(x: 1001, y: 400), sigma: .nan, windows: [front, back]))
        #expect(best.mass < 0.9)  // floored sigma (12 pt) still spreads across the edge
    }
}
