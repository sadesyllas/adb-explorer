# First Start ADB selection verification

The checked product revision is `4238d8fc8eaebee642131fd7572e980aff31cb9e` on `plan/finder-adb`. The app and provider build used arm64 macOS 27.2.1 (26B131), Xcode 27.2 (27B52), and the installed Apple Development identity. Both bundles passed strict signature verification and retained the macOS 13.0 deployment target.

## Controller and persisted routing

The Swift package suite passed 114 tests on a standalone rerun. The earlier concurrent verification hit a disposable port collision and two lookup tests timed out. The M8 controller replay passed its saved-port and row-selection test against a scripted origin, forward, and independent listener. The nine M19 controller tests passed against disposable loopback listeners and isolated preferences and device-folder state.

| Case | Observed result |
| --- | --- |
| Fresh successful starts at the suggested and an entered port | Finder selection and persisted preference match the started port. The selected tracker publishes the verified listener identity and the phone unique to that port. The next controller launch restores the same selection and confirms its snapshot. |
| Explicitly saved default or unavailable nondefault | A successful start on the other port leaves the preference and selection alone. No tracker for the newly started port is admitted. |
| Passive discovery, already-running port, failed start, unverified successful subprocess, and cancelled startup | None of these supplies a first selection. The unverified case returns a failure even after the injected startup client reports completion. |
| Compatible listener starts after the probe refuses the connection | A held SDK startup client exits successfully against the independently started listener. Finder persists the requested port and publishes that listener's phone. With a row choice committed during the same wait, Finder keeps that row's port, listener, and phone. |
| Explicit row choice concurrent with first start | The validated row target is the only selection written and the only endpoint admitted to publish. |
| Overlapping starts in either completion order | The first verified completion selects its endpoint. The delayed completion leaves the preference, tracker and snapshot at that endpoint. |
| Login, recovery, and executable picker | Login starts its separate configured port without setting Finder’s selection. Initial automatic recovery sets the fallback before starting. Retrying through the picker retains the original menu or login intent. A picker opened before a Finder selection still retries its original port and preserves the intervening choice. |

The default-port cases rebind only the default constant in a scratch source copy so the test uses two independent private peers. The installed listener on 5037 stayed active. The controller, discovery, tracker, publisher, and store in the test follow the product code. The held startup results control completion order and isolate the background startup cases from the workstation’s login-item state.

For the competing-start replay, the shim signals entry after the refused probe, then waits while the test brings up a compatible scripted peer. The test optionally commits the other row before releasing the real SDK `adb start-server` with child-process creation disabled. The requested listener's identity is checked before and after the command. A separate case exercises a listener present at the initial probe, which returns without launching a startup client or selecting a row. The installed Platform Tools 37.0.3 returned zero both for a fresh launch, which emitted a daemon acknowledgement, and for reuse of an already responsive private daemon. Selection uses command success, verification of the requested port, and Finder’s current choice. The replay covers compatible clients. Standard Platform Tools startup still applies its version negotiation, which can replace a mismatched daemon it encounters. [ADB client source](https://android.googlesource.com/platform/packages/modules/adb/+/refs/heads/main/client/adb_client.cpp)

## Signed menu and Finder

The completed signed Finder replay used `4238d8fc8eaebee642131fd7572e980aff31cb9e` with a unique bundle, App Group, preferences suite, and Finder domain. An earlier build at `c29535686bca9ce11c28978b9a3a3287f9d23626` demonstrated the same start, selection, and relaunch in the menu before the Finder provider was enabled. A private executable shim accepted only the requested `adb -L tcp:localhost:<fixture-port> start-server` invocation. On that invocation the runner started a read-only ADB fixture and released the startup client. This exercises the real menu prompt, subprocess and listener verification. The modeled phone has no connection to the physical phone.

After the early trial timed out, PlugInKit still found the Xcode intermediate copy of `org.adbexplorer.M19Probe.b181b42a.FileProvider`. The replay unregistered that copy and registered a single temporary app in `~/Applications`. PlugInKit showed the installed extension with its default election and the matching app name **ADB Explorer M19 b181b42a**. The domain initially reported `userEnabled: false`. The user opened the **ⓘ** sheet for **File Providers** under **Login Items & Extensions** and enabled just the trial. A later replay of that same identity reported `userEnabled: true`. The live menu host and its separately running ExtensionKit process were both observed from the installed path. [Apple’s Settings instructions](https://support.apple.com/en-ae/guide/mac-help/mtusr003/mac)

The native menu showed **Start ADB…** with port `5037` suggested. Entering `63861` started the private listener. The menu displayed the port and marked its row current. The App Group store recorded its confirmed listener and published `M19 63861 (1)` without a row click or manual refresh. **Open in Finder** opened the registered trial root. It listed the modeled phone, **Internal Storage**, and `M19-fixture-63861.txt`. The mounted file read matched the fixture bytes, and the peer recorded `RECV /storage/emulated/0/M19-fixture-63861.txt`. An ordinary quit and signed relaunch restored the current row and confirmed the same listener and phone folder. The mounted read succeeded again and may have used Finder’s cache.

The signed replay keeps the host’s main actor available while reading the mount so the extension can ask it to verify the ADB listener. The runner removed only the disposable domain using preserve-dirty-data cleanup, unregistered the extension and stopped the private peer. The shared listener on `5037` retained its original process and the regular Finder mount stayed in place.

The quick start’s existing-server path continues to use the row circle. Its first-start path matches the prompt and the transition to the current row. The real Platform Tools and Samsung walkthrough belongs to the reviewed regular installation.

## Replay the executable checks

From the repository root, use a real macOS login session and allow the tests to inspect the loopback listeners they create. For the signed replay, enable the displayed disposable provider in the **ⓘ** sheet for **File Providers** if the runner reports it is disabled. `--wait-for-enable` leaves the trial available until the user enables it or the operator cancels. Ordinary Quit and the targeted preserve-dirty-data cleanup operate on the trial only.

Use `--menu-only` to run the signed menu, publication, relaunch and cleanup checks without enabling the trial provider in System Settings.

The controller replay uses `adb` on `PATH` or in the standard Android SDK location. Set `M19_ADB` to an absolute path for another Platform Tools installation.

```sh
swift test --disable-sandbox --no-parallel
sh Verification/M8/check-controller.sh --disable-sandbox --no-parallel
python3 Verification/M19/check-controller.py
ADB_EXPLORER_TEAM_ID=YOUR_TEAM_ID sh Verification/TLA/check-bundle.sh
trial=$(mktemp -d)
python3 Verification/M19/check-signed.py "$trial/evidence" --team YOUR_TEAM_ID \
  --install-for-user --wait-for-enable
```

To rebuild an installed trial with the same identity and port, add `--tag` and `--port` to a new run directory after the prior run exits. When running from the evidence directory without `--install-for-user`, `--reuse` preserves its signed bundle and archives the prior logs. Use `--enable-timeout` for a bounded enablement wait.

[Scoped TLA+ verification](../TLA/README.md#first-selection-after-start-adb)
