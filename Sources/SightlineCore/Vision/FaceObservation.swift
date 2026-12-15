import CoreGraphics
import Foundation

/// What the platform's Vision adapter extracts from one camera frame, before any modelling. Numbers only:
/// the pixel buffer is released as soon as this is built.
///
/// All points and rects use normalized coordinates of the unmirrored camera image with the origin at the
/// TOP-LEFT (x right, y down, 0…1). The adapter converts from Vision's bottom-left convention.
public struct FrameObservation: Sendable, Equatable {
    /// Capture time (presentation timestamp converted to uptime seconds).
    public var t: Timestamp
    /// Pixel size of the analysed image, so normalized values can be turned into pixels.
    public var imageWidth: Int
    public var imageHeight: Int
    public var faces: [FaceObservationData]
    /// A system video effect (Reactions, Center Stage reframing) was active; the frame should be skipped.
    public var effectActive: Bool

    public init(t: Timestamp, imageWidth: Int, imageHeight: Int, faces: [FaceObservationData], effectActive: Bool = false) {
        self.t = t
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.faces = faces
        self.effectActive = effectActive
    }
}

/// One detected face.
public struct FaceObservationData: Sendable, Equatable {
    /// Face bounding box (normalized, top-left origin).
    public var boundingBox: CGRect
    /// Head rotation from VNDetectFaceRectanglesRequest revision 3, radians, as reported by Vision
    /// (sign conventions are normalized by FeatureExtractor, not here).
    public var roll: Double?
    public var yaw: Double?
    public var pitch: Double?
    /// Vision face detection confidence, 0–1.
    public var confidence: Double
    public var landmarks: FaceLandmarkPoints?

    public init(boundingBox: CGRect, roll: Double? = nil, yaw: Double? = nil, pitch: Double? = nil,
                confidence: Double = 1, landmarks: FaceLandmarkPoints? = nil) {
        self.boundingBox = boundingBox
        self.roll = roll
        self.yaw = yaw
        self.pitch = pitch
        self.confidence = confidence
        self.landmarks = landmarks
    }
}

/// Landmark regions from VNDetectFaceLandmarksRequest (76-point constellation), in normalized image
/// coordinates with a top-left origin. "Left" and "right" are Vision's names, kept as reported.
public struct FaceLandmarkPoints: Sendable, Equatable {
    public var leftEye: [CGPoint]
    public var rightEye: [CGPoint]
    public var leftPupil: CGPoint?
    public var rightPupil: CGPoint?
    public var faceContour: [CGPoint]
    /// Mean per-point precision estimate for each eye region (smaller = more precise), if Vision provided it.
    public var leftEyePrecision: Double?
    public var rightEyePrecision: Double?
    /// Overall landmark confidence, 0–1.
    public var confidence: Double

    public init(leftEye: [CGPoint], rightEye: [CGPoint], leftPupil: CGPoint?, rightPupil: CGPoint?,
                faceContour: [CGPoint] = [], leftEyePrecision: Double? = nil, rightEyePrecision: Double? = nil,
                confidence: Double = 1) {
        self.leftEye = leftEye
        self.rightEye = rightEye
        self.leftPupil = leftPupil
        self.rightPupil = rightPupil
        self.faceContour = faceContour
        self.leftEyePrecision = leftEyePrecision
        self.rightEyePrecision = rightEyePrecision
        self.confidence = confidence
    }
}
