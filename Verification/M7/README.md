# M7 writable-device recovery and source builds

## Clean source build

The source build used a clean checkout at `322c367e06c95c219cc2b7a4723fbfa4b29c0896`, Xcode 27.2 (27B52) on arm64 macOS 27.2.1 (26B131), and a separately installed Android SDK Platform Tools 37.0.3. Xcode used the existing Apple Development identity and wrote its build products to temporary DerivedData. Strict signature verification passed for the app and embedded provider. Their signatures contained the same team-prefixed App Group, and the provider had the App Sandbox and outgoing network client entitlements. `vtool -show-build` reported `MACOS` with `minos 13.0` for both executables. macOS 13 runtime compatibility remains unverified. [Local build steps](../../README.md#build-and-run-locally) · `M7-D1`

The first build in the workspace sandbox stopped when Xcode tried to write SwiftPM manifest diagnostics to its normal user cache. The same source-build command succeeded with the normal cache and signing services available. The project needs no package downloads for its local `ADBKit` dependency.

## Signed development Mac

The app and provider from the clean signed build ran from the established development app path. The app reported one registered domain and the provider completed a working-set callback. The app connected to real Platform Tools on an isolated USB-disabled listener. With automatic restart off, stopping the isolated listener produced an unavailable state. Starting it again restored the connected state. An ordinary application quit left the same listener process running. Relaunch reused the same Finder domain and reconnected. The two preexisting listeners on ports 5037 and 5041 were kept outside the trial.

The first two manual stop-and-quit windows expired. The second verified the signed app’s established TCP connection to the isolated listener on port 15037 before issuing the cue. On expiry the runner stopped its listener, restored and verified the original app, and kept its menu closed until the cue was withdrawn. The original signed app then resumed tracking on port 5037.

A late menu click reached the original app after it was reopened. The unified log on December 2 records the isolated candidate quitting during cleanup at 13:37:52 local, the original app reconnecting at 13:38:37, and that original process stopping port 5037 and quitting at 13:39:12. This action exercised the original app’s shared connection. The installed Platform Tools restarted the default loopback listener on port 5037, and at 13:40:57 the original signed app reconnected and reused the single registered domain. The 5037 listener has a new PID. The preexisting listener on 5041 kept its PID, and the isolated port remained closed. Both device lists were empty after restoration.

The original host has a November 30 executable timestamp and a different code-directory hash from the M7 candidate. Its exact checkout revision is unrecorded. Both signed host binaries contain the same stop-and-quit label, shutdown method symbols, and port-specific stop log format. The checked-in menu, shutdown controllers, and ADB host client are identical between M12 source revision `1c9c97a` and the M7 build revision `322c367`. The menu displays connection status and device counts. The active port is available in diagnostics. [Menu labels](../../App/ADBExplorerApp.swift) · [Port diagnostics](../../App/ADBConnectionController.swift)

A separate Swift probe compiled the connection controller and ADBKit from `d754bb0` with `-D DEBUG` on the same Mac. It used the app’s debug port override and waited for the connection to USB-disabled Platform Tools on loopback port 15038. The probe then awaited `beginShutdown()` and called `stopServer()` in the same order used by the app. The isolated listener closed, and both shared listeners retained their process IDs. [App shutdown](../../App/DomainController.swift) · [Connection controller](../../App/ADBConnectionController.swift)

The final isolated trial kept the regular menu closed until the observer confirmed the click. The clean signed candidate had an established connection to USB-disabled Platform Tools on port 15037 before the cue. At 13:45:55 local, that process logged a successful server stop on port 15037. Both the candidate and the isolated listener exited after **Stop ADB Server and Quit**. The pre-test shared listener PIDs stayed in place. The original app resumed only after the observer confirmed the isolated click.

## Signed Finder and physical phone

The first reconnects yielded no Samsung entry in the Mac’s USB inventory and no ADB transport. The final reconnect exposed the Samsung SM-A528B on Android 14 as an authorized `device` on the existing listener at port 5041. The clean signed Debug host used `ADB_EXPLORER_TEST_PORT=5041` and `ADB_EXPLORER_TEST_PRESERVE_FORWARDS=1`. This exercised the phone’s existing USB debugging authorization and left the preexisting ADB listeners running. The app and provider code-directory hashes were `d8e0331b921b315d2dc35cde7167d3fc5289a7d6` and `857833651711a2794306d8e1a839b773ecf7b3a7`, respectively.

| Check | Current signed and physical result |
| --- | --- |
| Finder and Quick Look | The registered location displayed the authorized phone and the disposable Download fixture. The observer pressed Space and confirmed the selected synthetic JPEG appeared. Finder copied the same 10,573 bytes to the Mac. |
| Upload and edit | Finder copied disposable text to the phone. A macOS atomic save replaced its contents. Direct ADB reads matched the inputs byte for byte. |
| Rename, move, and delete | Finder renamed the edited file, moved it into a fixture subfolder, and permanently deleted a separate file. Direct ADB reads confirmed the requested paths, edited bytes, and source and deletion absences. The signed provider logged confirmations. |
| Host and provider restart | Both processes received new PIDs. After relaunch, the mounted location fetched a fresh file created on the phone during the restart and its bytes matched. |
| USB disconnect and retry | The clean ADBKit probe held a save after the first 65,536 bytes. A direct read of the phone’s temporary file matched that chunk, and the original still matched. A physical cable pull closed the ADB connection, and the write failed while the device was absent from USB and both ADB device lists. On reconnect the same authorized USB serial returned on 5041. The original and sibling matched their initial bytes. An explicit retry rechecked the current phone state and published the full 2 MiB. Direct ADB matched SHA-256 `905fe59f94794bc519d40b0fab4de486c43f78251492a077565d52adaf47b4c2`, and the sibling still matched. |
| Lost final acknowledgement | The scoped relay received a successful shell exit after publication of a separate disposable phone file and dropped the exit frame. The clean ADBKit probe reported the write as unconfirmed, and a direct read matched all intended bytes. |

The phone retained a single ownership marker in the interrupted stage. All eight retained fixture files, including that marker, were checked and removed by exact path. The fixture’s absence was confirmed on the phone. The original signed app was restored and reopened on its default port 5037, and it reused the same domain. Both shared listener PIDs from the successful isolated and phone trials remained in place, and the phone remained authorized on 5041. The isolated server and reply relay were closed.

## Automated recovery

The M7 recovery callback at `d754bb0` starts a Finder save, waits for the original phone to receive the first 65,536 bytes, and then closes its staging connection. The operation finishes with `serverUnreachable`. A different USB serial reuses the same ADB transport ID. A strict scripted peer confirms that cleanup closes its selected socket before issuing a shell command and an explicit retry of the original Finder item sends the replacement no path-bearing request. The replacement stands in for another phone that could contain the same path. The test verifies isolation at the protocol boundary.

The original USB serial returns with its existing Finder ID. A new provider instance opens the same stores and receives an explicit retry of the original Finder base version and Mac bytes. The retry stats the original path, sees a changed size and modification time, returns the specified conflict, and keeps the Mac edit intact. The scripted peer accepts only the reads needed to evaluate that retry. The write slots hold live requests, and the persisted browse state retains item metadata and move and delete identity evidence. Reconnecting does not supply a save or its contents to the extension. [Callback fixture](../M5/ExtensionCallbacks.swift) · [Live write slots and save](../../Sources/ADBKit/AndroidStorageBrowser.swift) · [Persisted browse state](../../Sources/ADBKit/AndroidBrowseState.swift)

Run the package suite and the Finder callback replays from the repository root. The SwiftPM flags below are for a workspace that already runs in a sandbox and for serial execution of the loopback tests.

```sh
swift test --disable-sandbox --no-parallel
for milestone in M5 M6 M11 M12; do
  sh "Verification/$milestone/check-extension.sh" --disable-sandbox --no-parallel || exit 1
done
```

The final clean-checkout run at `d754bb0` passed 95 package tests and all 49 callback tests across M5/M7 (19), M6 (27), M11 (2), and M12 (1). The M12 replay needed a test-only update when the provider gained refresh signalling. Its File Provider manager replacement now fails the replay if a thumbnail callback attempts to signal an enumeration. Earlier test runs encountered the intermittent loopback address-in-use failure. [Thumbnail callback fixture](../M12/ThumbnailCallbacks.swift)

## Prior signed and phone observations

| Check | Recorded observation |
| --- | --- |
| Registration and activation | The signed M0 build registered one domain. Independent review observed Finder fetch uncached contents 49 seconds after the menu host quit. See `6e18cce:MILESTONES.md`. |
| Server controls | Signed M1 verification exercised startup using installed Platform Tools, an isolated listener, recovery, both menu quit commands and quit during a stalled start. See `e02dc11:MILESTONES.md` and `697072e:MILESTONES.md`. |
| Authorization, cable changes and relaunch | The signed M2 build showed the authorized phone in Finder, then removed and restored its folder in one window on USB disconnect and reconnect. Another test relaunched both signed processes. `M2-D2` |
| Quick Look and device-to-Mac copy | The observer previewed an uncached JPEG with Space. A signed Finder copy matched a 512 MiB input by SHA-256. A physical cable pull failed a separate 1.5 GiB copy and the Finder retry after reconnect matched the phone. See `cce6ef9:MILESTONES.md`. |
| Mac-to-device copy and edit | The signed M5 host used the mounted Finder domain and the authorized Samsung. Finder imports and Mac editor saves matched direct ADB reads. A stale save preserved the independent phone version, and Save As retained the Mac edit at a new path. [Signed Finder trial](../M5/README.md#signed-finder-trial) |
| Rename, move, permanent delete | The signed M6 host used Finder to rename a quoted filename, move a quoted nonempty folder, and permanently delete a disposable file. Direct ADB verified the exact paths, inodes and bytes of the moved entries and confirmed the deletion. [Signed Finder trial](../M6/README.md#signed-finder-trial) |
| Interrupted save and explicit retry | The M5 production API probe was interrupted after 65,536 bytes on the real USB phone. Its original and sibling matched after reconnect. The explicit 2 MiB retry matched by direct ADB. A separate lost reply followed confirmed publication and the phone contained the full intended bytes. [Physical and controlled trials](../M5/README.md#controlled-adb-checks) |

To repeat the signed phone checks, use a unique disposable folder under the authorized phone’s exported Download directory. Seed an image and a regular file, preview and download through Finder, and compare the bytes. Copy a new file from the Mac, edit it and then use Finder to rename and move it. Confirm the new path and edited bytes with direct ADB reads. Permanently delete a separate fixture item and confirm its absence. Use the existing [staging interrupt and retry probe](../M5/README.md#repeat-the-checks) to coordinate the cable pull and inspect the original before retrying. M7 widened the probe’s temporary progress hold from 85 to 480 seconds and confirmed the live staged bytes before giving the unplug cue. Exercise both quit modes on an [isolated test listener](../../README.md#verify-the-adb-controls) and restore the usual menu only after the observer confirms the isolated action or cancellation.
