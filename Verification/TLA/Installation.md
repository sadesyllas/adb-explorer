# Signed installation and cleanup

The shipping bundle and Finder display name are **ADB Explorer**. The app ID, provider ID, team-prefixed App Group, and `android-devices` domain identifier stay stable. File Provider lets the app update an existing domain’s name and hidden state in place by adding the same identifier. The app supplies the domain’s current hidden state during the update. [Domain registration](../../App/DomainController.swift#L324)

## Quit and terminal cleanup

A signed trial with a separate bundle ID and Finder domain exercised the application menu’s ⌘Q action and the installer’s native quit request. Both removed the registered trial domain and exited without confirmation. A second installer request launched the closed trial in cleanup-only mode, verified the domain was absent, and exited without registering it. The trial had no configured login item or unsynced files.

The signed replays below record earlier builds, when ordinary Quit kept the Finder location and terminal cleanup opened a confirmation.

## Installer checks

- The real zsh installer inferred the active Apple Development team, built both targets with the shared scheme, and installed into a private destination containing spaces with `--no-launch`. Strict signature checks passed for the app and embedded provider. A scratch copy of the archived old signed app upgraded from `Android Devices.app` to `ADB Explorer.app`. A pre-existing unrelated destination was refused. Cleanup on a missing bundle reported the Put Back and signed recovery path.
- The signed bundle check confirmed both IDs, the display name, the cleanup URL scheme, macOS 13.0 deployment targets, and compiled icon assets. The Swift suite passed all 114 tests. The canonical signed build uses Xcode 27.2 on macOS 27.2.1.

```zsh
zsh -n install.zsh
scratch=$(mktemp -d)
./install.zsh --applications-dir "$scratch/Applications With Spaces" --no-launch
codesign --verify --deep --strict "$scratch/Applications With Spaces/ADB Explorer.app"
ADB_EXPLORER_TEAM_ID=YOUR_TEAM_ID sh Verification/TLA/check-bundle.sh
swift test
```

## Isolated signed check

The signed replay used a scratch copy of the production sources, a separate app and provider identity, its own preferences, and three private Platform Tools listeners with USB and emulator discovery disabled. Two listeners were listed in the app and one was a control. The fixture seeded a hidden domain with the old name, a hidden bystander, and a real login item before opening the production startup path. The current label appeared on the same identifier and retained its hidden state.

The terminal command reached the native confirmation in both a running app and a standalone cleanup session. The fixture dismissed the first confirmation, injected a removal failure after clearing the login item, and retried. Cancellation and failure left both listed listeners alive. The retry preserved the bystander, quit, and stopped both listed listeners when the checkbox was on. A second standalone cleanup found the owned domain absent and skipped normal startup. Ordinary launch recreated the owned domain, with the login item disabled. Command-Q with the preference off kept both listeners alive. With it on, Command-Q stopped both. A new launch reported the preference off, and unchecked standalone cleanup left the listeners alive. The control listener and the regular Homebrew listener remained available.

The failure injection and dialog responses were fixture hooks in the scratch sources. The real removal used `.preserveDirtyUserData`, with no deliberately unsynced file in this fixture. A recovery-folder prompt on actual unsynced files, the user’s regular Finder sidebar, and the user’s unassisted installer walkthrough remain outside these checks. All fixture domains and exact PlugInKit entries were removed after the replay.

## Fresh-install login item regression

After M17, the user’s signed app registered its ordinary Finder domain and failed twice during login cleanup. The installed app and provider passed strict signature verification, the app had no saved login port, and Background Task Management showed no regular login item. macOS logged `record not found (-95)` for the precise app login record. Service Management surfaced that error as `SMAppServiceErrorDomain` code 1. The Finder domain was still registered after both attempts.

The same-team signed scratch install reproduced both the native `.notFound` status and the former removal error, with the status still `.notFound` afterward. The app now skips the removal request when Service Management initially reports `.notFound` or `.notRegistered`. A failure from an enabled or approval-required item still stops offboarding unless Service Management positively reports that the registration is gone. That includes the documented job-not-found error with a matching absent status when the SDK provides the typed error domain. [Controller](../../App/ADBConnectionController.swift#L286) · [Apple’s status definitions](https://developer.apple.com/documentation/servicemanagement/smappservice/status-swift.enum) · [Apple’s removal contract](https://developer.apple.com/documentation/servicemanagement/smappservice/unregister%28%29)

The installer replay used a disposable signed identity and a distinct Finder label alongside the user’s regular installation. It confirmed native unregistration, a repeated cold `--cleanup`, and both quit preferences for Command-Q and offboarding. Ordinary Quit kept its domain. The checked paths stopped only the listed private listener, and the unchecked paths kept it alive. The unlisted private listener and the regular ADB listener stayed available. The fixture never registered a login item. Its app, provider registration, domain and settings were cleared. The controller regression covers all four statuses, rejection for a still-registered item, an unrelated error with the same code, and concurrent removal. [Executable controller replay](../M8/check-controller.sh) · [Login cleanup model](LoginItemCleanup.tla)

## Review repairs

- **R1 — Recovery location.** The app offers Finder only after it can list the returned directory. It shows an unverified path without a Finder button and suppresses the prompt for a confirmed absent path. The filesystem check covered a preserved sample with known bytes, an absent path, an unexpected regular file and an unreadable directory. A signed fixture supplied those path outcomes to the production alert path and checked the buttons and the sample bytes. The sample folder was fixture data. During the separately authorized regular detachment, Apple’s preservation API itself returned a non-nil path that was absent. [Recovery UI](../../App/DomainController.swift#L372)
- **R2 — Cancellation.** A signed fixture injected the valid cleanup URL before ordinary AppKit startup, delivered a real terminal cleanup URL after ordinary startup, and delivered a cold cleanup request with its argument present. Cancelling the early request started the ordinary session once. Cancelling after startup kept it usable. Cold cancellation exited without starting, and a separate read confirmed its domain and saved login preference remained. The private ADB listener stayed running in each replay. [Launch and cancellation](../../App/DomainController.swift#L46)
- **R3 — Finder refresh.** The published source extraction replays a held signal and coalesced retry, a failed store load and retry, and a post-quiesce refresh that queues no task and sends no signals. [Executable check](check-finder-refresh.sh)
- **R4 — Interrupted install.** The real zsh script detected a live recorded owner and left its staging untouched. A staged sentinel survived an abandoned-lock check. An interrupted-upgrade fixture held its only signed copy under `previous/Android Devices.app`. The output identified the copy, the documented recovery preserved its bytes, and `--no-launch` completed the signed upgrade in scratch.

```zsh
sh Verification/TLA/check-recovery-path.sh
sh Verification/TLA/check-finder-refresh.sh
zsh -n install.zsh
```

## Clean baseline

The regular domain was disconnected and detached with `.preserveDirtyUserData` using an exact-identity signed temporary helper. The regular login item was inactive, the two App Group stores and its preference domain were removed, and the reported recovery path could not be found. The Homebrew listener remained at port 5037 on the same process. A further 105 exact app and provider packages were moved to the Bin, including previously parked copies and standalone extensions. After fixture teardown, searches found no on-disk project app or provider packages in the scoped installation and scratch roots, no active PlugInKit registration, and no active project domain. Launch Services retained 32 references to missing paths. Before the final fixture replay, Background Task Management listed only a disabled historical fixture entry. Its postflight diagnostic timed out. The final fixture used a saved preference without registering a login item. The user's regular end-to-end installer run follows M17.

## Model correspondence

- [Domain registration](DomainRegistration.tla) projects the startup exact-identifier lookup, guarded rename, hidden-state preservation, and reuse. The signed replay checks the daemon’s resulting state.
- [Quit controls](QuitControls.tla) covers menu and native Quit, cleanup-only launch, pending registration, retry after failure, recovery paths, and the optional server stop. Each route drains outstanding work before removing the login item and Finder domain. A listener can be replaced during shutdown. [App shutdown](../../App/DomainController.swift) · [Stop targets](../../Tests/ADBKitTests/ADBLocalServerDiscoveryTests.swift)
- [Menu keyboard](MenuKeyboard.tla) checks keyboard activation of the server checkbox and Quit in both keyboard presentations. [Menu controls](../../App/ADBExplorerApp.swift)

```zsh
export TLA2TOOLS_JAR=/absolute/path/to/tla2tools.jar
report=$(mktemp -d)
sh Verification/TLA/check-tlc.sh "$report/run" DomainRegistration QuitControls MenuKeyboard FinderRefresh LoginItemCleanup
```

[Current scoped counts](Installation-results.tsv) · [Historical coverage](README.md)
