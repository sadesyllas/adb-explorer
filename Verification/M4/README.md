# M10 verification of M4 Finder reads

M10 models the reviewed M4 implementation at `f379ea9533dd10ad4ba60ae8f16731c8dce73fc0`. The [TLC results](TLC.md) give the four completed baseline runs. The [trace record](traces/README.md) interprets earlier runs of individual diagnostic properties. The Lean result below applies to one receive-length decision extracted from Swift.

## Relationship to M4

The reachability witnesses show a completed regular-file fetch handing a closed stage to File Provider, an interrupted fetch returning an error and removing its stage, and an initially stale ID being rejected before socket selection. In `NoStaleVersionRejection`, stat and list both use the modern format. The file changes both size and modification time, the newer metadata reaches the cache, and the explicit request fails before reception. The original M4 review already observed stale-version rejection with both modern formats. [TLC trace](traces/README.md#reachability-witnesses)

M4 R9 repaired explicit fetches when a file's size changed at the same modification time and either wire format was legacy. The independent Swift review in commit `f744ced` checked all four stat/list combinations and recorded stale explicit requests failing before `RECV` with their stages removed. The model's only same-time size change keeps the legacy low word, so the four-format Swift checks provide the evidence for the R9 repair. [Modeled revisions](M4Read.tla#L15) · [Swift regression test](../../Tests/ADBKitTests/ADBFileSystemTests.swift#L1085)

M10 also found a separate metadata ordering discrepancy. If an item lookup has already sampled an older stat result, a directory refresh can save newer metadata for the same ID before that lookup finishes. The earlier lookup can then return its old result and write it back to the persistent cache. The prior implementer reported a scripted Swift observation on the reviewed source in which the refresh saved size 5 and the pending lookup returned and persisted size 3. The fixture remains in the pre-existing working-tree test change. Its transcript was unavailable during the TLC rerun. `M4Lookup` models this ordering independently of the fixture. [Lookup trace and source](traces/README.md#metadata-ordering)

R7 concerned keeping the listed size and anchor when a lookup observed an unchanged file through a different metadata format. R9 concerned rejecting a distinguishably stale explicit **fetch**. This discrepancy concerns an ordinary **lookup** resuming after a newer listing. Its product disposition is a separate follow-up.

## Swift read path

| Stage | Reviewed decision |
| --- | --- |
| `FileProviderExtension.fetchContents` and `stageDownload` | The extension allocates a unique staging URL and passes the item ID, optional requested version, and progress callback to the browser. The browser checks cancellation and creates the stage exclusively. [Extension](../../FileProviderExtension/FileProviderExtension.swift#L75) · [Browser](../../Sources/ADBKit/AndroidStorageBrowser.swift#L65) |
| `AndroidStorageBrowser.resolve`, `validateParents`, and `download` | The browser checks the cached ID and volume generation before refresh, resolves the item again after refreshing live volumes, checks the item kind and requested token, and verifies parent listability. It repeats scope checks after reception and reconciles the final metadata with the current cache. [Browser](../../Sources/ADBKit/AndroidStorageBrowser.swift#L33) |
| `ADBFileSystem.receive` and `ADBSyncConnection.receive` | The receive socket selects a transport and checks identity again. The receive path checks ancestors and stats the file before and after reception. It validates DATA header and payload, prevents an exact-length overrun, and accepts only a zero-size `DONE` with a matching count. [Receive orchestration](../../Sources/ADBKit/ADBFileSystem.swift#L130) · [Socket selection](../../Sources/ADBKit/ADBFileSystem.swift#L196) · [Frame loop](../../Sources/ADBKit/ADBFileSystem.swift#L291) |
| Close and File Provider callback | The browser closes the stage, checks task cancellation, and transfers ownership to the extension. The extension checks task and progress cancellation before returning the URL and item to File Provider. An error callback carries neither. The current owner attempts stage removal on failure, and removal can fail. [Browser](../../Sources/ADBKit/AndroidStorageBrowser.swift#L65) · [Callback](../../FileProviderExtension/FileProviderExtension.swift#L83) |

## TLC bounds and conclusions

`M4Read` has one fetch, one abstract cache entry, a bounded stream, and at most one or two remote changes depending on the run. It explores both stat and list formats, explicit and latest requests, empty files, cancellation checkpoints, and interleaved cache updates. Each DATA action represents a completely read and written payload. Failure classes cover malformed frames, short reads, missing completion, and local I/O errors. The model treats mount discovery, parent checks, socket continuity, and cache publication as discrete actions. It uses a one-bit legacy size, which lets lengths 1 and 3 share the same low bits within the default bound of three bytes. Swift uses 32 bits. `M4Lookup` separately splits taking a stat sample, publishing a listing, committing the lookup, and returning it.

A successful reviewed Finder read has either exact or legacy low-word length evidence. Successful modern regular-file stat supplies a 64-bit size. Legacy stat supplies a 32-bit low word. A compatible full-size observation from listing can strengthen the legacy stat to an exact check. The generic receive API also has an opt-in `.unknown` branch for nominal sizes. The reviewed Finder caller uses the strict default, and unavailable or non-regular stat metadata fails before reception. The models check the regular Finder path. [Length selection](../../Sources/ADBKit/ADBFileSystem.swift#L130) · [Stat decoding](../../Sources/ADBKit/ADBFileSystem.swift#L353)

At handoff the modeled stage is closed and its count satisfies the observed length rule. The pre- and post-receive stat observations agree, and a successful explicit request returns its requested token. Authorization, export, and parent listability were observed at earlier checks. The callback can run after a later remote change or cancellation. A metadata token shows agreement of observed fields. Bytes can change while those fields remain identical. The model also allows a legacy stream count that fits the low-word rule while exceeding the original exact length.

The mount can leave `original`, the peer can leave `intended`, and the parent can leave `listable` at most once each. The transitions remain one-way with `WorldChanges = 2`. A fetch that reaches the post-receive volume check after a mount change during reception still sees the changed mount and fails the check. `NoReplacementMountBytesAtHandoff` passed within this bound. A transient change followed by restoration between observations remains unverified. [Remote transitions](M4Read.tla#L94) · [Post-receive check](M4Read.tla#L254) · [TLC results](TLC.md)

The model assumes that scope and transport checks give the represented observations, decoded payloads retain their integrity during writes, and the current owner has exclusive access to the stage. Path traversal, protocol decoder correctness, real scheduling and cancellation delivery, cryptographic token collisions, and File Provider's handling after the callback remain outside these checks. The baseline identity result assumes `AllowUSBSerialReuse = FALSE`. The checks cover safety in the finite model. Fairness, eventual completion, and Swift-to-TLA+ refinement remain unproved.

## Reproduce the checks

From the repository root in a checkout containing this guide and the reviewed Swift files, use Java 17, the TLC jar described in [TLC.md](TLC.md), Python 3, and Lean 4.36.0 on `PATH`. The two historical Swift inputs ship in [reviewed](reviewed/).

```sh
export JAVA_HOME=$(/usr/libexec/java_home -v 17)
export PATH="$JAVA_HOME/bin:$PATH"
export TLA2TOOLS_JAR="$HOME/.local/share/lib/tla2tools.jar"
sh Verification/M4/check-tlc.sh safety
sh Verification/M4/check-lean.sh
```

On another platform point `PATH` at a Java 17 installation directly. Both scripts keep intermediate artifacts in temporary directories. To explore a different bound, change `WorldChanges` in a copy of `M4Read.cfg` and supply it with TLC's `-config` option. The command above automatically compares one and two changes and an initially empty file. The existing `check-tlc.sh traces` mode checks the individual formal diagnostic predicates by expecting TLC to report a violation of each predicate. The saved trace record comes from the earlier run.

## Lean kernel result

`check-lean.sh` exited 0 with Lean 4.36.0 (`611c117bfaf7b7ae1cfcf246ce6fba31e8f509e9`, arm64 macOS) and Python 3.14.6. Lean generated `.olean` files for the translated decision and the proof. `#print axioms` reported `[propext, Classical.choice, Quot.sound]` for all three theorems.

| Theorem | Kernel-checked statement |
| --- | --- |
| `M4.matches_iff_rule` | For every `UInt64`-width count and every translated length case, the decision accepts exactly when the arithmetic rule holds. The rule is equality for exact size, equality modulo `2^32` for a legacy low word, and true for unknown size. |
| `M4.exact_determines_total` | Any two counts accepted for the same exact size are equal. |
| `M4.low_word_does_not_determine_total` | Counts 1 and 4,294,967,297 both match low word 1. The exact-size rule for size 1 rejects the larger count. |

`extract-swift.py` loads the bundled historical Swift files and checks each SHA-256 digest against the reviewed revision. It parses the supported enum cases and the exhaustive switch body of `ADBReceiveLength.matches`, then translates the actual return expressions to Lean bit-vector operations. It also checks the receiver's reviewed `DONE` branch text for the call to `matches`. The generated Lean module SHA-256 was `673bf4493bf413d63497b3e66d82ecb5516a92e8245e7f223e3604c772367086`.

The restricted parser, its translation of Swift equality and fixed-width truncation, and the source-level identification of the caller are trusted steps. The kernel validates the translated function over the full stated integer widths. Swift's language semantics, compiler, framing loop and count accumulation, metadata decisions, transport, and File Provider path remain outside this proof. [Extractor](extract-swift.py) · [Theorem source](ReceiveLengthProof.lean)
