# M18 menu glyph sizing

The signed menu panel on macOS 27.2.1 (26B131) was captured at the active display’s 1× backing scale. Each capture shows the 350 × 217-point panel with two verified, USB-disabled Platform Tools daemons. The fixture opens the real SwiftUI menu and AppKit panel. A fixture domain object enables the two Finder controls without registering a Finder location. The regular app, live ADB server and mounted domain were outside the fixture.

[Before](before.png) · [After](after.png) · [After switching ports](after-switch.png)

| Symbol | Before | After |
| --- | ---: | ---: |
| Finder selection, current and available | 12 × 12 px | 13 × 13 px |
| Automatic restart, on and off | 12 × 12 px | 13 × 13 px |
| Stop | 12 × 12 px | 13 × 13 px |
| Open in Finder | 13 × 10 px | 13 × 10 px |
| Refresh Android Devices | 10 × 12 px | 10 × 12 px |

Measurements use the bounding rectangle of pixels with an RGB channel below 160 in each icon’s cell. The 13-point circles have the same maximum span as the folder and are one pixel larger than the refresh arrow’s maximum span. The first and second rows exchange selected and restart states in the third capture. Both states remain visually distinct. Neighboring glyphs have 19 clear pixels between their painted bounds, and the 13-pixel-tall glyphs fit in the 29-point rows.

## Checks

- The regular app built with Xcode 27.2 using the existing Apple Development identity. Strict signature verification passed for the app and embedded provider. Both Mach-O binaries target macOS 13.0.
- Both signed fixture runs verified the selected tracker, switched it to the other private port, changed each restart setting independently and stopped only the first daemon. The second daemon remained listening. These checks exercised the production controller methods from the fixture.
- The [M8 controller replay](../M8/README.md#first-review-repair) passed against disposable loopback peers. Restored and manual selections used current forwarding evidence.
- The source comparison against `405da5d` confirmed that the row control descriptions and states, enabled conditions, focus handling and activation callbacks are identical. The visual changes use the same 26 × 24-point hit targets. M16 established port-specific hover help and VoiceOver state in the regular menu. Its signed keyboard replay used Space to select a private port and to enable and disable its restart setting through both keyboard paths. [M16 live checks](../M16/README.md#arrow-free-menu-and-native-keyboard-walkthrough) · [M16 keyboard replay](../M16/README.md#r1-keyboard-compatibility)
- The standalone `swift test --disable-sandbox --no-parallel` retry passed all 114 tests. An earlier run had local listener identity and socket errors before the test runner exited with signal 6. The package sources and tests match the baseline.

## Regular menu

The user approved restarting the regular app to view the revised icons. Ordinary Quit and an atomic same-identity bundle swap relaunched the signed app at its existing path. The replacement app and embedded provider ran as processes 55014 and 55043 with CDHashes `60c047be85cb26308f9deaf8df62d7bf4df4f18a` and `6915fbe33d70b2c6e6ea5a027e680414df7ee1f5`. The app reused its sole registered Finder domain and reconnected to the selected port `5037` with one transport. ADB process 96530 still owned the listener, and the mount kept inode 21589950. The prior signed bundle is under `DerivedData/M18-pre-icons.y5cqffiq`.

The user confirmed that the revised icons look right in the running regular menu. After the walkthrough request for the three controls on port `5037`, the user reported, “All three read correctly and keyboard focus works.” The current-build report covers VoiceOver reading and keyboard focus. Hover-specific observations and positive Space activation come from the M16 checks of the shared control behavior. Stop’s effect was verified only in the isolated signed fixture.

## Repeat the signed comparison

Use the existing Apple Development team ID. The fixture uses Xcode, Python 3 and the SDK’s `adb`. Pass `--adb` if the SDK uses a different path. Capture directories must be new. The fixture bundles the original project and applies the reviewed glyph change for the after capture. Use `--baseline before` to capture the earlier layout or supply a revision available in your local Git history.

```sh
python3 Verification/M18/run-menu-fixture.py /tmp/m18-after --team YOUR_TEAM_ID
python3 Verification/M18/run-menu-fixture.py /tmp/m18-before --team YOUR_TEAM_ID --baseline before
```
