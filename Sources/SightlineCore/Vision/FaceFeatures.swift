import Foundation

/// Numbers extracted from one camera frame for the tracked face. This is everything Sightline keeps from
/// a frame: the pixel buffer is released as soon as these are computed.
///
/// Image coordinates are normalized to the (unmirrored) camera image: origin top-left, x right, y down,
/// both in 0…1.
public struct FaceFeatures: Codable, Sendable, Equatable {
    public var t: Timestamp
    /// Head rotation from Vision, radians.
    public var yaw: Double
    public var pitch: Double
    public var roll: Double
    /// Centre of the face bounding box.
    public var faceX: Double
    public var faceY: Double
    /// Face bounding-box width as a fraction of image width (a distance proxy: bigger = closer).
    public var faceWidth: Double
    /// Inter-pupil distance as a fraction of image width (0 when unavailable).
    public var ipd: Double
    /// Pupil offset in the eye-corner (canthus) frame, averaged over both eyes with width/quality weights,
    /// in units of the corner distance: 0 = midway between the corners, positive = image-right / image-down.
    /// Roll- and distance-invariant (see FeatureExtractor).
    public var eyeH: Double
    public var eyeV: Double
    /// Eye aspect ratio (height / width of the eye contour), averaged; drops sharply during blinks.
    public var eyeOpenness: Double
    /// 0–1 reliability of the eye measurements (eye size, symmetry, landmark confidence).
    public var eyeQuality: Double
    /// Vision face detection confidence, 0–1.
    public var faceConfidence: Double
    /// Vision landmark confidence, 0–1.
    public var landmarkConfidence: Double
    public var isBlink: Bool

    public init(
        t: Timestamp, yaw: Double, pitch: Double, roll: Double = 0, faceX: Double = 0.5, faceY: Double = 0.5,
        faceWidth: Double = 0.25, ipd: Double = 0.1, eyeH: Double = 0, eyeV: Double = 0,
        eyeOpenness: Double = 0.3, eyeQuality: Double = 1, faceConfidence: Double = 1,
        landmarkConfidence: Double = 1, isBlink: Bool = false
    ) {
        self.t = t
        self.yaw = yaw
        self.pitch = pitch
        self.roll = roll
        self.faceX = faceX
        self.faceY = faceY
        self.faceWidth = faceWidth
        self.ipd = ipd
        self.eyeH = eyeH
        self.eyeV = eyeV
        self.eyeOpenness = eyeOpenness
        self.eyeQuality = eyeQuality
        self.faceConfidence = faceConfidence
        self.landmarkConfidence = landmarkConfidence
        self.isBlink = isBlink
    }
}
