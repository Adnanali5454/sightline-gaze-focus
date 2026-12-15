import CoreGraphics
import Foundation
@testable import SightlineCore

/// Builds Vision-like observations (face box, pose, eye contours, pupils) whose features are known, so the
/// real FeatureExtractor and GazePipeline can be exercised without a camera.
enum SyntheticObservations {
    static let imageWidth = 1280
    static let imageHeight = 720

    /// An observation whose extracted features match `f` (yaw/pitch/roll, face position/size, pupil offsets,
    /// openness). `confidence` is the face confidence.
    static func observation(for f: FaceFeatures, extraFaces: [CGRect] = []) -> FrameObservation {
        FrameObservation(t: f.t, imageWidth: imageWidth, imageHeight: imageHeight,
                         faces: [face(for: f)] + extraFaces.map { FaceObservationData(boundingBox: $0, roll: 0, yaw: 0.3, pitch: 0.1, confidence: 0.95) })
    }

    static func face(for f: FaceFeatures) -> FaceObservationData {
        let w = Double(imageWidth), h = Double(imageHeight)
        let faceWidthPx = f.faceWidth * w
        let center = (f.faceX * w, f.faceY * h)
        let eyeWidth = 0.2 * faceWidthPx
        let cosR = cos(f.roll), sinR = sin(f.roll)
        func rotate(_ x: Double, _ y: Double) -> (Double, Double) { (x * cosR - y * sinR, x * sinR + y * cosR) }
        func eye(side: Double) -> ([CGPoint], CGPoint) {
            let (ox, oy) = rotate(side * 0.2 * faceWidthPx, -0.12 * faceWidthPx)
            let cx = center.0 + ox, cy = center.1 + oy
            var contour: [CGPoint] = []
            for k in 0..<8 {
                let a = Double(k) / 8 * 2 * Double.pi
                let (px, py) = rotate(0.5 * eyeWidth * cos(a), 0.5 * eyeWidth * f.eyeOpenness * sin(a))
                contour.append(CGPoint(x: (cx + px) / w, y: (cy + py) / h))
            }
            let (dx, dy) = rotate(f.eyeH * eyeWidth, f.eyeV * eyeWidth)
            return (contour, CGPoint(x: (cx + dx) / w, y: (cy + dy) / h))
        }
        let (leftContour, leftPupil) = eye(side: -1)
        let (rightContour, rightPupil) = eye(side: 1)
        let box = CGRect(x: f.faceX - f.faceWidth / 2, y: f.faceY - f.faceWidth * w / h / 2, width: f.faceWidth, height: f.faceWidth * w / h)
        return FaceObservationData(boundingBox: box, roll: f.roll, yaw: f.yaw, pitch: f.pitch, confidence: f.faceConfidence,
                                   landmarks: FaceLandmarkPoints(leftEye: leftContour, rightEye: rightContour, leftPupil: leftPupil,
                                                                 rightPupil: rightPupil, confidence: f.landmarkConfidence))
    }
}
