import AppKit
import CoreGraphics
import Darwin
import Foundation
import os
import SightlineCore

/// Eligible on-screen windows, front to back (research focus-8). Thread-safe and cheap enough for the camera's video
/// queue: the window server list is re-read at most once per `cacheLifetime` (a read costs about 0.2 ms).
///
/// Only the window number, owner pid, bounds, layer, alpha and on-screen flag are read. kCGWindowName and
/// kCGWindowOwnerName are never read (they need Screen Recording, and titles are private). Bundle identifiers come
/// from NSRunningApplication.
public final class WindowListProvider: Sendable {
    /// How long a window server read is reused.
    public let cacheLifetime: Double
    /// Sightline's own process; its windows are never listed.
    public let ownPID: pid_t
    private let filter = WindowListFilter()
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct Owner: Sendable {
        var bundleID: String?
        var excluded: Bool
    }

    private struct State: Sendable {
        /// Candidate windows of non-excluded processes, front to back.
        var candidates: [RawWindowInfo] = []
        var readAt: Timestamp = -.infinity
        var owners: [pid_t: Owner] = [:]
    }

    /// A provider that never lists `ownPID`'s windows and reuses a read for `cacheLifetime` seconds.
    public init(ownPID: pid_t = getpid(), cacheLifetime: Double = 0.1) {
        self.ownPID = ownPID
        self.cacheLifetime = cacheLifetime
    }

    /// Eligible on-screen windows, front to back, each assigned to the display of `layout` it overlaps most. Served
    /// from the cache when it is younger than `maxAge` (default `cacheLifetime`); pass 0 to force a fresh read.
    public func windows(layout: DisplayLayout, maxAge: Double? = nil) -> [SightlineCore.WindowRef] {
        let (candidates, owners) = candidateList(maxAge: maxAge ?? cacheLifetime)
        return filter.windows(from: candidates, excludedPIDs: [], layout: layout) { owners[$0]?.bundleID }
    }

    /// Windows in front of `window` in the latest list (its potential occluders), front to back.
    public func windowsInFront(of window: SightlineCore.WindowRef, layout: DisplayLayout, maxAge: Double? = nil) -> [SightlineCore.WindowRef] {
        let all = windows(layout: layout, maxAge: maxAge)
        guard let index = all.firstIndex(where: { $0.isSameWindow(as: window) }) else { return all }
        return Array(all[..<index])
    }

    /// Drops the cached list, e.g. right after a focus command changed the stacking order.
    public func invalidate() {
        state.withLock { $0.readAt = -.infinity }
    }

    /// Forgets what is known about a process (call when it quits; pids are eventually reused).
    public func forget(pid: pid_t) {
        state.withLock { $0.owners[pid] = nil }
    }

    /// Bundle identifier of a process, cached.
    public func bundleID(for pid: pid_t) -> String? { owner(of: pid).bundleID }

    /// Which of `ids` still exist anywhere: on any Space, minimized or not. Used to prune remembered windows without
    /// relying on destroy notifications, which Chromium, Electron, Qt and JVM apps do not always post.
    public func existingWindowIDs(_ ids: [UInt32]) -> Set<UInt32> {
        let unique = Array(Set(ids.filter { $0 != 0 }))
        guard !unique.isEmpty else { return [] }
        // CGWindowListCreateDescriptionFromArray needs a CFArray of raw CGWindowID values with nil callbacks; an array
        // of NSNumber silently yields empty descriptions (research focus-9).
        let pointers: [UnsafeRawPointer?] = unique.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        let descriptions: NSArray? = pointers.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress,
                  let array = CFArrayCreate(kCFAllocatorDefault, UnsafeMutablePointer(mutating: base), buffer.count, nil) else {
                return nil
            }
            return CGWindowListCreateDescriptionFromArray(array) as NSArray?
        }
        var existing = Set<UInt32>()
        for case let entry as NSDictionary in descriptions ?? [] {
            if let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value { existing.insert(number) }
        }
        return existing
    }

    // MARK: - Reading

    private func candidateList(maxAge: Double) -> ([RawWindowInfo], [pid_t: Owner]) {
        let now = FocusClock.now()
        if let cached = state.withLock({ now - $0.readAt <= maxAge ? ($0.candidates, $0.owners) : nil }) {
            return cached
        }
        // Read outside the lock so concurrent readers never wait on the window server.
        let raw = Self.readWindowServer().filter(filter.isCandidate)
        var lookup: [pid_t: Owner] = [:]
        for pid in Set(raw.map(\.pid)) { lookup[pid] = owner(of: pid) }
        let owners = lookup
        let candidates = raw.filter { !(owners[$0.pid]?.excluded ?? true) }
        state.withLock {
            $0.candidates = candidates
            $0.readAt = now
            if $0.owners.count > 512 { $0.owners = owners }
        }
        return (candidates, owners)
    }

    private func owner(of pid: pid_t) -> Owner {
        if let known = state.withLock({ $0.owners[pid] }) { return known }
        let app = NSRunningApplication(processIdentifier: pid)
        let bundleID = app?.bundleIdentifier
        var excluded = pid == ownPID || pid <= 0 || FocusExclusions.isExcluded(bundleID: bundleID)
        if app == nil, let name = Self.processName(pid), FocusExclusions.processNames.contains(name) { excluded = true }
        let owner = Owner(bundleID: bundleID, excluded: excluded)
        state.withLock { $0.owners[pid] = owner }
        return owner
    }

    /// The on-screen list (front to back), reduced to the keys Sightline may read.
    static func readWindowServer() -> [RawWindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as NSArray? else {
            return []
        }
        var result: [RawWindowInfo] = []
        result.reserveCapacity(list.count)
        for case let entry as NSDictionary in list {
            guard let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary) else { continue }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let onScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
            result.append(RawWindowInfo(windowID: number, pid: pid, bounds: bounds, layer: layer, alpha: alpha, isOnScreen: onScreen))
        }
        return result
    }

    /// Short process name (e.g. "WindowServer") for processes without an NSRunningApplication.
    static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
