# M16 server menu and local discovery

## Signed menu and discovery

The signed probe used the app’s SwiftUI menu and AppKit popover. The probe’s status button had a zero visible rectangle when opened programmatically, so the signed probe anchored the popover to its own panel and used explicit opening and dismissal. It captured the hosted view in the Greek locale. The regular app remained open separately.

| Check | Observation |
| --- | --- |
| Start with a previously unknown listener | The unrestricted app found a genuine USB-disabled SDK Platform Tools daemon on 63233. The daemon was already running at launch and the probe supplied neither a preferred selection nor a known-port hint. It reported no devices. |
| Changes while open | A genuine daemon launched through a Homebrew-style `bin/adb` symlink appeared once in 0.83 seconds and disappeared in 1.50 seconds. The selected tracker kept its original listener. The restricted trial added and removed its independently launched daemon in 2.74 and 2.26 seconds while checking an additional silent unrelated listener. |
| Idle and reopen | In each trial, two discovery scans ran in 3.3 seconds while open, and zero ran in the same interval after dismissal. A daemon started while closed appeared on reopening. Discovery issued zero startup calls. |
| Layout | The restricted trial rendered zero, one and eight verified server rows. At an in-process height budget of 265 points, local AppKit button events reached every row on four pages. The unrestricted trial included nine rows on five pages. The tallest rendered page measured 249 points. The Finder selection and footer stayed visible while paging. The controls for selection, restart and Stop fitted in every rendered row. |
| Locale and state | The displayed menu used the five-digit ASCII ports without grouping in rows and the Finder status. The selected row showed a filled checkmark and an unselected row showed an empty circle. The selected port stayed in the header when its row was on a different page. |
| Row controls | Selecting the second server resolved the exact new listener while preserving the first port’s restart choice. Stopping the first server cleared that choice and preserved the second tracker. An attempted Stop using the first listener’s stale row left its replacement socket alive. |
| Quit | A local Command-Q event reached the ordinary Quit handler and preserved all eight private daemons and an unrelated listener. The signed restricted bulk trial confirmed the exact eight listed port numbers across all four pages, cancelled restart, stopped those daemons and preserved the unrelated listener. The regular 5037 daemon was outside the bulk trial. |

## Executable resolution and listener exclusions

With `PATH=/usr/bin:/bin` and no saved override, the resolver found the SDK installation and a test Homebrew bin symlink. Each resolved executable started a real daemon on its requested disposable port. The production inventory discovered both without a port hint. A missing installation produced the error that offers the picker. A separate listening program whose executable name was `adb` was refused. The symlink fixture used a temporary prefix. [Android SDK Platform Tools](https://developer.android.com/tools/adb) · [Homebrew cask layout](https://formulae.brew.sh/cask/android-platform-tools)

The repeated M8 real ADB forward trial found only the daemon’s smart socket. The TCP forward received zero connections during discovery, selection and stop-target validation. The M8 opaque-peer controller case and the signed File Provider listener-identity replay also passed. [M8 listener verification](../M8/README.md#listener-provenance-after-host-quit)

## Regular development app

The app and embedded provider were signed with the existing Apple Development identity and targeted macOS 13.0. Verification used macOS 27.2.1 (26B131) and Xcode 27.2. Ordinary Quit and an atomic signed bundle swap preserved the regular app path, the registered Finder domain, port 5037 and the listening daemon PID 96530. The current host and provider ran as PIDs 12896 and 12901. Their CDHashes were `75ce0a09125983f488b038ea5308fe5c67233e62` and `62035a7be948a60c0e4ab194259db6d57ff5d9da`. The previous M15 bundle was retained under `DerivedData/M16-pre-menu.UPWE0U`. The existing Internal Storage Finder folder matched all 18 entries from a read-only phone listing after NFC normalization.

The 114 Swift package tests, M8 controller and M8 Finder callback replays passed. The M15 signed listener proof was also rerun. The physical phone was used for the read-only comparison. [Prior mounted M8 trial](../M8/README.md#signed-finder-routing) · [M15 signed Finder verification](../M15/README.md#signed-finder-and-physical-phone)

## Two-server Finder handoff

The first signed attempt used the separate M8 Trial provider registration. The host opened its restricted M15 service and published the fixture device. Reading the first file through the mount stalled. The signing requirement derives the exact host and provider identities from their App Group. Both trial targets resolved the same service name. The successful registration handshake established that those identities and the service name were accepted. [Service identity contract](../../Sources/ADBKit/ADBListenerVerification.swift)

The bounded rerun used the existing, explicitly approved M8 Fixture provider identity, its matching App Group and the same prior bundle path. The rerun created one private domain, used two owned ADB peers and a fresh modeled USB serial, and restored the prior bundle and approval after cleanup.

1. Clicking the first row selected port `65247`. The real Finder mount returned the first peer’s expected bytes.
2. The second peer appeared on `65248` while the first stayed selected. After the fixture device moved, a click selected the second row. The same mounted Internal Storage folder returned the second peer’s distinct file and bytes. Each peer logged `RECV` for its own file.
3. The second peer exited. Port `65248` stayed selected and unavailable across ordinary Quit and relaunch. Port `65247` continued listening.

The separate callback replay used the signed app’s exact published state with the production File Provider enumerator and `fetchContents` callbacks. It used the same exact-listener verification as the host and a private staging directory.

1. Clicking the first row selected port `64889`. The callbacks listed the fixture device and Internal Storage and fetched the first peer’s expected bytes.
2. The second peer appeared on `64890` while the first stayed selected. After the fixture device moved, a click selected the second row. The same Internal Storage identifier returned the second peer’s distinct file and bytes.
3. The second peer exited. Port `64890` stayed selected and unavailable across ordinary Quit and relaunch. Port `64889` continued listening.

The mounted and callback replays completed all three phases.

The separate signed probe activated a displayed Finder selection button and exercised the rendered pager through local events. An accessibility query from the signed process returned the status item label **ADB Explorer**. The status-item press returned `kAXErrorNoValue` and the query did not expose the SwiftUI row elements. At that point, the native status-bar anchor, keyboard traversal, VoiceOver and hover still required an interactive check.

A second signed probe presented the same SwiftUI menu in a visible AppKit window without registering a Finder domain. The window remained non-key after a foreground Launch Services launch. macOS reported that Full Keyboard Access was off. The local accessibility query returned the application and menu bar but no row elements. Its focus and press requests returned `kAXErrorNoValue`. This trial did not observe a row focus or run VoiceOver.

## Arrow-free menu and native keyboard walkthrough

The user requested removing the top triangle and initially saw no focus outline with Tab or Shift-Tab. The regular app now presents the same menu in a rounded, key-capable AppKit panel. After ordinary Quit and the signed swap, the host and provider ran as PIDs 16531 and 16536. The regular Finder mount matched all 18 phone entries, with the original ADB PID 96530 still listening on port 5037. The prior signed bundle is in `DerivedData/M16-pre-arrow-free.G0bBLS`.

- In the regular signed menu, the user confirmed that the triangle was gone and row keyboard focus worked. The user hovered all three controls on port 5037 and confirmed that each tooltip identified its action and port.
- The user verified with VoiceOver that all three row controls were identified, including port 5037 and the restart state.
- In the disposable signed panel, the window became key with macOS Keyboard navigation off. Tab visibly focused the private server’s selection button, Space selected that server, and Escape closed the panel. Local accessibility exposed the row’s selection Button, restart CheckBox and Stop Button with the expected help strings. Open discovery added and removed the separate real daemon, dismissal stopped idle scans, and reopening found the daemon started while closed.
- The package rerun passed all 114 tests. An early signed panel replay timed out while waiting for the extra daemons. The final replay waits for the fixture runner to confirm all its daemons have started.

## Final focus and Finder icon

The final signed menu keeps the window key with no button focused on opening and reopening. The signed panel captured both states without a focus outline. Its first Tab reached **Start ADB…**, the second reached the private row selection, Shift-Tab returned to **Start ADB…**, and Tab followed by Space selected the private server.

The folder button displayed just its icon beside refresh. The signed panel exposed `Open in Finder` as both its accessibility name and help. A click in the previously approved signed fixture opened that real disposable Finder location. Ordinary Quit left its daemon listening. The fixture domain was removed and the prior fixture bundle was restored. The default probe records the resolved private Finder URL request from the same icon.

The restricted signed panel showed all eight private servers across four pages within a 265-point height budget. The unrestricted panel showed nine rows across five pages. Each row remained reachable with no scrolling. The panel added and removed a daemon while open, made zero startup calls during discovery, made zero scans during the measured closed interval, and found the new listener on reopening. Restricted bulk Quit stopped only the eight listed daemons and preserved the unrelated listener. The checked-in probe completed its unrestricted replay, and the M8 controller and signed listener replays passed again.

The final regular app and provider ran as PIDs 17741 and 17747 with CDHashes `afa25ad6e33acda2ddd55bce6665dca3d8c8c48f` and `62035a7be948a60c0e4ab194259db6d57ff5d9da`. The app stayed on port 5037 with the original ADB PID 96530. The regular Finder folder matched all 18 entries again after relaunch. The prior signed bundle is in `DerivedData/M16-pre-final-menu.MLp4Gy`.

## R1 keyboard compatibility

The macOS 13 path uses transparent native AppKit buttons over the existing SwiftUI controls. Tab moves through visible, enabled controls in display order and Shift-Tab reverses the order. The focused native button shows the same outline as the modern SwiftUI control. Both presentations share the labels, tooltips and actions. [AppKit key-view behavior](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/EventOverview/HandlingKeyEvents/HandlingKeyEvents.html)

The signed probe ran both the actual modern path and the macOS 13 path selected by a test-only switch on macOS 27.2.1. Keyboard navigation was off in both runs. A native macOS 13 runtime was unavailable.

| Check | Result on both paths |
| --- | --- |
| Opening and reopening | The panel was key with the window as first responder and no control focused. The captured menu showed no focus outline before Tab. |
| Tab and Shift-Tab | Tab entered at **Start ADB…**, then reached the row’s selection, restart and Stop controls in order. Shift-Tab moved back through restart and selection to **Start ADB…**. The first Tab after reopening entered at **Start ADB…** again. |
| Space | One Space enabled restart with exactly one recorded action. A second Space disabled it with exactly one more action. Space on selection selected the private port. |
| Layout and lifecycle | The signed menu reached all eight private daemons across four constrained pages. Escape closed the panel and stopped periodic scans. Reopening found the daemon started while closed. The restricted bulk confirmation stopped its listed daemons and preserved the unrelated listener. |

The unrestricted signed replay also passed unknown-port discovery, nine rows across five pages, the folder icon’s Finder URL request, and ordinary Command-Q. The rerun passed all 114 package tests, SDK and Homebrew-style startup, the named non-server and real forward exclusions, the M8 controller and Finder callback checks, and the signed listener replacement check.

The R1 build was deployed after ordinary Quit. Both binaries declare a macOS 13.0 minimum. The host and embedded provider ran as PIDs 21750 and 21754, with CDHashes `bf1191ddf90e5eafccb4c5b733f908c06e36f375` and `62035a7be948a60c0e4ab194259db6d57ff5d9da`. Port 5037 remained selected on the original daemon PID 96530, and the existing Finder folder matched all 18 phone entries in a read-only comparison. The prior bundle is in `DerivedData/M16-pre-r1.CdurJL`.

## Repeat the checks

Use the repository’s existing development signing identity. The optional bulk flag requires the restricted trial. On current source it uses **Stop ADB servers when quitting**. The recorded comparison above used the earlier dedicated quit action.

```sh
swift test --disable-sandbox --no-parallel
sh Verification/M8/check-controller.sh --disable-sandbox --no-parallel
sh Verification/M8/check-extension.sh --disable-sandbox --no-parallel
python3 Verification/M8/check-provider-listener.py
sh Verification/M16/check-executables.sh

ADB_EXPLORER_TEAM_ID=YOUR_TEAM_ID zsh Verification/M16/build-popover-probe.sh
probe="$PWD/DerivedData/M16-probe-build/Build/Products/Debug/ADB Explorer.app"
evidence=$(mktemp -d)
python3 Verification/M16/run-popover-fixture.py "$probe" "$evidence/unrestricted"
python3 Verification/M16/run-popover-fixture.py "$probe" "$evidence/restricted" --empty --bulk
python3 Verification/M16/run-popover-fixture.py "$probe" "$evidence/compatibility" --empty --bulk --compatibility-keyboard
ADB_M16_REMOVE_TRIAL_DOMAIN=1 "$probe/Contents/MacOS/ADB Explorer"
```
