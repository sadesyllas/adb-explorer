# ADB Explorer

Browse authorized Android phones in Finder, preview media, and copy files in both directions. The menu bar app adds **ADB Explorer** under **Locations** in Finder. Each connected, authorized phone has its own folder, with **Internal Storage** and any readable mounted SD cards beneath it.

## Install

Use a Mac with full Xcode, Git, an Apple Development signing identity, and Android SDK Platform Tools. Open Xcode once to finish setup. In **Xcode → Settings → Accounts**, sign in and use your team’s **Manage Certificates** to create an **Apple Development** identity if needed. A configured Personal Team can sign this build. If `xcodebuild -version` fails, choose full Xcode under **Xcode → Settings → Locations → Command Line Tools**. [Xcode signing identities](https://developer.apple.com/documentation/xcode/sharing-your-teams-signing-certificates)

For Platform Tools, run `brew install --cask android-platform-tools` and check `adb version`. You can also install **Android SDK Platform-Tools** in Android Studio’s **SDK Manager → SDK Tools** and check `"$HOME/Library/Android/sdk/platform-tools/adb" version` with your SDK path. [Homebrew cask](https://formulae.brew.sh/cask/android-platform-tools) · [Android SDK Platform Tools](https://developer.android.com/tools/releases/platform-tools)

In zsh, clone the repository and run the installer.

```zsh
git clone https://github.com/sadesyllas/adb-explorer.git
cd adb-explorer
./install.zsh
```

The script signs both targets with the shared `ADBExplorer` scheme, installs `~/Applications/ADB Explorer.app`, and opens it. It selects the sole available Apple Development team or keeps the team used by the installed app. When asked to choose, run `ADB_EXPLORER_TEAM_ID=YOUR_TEAM_ID ./install.zsh` with the 10-character ID for your team. Use `--no-launch` to install without opening the app or `--applications-dir '/path/to/Applications'` to specify another destination. [Find your Apple Team ID](https://developer.apple.com/help/glossary/team-id/)

To update, finish active transfers and choose **Quit** in the menu before running the script again. The script can replace an existing same-team copy named `Android Devices.app`. The next launch restores the Finder location.

If an interrupted install leaves a staging folder, the script prints its location and reports any recorded process that still exists. Confirm the earlier installer has stopped. Use Finder’s **Go → Go to Folder** to locate the hidden folder and move the entire folder somewhere safe. The `previous` subfolder may contain your last signed app. If its old Applications path is free, copy that app back under the same name before retrying.

The app and its File Provider deploy to macOS 13.0. The signed build and Finder workflow have been exercised on an Apple silicon Mac with macOS 27.2.1 and Xcode 27.2. Running on macOS 13 remains unverified.

The available installation path is a locally signed source build. An Apple Development identity is for local development. Independent distribution would require **Developer ID Application** signing, hardened runtime, and Apple notarization, with the app and embedded provider signed together and their required entitlements intact. [Apple distribution signing](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/) · [Developer ID and notarization](https://developer.apple.com/developer-id/)

### Open the phone in Finder

1. On your unlocked phone, turn on **USB debugging** in **Developer options**. If the options are hidden, tap **Build number** seven times to reveal them. Connect the phone with a USB data cable and approve **Allow USB debugging?** for this Mac when it appears. The prompt may wait until the ADB server starts. For wireless debugging, pair and connect with Platform Tools first. [Android developer options](https://developer.android.com/studio/debug/dev-options) · [Android USB and wireless debugging](https://developer.android.com/tools/adb)
2. Click the Brass Scout fedora in the menu bar. If a local server already sees the phone, click the circle on its row. If the menu shows **No ADB servers running**, choose **Start ADB…**, keep the suggested `5037` or enter an unused port, and click **Start**. After a successful first start, the menu shows **Finder · 5037** (or your chosen port) and a checkmark on that row. If you already selected a different port, click the new server’s circle to switch. The menu reports unauthorized devices separately. If needed, run `adb -P 5037 devices -l` with the selected port and the same Platform Tools installation that runs the server.
3. In **System Settings → General → Login Items & Extensions**, click the **ⓘ** next to **File Providers**. In the sheet that opens, turn on **ADB Explorer** if it’s off and click **Done**. A first-time location can keep spinning in Finder when its provider is disabled, even if macOS shows no prompt.
4. Click the folder icon, **Open in Finder**. In **ADB Explorer**, open the phone’s model folder, then **Internal Storage → Download** or any visible storage folder. Leave ADB Explorer running for live access and device updates.

## Use ADB Explorer in Finder

### Browse, preview, and copy to the Mac

The location exposes the foreground Android user’s ADB-readable shared internal storage and mounted public SD volumes. A read-only volume remains browsable. Adopted storage appears when Android exposes it as the user’s logical shared storage. Each volume appears once under its canonical path. Android system files, other users’ storage, USB disks, and folders Android refuses to list are outside this view. Symbolic links and special files appear as metadata-only entries.

A phone that connects or disconnects updates an open Finder window while ADB Explorer is awake and running. Distinct phones with the same model get numbered folders. Choose **Refresh Android Devices** (the circular arrow next to the folder icon) to recheck the location and previously visited folders. Finder manages its cache and decides when to request fresh contents.

Open or Quick Look a regular file, or copy it to the Mac. A request for the latest contents reads the current file. A request for a specific version fails when the available metadata shows the file changed. Refresh and retry if Finder reports a change. Metadata can miss an edit with the same size and reported timestamps, and an older ADB reply may expose only the low 32 bits of file size. Finder or Quick Look can keep showing the cached copy in those cases.

Finder can request thumbnails for images, animations, video, and audio. For an uncached request, the provider reads the original over ADB and renders a still, video frame, embedded audio artwork, or, when it can decode audio without usable artwork, a waveform. Decoders and compatible preview providers on the Mac determine format support. Unsupported or corrupt media and requests that exceed the thumbnail limits (256 MiB or a 30-second worker deadline) use Finder’s usual icon. Finder can retain an older thumbnail after a same-path edit even when the opened file is current.

### Resume after sleep

System sleep, display sleep, and leaving the active macOS session pause live phone access. The Finder location and its cached items remain available. ADB Explorer refreshes once on a qualifying screen wake and once on a qualifying launch, including at login. Automatic refresh requires an awake display, an active local session, and either an open lid or a recognized Mac desktop model. A closed laptop lid keeps automatic work paused even with an awake external display.

If the app stays paused, open its menu in your active session and choose **Refresh Android Devices** once. Make sure the phone is available and the selected server is running. Reopen or retry the affected operation if Finder still shows an error. The first deliberate Refresh after a paused login launch can still perform the configured ADB start if the Mac and display have stayed awake and the session has stayed active.

Finder may show cached metadata or report that the server is unreachable while live access is paused. Sleep can interrupt a transfer or leave a change on the phone without confirmation. macOS keeps pending Mac edits for retry. Check the phone before retrying an interrupted write.

### Write to the phone

- **Create folders and import files.** Android applies its usual write permissions. Imports first stage complete contents on the destination volume and preserve a competing destination. Some volumes publish by creating the new name exclusively and copying into it, so the name can appear during the copy. A failed copy can leave a partial file. Check the phone before removing a partial result or retrying under a new name. Imports fail if the volume lacks a supported publication method that preserves competing entries.
- **Save an edited file.** The provider stages the new contents on the destination volume and compares the phone’s metadata with the original version before publishing. If it detects a conflict, it preserves the phone file and keeps the Mac edit available. It reports that the file changed on the phone and can show a system alert. Use **Save As** or **Duplicate** to save the Mac edit under a new name. A phone edit with indistinguishable metadata can escape the comparison. A separate edit after the comparison and before Android replaces the destination can also be overwritten.
- **Rename or move on one writable volume.** Finder keeps the same item identity and refuses an observed destination collision or a known cross-volume move. Android checks the destination and renames it in two steps. A competing entry created between those steps can be overwritten. For a combined move and edit, the move can remain in place if the upload fails. A retry rechecks the file at the new path before saving.
- **Delete permanently.** Use Finder’s **Delete Immediately** for files and folders. The device and volume roots are protected, and ADB Explorer provides no recoverable Trash for phone files. After a lost delete reply on devices that use legacy ADB LIST and STAT, a retry can delete a replacement directory at the same path if its metadata matches. A recursive retry can also delete the replacement’s contents.

If a disconnect interrupts confirmation of a save, move, or delete, reconnect and check the affected item on the phone before retrying. An interrupted upload can leave a hidden `.adb-explorer-upload-…` folder on the destination volume. ADB Explorer has no app-managed offline write queue or cleanup journal. macOS can retry its own pending File Provider requests.

## ADB servers and menu options

The menu discovers verified local ADB servers at launch and checks for changes while it’s open. Page arrows reach every listed port if the rows don’t fit. The selected port is shown under **ADB Servers**, even when unavailable, and persists across launches. Use a server’s row to select an already-running server. A healthy server can report **No phones connected**.

| Control | Behavior and default |
| --- | --- |
| **Start ADB…** | Prompts for a port and suggests `5037`. If the port is initially closed and startup succeeds, the app selects the verified listener there if Finder has no selection. This includes a compatible server another tool brings up during startup. Use the row for a listener that already answers the initial check. An existing or intervening selection takes precedence. |
| **Use port … for Finder** | The circle in the server row selects that port. The selected row has a checkmark. A fresh install has no selection. If your phone reappears on another server, select that server and reopen or retry the item. |
| **Restart ADB automatically on port …** | The repeat icon starts off on every launch. The app remembers the toggle per port until quit, and only the selected port’s setting governs recovery. Enabling it for a missing selected server starts that server. With no available server or selection, the fallback selects and starts `5037`. |
| **Start at Login…** | Off by default. Choose a separate startup port to make one start attempt when ADB Explorer refreshes at login. The menu displays **Login · port…** once configured. Use the power icon to turn it off. macOS may ask you to approve the login item. |
| **Stop ADB on port …** | The stop icon clears automatic restart for that port and stops only the listed server on that row. |
| **Stop ADB servers when quitting** | Off on every launch. Check it to stop the listed, verified local servers across all pages after Quit finishes unregistering the Finder location. Stopping a shared server can interrupt other tools and transfers. |
| **Quit** (⌘Q) | Removes the Finder location and turns off Start at Login. The app asks macOS to preserve unsynced local files and shows the recovery path if there is one to check. Opening the app again restores the Finder location. |

When asked to start ADB, the app looks for `adb` in configured Android SDK directories, the standard SDK, standard Homebrew locations, and its launch path, in that order. If it cannot find the executable, use **Choose adb…** to pick the Platform Tools binary. The app remembers that path as a fallback and retries the original port and startup request. A manual start retried this way can still select the first Finder port. An explicit row choice made while startup or the picker is pending takes precedence. Discovery of existing servers works without locating a binary.

## Uninstall

Finish transfers and choose **Quit** from the ADB Explorer menu. Follow any recovery prompt and move **ADB Explorer.app** to the Bin after it quits. If cleanup reports an error, keep the bundle and choose **Quit** again to retry.

If macOS reports a problem removing the login item, check **System Settings → General → Login Items & Extensions → Open at Login**. Remove **ADB Explorer** if it appears there, then retry cleanup.

From the source checkout, `./install.zsh --cleanup` requests the same cleanup. It opens a cleanup-only session when the app is closed and uses the existing session when the app is open. If you installed to a different directory with `--applications-dir`, pass the same directory for cleanup.

Moving the app to the Bin removes the bundle that supplies the File Provider extension. Cleanup also removes its registered Finder location and main app login item. If **ADB Explorer.app** is already in the Bin, use **Put Back** and run the cleanup command or menu action. If that bundle is gone or you only have the older **Android Devices.app**, use `./install.zsh --no-launch` with the original signing team, then run `./install.zsh --cleanup` and move the recovered bundle to the Bin once it quits. macOS can retain a disabled historical entry in System Settings after cleanup. A later ordinary launch restores the Finder location. Use **Start at Login…** if you want to enable its login item again.

## Contributor guide

- **Keep platform and protocol code separate.** `App/` owns the status panel, login item, single File Provider domain, ADB selection, and event-driven device tracking. `FileProviderExtension/` handles native enumeration, working-set changes, content, thumbnails, and mutations. `Sources/ADBKit/` owns ADB framing, paths, metadata, device identity, and bounded streaming. The package can access any Android path that ADB permits. Keep the narrower Finder export boundary enforced in its provider-facing storage browser for every lookup, listing, operation, working-set refresh, and replay.
- **Keep signing and identity aligned.** Keep the app and provider on the same signing team with App Group `<TEAM_ID>.org.adbexplorer.ADBExplorer` in their signed entitlements and Info.plists. macOS recognizes the team-prefixed group through the signing identity. The sandboxed provider needs the outgoing network client entitlement for loopback ADB. Its restricted File Provider service checks the peer’s signing identity in both directions. Preserve the domain identifier and bundle identities for in-place builds. The persistent stores support reopening this build’s state, including retries, following a relaunch. Pending mutations serialized by pre-release builds fall outside that contract. [Apple App Groups entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.application-groups)
- **Keep routing and scope bound to each request.** Read-only server discovery distinguishes the ADB smart socket from its forwards. Revalidate the exact listener before stop requests or before a new provider socket sends an ADB command. When the system hides listener identity from the extension, the running menu app can verify the exact accepted loopback connection without carrying the file bytes. A unique authorized USB serial can keep its Finder ID across reconnects and can retain it across port changes when a fresh check confirms absence on the previous port. Reusable endpoints and ambiguous serials require a session-scoped transport marker. The marker uses an unlinked private Unix socket, with no TCP listener or Android-side files. Finder labels can differ for colliding or unrepresentable names, so keep exact Android name bytes and opaque IDs for lookups.
- **Preserve refresh and streaming guarantees.** Limit refresh to device roots, visited folders, and the working set, with a follow-up when overlapping observations cannot be merged safely. Keep delayed results from restoring stale item metadata or discarding confirmed independent changes. Keep requests bound to the same device, selected endpoint, and exported volume through handoff. The package can explicitly opt into receiving an unknown length while still validating frames, completion and observed metadata. Finder uses strict receives for exported files. Keep transfers bounded and cancellable. Thumbnails stage originals only on demand to avoid downloading every original in a browsed folder.
- **Keep mutation recovery scoped.** Confirm publication or deletion before reporting success. On retry, recheck the original item and destination against stored evidence. Preserve pending directory identity if access is denied and use the explicit recursive option for tree removal. Coalesce notices for the same item and save base so retries can return a conflict without repeatedly presenting the same alert.
- **Keep native interaction.** The Brass Scout color icon belongs to the app bundle. The provider’s `CFBundleSymbolName` selects a dedicated monochrome sidebar symbol for Finder to tint. Finder may use a generic folder when customization is unavailable. The menu bar uses the matching 18-point template, and 13-point per-port glyphs in the 26 × 24-point controls match the visible size of the Finder actions. Menu rows share actions, accessible names, and focus treatment between SwiftUI and the macOS 13 AppKit controls. The panel opens with no focused control. Tab enters the controls in order, and Escape dismisses the panel. Show port identifiers as ungrouped decimal digits in every locale. Refresh server discovery 1.5 seconds after each inventory while the panel is open, and keep device tracking event-driven.

### Check a signed build

From the installed bundle, check the signatures and read both entitlement sets. Confirm the same team-prefixed App Group appears in both, along with App Sandbox and outgoing network client on the provider. Local diagnostics use the `org.adbexplorer.ADBExplorer` subsystem in Console.

```sh
app="$HOME/Applications/ADB Explorer.app"
provider="$app/Contents/PlugIns/ADBExplorerFileProvider.appex"
codesign --verify --strict --deep "$app"
codesign --verify --strict "$provider"
codesign --display --entitlements - "$app"
codesign --display --entitlements - "$provider"
```

### Verify the ADB controls

Run `swift test` from the repository root for the scripted ADB protocol and recovery checks. For signed Finder checks, use a real Mac and a disposable folder on an authorized phone. Exercise browse, fetch, upload, and retry with Finder and compare the results with ADB. In a separate source copy, give a test build its own `PRODUCT_BUNDLE_IDENTIFIER_BASE` and change the domain identifier and display name in `AndroidDevicesLocation.swift` before testing alongside an existing installation.

Run `python3 Verification/M3/check-menu.py` on an awake Mac with an active local session to exercise ordinary and background Launch Services opens against the current display, session, and lid state. The disposable app also replays login and workspace events with simulated evidence. Run `Verification/M2/check-extension.sh` to replay Finder callbacks across loss and renewal of the awake host with disposable ADB and File Provider fixtures. These replays leave actual system sleep and maintenance wakes to macOS.

For stop and restart checks, use a signed Debug trial bundle and disposable local ADB servers on unused ports. For example, with `trial_app` set to the absolute path to the signed trial bundle, isolate port discovery and preferences and disable USB and emulator discovery for the test daemons. Check the listed ports before testing the quit checkbox.

```sh
open -n --env ADB_EXPLORER_TEST_PORTS=15037,15041 \
  --env ADB_EXPLORER_TEST_PREFERENCES=org.adbexplorer.DevelopmentTrial \
  --env ADB_USB=0 --env ADB_MDNS=0 --env ADB_LOCAL_TRANSPORT_MAX_PORT=5554 "$trial_app"
```

Clean up each developer trial from its own signed app before putting it in the Bin. Check the exact trial path in `pluginkit -mAvvv` if a File Providers row remains. Once its domain is unregistered, remove only that trial’s embedded extension path with `pluginkit -r "$trial_app/Contents/PlugIns/ADBExplorerFileProvider.appex"`, then put the trial bundle in the Bin.
