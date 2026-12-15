import Foundation

/// Why no camera could be chosen.
public enum CameraResolutionFailure: Sendable, Equatable {
    /// This Mac has no camera right now.
    case noCameras
    /// The preferred camera is not connected (and no fallback applies).
    case missing
    /// The camera to use is the built-in one and the lid is closed.
    case lidClosed
}

/// Which camera to use.
public enum CameraDeviceResolution: Sendable, Equatable {
    /// Use this camera. `isFallback` is true when it stands in for a preferred camera that is not connected.
    case use(CameraDeviceInfo, isFallback: Bool)
    case unavailable(CameraResolutionFailure)

    /// The camera to use, if any.
    public var device: CameraDeviceInfo? {
        if case .use(let info, _) = self { return info }
        return nil
    }
}

/// Picks the camera to capture from. Pure.
///
/// - A preferred uniqueID that is connected wins.
/// - No preference means the built-in camera. A Mac without one (desktop Macs) uses the first camera, but a
///   closed lid never silently moves to another camera: calibrations are per camera, and the user chooses.
/// - A preferred camera that is not connected falls back to the built-in camera when `fallbackToBuiltIn`
///   (reported as a fallback so the runtime can pick the matching calibration); it switches back as soon as
///   the preferred camera reappears.
/// Sightline never follows `AVCaptureDevice.systemPreferredCamera`, which is nil until the run loop runs and
/// changes by itself (for example when an iPhone is mounted).
public enum CameraDeviceResolver {
    /// - Parameters:
    ///   - devices: connected cameras (duplicates by uniqueID are ignored).
    ///   - lidClosed: the laptop lid is closed (from IORegistry), when known.
    ///   - knownBuiltInIDs: uniqueIDs seen as built-in earlier in this run, to recognize a preferred built-in
    ///     camera that disappeared because the lid closed.
    public static func resolve(
        preferredUniqueID: String?, devices: [CameraDeviceInfo], fallbackToBuiltIn: Bool = true,
        lidClosed: Bool = false, knownBuiltInIDs: Set<String> = []
    ) -> CameraDeviceResolution {
        let devices = deduplicated(devices)
        let builtIn = devices.first { $0.kind == .builtIn }
        if let preferred = preferredUniqueID {
            if let match = devices.first(where: { $0.uniqueID == preferred }) { return .use(match, isFallback: false) }
            if lidClosed && knownBuiltInIDs.contains(preferred) { return .unavailable(.lidClosed) }
            if fallbackToBuiltIn, let builtIn { return .use(builtIn, isFallback: true) }
            return .unavailable(devices.isEmpty ? .noCameras : .missing)
        }
        if let builtIn { return .use(builtIn, isFallback: false) }
        if lidClosed { return .unavailable(.lidClosed) }
        if let first = devices.first { return .use(first, isFallback: false) }
        return .unavailable(.noCameras)
    }

    /// Devices with duplicate uniqueIDs removed, keeping the first occurrence and the order.
    public static func deduplicated(_ devices: [CameraDeviceInfo]) -> [CameraDeviceInfo] {
        var seen = Set<String>()
        return devices.filter { seen.insert($0.uniqueID).inserted }
    }
}
