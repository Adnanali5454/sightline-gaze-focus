import CoreGraphics
import Foundation
import Testing
@testable import SightlineCore

/// Developer check against a real calibration (numbers only), skipped unless SIGHTLINE_CALIBRATION points to
/// a calibration.json. Prints leave-one-target-out zone scores for the current feature set.
@Suite("Real calibration (optional)")
struct RealCalibrationTests {
    @Test func scoresOnRealCalibration() throws {
        guard let path = ProcessInfo.processInfo.environment["SIGHTLINE_CALIBRATION"] else { return }
        struct Store: Decodable { var profiles: [String: CalibrationProfile] }
        let store = try DataDirectory.decoder.decode(Store.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        for profile in store.profiles.values {
            let layout = DisplayLayout(displays: profile.displays.map {
                DisplayDescriptor(key: $0.key, displayID: 0, name: $0.name, frame: CGRect(origin: .zero, size: $0.size), isBuiltin: $0.isBuiltin)
            }, separateSpaces: true)
            let output = try #require(ModelTrainer.train(poses: profile.poses, targets: profile.targets, layout: layout))
            for (zone, score) in output.quality.zoneScores.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                print("REAL \(zone.rawValue.prefix(24)): \(String(format: "%.1f", score))  (was \(String(format: "%.1f", profile.quality.zoneScores[zone] ?? -1)))")
            }
        }
    }
}
