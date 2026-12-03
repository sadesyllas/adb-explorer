# M11 Finder metadata lookup verification

The implementation, regressions, and model are pinned to `2cb14c3d8918062bc278c3d2f22fe72e4200653b`. The direct-folder comparison uses `437b041ee4a3bbecbf1efb852e58c2d2c22a89d6`, which fixed repeated listings and ancestor denials. The original M11 implementation at `7e60fafb525efdf27ae86f508dcff6b309329e21` supplies the baseline for those earlier repairs. The original size-change comparison uses `5773920c63de39ed9f4480d7946dc6af5f7feb3f`. The TLC comparison reuses the historical M4 model and configuration as recorded by M10. [M4 lookup module](../M4/M4Lookup.tla) · [M4 configuration](../M4/M4Lookup.cfg) · [M10 results](../M4/TLC.md)

## Swift and File Provider

The original scripted peer holds a size-3 stat reply while a folder refresh publishes size 5 under the same ID. The original pre-fix run executed six tests and failed three cases with 19 assertion failures. The old code returned and persisted size 3, advanced the directory anchor, and prompted a later working-set refresh to emit another update. A same-ID reappearance let the old lookup bind to a replacement, and a held parent denial retired a newly refreshed branch. [Scripted cases](../../Tests/ADBKitTests/ADBFileSystemTests.swift#L1205)

The R1 and R2 comparison ran 12 delayed-lookup cases against the original M11 implementation. Five cases failed with 27 assertion failures. In R1 the old lookup returned and persisted size 3 after a listing reconfirmed the cached size-5 photo, both with and without a new sibling. In R2 the caller received the expected error, but the denied parent, cached children, and folder anchor disappeared even after a later positive listing or access probe. [Held-stat tests](../../Tests/ADBKitTests/ADBFileSystemTests.swift#L1205) · [Held-denial tests](../../Tests/ADBKitTests/ADBFileSystemTests.swift#L1233)

The direct-folder replay holds the reply to a lookup of the folder itself while a successful enumeration of its contents adds a sibling. Before the final R2 fix, a delayed denial erased the folder, both children, and the published anchor. A delayed stat reporting a regular file also retired that branch and returned the wrong kind. The two protected cases failed seven assertions in total. The unchallenged-denial control passed. After repair, the superseded denial fails the request, the superseded file stat returns the confirmed folder, and both preserve the fresh listing. [Direct-folder tests](../../Tests/ADBKitTests/ADBFileSystemTests.swift#L1253)

All 74 tests passed after repair with Apple Swift 6.4.2 (`swiftlang-6.4.2.1.9`). The same-anchor reconfirmation kept both directory and working-set anchors. An added sibling produced only its update, and the delayed lookup caused no later delta. A held parent denial failed the lookup and preserved the positively confirmed branch, while an unchallenged denial still retired the parent and descendants. Existing tests also passed for lookup publication without an intervening listing, retirement, shared inventory, and latest and explicit-version fetches. [Storage browser tests](../../Tests/ADBKitTests/ADBFileSystemTests.swift)

Xcode 27.2 (`27B52`) built the app and extension for arm64 macOS with the installed Apple Development certificate. Both passed strict signature verification. The signatures showed the shared App Group, and the provider had the sandbox and outgoing connection entitlements. The replay compiled the production extension and enumerator sources into a temporary test bundle and redirected their App Group stores to fixture paths. It held the stat reply while invoking the extension's directory-change enumeration. On the original M11 code the R1 callback replay failed four assertions and the original size-change replay passed. Both cases passed after repair. In the repeated-value case the enumerator emitted only the added sibling, the item callback returned the reconfirmed size and version, and the directory anchor remained at the one reported by the enumerator. This replay exercises the File Provider entry points in-process. Daemon activation and Finder presentation were outside this replay. [Callback fixture](ExtensionCallbacks.swift) · [Replay script](check-extension.sh)

## Model correspondence and bounds

One lookup, one target item, and one parent represent the competing observations. `Old` is the three-byte revision, `New` the distinguishable five-byte revision, and `Absent` confirmed missing or ineligible. The model distinguishes an access denial for an ancestor (`ParentDenied`) from a denial for the directory being looked up (`DirectDenied`). For a denial trace, the target history represents the retained entry or branch. The Swift tests inspect the individual children and anchors, and cover a conflicting file kind separately. The remote starts old and the cache starts with either observed value. The remote can change from old to new, become absent, reappear as new once, and become absent again. That permits at most four changes. There can be at most three directory publications and one separate positive access observation. A publication counts even when the target's value repeats. The history appends only distinguishable target changes and holds at most five entries, below Swift's eight retained directory snapshots. The anchor in the model describes the target projection. Other entries and their effect on directory and working-set anchors are exercised in Swift. Durable filesystem errors, cancellation, transport internals, and metadata token construction are outside the model. [M11 model](M11Lookup.tla) · [TLC configuration](M11Lookup.cfg)

| Model action | Swift decision and executable evidence |
| --- | --- |
| `Resolve` and `CaptureObservation` | The browser resolves the ID in its current volume and captures the item's parent anchor and listing observation before awaiting the access and stat requests. It captures the relevant access observation before each ancestor probe and directly before requesting metadata for a cached folder. The scripted peer receives each held request before the test starts its refresh. The model treats a single denial probe as starting with resolution. [Browser entry point](../../Sources/ADBKit/AndroidStorageBrowser.swift#L37) · [Held observations](../../Tests/ADBKitTests/ADBFileSystemTests.swift#L1233) |
| `PublishListing` | The actor installs and persists changed contents before marking the relevant listing complete. With an equal snapshot it still marks the successful listing and keeps the existing anchor. The working set projects current directory entries. Swift checks the real working-set and directory deltas before and after the held reply, including a sibling-only update and a wholly unchanged listing. [Directory publication](../../Sources/ADBKit/AndroidStorageBrowser.swift#L249) · [Working-set projection](../../Sources/ADBKit/AndroidBrowseState.swift#L275) |
| `ConfirmListAccess` | A successful list or listability result records positive access for the directory being tested. A completed listing also reconfirms that access. This can supersede an earlier denial without making an observation about any specific child version. For an ancestor denial, a positive directory probe can protect the branch. For a direct denial, listing the folder's children confirms access even when its entry in the enclosing folder stays unchanged. The model represents that latter confirmation with `ConfirmListAccess`, leaving the listing count for the folder's own metadata unchanged. [Refresh and child probe](../../Sources/ADBKit/AndroidStorageBrowser.swift#L249) · [Parent validation](../../Sources/ADBKit/AndroidStorageBrowser.swift#L282) |
| `SelectLookup` | After the last ADB await, the actor checks active device visibility and the retained entry history. It returns current metadata when a listing or another cache update superseded the stat, fails if it can no longer confirm the item, or records unsuperseded metadata. The current-entry check, any save, and result selection run in one actor turn. Both denial paths compare the latest access observation for the folder they would retire. A direct lookup also checks the listing and history of its entry in the enclosing folder. A superseded denial fails the request and preserves the branch. The model abstracts the effect on that branch through the target item. [Final selection](../../Sources/ADBKit/AndroidStorageBrowser.swift#L37) · [History check](../../Sources/ADBKit/AndroidBrowseState.swift#L196) · [Denial guard](../../Sources/ADBKit/AndroidStorageBrowser.swift#L295) |
| `ReturnLookup` | After `await browser.item`, the extension task wraps the selected item and invokes the File Provider completion. A refresh can commit after selection and before this task resumes. The extension callback has no directory-cache write. [Completion handler](../../FileProviderExtension/FileProviderExtension.swift#L41) |

The observation tokens are actor-local and per directory. The actor keeps them while a lookup needs them, with no change to the stored format. Swift also rejects expired parent anchors, checks volume generations, and compares best-known metadata when compatible stat evidence leaves Finder's version unchanged. Remote rewrites with identical observable metadata remain indistinguishable. The ordering applies to relevant observations completed in the actor. Competing refreshes that overlap each other and arbitrary remote changes outside those observations remain outside the check. TLC checks finite histories of one target and one parent. [Observation lifetime](../../Sources/ADBKit/AndroidStorageBrowser.swift#L313) · [History check](../../Sources/ADBKit/AndroidBrowseState.swift#L196)

## TLC results

TLC `2026.11.28.004411` (`40a7882`), jar SHA-256 `df7cef5d37bcca879817424c001696e07fd094d68a72690449af3045fd972469`, ran on Temurin Java `17.0.21.1+2`. Runs used breadth-first search, one worker, seed 10 and fingerprint polynomial index 0. The script expects exit 12 for each named diagnostic invariant and exit 0 for the corrected safety configuration. [TLC script](check-tlc.sh)

| Input and check | Generated | Distinct | Depth | Outcome |
| --- | ---: | ---: | ---: | --- |
| `M4Lookup.LookupDoesNotRegressCache` | 44 | 32 | 6 | Old stat overwrites new cache entry. |
| `M4Lookup.LookupReturnsLatestListing` | 69 | 50 | 7 | That old result reaches the caller after the new publication. |
| `M11Lookup.cfg` | 103,127 | 63,453 | 13 | All six invariants passed, with no states left on the queue. |
| `NoCurrentSuccess` | 205 | 161 | 5 | An unchanged item succeeds and keeps its anchor. |
| `NoRefreshedSuccess` | 1,729 | 1,397 | 7 | Old sample, new publication, then selection and delivery of new. |
| `NoReconfirmedSuccess` | 3,223 | 2,601 | 7 | A repeat publication keeps the entry history unchanged and the delayed lookup returns the reconfirmed value. |
| `NoFreshStatPublishes` | 649 | 515 | 6 | A fresh stat can publish changed metadata when no relevant listing intervenes. |
| `NoRetiredRejection` | 1,763 | 1,423 | 7 | Old sample, absence published, then error while the cache stays absent. |
| `NoReappearedRejection` | 12,202 | 9,778 | 9 | Published absence and reappearance precede selection. The original lookup fails and the new entry remains. |
| `NoSupersededParentDenial` | 5,370 | 4,314 | 8 | A parent denial is sampled before a positive observation. The lookup fails and the eligible entry remains. |
| `NoReconfirmedListingProtectsBranch` | 8,909 | 7,126 | 8 | An equal listing protects the branch while the delayed denial returns an error. |
| `NoAccessProbeProtectsBranch` | 8,914 | 7,130 | 8 | A positive access probe alone protects the branch while the delayed denial returns an error. |
| `NoUnchallengedDenialRetiresBranch` | 688 | 550 | 6 | A denial without a superseding observation still retires the branch. |
| `NoDirectDenialAfterFolderAccess` | 8,976 | 7,179 | 8 | Direct lookup samples a denial. The folder becomes listable, and its own entry history stays intact when the lookup fails. |
| `NoUnchallengedDirectDenialRetiresFolder` | 698 | 559 | 6 | Direct lookup retires an inaccessible folder when no later access or listing supersedes its denial. |
| `CallbackUsesLatestListing` | 1,736 | 1,403 | 7 | A refresh strictly after selection can precede the Finder callback. |

In the last trace the actor samples and selects size 3 while its published cache is still size 3. It then publishes size 5 before the extension task delivers the already-selected size-3 value. The cache remains size 5 through the callback. When publication precedes selection, the fixed regression delivers size 5 and retains the refreshed cache and anchor. [Model selection and callback](M11Lookup.tla#L68)

## Replay

Run from a repository root containing this guide and the pinned Swift source. The three baseline archives contain the historical Swift source and the matching regression tests described above. The commands use temporary paths and a loopback peer. `--disable-sandbox` is needed when an outer workspace sandbox prevents SwiftPM from starting its own manifest sandbox.

```sh
swift test --disable-sandbox
sh Verification/M11/check-extension.sh --disable-sandbox

export JAVA_HOME=$(/usr/libexec/java_home -v 17)
export PATH="$JAVA_HOME/bin:$PATH"
export TLA2TOOLS_JAR="$HOME/.local/share/lib/tla2tools.jar"
sh Verification/M11/check-tlc.sh
```

To reproduce the direct-folder comparison, apply the three final folder tests to the first R2 repair. This command is expected to exit 1.

```sh
baseline=$(mktemp -d)
tar -xzf Verification/M11/Baselines/direct-folder.tar.gz -C "$baseline"
swift test --disable-sandbox --package-path "$baseline" --filter ADBFileSystemTests/testDelayedLookupOfFolder
```

To reproduce the earlier R1 and R2 comparison, run the new fixtures on the original M11 implementation. Both test commands are expected to exit 1.

```sh
baseline=$(mktemp -d)
tar -xzf Verification/M11/Baselines/ancestor-denial.tar.gz -C "$baseline"
swift test --disable-sandbox --package-path "$baseline" --filter ADBFileSystemTests/testDelayedLookup
mkdir -p "$baseline/Verification/M11"
cp Verification/M11/ExtensionCallbacks.swift Verification/M11/check-extension.sh "$baseline/Verification/M11/"
sh "$baseline/Verification/M11/check-extension.sh" --disable-sandbox
```

To reproduce the first M11 failure against the original production source, run the original M11 fixture. The filtered run is expected to exit 1.

```sh
baseline=$(mktemp -d)
tar -xzf Verification/M11/Baselines/size-change.tar.gz -C "$baseline"
swift test --disable-sandbox --package-path "$baseline" --filter ADBFileSystemTests/testDelayedLookup
```

To reproduce the signing check, set `ADB_EXPLORER_TEAM_ID` to the installed Apple Development certificate's team ID.

```sh
derived=$(mktemp -d)
xcodebuild -project ADBExplorer.xcodeproj -scheme ADBExplorer -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
  -disableAutomaticPackageResolution DEVELOPMENT_TEAM="$ADB_EXPLORER_TEAM_ID" \
  CODE_SIGN_IDENTITY='Apple Development' build
app="$derived/Build/Products/Debug/ADB Explorer.app"
provider="$app/Contents/PlugIns/ADBExplorerFileProvider.appex"
codesign --verify --strict --deep "$app"
codesign --verify --strict "$provider"
```
