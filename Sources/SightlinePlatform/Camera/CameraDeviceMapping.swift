import AVFoundation
import CoreMedia
import SightlineCore

/// Converts AVFoundation capture objects into SightlineCore value snapshots.
enum CameraDeviceMapping {
    /// Transport type of built-in devices ('bltn').
    static let builtInTransport: Int32 = 0x626C_746E

    /// Identity and label of a device.
    static func info(for device: AVCaptureDevice) -> CameraDeviceInfo {
        CameraDeviceInfo(uniqueID: device.uniqueID, modelID: device.modelID, name: device.localizedName, kind: kind(of: device))
    }

    /// Built-in, Continuity, external or other. Never uses `position`: every Mac camera reports .unspecified.
    static func kind(of device: AVCaptureDevice) -> CameraDeviceKind {
        if device.isContinuityCamera || device.deviceType == .continuityCamera { return .continuity }
        if device.transportType == builtInTransport || device.deviceType == .builtInWideAngleCamera { return .builtIn }
        if device.deviceType == .external { return .external }
        return .other
    }

    /// Value snapshots of `device.formats`, indexed by position.
    static func formatSnapshots(of device: AVCaptureDevice) -> [CameraFormatSnapshot] {
        device.formats.enumerated().map { index, format in snapshot(of: format, index: index) }
    }

    static func snapshot(of format: AVCaptureDevice.Format, index: Int) -> CameraFormatSnapshot {
        let description = format.formatDescription
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        let ranges = format.videoSupportedFrameRateRanges.map {
            CameraFrameRateRange(minFPS: $0.minFrameRate, maxFPS: $0.maxFrameRate)
        }
        return CameraFormatSnapshot(
            index: index, width: Int(dimensions.width), height: Int(dimensions.height),
            pixelFormat: CMFormatDescriptionGetMediaSubType(description), frameRateRanges: ranges)
    }

    /// The frame duration for a FormatSelector choice, taken from the range's own CMTime where possible.
    static func frameDuration(_ choice: FrameDurationChoice, in range: AVFrameRateRange) -> CMTime {
        switch choice {
        case .rangeMinimumRate: return range.maxFrameDuration
        case .rangeMaximumRate: return range.minFrameDuration
        case .exact(let fps): return CMTime(seconds: 1 / max(fps, 0.1), preferredTimescale: 1_000_000)
        }
    }

    static func authorization(_ status: AVAuthorizationStatus) -> CameraAuthorization {
        switch status {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }
}
