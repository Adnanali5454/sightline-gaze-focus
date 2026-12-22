# Set up Sightline, step by step

Sightline is a Mac app that moves the keyboard to the screen you look at. It is free and open source. This guide is for people who have not done this before.

You need a Mac with macOS 14 or newer and a camera. Two screens make it most useful.

## 1. Install Apple's command line tools

Open **Terminal** and run:

```bash
xcode-select --install
```

Press Install in the window that opens and wait for it to finish.

## 2. Download Sightline

```bash
git clone https://github.com/Adnanali5454/sightline-gaze-focus.git
cd sightline-gaze-focus
```

## 3. Build and install it

```bash
make install
```

This checks the code, runs the tests, builds the app and puts **Sightline** in your Applications folder. It takes a few minutes the first time.

## 4. Give it two permissions

1. **Camera**, so it can see which way you face. Pictures stay on your Mac.
2. **Accessibility**, so it can move the keyboard focus. Turn it on in **System Settings**, then **Privacy & Security**, then **Accessibility**.

## 5. Calibrate it

Follow the dot with your eyes and head, then look at your other screens and your keyboard when it asks. This takes about 90 seconds.

## 6. Try it

1. Open a different window on each screen.
2. Turn to one of them and start typing.
3. Look at the eye in the menu bar. It shows which screen it thinks you are facing.
4. If it gets in your way, pause it from the same menu.

## If something goes wrong

| What you see | What to do |
|---|---|
| It picks the wrong screen | Press **Recalibrate** in the menu, above all after moving a screen or the camera. |
| Accessibility is on but nothing happens | Remove Sightline from the Accessibility list and add it again. |
| It cannot find your face | Turn a light on in front of you. A bright window behind you makes it hard to see you. |

## Good to know

- Mac only.
- You calibrate again after moving your screens or camera.

The checks, tests and build were run on a clean copy on 22 December 2026. The permission and calibration steps come from the README.

## Stuck?

- Open an [issue](https://github.com/Adnanali5454/sightline-gaze-focus/issues) and say which step you were on.
- Want it set up for you? Visit [landingease.com](https://landingease.com).
