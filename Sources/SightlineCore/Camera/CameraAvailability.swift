import Foundation

/// What the platform should do to the capture session.
public enum CameraAction: Sendable, Equatable {
    /// Configure the session for the resolved camera if needed, then `startRunning`, and report the outcome
    /// with `CameraSessionEvent.started` or `.startFailed`.
    case startSession(attempt: Int)
    /// `stopRunning` (idempotent).
    case stopSession
}

/// Session outcomes and AVFoundation notifications, as reported by the platform.
public enum CameraSessionEvent: Sendable, Equatable {
    /// `startRunning` returned; `running` is AVCaptureSession.isRunning afterwards.
    case started(running: Bool)
    /// Configuration or `startRunning` failed; `code` is the NSError/AVError code when known.
    case startFailed(code: Int?)
    /// didStopRunning arrived although Sightline did not stop the session (sleep, lock, device loss).
    case stoppedUnexpectedly
    /// runtimeErrorNotification; `code` is the AVError code when known.
    case runtimeError(code: Int?)
    /// wasInterruptedNotification (the reason is not available on macOS).
    case interrupted
    /// interruptionEndedNotification: the session restarts by itself.
    case interruptionEnded
}

/// Frame arrival as seen by the frame processor since the last `startSession`.
public struct CameraFrameHealth: Sendable, Equatable {
    /// Frames delivered in this run, including warm-up frames.
    public var framesThisRun: Int
    /// Uptime of the latest delivered frame in this run.
    public var lastFrameAt: Timestamp?
    /// The black-frame detector currently reports a black image.
    public var isBlack: Bool

    public init(framesThisRun: Int = 0, lastFrameAt: Timestamp? = nil, isBlack: Bool = false) {
        self.framesThisRun = framesThisRun
        self.lastFrameAt = lastFrameAt
        self.isBlack = isBlack
    }
}

/// State of the camera Sightline should use, as far as availability goes.
public struct CameraDeviceCondition: Sendable, Equatable {
    /// Whether the camera to use is connected.
    public enum Presence: Sendable, Equatable {
        /// This Mac has no camera at all.
        case noCameras
        /// Cameras exist, but not the one to use.
        case missing
        case present
    }

    public var presence: Presence
    /// AVCaptureDevice.isSuspended (privacy shutter, or the lid of a notebook closed).
    public var suspended: Bool
    /// Another app is using the camera. Not an error by itself (macOS shares cameras), but failures while it
    /// is true are reported as `lockedByOther`, and it becoming false triggers an immediate retry.
    public var inUseByAnotherApplication: Bool
    /// The built-in camera is unusable because the lid is closed.
    public var lidClosed: Bool

    public init(presence: Presence, suspended: Bool = false, inUseByAnotherApplication: Bool = false, lidClosed: Bool = false) {
        self.presence = presence
        self.suspended = suspended
        self.inUseByAnotherApplication = inUseByAnotherApplication
        self.lidClosed = lidClosed
    }

    /// No camera at all.
    public static let noCameras = CameraDeviceCondition(presence: .noCameras)
    /// A connected, usable camera.
    public static let present = CameraDeviceCondition(presence: .present)

    /// The session can be started with this camera.
    public var isUsable: Bool { presence == .present && !suspended && !lidClosed }
}

/// Decides when the capture session runs, retries failures with backoff, and derives the camera status.
/// Pure: every input carries an injected uptime `now`, and every output is a `CameraAction` for the platform
/// to execute (then report back with `handle(_:at:)`).
///
/// - The session runs only while it is wanted, authorized, not stopped by the system (lock, sleep, pause,
///   remote input) and the camera is present, not suspended and not behind a closed lid.
/// - Failures (start errors, no first frame within 3 s, no frame for 3 s at 15 fps or 5 s at 5 fps,
///   unexpected stops, runtime errors, interruptions longer than 30 s) stop the session and retry after
///   1, 2, 4, 8, 16, 30, then 60 s. The count resets after 10 s of healthy frames, on a fresh `start`, on a
///   camera change and after a system stop.
/// - Positive events (camera reconnected or unsuspended, lid opened, the other app released the camera,
///   permission granted, unlock/wake/resume) retry at once instead of waiting out the backoff. Unlock and
///   wake are debounced by `resumeDelay`.
/// - A black image (reported by the frame processor after 2 s) causes at most one restart per healthy
///   period, never a restart loop.
public struct CameraAvailability: Sendable, Equatable {
    /// Timings of the watchdogs, retries and debounce.
    public struct Configuration: Sendable, Equatable {
        /// Delay before retry n (1-based); the last value repeats.
        public var backoff: [Double] = [1, 2, 4, 8, 16, 30, 60]
        /// Healthy running time after which the failure count resets.
        public var healthyResetAfter: Double = 10
        /// Maximum time from `startRunning` returning to the first frame.
        public var firstFrameTimeout: Double = 3
        /// Maximum gap between frames while running at a normal target rate.
        public var stallTimeout: Double = 3
        /// Maximum gap between frames when the target rate is below `slowRateThreshold`.
        public var slowStallTimeout: Double = 5
        /// Target rates below this use `slowStallTimeout`.
        public var slowRateThreshold: Double = 10
        /// Restarts allowed for a black image before the status just stays `black`.
        public var blackRestartLimit = 1
        /// An interruption lasting longer than this counts as a failure.
        public var interruptionTimeout: Double = 30
        /// Debounce before restarting after unlock or wake.
        public var resumeDelay: Double = 0.5

        /// The defaults.
        public init() {}
    }

    enum Phase: Sendable, Equatable {
        /// Session stopped; starts when conditions allow (and `resumeNotBefore` has passed).
        case idle
        /// Session stopped after a failure; retries at `until`.
        case waiting(until: Timestamp)
        /// `startSession` issued; awaiting `.started` / `.startFailed`.
        case starting(since: Timestamp)
        /// `startRunning` returned; no frame yet.
        case awaitingFirstFrame(since: Timestamp)
        case running(since: Timestamp)
        /// Interrupted by the system; it restarts by itself when the interruption ends.
        case interrupted(since: Timestamp)
    }

    public var configuration: Configuration

    /// The runtime wants the camera on.
    public private(set) var wanted = false
    public private(set) var authorization: CameraAuthorization = .notDetermined
    /// State of the camera to use.
    public private(set) var device: CameraDeviceCondition = .noCameras
    /// Reasons Sightline currently keeps the camera off (empty = none).
    public private(set) var stopReasons: Set<CameraStopReason> = []
    /// The frame gate's target rate (only affects the stall timeout here).
    public private(set) var targetFPS: Double = 15
    /// Failures since the last reset; decides the next backoff delay.
    public private(set) var consecutiveFailures = 0
    /// What went wrong most recently (kept until the next reset, for the status).
    public private(set) var lastFailure: CameraFailure?
    /// The running session delivers a black image.
    public private(set) var isBlack = false

    private(set) var phase: Phase = .idle
    private var blackRestarts = 0
    private var healthySince: Timestamp?
    private var resumeNotBefore: Timestamp = -.infinity

    /// A machine that is off: not wanted, permission unknown, no camera.
    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: - Outputs

    /// The status to show.
    public var state: CameraState {
        guard wanted else { return .off }
        guard authorization == .authorized else { return .unauthorized }
        if let reason = CameraStopReason.allCases.first(where: stopReasons.contains) { return .stoppedBySystem(reason) }
        if device.lidClosed { return .unavailable(.lidClosed) }
        switch device.presence {
        case .noCameras: return .noDevice
        case .missing: return .unavailable(.disconnected)
        case .present: if device.suspended { return .unavailable(.suspended) }
        }
        switch phase {
        case .idle, .starting, .awaitingFirstFrame:
            return .starting(attempt: consecutiveFailures + 1)
        case .waiting:
            switch lastFailure {
            case .lockedByOther: return .unavailable(.lockedByOther)
            case .startFailed: return .starting(attempt: consecutiveFailures + 1)
            default: return .stalled
            }
        case .running:
            return isBlack ? .black : .running
        case .interrupted:
            return .unavailable(.lockedByOther)
        }
    }

    /// When the pending retry is due, while waiting after a failure.
    public var retryAt: Timestamp? {
        if case .waiting(let until) = phase { return until }
        return nil
    }

    /// The machine believes the session is (being) started.
    public var isSessionActive: Bool {
        switch phase {
        case .starting, .awaitingFirstFrame, .running, .interrupted: return true
        case .idle, .waiting: return false
        }
    }

    /// Whether `tick` must be called periodically (watchdogs, retries, debounced resume).
    public var needsTicks: Bool {
        guard wanted else { return false }
        if phase == .idle { return canRun }
        return true
    }

    /// Frame gap that counts as a stall at the current target rate.
    public var stallTimeout: Double {
        targetFPS < configuration.slowRateThreshold ? configuration.slowStallTimeout : configuration.stallTimeout
    }

    var canRun: Bool { wanted && authorization == .authorized && stopReasons.isEmpty && device.isUsable }

    // MARK: - Inputs

    /// The runtime wants the camera on (`start`) or off (`stop`). Asking again while wanted retries now.
    public mutating func setWanted(_ wanted: Bool, at now: Timestamp) -> [CameraAction] {
        if wanted {
            if self.wanted {
                retryNow(now)
            } else {
                self.wanted = true
                clearFailures()
            }
        } else {
            self.wanted = false
        }
        return reconcile(at: now)
    }

    /// Camera permission changed (or was re-read). Being granted permission clears the failure count.
    public mutating func setAuthorization(_ authorization: CameraAuthorization, at now: Timestamp) -> [CameraAction] {
        let granted = authorization == .authorized && self.authorization != .authorized
        self.authorization = authorization
        if granted { clearFailures() }
        return reconcile(at: now)
    }

    /// Updates the state of the camera to use (same camera; see `deviceChanged` for a different one).
    public mutating func setDevice(_ condition: CameraDeviceCondition, at now: Timestamp) -> [CameraAction] {
        let old = device
        device = condition
        let positive = (old.presence != .present && condition.presence == .present)
            || (old.suspended && !condition.suspended)
            || (old.inUseByAnotherApplication && !condition.inUseByAnotherApplication)
            || (old.lidClosed && !condition.lidClosed)
        if positive { retryNow(now) }
        return reconcile(at: now)
    }

    /// A different camera (or a new instance of it after a reconnect) must be configured: stops a running
    /// session and starts again at once with a fresh failure count.
    public mutating func deviceChanged(to condition: CameraDeviceCondition, at now: Timestamp) -> [CameraAction] {
        let wasActive = isSessionActive
        device = condition
        phase = .idle
        clearFailures()
        return (wasActive ? [.stopSession] : []) + reconcile(at: now)
    }

    /// Lock, sleep, pause or remote input began (`active`) or ended.
    public mutating func setStopReason(_ reason: CameraStopReason, active: Bool, at now: Timestamp) -> [CameraAction] {
        if active {
            stopReasons.insert(reason)
        } else if stopReasons.remove(reason) != nil, stopReasons.isEmpty {
            if reason == .lock || reason == .sleep { resumeNotBefore = now + configuration.resumeDelay }
            clearFailures()
        }
        return reconcile(at: now)
    }

    /// The frame gate's target rate (changes the stall timeout only; no restart).
    public mutating func setTargetFPS(_ fps: Double) {
        targetFPS = fps
    }

    /// Reports the outcome of a `startSession` or an AVFoundation notification.
    public mutating func handle(_ event: CameraSessionEvent, at now: Timestamp) -> [CameraAction] {
        switch event {
        case .started(let running):
            guard case .starting = phase else { return [] }
            guard running else { return fail(.startFailed, at: now) }
            phase = .awaitingFirstFrame(since: now)
            return []
        case .startFailed(let code):
            guard case .starting = phase else { return [] }
            return fail(Self.isLockedByOther(code) ? .lockedByOther : .startFailed, at: now)
        case .stoppedUnexpectedly:
            switch phase {
            case .awaitingFirstFrame, .running: return fail(.stoppedUnexpectedly, at: now)
            default: return []
            }
        case .runtimeError(let code):
            let locked = Self.isLockedByOther(code)
            guard isSessionActive else {
                // A late error for a start that already failed still tells us why.
                if locked, case .waiting = phase { lastFailure = .lockedByOther }
                return []
            }
            return fail(locked ? .lockedByOther : .runtimeError, at: now)
        case .interrupted:
            switch phase {
            case .awaitingFirstFrame, .running:
                phase = .interrupted(since: now)
                healthySince = nil
            default:
                break
            }
            return []
        case .interruptionEnded:
            guard case .interrupted = phase else { return [] }
            phase = .awaitingFirstFrame(since: now)
            return []
        }
    }

    /// Advances watchdogs and retries. Call about twice a second while `needsTicks`, and right after the first
    /// frame of a run.
    public mutating func tick(_ health: CameraFrameHealth, at now: Timestamp) -> [CameraAction] {
        if case .awaitingFirstFrame(let since) = phase {
            if health.framesThisRun > 0 {
                phase = .running(since: now)
            } else if now - since >= configuration.firstFrameTimeout {
                return fail(.noFirstFrame, at: now)
            }
        }
        switch phase {
        case .running(let since):
            let last = health.lastFrameAt ?? since
            if now - Swift.max(last, since) >= stallTimeout {
                return fail(.stalled, at: now)
            }
            if health.isBlack {
                isBlack = true
                healthySince = nil
                if blackRestarts < configuration.blackRestartLimit {
                    blackRestarts += 1
                    lastFailure = .blackImage
                    phase = .starting(since: now)
                    return [.stopSession, .startSession(attempt: consecutiveFailures + 1)]
                }
            } else {
                isBlack = false
                let healthy = healthySince ?? now
                healthySince = healthy
                if now - healthy >= configuration.healthyResetAfter { clearFailures(keepHealthy: true) }
            }
        case .interrupted(let since):
            if now - since >= configuration.interruptionTimeout { return fail(.interruptedTooLong, at: now) }
        case .idle, .waiting, .starting, .awaitingFirstFrame:
            break
        }
        return reconcile(at: now)
    }

    /// AVError codes meaning another client holds the device: -11815 DeviceInUseByAnotherApplication,
    /// -11817 DeviceLockedForConfigurationByAnotherProcess.
    public static func isLockedByOther(_ code: Int?) -> Bool {
        code == -11815 || code == -11817
    }

    // MARK: - Internals

    private mutating func fail(_ kind: CameraFailure, at now: Timestamp) -> [CameraAction] {
        let wasActive = isSessionActive
        consecutiveFailures += 1
        switch kind {
        case .startFailed, .noFirstFrame, .stalled, .stoppedUnexpectedly, .runtimeError:
            lastFailure = device.inUseByAnotherApplication ? .lockedByOther : kind
        default:
            lastFailure = kind
        }
        healthySince = nil
        isBlack = false
        let delays = configuration.backoff.isEmpty ? [1] : configuration.backoff
        let delay = delays[Swift.min(consecutiveFailures, delays.count) - 1]
        phase = .waiting(until: now + delay)
        return (wasActive ? [.stopSession] : []) + reconcile(at: now)
    }

    private mutating func reconcile(at now: Timestamp) -> [CameraAction] {
        guard canRun else {
            let wasActive = isSessionActive
            phase = .idle
            isBlack = false
            healthySince = nil
            return wasActive ? [.stopSession] : []
        }
        switch phase {
        case .idle where now >= resumeNotBefore:
            return start(at: now)
        case .waiting(let until) where now >= until:
            return start(at: now)
        default:
            return []
        }
    }

    private mutating func start(at now: Timestamp) -> [CameraAction] {
        phase = .starting(since: now)
        return [.startSession(attempt: consecutiveFailures + 1)]
    }

    private mutating func retryNow(_ now: Timestamp) {
        if case .waiting = phase { phase = .waiting(until: now) }
    }

    private mutating func clearFailures(keepHealthy: Bool = false) {
        consecutiveFailures = 0
        lastFailure = nil
        blackRestarts = 0
        if !keepHealthy { healthySince = nil }
    }
}
