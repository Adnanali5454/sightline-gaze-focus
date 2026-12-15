import Foundation

/// Most-recently-used windows per display, as CGWindowIDs (research focus-10: a list, not a single "last window",
/// so a closed, minimized or off-Space window falls back to the next one used there).
///
/// A window lives on at most one display's list: touching it on another display moves it there.
public struct DisplayWindowMRU: Sendable, Equatable {
    /// One remembered window.
    public struct Entry: Sendable, Hashable {
        public var windowID: UInt32
        public var pid: Int32

        public init(windowID: UInt32, pid: Int32) {
            self.windowID = windowID
            self.pid = pid
        }
    }

    /// Entries per display, most recent first.
    public private(set) var lists: [DisplayKey: [Entry]] = [:]
    /// Oldest entries beyond this many per display are dropped.
    public var capacityPerDisplay: Int

    /// An empty list keeping at most `capacityPerDisplay` windows per display.
    public init(capacityPerDisplay: Int = 24) {
        self.capacityPerDisplay = max(1, capacityPerDisplay)
    }

    /// Records that `windowID` was just used on `display`.
    public mutating func touch(windowID: UInt32, pid: Int32, display: DisplayKey) {
        guard windowID != 0 else { return }
        remove(windowID: windowID)
        var list = lists[display] ?? []
        list.insert(Entry(windowID: windowID, pid: pid), at: 0)
        if list.count > capacityPerDisplay { list.removeLast(list.count - capacityPerDisplay) }
        lists[display] = list
    }

    /// Forgets a window (closed).
    public mutating func remove(windowID: UInt32) {
        removeAll { $0.windowID == windowID }
    }

    /// Forgets every window of a process (quit).
    public mutating func removeAll(pid: Int32) {
        removeAll { $0.pid == pid }
    }

    /// Forgets every entry matching `predicate`.
    public mutating func removeAll(where predicate: (Entry) -> Bool) {
        for (key, list) in lists {
            let kept = list.filter { !predicate($0) }
            if kept.count != list.count { lists[key] = kept.isEmpty ? nil : kept }
        }
    }

    /// Entries used on `display`, most recent first.
    public func entries(on display: DisplayKey) -> [Entry] { lists[display] ?? [] }

    /// Window ids used on `display`, most recent first.
    public func windowIDs(on display: DisplayKey) -> [UInt32] { entries(on: display).map(\.windowID) }

    /// Every remembered window id on any display.
    public var allWindowIDs: [UInt32] { lists.values.flatMap { $0.map(\.windowID) } }
}
