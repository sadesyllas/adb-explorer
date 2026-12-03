# M10 TLC trace record

The earlier proof-of-reachability and diagnostic runs used the models and default bounds identified in [TLC.md](../TLC.md), with one TLC worker. The following are compact state sequences from the retained prior trace output. TLC stopped at the first violation per predicate, so the counts describe partial searches. The November 30 rerun in [TLC.md](../TLC.md) covers the four baselines.

## Reachability witnesses

The `No…` predicates below negate an outcome to ask TLC for a witness. Their violations demonstrate that the described outcome is reachable.

| Predicate | State sequence | Generated / distinct |
| --- | --- | ---: |
| `NoSuccessfulRead` | Exact size 1 → complete one-byte payload → valid `DONE` → unchanged final stat → reconcile → close → File Provider receives URL and item. | 311,570 / 129,542 |
| `NoSuccessfulRead` with `OriginalSize = 0` | Exact size 0 → valid `DONE` with no payload → unchanged final stat → close → File Provider receives URL and item. | 217,448 / 90,555 |
| `NoInterruptedRead` | One byte staged → disconnect before `DONE` → transport error → stage removed → error callback. | 131,248 / 57,994 |
| `NoInitialStaleRejection` | Stage created → ID missing at first resolution → stale-item error → stage removed → error callback. | 9,531 / 4,259 |
| `NoStaleVersionRejection` | Modern stat and list → size 1 to 2 and modification time 0 to 1 → new metadata published before the pre-receive comparison → stale explicit version rejected → stage removed. | 40,923 / 17,063 |
| `NoPostCheckRefreshRejection` | Stream and final stat complete → new listing updates cache before reconciliation → explicit fetch fails → stage removed. | 312,073 / 129,750 |
| `NoReplacementSocketRejection` | The selected socket resolves to an unrelated modeled identity → identity check fails → stage removed → error callback. | 48,600 / 19,885 |
| `NoReplacementMountBytesOnDisk` | Bytes from a changed modeled mount reach the temporary stage → receive fails → stage removed → error callback. | 131,884 / 58,288 |
| `NoRetiredLookup` | Lookup samples old metadata → listing retires ID → lookup commit and callback both yield absence. | 73 / 53 |

## Bounds on stronger read claims

| Predicate | Counterexample and source or model assumption | Generated / distinct |
| --- | --- | ---: |
| `NoCleanupFailure` | Stage closed → task cancellation observed → removal fails → orphaned stage and cancellation error. Swift attempts removal with `try?`. | 316,075 / 131,392 |
| `NoSuccessAfterCancel` | Last callback check passes → cancellation → completed URL and item handed off. Swift checks both task and progress once before the callback. | 316,061 / 131,384 |
| `AuthorizedAtHandoff` | Last callback check passes → intended transport disconnects → completed URL and item handed off. The bytes were read on the intended socket before the disconnect. | 318,500 / 132,412 |
| `ExportedAtHandoff` | Last callback check passes → mount changes → completed URL and item handed off. The volume check precedes the last callback check. | 318,509 / 132,415 |
| `ParentListableAtHandoff` | Last callback check passes → parent disappears → completed URL and item handed off. The parent check also precedes the callback. | 318,521 / 132,421 |
| `BytesMatchInitialRevision` | A rewrite preserves all observed metadata → a payload from the rewritten file is staged → both stat observations and the explicit token agree → URL and item handed off. Swift derives the version from metadata. | 318,984 / 132,616 |
| `AbsoluteLegacyLength` | Legacy evidence with low word 1 → model supplies payloads of 1 and 2 bytes → count 3 passes the reduced-width rule at `DONE` → URL and item handed off. The model allows bounded stream counts independently of the original exact size. | 327,539 / 136,377 |
| `NoSameLowBitsRewrite` | Original and rewritten revisions agree in legacy observations → reduced-width count 3 matches low word 1 → version checks agree → URL and item handed off. The modeled equality abstracts away full-size evidence. | 333,543 / 138,810 |
| `NoForeignBytes` with `AllowUSBSerialReuse = TRUE` | Under the alternate model assumption, the authorization relation accepts an identity that shares the original identifier, so the stronger byte-origin claim fails. This establishes a dependency on the base model's identity assumption. | 340,442 / 142,222 |

## Metadata ordering

The recorded `M4Lookup` counterexamples invalidate both `LookupDoesNotRegressCache` and `LookupReturnsLatestListing`. The item remains present under the same ID throughout this sequence.

| Step | Action | Remote version | Latest listed version | Stored version | Lookup sample or result |
| ---: | --- | --- | --- | --- | --- |
| 1 | Initial | old | old | old | — |
| 2 | Resolve | old | old | old | — |
| 3 | Capture stat | old | old | old | old sample |
| 4 | Change file | new | old | old | old sample |
| 5 | Publish listing | new | new | new | old sample |
| 6 | Commit lookup | new | new | old | old result |
| 7 | Return lookup | new | new | old | old result delivered |

TLC first reached step 6 for `LookupDoesNotRegressCache` after 44 generated and 32 distinct states. It reached step 7 for `LookupReturnsLatestListing` after 69 generated and 50 distinct states. In the retirement witness, the listing instead sets the cache to absent at step 5. The presence guard leaves both stored version and lookup result absent through step 7.

In reviewed Swift, `item(for:)` awaits metadata and then calls `recordLookup`. `recordLookup` finds the same ID in the current directory snapshot and reconciles the supplied stat against that row. The same-format stat can replace newer metadata because the commit checks presence without checking the ordering of the observations. `save` persists the changed state, and the extension uses the returned row to construct its item callback. [Browser lookup](../../../Sources/ADBKit/AndroidStorageBrowser.swift#L25) · [Cache commit](../../../Sources/ADBKit/AndroidBrowseState.swift#L190) · [Extension item callback](../../../FileProviderExtension/FileProviderExtension.swift#L22)

The earlier implementer reported a scripted Swift check against the reviewed M4 source. A refresh saved size 5 with a changed version, then the delayed lookup returned the initial size 3 and persisted size 3 under the same ID. The pre-existing unstaged fixture records those assertions. This report is separate evidence from the finite TLC run and its abstract `old` and `new` versions. The original Swift command and transcript were unavailable during the retry.
