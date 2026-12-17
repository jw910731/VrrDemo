# VrrDemo

A small Metal 4 scene for testing Variable Refresh Rate (Adaptive-Sync / ProMotion) on external displays.
A camera orbits a field of animated pillars, and frames are presented at whatever rate you choose, so a
VRR display can follow it.

## Using it

- Adaptive-Sync on macOS only engages in **full screen**: press **F** or the HUD's *Full Screen* button.
- Windowed, the SwiftUI HUD shows the display's refresh range and measured frame timing. It also has the
  pacing controls, the display-mode switcher (the macOS equivalent of a KMS modeset, done with
  `CGConfigureDisplayWithDisplayMode`), and diagnostics.
- In full screen the HUD is replaced by a status panel drawn into the frame (see *Known issue*).

| Key | Action |
|---|---|
| ↑ / ↓ | Fixed rate, or the upper bound of sweep/alternate/random (⇧ = steps of 10) |
| ← / → | Lower bound |
| M | Cycle pacing mode: Fixed, Sweep, Alternate, Random, Unlimited |
| P | Toggle `present(afterMinimumDuration:)` |
| V | Toggle V-Sync (`CAMetalLayer.displaySyncEnabled`) |
| H | Hide the HUD (windowed) or the status panel (full screen) |
| F | Toggle full screen |

Start-up options are passed with `open VrrDemo.app --args …`. They're listed in
`VrrDemo/LaunchOptions.swift`.

## Deploying to a test Mac

```sh
scripts/deploy.sh user@host          # build universal Release, copy over SSH, launch
scripts/deploy.sh user@host --logs   # …then stream the app's logs
```

## Known issue: full-screen display-driver hang

On macOS 27.3 (M4 and M4 Max; MSI MPG 274URF QD over DisplayPort, VRR 48–160 Hz), a SwiftUI HUD that
keeps updating above the CAMetalLayer in full screen deadlocks the display coprocessor.

1. WindowServer stops responding and is killed by the watchdog.
2. The restarted WindowServer can't finish starting.
3. The kernel panics about 2 minutes later.

Bisect results, all in full screen with VRR active:

| Above the Metal layer | Result |
|---|---|
| Nothing | OK |
| Plain layer changing colour 10×/s | OK |
| Text layer redrawing 10×/s | OK |
| SwiftUI HUD, static (with blur) | OK |
| SwiftUI HUD, updating (with or without blur) | **Hang + kernel panic** |

None of these made a difference: Metal 4 vs Metal 3 submission, presented handlers, pixel format,
the render thread vs a display link, resize thread, or display-mode queries.

**Workaround (default):** the HUD is removed from the window while in full screen, and status is drawn by
Metal into the drawable (`StatusOverlay.swift`). To reproduce the hang deliberately, launch with
`-swiftUIHUDInFullScreen YES`. Do that on a test machine, because it will panic.
