import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import SightlineCore
import Vision
import os

// VERIFY: roll ~0 for an upright head with orientation .up, and the signs of yaw/pitch for this unmirrored
// front camera (turning to the user's right, nodding down) before FeatureExtractor relies on them.
// VERIFY: precisionEstimatesPerPoint semantics (assumed: smaller = more precise) and landmark confidence range.

/// Per-frame face analysis with Vision: every face's box and head rotation, plus eye landmarks for one face.
///
/// Pipeline, chosen as the cheapest one that is still correct at 15 fps:
/// 1. `VNDetectFaceRectanglesRequest` revision 3 on every frame, for every face's box and continuous roll,
///    yaw and pitch (earlier revisions report yaw in discrete bins and no pitch).
/// 2. `VNDetectFaceLandmarksRequest` revision 3 with the 76-point constellation (the only one with pupils
///    and per-point precision estimates), fed with ONE observation from step 1 through
///    `inputFaceObservations`; its result is a copy of that observation (same box and angles) plus
///    landmarks. Without an input observation (nil or empty) the landmarks request runs face detection a
///    second time; with all faces it would pay for people who are not the user. The face chosen is the one
///    continuing the previous frame's (or the runtime's hinted) face, otherwise the largest
///    (`FaceTargetSelector`), so a person walking behind cannot take over.
/// 3. One long-lived `VNSequenceRequestHandler` and long-lived request objects: no per-frame allocation of
///    handlers or models. The handler holds the pixel buffer only for the duration of each `perform` call
///    (VNRequestHandler.h), and nothing here keeps a buffer, image or crop afterwards.
///
/// Measured on this Mac (M3 Pro, release build, synthetic 1280x720 frames, CPU time per frame): step 1 alone
/// about 1.8 ms; steps 1 + 2 with one face about 4.1 ms (about 6% of one core at 15 fps); both requests in a
/// single `perform` call 5.6 ms (detection runs twice); a per-frame VNImageRequestHandler costs the same as
/// the sequence handler; a 640x360 buffer saves under 10%. The first call of a process also loads the models
/// (about 150 ms).
///
/// Orientation: buffers are passed as `.up`. The capture connection is pinned to unmirrored landscape (no
/// rotation), so image coordinates are the camera's own: x to the right of the camera image as the camera
/// sees it (the user's left), y down after conversion to top-left coordinates. A portrait-mounted
/// Continuity iPhone would need another orientation; set `orientation` for it.
///
/// Not thread-safe: use from one serial queue (the camera's video queue).
public final class FaceAnalyzer {
    /// Result of analysing one frame.
    public struct Result: Sendable {
        /// Faces in normalized top-left image coordinates; only one carries landmarks.
        public var faces: [FaceObservationData]
        /// A Vision request failed on this frame (faces may be missing or lack landmarks).
        public var failed: Bool
        /// Time spent in Vision for this frame.
        public var milliseconds: Double
    }

    /// Orientation passed to Vision. `.up` for the unmirrored landscape buffers the camera delivers.
    public var orientation: CGImagePropertyOrientation = .up
    /// Average Vision time per analysed frame (exponential moving average), milliseconds. Excludes the first
    /// frame, which also loads the models (about 150 ms once per process).
    public private(set) var averageMilliseconds: Double = 0
    /// Vision time of the first analysed frame, including model loading.
    public private(set) var firstFrameMilliseconds: Double?
    /// Frames analysed so far.
    public private(set) var analyzedFrames = 0
    /// Frames on which a Vision request failed.
    public private(set) var failedFrames = 0

    private let handler = VNSequenceRequestHandler()
    private let rectangles: VNDetectFaceRectanglesRequest
    private let landmarks: VNDetectFaceLandmarksRequest
    /// Top-left box of the face that got landmarks on the previous frame.
    private var previousLandmarkFace: CGRect?

    /// Creates the requests (revision 3, 76-point landmarks); Vision loads its models on the first frame.
    public init() {
        rectangles = VNDetectFaceRectanglesRequest()
        rectangles.revision = VNDetectFaceRectanglesRequestRevision3
        landmarks = VNDetectFaceLandmarksRequest()
        landmarks.revision = VNDetectFaceLandmarksRequestRevision3
        landmarks.constellation = .constellation76Points
    }

    /// Analyses one frame synchronously. `preferredFace` (normalized, top-left) is the face the caller is
    /// tracking; it takes priority over this analyzer's own frame-to-frame continuity. With `landmarks` false
    /// only step 1 runs (about half the cost; boxes and head pose only).
    public func analyze(_ pixelBuffer: CVPixelBuffer, preferredFace: CGRect? = nil, landmarks includeLandmarks: Bool = true) -> Result {
        let start = ProcessInfo.processInfo.systemUptime
        var failed = false
        var faces: [FaceObservationData] = []
        do {
            try handler.perform([rectangles], on: pixelBuffer, orientation: orientation)
            let detected = rectangles.results ?? []
            let boxes = detected.map { VisionCoordinates.topLeftRect(fromVision: $0.boundingBox) }
            faces = zip(detected, boxes).map { observation, box in
                FaceObservationData(
                    boundingBox: box, roll: observation.roll?.doubleValue, yaw: observation.yaw?.doubleValue,
                    pitch: observation.pitch?.doubleValue, confidence: Double(observation.confidence))
            }
            // Never run the landmarks request with an empty input: it would then detect faces again by itself.
            if includeLandmarks, let target = FaceTargetSelector.select(boxes, previous: preferredFace ?? previousLandmarkFace) {
                previousLandmarkFace = boxes[target]
                landmarks.inputFaceObservations = [detected[target]]
                defer { landmarks.inputFaceObservations = nil }
                do {
                    try handler.perform([landmarks], on: pixelBuffer, orientation: orientation)
                    if let observation = landmarks.results?.first, let points = observation.landmarks {
                        faces[target].landmarks = Self.landmarkPoints(points, visionFaceBox: observation.boundingBox)
                    }
                } catch {
                    failed = true
                    logFailure("face landmarks", error)
                }
            }
        } catch {
            failed = true
            logFailure("face rectangles", error)
        }
        let milliseconds = (ProcessInfo.processInfo.systemUptime - start) * 1000
        analyzedFrames += 1
        if failed { failedFrames += 1 }
        switch analyzedFrames {
        case 1: firstFrameMilliseconds = milliseconds
        case 2: averageMilliseconds = milliseconds
        default: averageMilliseconds += 0.1 * (milliseconds - averageMilliseconds)
        }
        return Result(faces: faces, failed: failed, milliseconds: milliseconds)
    }

    /// Forgets which face was followed (after a camera restart or change).
    public func resetTracking() {
        previousLandmarkFace = nil
    }

    /// Converts Vision landmarks (points relative to the face box, bottom-left origin) to image points.
    static func landmarkPoints(_ landmarks: VNFaceLandmarks2D, visionFaceBox: CGRect) -> FaceLandmarkPoints {
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            guard let region else { return [] }
            return region.normalizedPoints.map { VisionCoordinates.imagePoint($0, inFace: visionFaceBox) }
        }
        func centroid(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
            let p = points(region)
            guard !p.isEmpty else { return nil }
            let n = CGFloat(p.count)
            return CGPoint(x: p.reduce(0) { $0 + $1.x } / n, y: p.reduce(0) { $0 + $1.y } / n)
        }
        /// Mean per-point precision estimate over the eye contour and its pupil (76-point constellation only).
        func precision(_ regions: VNFaceLandmarkRegion2D?...) -> Double? {
            let values = regions.flatMap { region -> [Double] in
                region?.precisionEstimatesPerPoint?.map { Double($0) } ?? []
            }.filter(\.isFinite)
            guard !values.isEmpty else { return nil }
            return values.reduce(0, +) / Double(values.count)
        }
        return FaceLandmarkPoints(
            leftEye: points(landmarks.leftEye), rightEye: points(landmarks.rightEye),
            leftPupil: centroid(landmarks.leftPupil), rightPupil: centroid(landmarks.rightPupil),
            faceContour: points(landmarks.faceContour),
            leftEyePrecision: precision(landmarks.leftEye, landmarks.leftPupil),
            rightEyePrecision: precision(landmarks.rightEye, landmarks.rightPupil),
            confidence: Double(landmarks.confidence))
    }

    /// Logs the first failure and then every 100th, so a persistent failure cannot flood the log.
    private func logFailure(_ what: StaticString, _ error: any Error) {
        guard failedFrames % 100 == 0 else { return }
        Log.vision.error("\(what, privacy: .public) request failed (\(self.failedFrames + 1) so far): \(error.localizedDescription, privacy: .public)")
    }
}
