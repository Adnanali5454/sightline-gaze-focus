import Foundation
import ObjCTry
import os

/// Runs AVFoundation mutators through the Objective-C exception shim, so a misuse exception (unsupported
/// format or frame duration, mirroring while auto-adjust is on, start inside begin/commitConfiguration, ...)
/// becomes a logged failure instead of terminating the app.
/// The block runs synchronously on the calling thread and is not retained.
enum AVGuard {
    /// Runs `body`; returns false (and logs `what`) if it raised an Objective-C exception.
    @discardableResult
    static func perform(_ what: StaticString, _ body: () -> Void) -> Bool {
        do {
            try ObjCTry.perform(body)
            return true
        } catch {
            Log.camera.error("\(what, privacy: .public) raised: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Runs a throwing AVFoundation call; returns its NSError code (or -1 for an Objective-C exception) on
    /// failure, nil on success.
    static func performThrowing(_ what: StaticString, _ body: () throws -> Void) -> Int? {
        var thrown: (any Error)?
        do {
            try ObjCTry.perform {
                do { try body() } catch { thrown = error }
            }
        } catch {
            Log.camera.error("\(what, privacy: .public) raised: \(error.localizedDescription, privacy: .public)")
            return -1
        }
        if let thrown {
            let code = (thrown as NSError).code
            Log.camera.error("\(what, privacy: .public) failed (\(code)): \(thrown.localizedDescription, privacy: .public)")
            return code
        }
        return nil
    }
}
