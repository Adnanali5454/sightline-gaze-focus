import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

@Suite("Display topology")
struct TopologyTests {
    // This Mac as probed: built-in 1800×1169 (main) with the ED320QR 1920×1080 to its left, bottom-aligned.
    static let builtin = DisplayDescriptor(key: DisplayKey("37D8832A-2D66-02CA-B9F7-8F30A301B230"), displayID: 1,
                                           name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1800, height: 1169),
                                           scale: 2, isBuiltin: true, isMain: true)
    static let external = DisplayDescriptor(key: DisplayKey("8F9DB6D1-CAD1-4897-A536-E8B1B5BF570C"), displayID: 2,
                                        name: "External Display", frame: CGRect(x: -1920, y: 89, width: 1920, height: 1080))
    static let thisMac = DisplayLayout(displays: [builtin, external], separateSpaces: false)

    @Test func sortsLeftToRightAndFindsDisplaysByPoint() {
        #expect(Self.thisMac.displays.map(\.name) == ["External Display", "Built-in Retina Display"])
        #expect(Self.thisMac.display(containing: CGPoint(x: -10, y: 500))?.key == Self.external.key)
        #expect(Self.thisMac.display(containing: CGPoint(x: 10, y: 20))?.key == Self.builtin.key)
        // Above the left monitor's top edge (y < 89) there is no display; nearest is the left monitor.
        #expect(Self.thisMac.display(containing: CGPoint(x: -500, y: 40)) == nil)
        #expect(Self.thisMac.nearestDisplay(to: CGPoint(x: -500, y: 40))?.key == Self.external.key)
        #expect(Self.thisMac.mainDisplay?.key == Self.builtin.key)
    }

    @Test func sharedEdgeBetweenBuiltinAndLeftMonitor() throws {
        let edges = Self.thisMac.sharedEdges(of: Self.builtin.key)
        let edge = try #require(edges.first)
        #expect(edges.count == 1)
        #expect(edge.side == .left)
        #expect(edge.neighbor == Self.external.key)
        #expect(edge.start == CGPoint(x: 0, y: 89) && edge.end == CGPoint(x: 0, y: 1169))
        let mirror = Self.thisMac.sharedEdges(of: Self.external.key)
        #expect(mirror.map(\.side) == [.right])
        #expect(mirror.first?.length == 1080)
    }

    @Test func stackedAndCornerContacts() {
        let top = DisplayDescriptor(key: DisplayKey("top"), displayID: 3, name: "Top", frame: CGRect(x: 0, y: -1440, width: 2560, height: 1440))
        let bottom = DisplayDescriptor(key: DisplayKey("bottom"), displayID: 4, name: "Bottom", frame: CGRect(x: 380, y: 0, width: 1800, height: 1169), isMain: true)
        let corner = DisplayDescriptor(key: DisplayKey("corner"), displayID: 5, name: "Corner", frame: CGRect(x: 2180, y: 1169, width: 1000, height: 800))
        let layout = DisplayLayout(displays: [top, bottom, corner], separateSpaces: true)
        #expect(layout.sharedEdges(of: bottom.key).map(\.side) == [.top])  // corner-only contact ignored
        #expect(layout.sharedEdges(of: top.key).map(\.side) == [.bottom])
        #expect(layout.sharedEdges(of: corner.key).isEmpty)
        #expect(layout.neighbors(of: bottom.key) == [top.key])
    }

    @Test func windowDisplayIsTheOneWithMostOverlap() {
        let straddling = CGRect(x: -300, y: 200, width: 1000, height: 500)  // 300 pt on the left monitor, 700 on built-in
        #expect(Self.thisMac.display(bestOverlapping: straddling)?.key == Self.builtin.key)
    }

    @Test func zoneIDsRoundTripThroughJSONIncludingAsDictionaryKeys() throws {
        let zones: [ZoneID: Double] = [.display(Self.builtin.key): 0.7, .foreign("other-mac"): 0.3]
        let data = try JSONEncoder().encode(zones)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"foreign:mac-studio\""))
        #expect(json.contains("\"display:37D8832A-2D66-02CA-B9F7-8F30A301B230\""))
        #expect(try JSONDecoder().decode([ZoneID: Double].self, from: data) == zones)
        #expect(ZoneID(rawValue: "bogus") == nil)
    }

    @Test func settingsDecodeTolerantlyAndClamp() throws {
        let json = #"{"screenDwell": 5.0, "typingPause": 2, "appModes": {"com.apple.Safari": "ignore"}}"#
        let s = try JSONDecoder().decode(SightlineSettings.self, from: Data(json.utf8))
        #expect(s.screenDwell == 1.5)  // clamped to the supported range
        #expect(s.typingPause == 2)
        #expect(s.paneDwell == 0.3)  // missing key → default
        #expect(s.focusMode(forBundleID: "com.apple.Safari") == .ignore)
        #expect(s.focusMode(forBundleID: "com.microsoft.VSCode") == .windowOnly)  // Electron: pane focus is opt-in (review #3).
        #expect(s.focusMode(forBundleID: "com.jetbrains.pycharm") == .pane)
        #expect(s.focusMode(forBundleID: "com.google.Chrome") == .windowOnly)
        let roundTrip = try JSONDecoder().decode(SightlineSettings.self, from: JSONEncoder().encode(s))
        #expect(roundTrip == s)
        #expect(SightlineSettings().pauseShortcut.displayString == "⌃⌥⌘G")
    }
}
