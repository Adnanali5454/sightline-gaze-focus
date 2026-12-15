# Claude Code Build Prompt: Sightline (gaze-driven focus for multi-monitor Macs)

Paste everything below the line into Claude Code, started in an empty folder (for example `~/Developer/Sightline`).

---

## 0. Role, mode and ground rules

You are a senior macOS engineer (Swift, AppKit, SwiftUI, AVFoundation, Vision, Accessibility/AX, CoreGraphics). You are building **Sightline**, a native macOS menu bar app that moves keyboard focus to the screen, window, or split pane the user is looking at, using the Mac's camera. It is a personal tool for one user with three displays, built to production quality.

Rules for this whole build:

1. **Work in stages.** Complete one milestone at a time (Section 9). At the end of each milestone: build, run tests, and give me a short status report (what works, what was verified and how, what is uncertain, what is next). Stop and wait for my go-ahead before starting the next milestone.
2. **Never fake verification.** If you cannot verify something (for example, it needs my camera, my face, or physical displays), say so plainly and tell me exactly what to test manually.
3. **Flag uncertainty.** Several macOS behaviors here are version-dependent or undocumented. When you rely on one, mark it in code with `// VERIFY:` and list it in your milestone report.
4. **Privacy is a hard requirement**, not a feature (Section 7).
5. **Keep business logic pure and testable.** Anything that makes decisions (classification, dwell, hysteresis, typing hold, mouse suppression) takes injected time and injected inputs, with no direct calls to system APIs, so it can be unit tested with simulated timelines.
6. Use Swift 6 with strict concurrency where practical. No third-party dependencies except where listed in Section 8.
7. Before writing code, read this entire prompt, then produce `PLAN.md` summarizing the architecture, your chosen file layout, and any risks you see. Wait for my approval of the plan.

## 1. What we are building (functional spec)

### 1.1 The problem
On macOS, keyboard focus stays in the last window clicked. With several displays, the user looks at another screen, starts typing, and the keystrokes land in the window they left. Sightline removes the "click first" step.

### 1.2 Core behaviors (v1 must have all of these)

**A. Screen switching (head pose)**
- Continuously estimate which display the user is facing from head yaw and pitch.
- When the user settles on a different display for longer than the **screen dwell delay** (default 300 ms, adjustable 100 to 1500 ms), move focus to that display.
- "Move focus to that display" means: bring forward the window the user is looking at on that display if it can be determined with confidence; otherwise the **last window the user used on that display** (per-display memory). Do it through Accessibility, with no synthetic click.
- Also move the mouse pointer onto that display (to the focused window's center, or to the last pointer position remembered for that display), so Spaces, Mission Control and newly opened windows follow the user.
- **Hysteresis:** a "head turn needed" setting (default 50%) sets where the boundary between two adjacent displays sits, and switching back requires a slightly larger turn than switching away (default extra margin 15% of the boundary width), so looking at a bezel does not ping-pong.
- **Off-screen rejection:** poses far from every calibrated display (looking down at a phone, at the ceiling, out a window) are ignored. Focus does not change.

**B. Window and split-pane focus within a display (eye position)**
- On by default, works with a single display too.
- Uses eye/pupil position on top of head pose to estimate a gaze point on the display.
- Browsers, chat apps, docs and every non-allowlisted app switch as **whole windows** only.
- Terminals and code editors on the **pane allowlist** get split-pane focus: iTerm2, Terminal, Ghostty, Warp, kitty, WezTerm, Hyper, VS Code, Cursor, Windsurf, VSCodium, Zed, Sublime Text, Xcode, JetBrains IDEs, Android Studio.
- **Pane dwell delay** (default 300 ms) before a pane takes focus.
- Pane focus goes through Accessibility first. Only if an app refuses AX focus for panes, fall back to a synthetic click at the pane's center, only inside allowlisted apps, and only if the "Allow click fallback" setting is on (default on, user can disable).

**C. "Smart, not twitchy" guards**
- **Typing hold:** while the user is typing, panes never change. For a configurable pause after the last keystroke (default 3 s) panes stay put. A screen switch is still allowed during the hold, but only after a longer dwell (default ~1 s).
- **Mouse priority:** while the mouse or trackpad is moving, clicking or scrolling, and for 1.5 s after, Sightline never moves focus or the pointer. Sightline's own pointer warps must not count as user mouse activity.
- **Lock and sleep:** stop the camera when the Mac locks, the screensaver starts, the displays sleep, or the system sleeps. Resume on unlock/wake.
- **Pause:** global shortcut ⇧⌘G (configurable) and a menu item toggle tracking. The menu bar icon reflects state (tracking, paused, no face, needs calibration, permission missing).

**D. Calibration**
- First-run and on-demand. For each display: a full-screen overlay shows a dot that moves through a grid (at minimum 9 points) plus extra points along every edge the display shares with a neighbor. About 20 s per display. The user follows the dot with their eyes and head naturally.
- Record feature vectors at each point (Section 3.3) after a short settle delay per point, discard outliers.
- Fit the models in Section 3.4. Show a quality score per display at the end, with a "Calibrate again" option.
- Moving closer to or farther from the camera must be compensated automatically (normalize by face size and inter-pupil distance).
- Calibrations are keyed by **display UUID** (not CGDirectDisplayID, which can change) and by camera unique ID.

**E. Learning from clicks (on by default, toggle in Settings)**
- The user looks where they click. Every user mouse-down becomes a weak labeled sample (feature vector at the time of the click, labeled with the click location and display). Feed it into the models with a lower weight than calibration samples and with time decay.
- **Drift detection:** keep a rolling per-display mismatch rate between the predicted display/region and actual clicks. If it crosses a threshold (for example 30% over the last 40 clicks on that display), post a local notification: accuracy dropped on <display name>, recalibrate. Never auto-recalibrate silently.

**F. Settings (SwiftUI window)**
Mirror these groups:
- *Switching screens:* screen dwell delay; head turn needed (boundary position %).
- *Within the same screen:* focus the window or pane I look at (on/off); pane dwell delay; allow click fallback (on/off); per-app pane mode overrides (Pane / Window only / Ignore).
- *While typing:* wait while I'm typing (on/off); typing pause (seconds); screen switch dwell during typing.
- *Camera:* camera picker (built-in, external, Continuity Camera); live preview toggle (preview only in the Settings window, never stored).
- *Extras:* show gaze dot overlay (debug aid); pause/resume shortcut recorder; learn from clicks (on/off); launch at login.
- *Diagnostics:* live readout of yaw, pitch, estimated gaze point, predicted display, confidence, FPS, CPU; "Reset learned data"; "Export calibration features (CSV, no images)".

**G. Menu bar**
Eye icon menu: status line (Facing: <display>, Tracking/Paused), Pause Tracking ⇧⌘G, Recalibrate…, Settings… ⌘,, Welcome Guide…, Quit.

**H. Onboarding (about 2 minutes)**
1. Explain and request Camera permission.
2. Explain and request Accessibility permission (open the right System Settings pane, poll `AXIsProcessTrusted()` and advance automatically when granted).
3. Calibrate each display.
4. Short "try it" step: turn to each screen and watch the menu bar status change.
Starts at login afterwards via `SMAppService.mainApp`.

### 1.3 Explicit non-goals for v1
No licensing, no accounts, no analytics, no network calls of any kind, no auto-update. (Stretch goals are in Section 10.)

## 2. Target environment

- macOS 14 Sonoma or later; Apple silicon primary, Intel should compile.
- The user runs **three displays**: a laptop's built-in display plus two external displays arranged as extended desktops. Treat the arrangement as arbitrary (side by side, stacked, laptop below). Read it live from `NSScreen.screens` / CoreGraphics and react to reconfiguration.
- Camera: the built-in FaceTime camera by default, but with three screens the best results come from a camera centered in front of the user. Support any `AVCaptureDevice` including external USB webcams and Continuity Camera (`AVCaptureDevice.DiscoverySession` with `.builtInWideAngleCamera`, `.external`, `.continuityCamera`).
- If the laptop is in clamshell mode the built-in camera is unavailable: detect this and prompt to choose another camera.

## 3. Architecture

Organize as a Swift package-backed Xcode app project:

```
Sightline/
  App/                      SightlineApp.swift (MenuBarExtra), AppDelegate, AppState
  Camera/                   CameraService (AVCaptureSession), CameraPicker
  Vision/                   PoseEstimator (Vision requests), FeatureExtractor, OneEuroFilter
  Calibration/              CalibrationSession, CalibrationOverlayWindow, CalibrationStore, GazeModel, ScreenClassifier
  Decision/                 FocusDecisionEngine (pure), ActivityMonitor (keyboard/mouse), Settings model
  Focus/                    DisplayTopology, WindowTracker (per-display memory), FocusController, PaneResolver, AppAdapters/
  Learning/                 ClickLearner, DriftDetector
  UI/                       SettingsView, OnboardingView, GazeDotOverlay, DiagnosticsView, MenuContent
  Support/                  Permissions, Hotkey, LoginItem, Logging, SystemEvents (lock/sleep)
Tests/                      DecisionEngineTests, GazeModelTests, ClassifierTests, TopologyTests, ReplayTests
Fixtures/                   recorded feature streams (numbers only) for replay tests
```

Data flow (one direction, each stage replaceable):

`CameraService` → frames (CVPixelBuffer, in memory) → `PoseEstimator` → `FaceFeatures` (numbers only; frame released immediately) → `OneEuroFilter` smoothing → `GazeModel` + `ScreenClassifier` → `GazeEstimate { displayUUID?, point?, confidence, offScreen }` → `FocusDecisionEngine` (with inputs from `ActivityMonitor`, settings, current focus state) → `FocusCommand` (`.focusDisplay`, `.focusWindow`, `.focusPane`, `.none`) → `FocusController` executes via AX.

### 3.1 Camera
- `AVCaptureSession`, preset 1280x720, frame rate capped at **15 fps** (set `activeVideoMinFrameDuration`), `alwaysDiscardsLateVideoFrames = true`, output on a dedicated serial queue with `.userInitiated` QoS.
- Never write frames to disk, never retain frames beyond the Vision call.
- Stop the session on lock, screensaver, display sleep, system sleep, and pause. Restart cleanly.

### 3.2 Vision
- `VNDetectFaceRectanglesRequest` with `revision = VNDetectFaceRectanglesRequestRevision3` for continuous roll, yaw and pitch (radians).
- `VNDetectFaceLandmarksRequest` (latest revision) fed with the face observation, for `leftPupil`, `rightPupil`, `leftEye`, `rightEye` contours and face contour.
- Run both in one `VNImageRequestHandler` per frame with correct orientation for the chosen camera (mirroring matters for front cameras).
- If multiple faces: track the largest / most central face and keep identity by bounding-box continuity so a person walking behind the user does not steal control.
- `// VERIFY:` measure real yaw/pitch noise on this hardware in Milestone 1 and report it; tune filter parameters from real numbers.

### 3.3 Features (per frame)
- Head: yaw, pitch, roll.
- Face geometry: bounding-box center (x, y) and size in the frame (distance proxy), inter-pupil distance in pixels.
- Eyes: for each eye, pupil position normalized within the eye contour's bounding box (horizontal and vertical ratio), averaged across both eyes with a quality weight (penalize when an eye contour is small or occluded, for example blinks).
- Confidence: face capture quality, landmark confidence, blink detection flag (skip frames during blinks).
- Smooth each channel with a **One Euro filter** (tunable min cutoff and beta) rather than a fixed moving average, so it is steady when still and responsive when turning.

### 3.4 Models
- **ScreenClassifier (head pose → display):** per display, store the calibration cloud in yaw/pitch space (plus face-center offset). Classify with a nearest-region approach (Mahalanobis distance to each display's distribution, or a small logistic regression). Compute a confidence margin between best and second best. Off-screen when the distance to every display exceeds a threshold learned from the calibration spread. Implement boundary position ("head turn needed") and hysteresis on top of this decision.
- **GazeModel (features → point on a display):** per display, a regularized (ridge) polynomial regression, second order, from normalized features to display-local coordinates. Normalize features for distance using face size and inter-pupil distance. Report expected error (from calibration residuals) so the pane resolver knows whether it can trust a point.
- **Online updates:** click samples update the models incrementally with lower weight and exponential time decay. Keep calibration samples as an anchor so the model never drifts away from them entirely.
- Persist models and sample features (numbers only) in Application Support as versioned JSON. Never persist images.

### 3.5 Decision engine (pure, fully unit tested)
State machine inputs: time, `GazeEstimate`, keyboard activity timestamps, user mouse activity timestamps, paused flag, settings, current focused display/window/pane.
Rules, in priority order:
1. Paused, locked, no face, low confidence, or off-screen → no command.
2. User mouse activity within the last 1.5 s → no command.
3. Candidate display differs from focused display and has been stable for the dwell delay (longer dwell during typing hold) with hysteresis satisfied → `.focusDisplay`.
4. Same display, pane/window mode on, not in typing hold, gaze point stable inside a different window or pane for the pane dwell delay, gaze error small enough relative to target size → `.focusWindow` or `.focusPane`.
5. Otherwise → no command.
Include a cooldown after any focus command (for example 400 ms) to prevent oscillation. Every decision is logged at debug level with its reason, so misfires can be diagnosed.

### 3.6 Focus execution
- **DisplayTopology:** map displays by UUID (`CGDisplayCreateUUIDFromDisplayID`), frames in a single coordinate space (be careful: AppKit is bottom-left origin, CoreGraphics/AX are top-left; write one tested conversion utility). Listen to `CGDisplayRegisterReconfigurationCallback` and `NSApplication.didChangeScreenParametersNotification`. When a calibrated display disappears or a new one appears, mark calibration incomplete and prompt.
- **WindowTracker (per-display memory):** observe `NSWorkspace.didActivateApplicationNotification` and AX `kAXFocusedWindowChangedNotification` / `kAXMainWindowChangedNotification` per running app (AXObserver). Record for each display the last focused (app pid, AX window element, CGWindowID, window title) and the last pointer position. Handle apps quitting, windows closing, minimized windows, full-screen Spaces.
- **Focusing a window:** `NSRunningApplication.activate(...)`, then set `kAXMainAttribute` true on the target window, then `AXUIElementPerformAction(kAXRaiseAction)`. Verify afterwards by reading the app's `kAXFocusedWindowAttribute`; if it did not take, retry once. Mapping AX windows to CGWindowIDs requires the private `_AXUIElementGetWindow`; it is widely used (for example by AltTab) but undocumented, so isolate it in one file behind a protocol, mark `// VERIFY:`, and fall back to matching by frame and title if it fails. Do not use other private SkyLight/CGS APIs unless a milestone report shows AX alone fails for a specific case, and ask me first.
- **Pointer:** `CGWarpMouseCursorPosition`, then `CGAssociateMouseAndMouseCursorPosition(true)` to avoid the post-warp stall. Tag Sightline's own warps (record expected position and time) so ActivityMonitor ignores them.
- **Window under gaze:** `CGWindowListCopyWindowInfo(.optionOnScreenOnly, ...)` for z-ordered on-screen windows with bounds, layer 0 only, excluding Sightline's own overlay windows; pick the topmost window containing the gaze point, only if gaze error is small relative to the window.

### 3.7 Pane resolution and app adapters
- Generic path: `AXUIElementCopyElementAtPosition` at the gaze point in the target app, walk up to the nearest focusable pane container (AXTextArea, AXScrollArea inside an AXSplitGroup, or equivalent), set `kAXFocusedAttribute` true, verify it took.
- Each allowlisted app gets an `AppAdapter` conforming to one protocol: `panes(in window) -> [PaneRect]`, `focus(pane) -> Result`. Implement generic AX first, then add app-specific adapters only where needed and verified. Candidates to investigate (report findings, do not assume):
  - kitty: `kitty @ focus-window --match id:<n>` if remote control is enabled.
  - WezTerm: `wezterm cli activate-pane --pane-id <n>`.
  - iTerm2: AX first; iTerm2 Python API or AppleScript if AX cannot focus a split.
  - Electron editors (VS Code, Cursor, Windsurf, VSCodium): AX trees are often shallow; likely need the click fallback. Confirm.
  - JetBrains IDEs, Android Studio (Java Swing/Compose AX): confirm.
- **Click fallback:** a single left click at the pane center via CGEvent, only in allowlisted apps, only when AX focus failed, only when the setting is on, never inside a text selection area if avoidable (prefer the pane's gutter/header region if the adapter knows it). Log every synthetic click.

### 3.8 Activity monitoring
- `NSEvent.addGlobalMonitorForEvents` for keyDown/flagsChanged (typing hold) and for mouseMoved/drag/scroll/down (mouse priority and click learning). Global key monitoring requires the Accessibility trust. `// VERIFY:` on macOS 14/15 that no separate Input Monitoring prompt is triggered; if it is, handle that permission in onboarding.
- Record timestamps only. Never record which keys were pressed.

### 3.9 System integration
- Lock/unlock: distributed notifications `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`; screensaver start/stop; `NSWorkspace.screensDidSleepNotification`, `screensDidWakeNotification`, `willSleepNotification`, `didWakeNotification`.
- Global hotkey: `KeyboardShortcuts` (sindresorhus) package, default ⇧⌘G.
- Launch at login: `SMAppService.mainApp`.
- Notifications: `UNUserNotificationCenter` for drift alerts only.
- Gaze dot: borderless, click-through `NSPanel` per display at `.screenSaver` level with `.canJoinAllSpaces` and `.fullScreenAuxiliary`, ignoring mouse events, excluded from window-under-gaze detection.

## 4. Permissions, signing and packaging

- **Not sandboxed** (Accessibility control of other apps does not work from the sandbox). Hardened runtime on. Entitlement `com.apple.security.device.camera`. `NSCameraUsageDescription` in Info.plist. `LSUIElement = YES` (menu bar only, no Dock icon).
- Sign with a **stable** signing identity (my Apple Development certificate, or Developer ID if available). TCC grants for Camera and Accessibility are tied to the code signature: an unstable or ad-hoc signature changing between builds will silently revoke Accessibility. Document this in the README and provide a `make install` that builds Release, signs, copies to `/Applications/Sightline.app`, and relaunches.
- Provide `scripts/reset-permissions.sh` using `tccutil reset Accessibility <bundle id>` and `tccutil reset Camera <bundle id>` for debugging.
- Bundle identifier: `dev.sightline.app`.

## 5. Performance budget

- Idle tracking at 15 fps: under 5% CPU on Apple silicon averaged over a minute, measured and reported in Milestone 1 and again at the end. Use Instruments or `top` sampling and report the numbers.
- End-to-end latency from settled gaze to focus change: dwell delay plus under 100 ms.
- Adaptive frame rate: drop to 5 fps when no face has been seen for 10 s; return to 15 fps when a face appears.

## 6. Edge cases you must handle (and test where possible)

- Display unplugged or added mid-session; resolution or arrangement changed; mirroring turned on.
- "Displays have separate Spaces" on or off (read `com.apple.spaces spans-displays`); report how behavior differs.
- Full-screen apps and Stage Manager.
- Target window closed, minimized, or its app quit since it was remembered: fall back to the frontmost window on that display, or to activating the Finder desktop on that display if none.
- Two windows of the same app on different displays.
- Sightline's own windows (Settings, calibration) must never be treated as focus targets during tracking.
- Secure input active (password fields, `IsSecureEventInputEnabled()`): do not change focus.
- Camera taken by another app (Zoom, FaceTime) or disconnected: show status, retry with backoff, never crash.
- User wearing glasses, low light, backlit window: degrade to screen-level switching only when landmark confidence is low, and surface that in Diagnostics.
- Multiple people in frame.
- Clamshell mode with built-in camera unavailable.
- User leaning or sitting off-center: face-center offset is a feature for exactly this reason.

## 7. Privacy requirements (hard rules)

- Frames exist only in memory for the duration of processing. No frame, crop, thumbnail or video is ever written to disk or logs.
- No network access at all. Do not include the `com.apple.security.network.client` entitlement, add a CI grep check that fails the build if `URLSession`, `NWConnection` or `Network` framework imports appear outside the (disabled by default) stretch-goal AIOS hook, and state in the README that the app makes zero network requests.
- Keystroke monitoring records timestamps only, never key codes or characters.
- Stored data: calibration and click-learning feature vectors (numbers), settings. Provide "Reset learned data" and "Delete all data".
- Camera indicator light is expected while tracking; the menu bar status must make it obvious when the camera is on.

## 8. Allowed dependencies

- `KeyboardShortcuts` (sindresorhus) for the global shortcut recorder.
- Nothing else without asking me first. Implement One Euro filter, ridge regression, and statistics yourself (they are small), with tests.

## 9. Milestones (stop and report after each)

**M0: Plan.** `PLAN.md` with architecture, file layout, risks, and the list of `VERIFY` items you expect. Wait for approval.

**M1: Camera + Vision spike.** Menu bar app skeleton, camera picker, live Diagnostics window showing yaw/pitch/roll, pupil ratios, face size, FPS and CPU. Report measured noise levels and CPU on my hardware (I will run it and paste numbers if you cannot). Acceptance: stable readings, under 5% CPU, frames never touch disk.

**M2: Display topology + window tracking + focus execution, without the camera.** Per-display window memory, AX focus, pointer warp, coordinate conversions with tests. Add a debug menu "Focus display 1/2/3" to exercise it manually. Acceptance: focusing each display from the menu reliably brings forward the last used window there and moves the pointer, across all three displays, with Spaces on and off.

**M3: Calibration + screen classification.** Calibration overlay across all displays, ScreenClassifier, off-screen rejection, quality score, persistence keyed by display UUID. Acceptance: Diagnostics shows the correct facing display with high confidence as I turn between the three screens, and "off-screen" when I look at my desk.

**M4: Decision engine + end-to-end screen switching.** Pure engine with full unit tests over simulated timelines (dwell, hysteresis, typing hold, mouse priority, cooldown, lock). Wire it end to end. Acceptance: I can turn to any of the three screens and type without clicking; quick glances do not switch; typing and mouse use are never interrupted.

**M5: Gaze point + window and pane focus.** GazeModel, gaze dot overlay, window-under-gaze, generic AX pane focus, app adapters and click fallback, per-app overrides. Report a table: each allowlisted app × (window focus works / pane focus via AX / pane focus via adapter / needs click fallback / not working). Acceptance: whole-window switching on one display works reliably; pane focus works in at least Terminal, iTerm2 and one VS Code family editor.

**M6: Learning from clicks + drift detection.** Weighted online updates with decay, rolling mismatch per display, notifications. Replay tests using recorded feature fixtures. Acceptance: accuracy measurably improves over a session in replay tests; a simulated moved monitor triggers the drift alert.

**M7: Settings, onboarding, menu, hotkey, login item, polish.** Full Settings window per Section 1.2 F, onboarding per H, ⇧⌘G, launch at login, lock/sleep handling, `make install`, README. Acceptance: fresh install onboarding to working state in about 2 minutes.

**M8: Hardening and final report.** Run through every Section 6 edge case, fix or document each. Final performance numbers. List of every remaining `VERIFY` item and its status.

## 10. Stretch goals (only after M8, only when I ask)

1. **tmux pane focus:** if the focused terminal pane is running tmux, map the gaze point to a tmux pane using `tmux list-panes -F` geometry and call `tmux select-pane -t`.
2. **Local event hook for my AIOS:** optional localhost-only (127.0.0.1) Unix socket or HTTP endpoint that publishes "facing display / focused app" events, off by default, so other local agents can react to where I am working.
3. **Per-display profiles:** different dwell and pane settings per display.
4. **Two-Mac bridge (see Section 11):** only if my setup needs it.

## 11. Open question about my hardware (answer before M2)

My three screens are: the laptop display, an extended monitor, and a screen I describe as "the other Mac". Ask me to confirm which of these is true before building display logic:

- **(a)** All three displays are driven by one Mac (the laptop, with two external monitors attached). This is the standard case and everything above applies directly.
- **(b)** The laptop and the other Mac are two separate computers, shared through Universal Control or a software KVM. A single app cannot move keyboard focus to another computer's screen through Accessibility. This would need a separate design: an instance on each Mac talking over the local network (Network.framework with Bonjour, encrypted, local only), each deciding whether I am facing its screens, plus a way to hand the keyboard and mouse across. Universal Control has no public API, so handing input across would need a research spike (for example, whether synthesized pointer movement across the shared edge triggers Universal Control, or using an open-source KVM such as Deskflow instead). Treat this as a separate project with a go/no-go spike, not as part of v1.

## 12. Definition of done

- All M0 to M8 acceptance criteria met or explicitly documented as not achievable with the reason.
- `swift test` / Xcode tests green; decision engine and models covered by unit and replay tests.
- README covers install, permissions, signing caveat, calibration tips (sit normally, use a camera that faces you, recalibrate after moving monitors), privacy statement, and troubleshooting.
- A final status report listing what was verified automatically, what I verified manually, and what remains uncertain.
