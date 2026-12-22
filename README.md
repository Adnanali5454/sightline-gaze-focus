<div align="center">

<img src="docs/assets/banner.svg" alt="Sightline: look at a screen, start typing, focus follows your eyes" width="100%" />

<br />

[![License: MIT](https://img.shields.io/badge/License-MIT-6366f1.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple)
![Swift](https://img.shields.io/badge/Swift-6-f05138?logo=swift&logoColor=white)
![Tests](https://img.shields.io/badge/tests-239-22c55e)
![Network code](https://img.shields.io/badge/network%20code-none-0ea5e9)

**A menu bar app that moves keyboard focus to whatever screen, window or split pane you are looking at, using the Mac's camera. No clicking first.**

[How it works](#-how-it-works) · [Install](#-install) · [First run](#-first-run) · [Daily use](#-daily-use) · [Privacy](#-privacy) · [Architecture](#-architecture) · [Development](#-development)

</div>

---


## See it in action

<p align="center">
  <img src="docs/assets/hero.png" alt="Sightline hero" width="100%">
</p>

### Demo (animated illustration)

<p align="center">
  <a href="docs/assets/demo.mp4"><img src="docs/assets/demo.gif" alt="Sightline demo: an animated illustration of head turns moving keyboard focus between two displays and panes" width="88%"></a>
  <br><sub>Animated illustration, not a screen recording (28 s). Click for the full-quality MP4. This is an illustration, not a screen recording: the app needs a camera and Accessibility permission, so the motion graphic shows what it does using the real thresholds (300 ms dwell, hysteresis, off-screen rejection, typing hold).</sub>
</p>

### Animated walkthrough

<p align="center">
  <a href="docs/assets/walkthrough.mp4"><img src="docs/assets/walkthrough.gif" alt="Sightline animated walkthrough" width="88%"></a>
  <br><sub>Feature walkthrough. Click for the MP4.</sub>
</p>

### Screenshots

<table>
<tr><td width="50%"><a href="docs/assets/01-typing-display1.png"><img src="docs/assets/01-typing-display1.png" alt="Typing in Display 1"></a><br><b>Typing in Display 1</b><br><sub>Focus follows where you already work.</sub></td><td width="50%"><a href="docs/assets/02-dwell.png"><img src="docs/assets/02-dwell.png" alt="Dwell before switching"></a><br><b>Dwell before switching</b><br><sub>Turn your head toward another screen; a 300 ms dwell confirms it.</sub></td></tr>
<tr><td width="50%"><a href="docs/assets/03-focus-moved.png"><img src="docs/assets/03-focus-moved.png" alt="Focus moves"></a><br><b>Focus moves</b><br><sub>Keystrokes land on the screen you are facing. No click needed.</sub></td><td width="50%"><a href="docs/assets/04-pane-focus.png"><img src="docs/assets/04-pane-focus.png" alt="Pane-aware focus"></a><br><b>Pane-aware focus</b><br><sub>Eye position picks the split pane inside editors and terminals.</sub></td></tr>
<tr><td width="50%"><a href="docs/assets/05-offscreen-ignored.png"><img src="docs/assets/05-offscreen-ignored.png" alt="Off-screen gaze ignored"></a><br><b>Off-screen gaze ignored</b><br><sub>Looking at your phone changes nothing.</sub></td><td width="50%"><a href="docs/assets/term-01-privacy-gate.png"><img src="docs/assets/term-01-privacy-gate.png" alt="Privacy gate (real output)"></a><br><b>Privacy gate (real output)</b><br><sub>make check fails the build if any network code appears.</sub></td></tr>
<tr><td width="50%"><a href="docs/assets/term-02-build.png"><img src="docs/assets/term-02-build.png" alt="Build (real output)"></a><br><b>Build (real output)</b><br><sub>swift build with only the Xcode Command Line Tools.</sub></td><td></td></tr>
</table>

### How it works

Each camera frame becomes head pose and pupil features, a per-user calibrated classifier picks a screen, and a pure-Swift decision engine decides whether to act, then the focus planner uses the Accessibility API to raise the window or pane.

```mermaid
sequenceDiagram
  participant Cam as Camera
  participant Vis as Vision pose + pupils
  participant Cls as Screen classifier
  participant Eng as Decision engine
  participant AX as Accessibility API
  Cam->>Vis: frame
  Vis->>Cls: yaw, pitch, roll, pupils
  Cls->>Eng: screen / pane guess
  Note over Eng: dwell 300 ms, hysteresis,<br/>typing hold, mouse suppression
  Eng->>AX: focus screen / raise window / focus pane
  AX-->>Eng: done
```

<sub>All media above was captured from a local run against seeded dummy data (fake names, `example.com` addresses). The animation is an illustration that uses the documented behaviour, not footage of the app. Nothing in these captures used a camera or Accessibility access. The unit tests need the Swift Testing module, which is not in the Command Line Tools on this machine, so they were not run here.</sub>

## The problem

On macOS, keyboard focus stays in the last window you clicked. With two or three displays you look at another screen, start typing, and your keystrokes land in the window you just left. Sightline removes the "click first" step: **turn to a screen and type.**

## ✨ What it does

| | |
|---|---|
| 🖥️ **Screen switching** | Estimates which display you face from head yaw and pitch, and moves focus there after a short dwell (300 ms by default) |
| 🪟 **Window and pane focus** | Adds eye position on top of head pose to pick the window you are looking at, and even the split pane in VS Code, Cursor, Xcode, JetBrains IDEs, iTerm2, Terminal, Ghostty, kitty, WezTerm and more |
| 🧲 **Hysteresis** | Switching back needs a slightly larger turn than switching away, so looking at a bezel never ping-pongs |
| 🙅 **Off-screen rejection** | Looking down at your phone or out of the window changes nothing |
| ⌨️ **Typing hold** | While you type, panes stay put; switching screens needs a longer look |
| 🖱️ **Mouse respect** | While you use the mouse or trackpad (and 1.5 s after), Sightline stays out of the way |
| 🔁 **Universal Control aware** | Recognises another Mac's screen driven through Universal Control and waits while your input is there |
| 🎯 **Learns from clicks** | Optional: every real click becomes a quiet training example that sharpens your personal gaze model |
| 🧭 **Calibration** | A 90-second guided calibration: follow a dot, glance at the other screens, look at your keyboard |

## 🧠 How it works

```mermaid
flowchart LR
    CAM[Camera frames<br/>AVFoundation] --> VIS[Vision<br/>face landmarks + head pose]
    VIS --> FEAT[Features<br/>yaw, pitch, roll, pupils]
    FEAT --> CLS[Screen classifier<br/>per-user calibrated model]
    CLS --> ENG[Decision engine<br/>dwell, hysteresis, typing hold,<br/>mouse suppression]
    ACT[Activity monitor<br/>last key time, pointer, Universal Control] --> ENG
    ENG --> FOC[Focus planner]
    FOC --> AX[Accessibility API<br/>raise window, focus pane, move pointer]
```

Every decision-making part (classifier, dwell timers, hysteresis, typing hold, mouse suppression) is **pure Swift with injected time and inputs**, so it is unit tested against simulated timelines and recorded sessions instead of a live camera.

## 📦 Install

New to this? Follow the [step-by-step guide](docs/STEP_BY_STEP.md). It starts from an empty computer.

Requirements: a Mac on **macOS 14 or newer** with a camera, and the **Xcode Command Line Tools** (`xcode-select --install`). Full Xcode is not needed.

```bash
git clone https://github.com/Adnanali5454/sightline-gaze-focus.git
cd sightline-gaze-focus
make install
```

`make install` runs the privacy gate and the tests, builds a release binary, signs it with a local identity (created automatically the first time), copies `Sightline.app` to `/Applications` and launches it.

## 🚀 First run

About two minutes:

1. **Camera:** click *Allow* when macOS asks.
2. **Accessibility:** Sightline opens *System Settings › Privacy & Security › Accessibility*; switch Sightline on. macOS requires you to do this yourself.
3. **Calibrate:** follow the dot with your eyes and head as you naturally would, look where it asks on any other screens, then at your keyboard. About 90 seconds.
4. **Try it:** turn to each screen and watch the status line in the menu bar change.

Sightline starts at login after that.

## 🖐 Daily use

- Turn to a screen and type. Quick glances don't switch; a look of about a third of a second does.
- Within a screen, looking at another window, or another pane in your editor or terminal, focuses it.
- **Pause / resume: ⌃⌥⌘G**, or use the menu. Pausing switches the camera (and its green light) off.
- The menu bar eye shows the status: *Facing: … · Tracking*, paused, no face visible, input on another Mac, or something that needs attention.

### Settings

Screen dwell and "head turn needed" · window and pane focus with per-app overrides (*Pane* / *Window only* / *Ignore*) · typing hold · camera choice with live preview · debug gaze dot · pause shortcut · learn from clicks · launch at login · Diagnostics with live numbers, reset learned data, delete all data and CSV export of calibration features.

## 🔒 Privacy

Privacy is a hard requirement, not a feature.

- Camera frames are processed in memory and dropped immediately. **Nothing is saved and nothing is sent anywhere.**
- Sightline contains **no network code at all**, and `scripts/check-privacy.sh` fails the build if any appears.
- From the keyboard it reads only **the time of the last key press**, never which keys.
- It stores settings, calibration and click-learning numbers in `~/Library/Application Support/dev.sightline.app`. *Settings › Diagnostics › Delete all data* removes everything.

## 🏗 Architecture

```
Sources/
├── SightlineCore/       Pure logic: calibration, gaze model, classifier, decision engine, geometry (fully unit tested)
├── SightlinePlatform/   Everything that talks to macOS: camera, Vision, Accessibility, displays, hotkeys, login item
├── SightlineRuntime/    Wiring: tracking coordinator, frame processor, adapters, self-test
├── SightlineUI/         Menu bar, calibration panel, settings, diagnostics
├── Sightline/           App entry point
├── ObjCTry/             Tiny Objective-C shim to catch NSExceptions from AppKit
└── ax-dump/             Developer tool: dump the Accessibility tree of the frontmost app
Tests/SightlineCoreTests 239 tests, including replays of synthetic look-around sessions
docs/SPEC.md             The original engineering spec the app was built from
```

## 🛠 Troubleshooting

| Problem | Fix |
|---|---|
| Switches to the wrong screen | *Recalibrate…* from the menu, especially after moving a monitor, the camera or the lid angle |
| Accessibility is on but nothing happens | Remove Sightline from the Accessibility list and add it again, or `make reset-permissions` and relaunch |
| "No face in view" | Face the camera and check the lighting; a bright window behind you hurts |
| Pane focus misbehaves in one app | *Settings › Within the same screen*: set that app to *Window only* |
| Want to see why it did something | The Diagnostics window, or `log stream --level debug --predicate 'subsystem == "dev.sightline.app"'` |

## 👩‍💻 Development

```bash
make test      # unit and replay tests
make app       # build and sign build/Sightline.app
make check     # privacy gate only
make cpu       # average CPU of the running app over 60 s
```

Ideas that would make great contributions: a gaze-triggered Universal Control hand-off, a calibration quality report, and support for more pane-aware editors.

## Known limits

Being upfront saves you time:

- **Mac only.** Needs macOS 14 or newer, a camera, and the Xcode Command Line Tools.
- **You must grant Accessibility yourself.** macOS does not let an app turn this on for you.
- **Recalibrate after setup changes.** Moving a monitor, the camera or the lid angle can send focus to the wrong screen until you recalibrate from the menu.
- **Lighting matters.** A bright window behind you can make the camera lose your face.

Found a gap? [Open an issue](https://github.com/Adnanali5454/sightline-gaze-focus/issues).

## 🤝 Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md). Report security issues privately as described in [SECURITY.md](SECURITY.md).

## 📄 License and credit

Released under the [MIT License](LICENSE). Copyright © 2026 **Syed Ali Adnan**.

You may use and modify Sightline freely, including commercially, as long as the copyright notice is kept. If you build on it, please credit the project with a link to [github.com/Adnanali5454](https://github.com/Adnanali5454).
