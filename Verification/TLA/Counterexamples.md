# Counterexamples and remaining claims

The three expected violations below belong to the [M13 product revision](README.md). Each can be reproduced with `check-tlc.sh` and the named model. A standard safety run uses the predicates in the model's configuration. The replay then runs each open claim as a separate added invariant, requires TLC exit 12, and checks that TLC names that claim. The retained traces begin at the violated invariant message.

## Editor save can overwrite an edit after the final comparison

`PreservePhoneEditThroughRename` is false. Start a Mac save of the observed Android base. Complete staging and let the remote shell's last full metadata comparison pass. Write distinguishably different phone bytes at the target after that comparison. The separate `mv -f` then overwrites those phone bytes. TLC found this at trace depth 6. [TLC trace](traces/EditorSave.open-PreservePhoneEditThroughRename.txt)

The `.replace` path checks the base version before staging, at reservation, after staging and twice in the publication command. The last comparison and rename are separate filesystem operations. Reviewed M5 verification explicitly records the gap, independently of rewrites with indistinguishable metadata. The user chose to keep ordinary saves and document the race. Observable conflicts are exercised by the package and extension tests. The stronger claim that every distinguishable edit through the moment of rename survives remains open. [Final shell commands](../../Sources/ADBKit/ADBFileWrites.swift#L332) · [Previously documented gap](../M5/README.md#implementation) · [User-facing save behavior](../../README.md#write-to-the-phone)

The source-extraction replay supplies the real final comparison and rename commands to a temporary local shell. The fixture stat uses the actual file's size, inode and mode. The comparison rejects an injected distinguishable edit before the stat with exit 23 and retains its bytes. Inserting the same write immediately before executing the rename returns exit 0 and installs the Mac bytes. The replay demonstrates the two-command ordering with the local filesystem. The phone shell, the rest of the generated command, and File Provider's callback run separately in the established M5 fixtures. [Source replay](check-save-publication.py)

## A competing rename destination can be overwritten

`PreserveEveryCompetingDestination` is false. The shell checks vacancy, Toybox checks it again, and a competing entry appears before the actual rename. The exact-target rename can replace the competitor. TLC found the violation at trace depth 5. The ordinary geometry, original inode confirmation, and rejection of an observed collision are still checked. [TLC trace](traces/RenameMove.open-PreserveEveryCompetingDestination.txt)

This is the documented and accepted M6-D1 tradeoff for ordinary exact-target moves on the development phone's shared-storage implementation. Prior M6 evidence records the platform's separate check/rename behavior and the observed ordinary phone path. The current callback replays verify exact-target identity, observed collisions, and different-filesystem refusal. They do not force the internal Toybox interval on the physical phone. The stronger no-clobber claim stays open for this move operation. New-file imports have their own exclusive publication requirements. [User-facing move behavior](../../README.md#write-to-the-phone) · [Reviewed Android move evidence](../M6/README.md) · [Exact-target shell](../../Sources/ADBKit/ADBFileWrites.swift#L89)

## The legacy delete retry can remove a replacement

`PreserveLegacyReplacement` is false. A delete removes the original directory before its reply is lost. A different same-name directory with matching available metadata appears. A same-build retry compares only legacy evidence and can remove that replacement. TLC found the violation at trace depth 9. Modern stat evidence distinguishes the different inode in the model. A hidden original can therefore be retired while the replacement stays at the same name. [TLC trace](traces/PermanentDelete.open-PreserveLegacyReplacement.txt)

The legacy LIST/STAT case was independently reproduced in M6 R7 and explicitly accepted for this release in M6-D12. The modern-stat control retained the replacement, including when LIST was legacy. The model accepts metadata matching as a possible weak observation and does not infer a device identity from it. The stronger replacement-preservation claim remains open. [Independent reproduction and accepted risk](../M6/README.md#accepted-risk-on-legacy-delete-retry-r7) · [Same-build retry](../../Sources/ADBKit/AndroidStorageBrowser.swift#L415)

## Private control refutations

Each control injects one faulty operation in a temporary TLC configuration. The configured invariant must reject that control. The ordinary model and the product source both retain their checks. These four refutations validate the model safeguards rather than reporting product defects. The runner retains their full logs at the requested output path, and the ordering replay reads the generating actions. [Control inputs](controls.tsv) · [Ordering replay](check-review-traces.py) · [Counts](results.tsv)

| Control | Rejected behavior |
| --- | --- |
| ServerDiscovery | Forgetting the origin's prior state after a malformed follow-up lets the forward's own response admit it. |
| FinderRouting | Accepting a delayed A publication after B has committed overwrites B's endpoint and confirmed device view. |
| FinderRefresh | Starting work for a queued refresh before the previous pass completes creates a second active pass ID. |
| InterruptedWrite | Reconnect starts a failed write again using its old explicit request ID. |

## Reviewed historical results and abstractions

- M4's historical `M4Lookup` counterexamples reproduce the superseded stat writing and delivering an older value after a refresh. M11 covers it on the current implementation. M11 also preserves the distinct `CallbackUsesLatestListing` trace, in which publication can occur after actor selection and before the callback. That trace concerns the real callback boundary, where there is no further cache mutation by the lookup. [Historical ordering](../M4/traces/README.md#metadata-ordering) · [Current lookup correspondence](Finder.md#m11-metadata-ordering)
- The other M4 trace predicates cover supported success/failure paths and stronger claims about last-check timing, legacy lengths, byte identity, and USB serial reuse. The reviewed interpretation and bounds remain attached to their original source revision. [M4 trace interpretation](../M4/traces/README.md) · [Reviewed conclusions](../M4/README.md#tlc-bounds-and-conclusions)
- The M13 witness predicates intentionally deny particular reachable paths. Refuting them demonstrates model reachability. Their result does not extend the safety predicates, assert progress under arbitrary scheduling, or demonstrate that one trace exercises the entire Swift implementation.
- The paired implementation evidence includes archived observations where macOS, Android or a human observer supplies the behavior. Native macOS 13 runtime, all possible external decoders, exact wall-clock liveness, arbitrary failures in the local filesystem or kernel, indistinguishable metadata rewrites, and arbitrary concurrent callers remain outside the checked claims.
