# Feature verification at the reviewed product revision

Product source is `c70d8c977e3fda4d0b2bb2a56e86d3104ef2275e` on `plan/finder-adb`, after the M18 independent review. Each new model projects this source. From the previous M13 pin `ce2dbd4ad5a7a702e4dd6329d0b62f7306600119`, the product and test diff contains only the M18 row glyph styling in `App/ADBExplorerApp.swift`. The current-source replays cover that change, the combined edit path, and the M13 review fixes. Earlier implementation observations still support the unchanged paths. M4 and M11 retain their original model and proof revisions.

## Coverage by milestone

| Milestone | Implemented feature and its model |
| --- | --- |
| M0 | [Finder domain registration, opening, and independent extension activation](Finder.md#finder-location) |
| M1 | [ADB host framing](Finder.md#host-framing), [device tracking and menu connection status](Finder.md#device-tracking-and-status). Current startup, recovery and quit behavior is covered in M8. |
| M2 | [Persistent live device folders and Finder deltas](Finder.md#device-folders), [Finder refresh signals](Finder.md#finder-refresh) |
| M3 | [Directory metadata](Finder.md#directory-metadata), [exact Android paths and Finder display names](Finder.md#exact-names), [directory and working-set changes](Finder.md#directory-and-working-set-changes), [device transport continuity](Finder.md#transport-identity), [transport marker lifecycle](Finder.md#transport-marker-lifecycle) |
| M4 | [Reviewed storage export and Finder fetch evidence](Finder.md#m4-storage-scope-and-fetch), including volume discovery, legacy cache migration, stage handoff, Quick Look inputs, byte counts, progress/cancellation, and independent browsing |
| M10 | Produced the M4 TLA+ configurations, traces, and the Lean receive-length result. It introduced no product behavior. |
| M9 | Evaluated Finder’s generic-icon baseline, measured the existing browsing experience, and recorded the user’s prototype decision. It introduced no product behavior. [Investigation](../M9/README.md) |
| M11 | [Delayed metadata lookup and directory refresh ordering](Finder.md#m11-metadata-ordering), with an applicability check on the current Swift implementation |
| M12 | [Versioned thumbnail requests and isolated failures](Finder.md#thumbnail-requests), [image, video, audio and preview rendering](Finder.md#media-rendering) |
| M5 | [Folder creation](Writes.md#folder-creation), [file import](Writes.md#file-import), [import cache reconciliation](Writes.md#import-cache-reconciliation), [editor save and conflict response](Writes.md#editor-save), [conflict notice history](Writes.md#save-conflict-notice), [live write admission](Writes.md#write-admission) |
| M6 | [Rename and move](Writes.md#rename-and-move), [combined edit and move](Writes.md#combined-edit-and-move), [permanent deletion](Writes.md#permanent-deletion) |
| M7 | [Interrupted-write recovery and explicit retry](Writes.md#interrupted-write-recovery) exercise behavior added by the product milestones. M7 ran signed source-build, restart, and physical-device acceptance. It introduced no additional product behavior. [Acceptance evidence](../M7/README.md) |
| M8 | [Read-only local server discovery](Servers.md#local-discovery), [saved server selection](Servers.md#server-selection), [Finder server routing](Servers.md#finder-routing), [compound callback routing](Writes.md#combined-edit-and-move), [manual and login startup](Servers.md#startup), [automatic recovery](Servers.md#automatic-recovery), [per-port Stop](Servers.md#per-port-stop), [ordinary and explicit bulk quit](Servers.md#quit-controls) |
| M15 | [Finder listener verification and running-host assistance](Servers.md#finder-listener-proof) |
| M16 | [Open-menu server inventory](Servers.md#live-menu-inventory), [ADB executable resolution and picker](Servers.md#adb-executable-resolution), [menu pagination and current-port status](Servers.md#menu-pagination), [accessible menu and keyboard actions](Servers.md#menu-keyboard) |
| M14 | [Color application icon](Finder.md#application-icon), [Finder sidebar icon](Finder.md#finder-sidebar-icon), [native menu bar icon](Finder.md#status-item-icon) |
| M18 | [Per-port glyph presentation and control state](Servers.md#server-row-glyphs), with the rendered menu comparison for the appearance claim |
| M13 | This inventory, models, and verifier. No product behavior. M17 is later documentation and source-installation closeout. |

Each linked section names the model and configuration, checked properties, bounds, source decisions, matching executable evidence, and assumptions. The TLA+ configurations check state safety. `witnesses.tsv` names intentionally false predicates used to reach concrete success, failure and interleaving paths. The [open-claim inputs](violations.tsv) exercise known stronger claims. Four [private controls](controls.tsv) deliberately violate model safeguards. [Counterexamples and dispositions](Counterexamples.md) No fairness or Swift refinement theorem is asserted. The Lean result applies to the translated receive-length check in the historical M4 revision.

The subsequent installation and cleanup change updates the [domain registration](Finder.md#finder-location), [quit controls](Servers.md#quit-controls), and [keyboard](Servers.md#menu-keyboard) models. Its signed tests and TLC results are recorded with the [installation evidence](Installation.md).

## First selection after Start ADB

M19 was checked at product revision `4238d8fc8eaebee642131fd7572e980aff31cb9e`. The scoped [FirstStartSelection model](FirstStartSelection.tla) and [TLC configuration](FirstStartSelection.cfg) extend the historical M13 coverage with first selection after a verified menu start, including the requested-port decision in `cf048ff`.

- `StartupFinishesSafely` connects `ADBServerStarter.startIfMissing` to `ADBConnectionController.selectStartedServerIfUnselected`. A listener responding at the first probe leaves selection to its row. After a refused probe, either a successful daemon launch or a successful command reusing a compatible listener can proceed to verification on the requested port. That uses the usual selection, starts a new tracker generation, and clears old modeled routing only when there is no saved or intervening choice. Failure, cancellation, background startup and delayed completion preserve the current choice.
- `SelectionIsPersisted` pairs the displayed port with persistence through `applySelection` and checks restoration. In the model a pending row choice resolves before an eligible menu completion. The executable controller checks hold the startup client, select a verified row and check the recorded preference and published endpoint.
- `PublishedReplyIsCurrent` binds a confirmed device snapshot to the model’s selected port and generation. It projects `ADBServerSession.select` and the publisher’s selection ID guard in `DeviceFolderPublisher.commitPending`. The controller replays use distinct phone snapshots and listener IDs. The historical [Finder routing](Servers.md#finder-routing) checks cover outstanding Finder requests.

The finite model allows ports `5037` and `15419`, two startup requests, at most two selection-generation changes, one pending row choice, one in-flight tracker reply and one relaunch. `Start` samples the initial probe. `Discover` can add a listener between a refused probe and a compatible reuse result. The competing-start witnesses cover that ordering followed by verified publication, a pending row, and a different row committed before command completion. Background launch represents the shared startup path for login or recovery, with initial recovery selection modeled separately. The model reduces listener verification to a running set and represents route publication as a port/generation pair. SDK version negotiation, socket identity and replacement, revalidation, filesystem errors, physical timing, and app and File Provider processes are outside this model. It checks safety under these bounds. [Controller and signed checks](../M19/README.md)

TLC completed the safety search with 6,188,487 generated states, 1,193,688 distinct states and search depth 23. Fifteen deliberately false witness predicates reached the first selection and publication, relaunch, unavailable saved default, failure and cancellation, initially running listener, compatible competing startup with and without a row choice, lost listener and cancellation during verification, pending row and its precedence, overlapping starts, background startup and rejected old tracker reply. No safety property failed. [Counts per check](FirstStartSelection-results.tsv)

```sh
export TLA2TOOLS_JAR="$HOME/.local/share/lib/tla2tools.jar"
trial=$(mktemp -d)
sh Verification/TLA/check-tlc.sh "$trial/m19" FirstStartSelection
```

## Replay the model checks

TLC `2026.11.28.004411`, revision `40a7882`, jar SHA-256 `df7cef5d37bcca879817424c001696e07fd094d68a72690449af3045fd972469`, Temurin Java `17.0.21.1+2`. New configurations use one worker, breadth-first search, seed 10 and fingerprint polynomial index 0. [Recorded state counts and outcomes](results.tsv)

From the repository root with Java 17 on `PATH`:

```sh
export TLA2TOOLS_JAR="$HOME/.local/share/lib/tla2tools.jar"
trial=$(mktemp -d)
sh Verification/TLA/check-tlc.sh "$trial/features"
python3 Verification/TLA/check-review-traces.py "$trial/features" > "$trial/review-orders.txt"
sh Verification/M4/check-tlc.sh safety > "$trial/m4-safety.log"
sh Verification/M4/check-tlc.sh traces > "$trial/m4-traces.log"
sh Verification/M11/check-tlc.sh > "$trial/m11.log"
```

Append model names to the first command for a targeted run. Use a fresh output directory each time. The retained per-check counts list generated and distinct states, plus graph depth for completed safety searches or reported trace length for refutations. The [review trace record](traces/review-orders.txt) records the action sequences checked by the ordering script. TLC state files are temporary. Logs and witnesses stay in the requested output directory. The reviewed modules and configurations have one canonical copy in [M4](M4) and [M11](M11) under this folder. Their former paths resolve to those copies. Historical wrappers use their original configurations, workers and inputs. [Historical M4 counts](../M4/TLC.md) · [Historical M11 counts](../M11/README.md#tlc-results)

## Recorded verification

| Check | Result |
| --- | --- |
| New TLC configurations | 38 complete safety searches, 141 reachability traces, 3 open-claim traces, and 4 private control refutations. [Counts per check](results.tsv) |
| Reviewed M4 TLC replay | Four complete configurations. Generated/distinct/depth: 339,744/140,804/31 for the default read, 3,598,809/1,366,957/33 with two remote changes, 246,124/101,769/31 for an initially empty file, and 130/80/9 for the historical lookup. The diagnostic replay reproduced the existing trace outcomes. [M4 evidence](../M4/TLC.md) |
| Reviewed M11 TLC replay | 103,127 generated and 63,453 distinct states, complete graph depth 13. The historical M4 refutations, M11 witnesses, and known callback interval reproduced. [M11 evidence](../M11/README.md#tlc-results) |
| Current Swift package and callbacks | 114 package tests, 50 extension callbacks (M5 19, M6 27, M8 1, M11 2, M12 1), and the M8 controller test passed at the current pin. Five targeted replay tests passed for hidden-directory relaunch, forward evidence, delayed publication and notice counts. The extracted refresh method covered held signals and store failure before dispatch. The previous M13 run at `ce2dbd4` also ran the private write-admission fixture. |
| Listener and executable | In the prior M13 run at `ce2dbd4`, the standalone signed listener replay admitted the original socket after its publisher exited. Its replacement received zero ADB commands. The SDK and Homebrew symlink fixtures started, discovered, and stopped both private daemons with minimal PATH. The missing tool and named non-server cases took the intended branches. |
| Media | The local M12 decoder matrix passed in the prior M13 run at `ce2dbd4`. It included content-detected video and audio, Quick Look SVG, artwork, waveform, and fallback for damaged JPEG, PNG, and the fixture's FFV1 MOV. [Renderer expectations](../M12/check-renderer.swift) |
| Signed bundle | Fresh arm64 build with Xcode 27.2 and Apple Development signing. Both bundles declared macOS 13.0 and passed strict verification. The built app selected AppIcon. The status and provider symbols each had seven compiled catalog entries. [Bundle assertions](check-bundle.sh) |
| M18 signed menu | The current-pin replay captured both row states at 1× and exercised private tracker selection, independent restart and per-port Stop. The measurements matched the reviewed M18 captures. The 1× circular glyphs measured 13 × 13 pixels with 19 pixels between neighbors. [Correspondence and capture replay](Servers.md#server-row-glyphs) |
| M4 Lean | All three historical receive-length theorems repeated with the original source extractor and Lean 4.36.0. [Proof limit](../M4/README.md#lean-kernel-result) |

The original M13 sandboxed Swift run could not see listener ownership and its XCTest worker aborted. The retry and the current-pin rerun passed with access to private loopback listener evidence. The signed bundle check built in a temporary directory. The M18 replay opened a separate signed probe without registering a domain. The linked reviewed observations supply the evidence for the regular app and mounted Android workflows.

## Replay the implementation checks

The replay used macOS 27.2.1 (26B131), Xcode 27.2 (27B52), Apple Swift 6.4.2 (swiftlang-6.4.2.1.9), Python 3.14.6 and Android Platform Tools 37.0.3-16887417. Use an environment in which the test process can inspect its own loopback listeners and run the installed media services. SwiftPM's `--disable-sandbox` flag only affects SwiftPM's nested sandbox.

```sh
swift test --disable-sandbox --no-parallel
sh Verification/TLA/check-callbacks.sh --disable-sandbox --no-parallel
sh Verification/TLA/check-admission.sh --disable-sandbox --no-parallel
sh Verification/TLA/check-finder-refresh.sh
sh Verification/TLA/check-review-fixtures.sh --disable-sandbox --no-parallel
sh Verification/M8/check-controller.sh --disable-sandbox --no-parallel
python3 Verification/M8/check-provider-listener.py
sh Verification/M16/check-executables.sh
python3 Verification/TLA/check-save-publication.py

# Set this to the team for an installed Apple Development signing identity.
sh Verification/TLA/check-bundle.sh
```

Use the [M18 signed capture and measurement commands](Servers.md#server-row-glyphs) to repeat the glyph comparison. Use the [M12 fixture and renderer commands](../M12/README.md#reproduce-the-checks) for the local decoder matrix. The [M16 signed probe](../M16/README.md#repeat-the-checks) provides the UI evidence for the production layout and keyboard paths. The [M14 signed observations](../M14/README.md#independent-review) provide the appearance and live Finder evidence for all three icon surfaces. The current-source checks use private peers, staging directories, or builds. Previously recorded signed Finder and device observations are identified in the correspondence sections.

Run the historical M4 proof against the bundled, digest-checked Swift inputs from the repository root.

```sh
sh Verification/M4/check-lean.sh
```

The Lean 4.36.0 replay reported `propext`, `Classical.choice`, and `Quot.sound` for `M4.matches_iff_rule`, `M4.exact_determines_total`, and `M4.low_word_does_not_determine_total`. Its trusted source translation, assumptions and compiler gap are documented with the reviewed proof. [Lean result](../M4/README.md#lean-kernel-result)
