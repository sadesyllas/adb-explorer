# M12 Finder media thumbnails

The replicated File Provider extension responds to Finder thumbnail requests using a temporary copy of the requested original. It captures the published item version, uses the same device, export, ancestor and version checks as a full fetch, and checks the item again before returning the thumbnail. It then removes its stage. Finder draws and caches the result. Unsupported media and items above the prototype limits use the system's normal icon. A failed item leaves the rest of the batch usable. [Thumbnail callback](../../FileProviderExtension/ThumbnailRequests.swift) · [Shared staged download](../../Sources/ADBKit/AndroidStorageBrowser.swift) · [Apple thumbnail protocol](https://developer.apple.com/documentation/fileprovider/nsfileproviderthumbnailing)

The extension uses Image I/O for still images and image sequences, AVFoundation for video frames and artwork, and Core Audio and AVFoundation for artwork and waveform generation. Quick Look can supply a content thumbnail for a recognized media type through an installed compatible provider. Container signatures and the root element of self-contained SVG let compatible renderers open some files with unfamiliar extensions. When a renderer requires a known suffix, the stage gets a temporary hard link. A known picture track uses a video decoder or a compatible video thumbnail provider, then the usual icon when neither can render a frame. [Media rendering](../../FileProviderExtension/MediaThumbnail.swift) · [Audio rendering](../../FileProviderExtension/AudioThumbnail.swift)

Before accepting a PNG or JPEG bitmap, the renderer checks its encoded data. For PNG it verifies chunk lengths and CRCs, then uses the macOS SDK’s zlib to verify the compressed stream and expected number of filtered scanline bytes for each frame. It discards inflated data in 32 KiB blocks and checks for cancellation between blocks. For JPEG it follows the primary image’s segment and scan markers. For dimensioned baseline and extended-sequential Huffman scans with in-file tables, it also counts all expected blocks from the frame dimensions and sampling factors, checks restart boundaries, and requires every component’s scan. The block check skips coefficient values, allocates no pixel buffer and checks for cancellation during the scan. Image I/O decodes the pixels and handles JPEG coding modes that receive marker-only validation, including progressive scans and streams with deferred height or external tables. Marker-only checks leave damage within an otherwise well-framed scan to Image I/O. The same checks apply to embedded artwork. [Image validation](../../FileProviderExtension/ThumbnailImageData.swift) · [JPEG scan validation](../../FileProviderExtension/ThumbnailJPEGScan.swift) · [JPEG specification](https://www.w3.org/Graphics/JPEG/itu-t81.pdf) · [PNG specification](https://www.w3.org/TR/png-3/)

The prototype allows two active thumbnail originals across overlapping requests. The per-original limit is 256 MiB, enforced during ADB framing even if the device has no exact length. A 30-second per-worker deadline requests cancellation, and a synchronous decoder may need to finish its current operation. Cancelling Finder’s batch reports cancellation while the worker keeps its permit and original until cleanup is safe. The renderer fits the result inside the dimensions Finder supplies up to 1,024 pixels on the longest edge. Image I/O downsampling accepts frames up to 120 million source pixels. The audio waveform uses peaks from up to the first 12 seconds of decoded samples. macOS owns the retained thumbnail cache. The existing metadata-observation limits also apply to thumbnail freshness. [ADB transfer limit](../../Sources/ADBKit/ADBFileSystem.swift) · [Version observations](../../README.md#finder-previews-and-copies)

## Signed Finder trial

The development Mac ran macOS 27.2.1 (26B131) and Xcode 27.2 (27B52). The signed Debug extension used the existing Android Devices domain and the authorized Samsung SM-A528B USB transport on port 5037. The existing listener on port 5041 remained running. The retained local corpus accounts for 816,511,047 bytes (778.69 MiB) before the replacement trials. The 320 unmodified synthetic M9 JPEGs account for 814,092,894 bytes, the nineteen additional samples account for 2,418,153 bytes, and the hidden `.nomedia` marker is empty. The marker existed before the first upload, leaving 339 visible items. The lighthouse was `IMG_3282.jpg`, SHA-256 `616634c6a1996030de868e37c425ede5bfab7e62640e90b77696752537e751f0`. The same hash was verified on the phone and in the original M9 fixture. [M9 baseline](../M9/README.md#finder-check)

The observer reported that previews began appearing as soon as the folder opened, including in List view. While scrolling, several images appeared every 2–5 seconds, and the previews were still there on revisit. The observer identified the lighthouse as `IMG_3282`, saw video frames for both H.264 and HEVC, saw yellow cover art on the MP3, and recognized waveforms on the M4A and WAV. The observer also reported about 24–30% CPU during initial folder loading. The process and measurement interval were unspecified. These are qualitative UI observations. The callback timings below measure individual jobs.

### Same-path replacement in Finder

Every trial changed only the fixture’s `0001.png`. The observer checked the small icon after **Refresh Android Devices** with Quick Look closed. The expected colors for the final three checks were withheld from the observer until they reported what they saw.

| Replacement | Android observations | Finder observation |
| --- | --- | --- |
| Original yellow to magenta at 22:54:09 | Size changed from 1,987 to 1,984 B. The 22:43:16 modification time stayed the same. The new hash matched the intended image. | The dataless placeholder showed 1,984 B after refresh. The small icon stayed yellow. Opening Quick Look separately showed the magenta image. |
| Magenta to lime at 23:00:45 | Size stayed 1,984 B. Modification time changed to 23:00:44 and the Android inode changed. The new hash matched the intended image. | The observer saw the small icon change to lime after a few seconds. |
| Lime to blue at 23:03:10 | An in-place write preserved 1,984 B, Android inode 1,286,145, filesystem 177 and modification time 23:00:44.000000000. Change time advanced. The new hash matched the intended image. | The small icon stayed lime for at least 30 seconds. After that observation, the materialized Mac file’s SHA-256 matched the exact blue bytes. |
| Blue to orange-red at 23:05:19 | The same in-place method preserved size, inode and filesystem. Both timestamps advanced and the modification time became 23:05:19.000000000. The new hash matched the intended image. | The observer saw a red small icon and a brief loading bar. The materialized Mac file’s SHA-256 matched the exact orange-red bytes. |

The blue and orange-red hashes were `d1b04cc78622038dc44fec85014c1433f5af9dcc63c32f7cfd65d2a3da69f96a` and `c327e06166bcf70890fc2a6d01e8397b8bc504e34ce307b4b71474d7cffd6221`. The scoped trace recorded working-set updates for the final three refreshes. The item was already materialized and the trace contains no thumbnail callback for those updates. A newer Android modification time coincided with a visible update in both cases on this Mac. The two preserved-time cases kept the old icon even though the changed file was available locally or in Quick Look. The trace leaves the Finder cache key and internal display path undetermined.

The initial mixed-media run used the earlier signed build. The signed build used for the paired in-place trials added a final handoff check on the actor that publishes new versions. The repaired provider checks the captured kind and version at handoff for every successful result, including a queued metadata-only item. A previously unknown ID must still be absent to report its original fallback. The callback replay rejects an older image or fallback after an updated version is observed, then returns the replacement on a new request. macOS supplies item identifiers and size in the request, so the extension uses the version it had published. [Apple thumbnail callback](https://developer.apple.com/documentation/fileprovider/nsfileproviderthumbnailing/fetchthumbnails(for:requestedsize:perthumbnailcompletionhandler:completionhandler:))

### Callback and staging measurements

The initial trace from 22:48:41.220 through 22:51:27.498 local time recorded 63 batches with 491 requested entries. Forty-two batches finished without a global error and 21 ended early. The batches delivered 340 per-item completions. Among 346 started worker jobs, the recorded original payload was 826,314,872 bytes (788.04 MiB) and encoded output was 138,058,187 bytes (131.66 MiB). The trace counted original ADB `DATA` bytes written locally, including bytes spent on requests later cancelled. It excludes ADB framing, metadata, lower-level USB overhead and payload discarded before a local write. The thumbnail byte count covers encoded output ready for callback and may include a result cancelled just before delivery.

The first encoded thumbnail was ready 712 ms after the first callback began. The lighthouse worker received 2,567,487 original bytes and returned 431,118 bytes at 1,024-pixel bounding dimensions. It took 944 ms from worker start, including 661 ms for staging and its checks, 27 ms for frame generation and 7 ms for encoding. The remaining time includes the final metadata check. The UI drawing delay and the time before Finder requested the lighthouse were outside that worker measurement. M9’s observer saw generic JPEG icons in the same JPEG corpus and could not distinguish the lighthouse by sight. M9 measured isolated 160 and 320 px encodes. The initial M12 Finder trial used 1,024 px output, so its encoded payload and wait times describe a different request size and workload.

| Output successfully encoded | Worker results | Median staged original | Median encoded output | Median generation | Median encoding | Median worker elapsed |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M9 JPEG | 320 | 2,543,933 B | 430,122 B | 32 ms | 7 ms | 778 ms |
| AVFoundation video frame | 4 | 282,059 B | 27,476 B | 30 ms | 1 ms | 770 ms |
| Embedded audio artwork | 2 | 23,080 B | 10,135 B | 9 ms | 1 ms | 767 ms |
| Audio waveform | 6 | 33,529 B | 65,774 B | 107 ms | 2 ms | 788 ms |

There were at least two separate reads of one uniquely sized M9 JPEG. An additional JPEG original was staged and encoded but did not reach the output count after the batch ended. The log shows overlapping demand, re-requests and cancelled work. A visible warm thumbnail without a callback is consistent with macOS reusing its cache. Process logging cannot identify specific system cache hits, their disk allocation, eviction timing, or whether the system separately holds materialized originals.

All 346 worker traces indicated their original stage was absent at exit, including two jobs that did not obtain a complete stage. The largest observed original was 2,580,616 bytes. The two-worker overlap and largest observed original bound simultaneous original data written to about 4.93 MiB in this fixture. Actual peak filesystem allocation was unmeasured. The returned encoded data gives the potential thumbnail cache payload before macOS overhead.

The initial mixed browse fetched roughly the whole fixture in original payload. A recognizable grid can be produced with demand-driven originals, and the logged overlapping requests already cancel and retry items. Preparing more originals ahead of time can add to this traffic. Smaller phone-side preview payloads could reduce USB traffic, with format coverage, Android permissions and generation cost still to evaluate. The results are input for a later product decision.

### Formats and negative cases

These results come from running the same renderer against the fixture on the development Mac with access to normal macOS media services. The Finder trace demonstrates both native video and audio routes, Image I/O, and regular-icon fallback for corrupt JPEG and text. Playback or thumbnailing by unrelated installed apps does not establish that the File Provider can invoke their decoders.

| Fixture | Result on this Mac |
| --- | --- |
| JPEG, PNG, GIF animation and animated PNG | Image I/O, including the byte-identical M9 lighthouse JPEG |
| H.264 in MP4 and HEVC in MOV | AVFoundation video frame |
| MP3 with a JPEG cover | Embedded artwork |
| AAC in M4A, FLAC, PCM WAV, Ogg Vorbis and MP3 with damaged cover data | Core Audio waveform from decoded samples |
| PNG, H.264 MP4 and PCM WAV with the same unfamiliar extension | Image, video frame and waveform from the detected contents |
| SVG tested separately with its normal suffix and an unfamiliar suffix | Equal Quick Look content thumbnails |
| XML with a non-media root, truncated PNG with either suffix, incomplete PNG pixel stream in intact chunks, half-length lighthouse JPEG with or without its original end marker | Usual icon fallback |
| Intact yellow-square and black PNGs, Adam7 PNG, intact black JPEG, and baseline, progressive, restart-marked and multi-scan sequential lighthouse JPEGs | Image I/O |
| MOV with FFV1 picture and readable PCM audio | Fallback on this Mac |
| Header-only corrupt JPEG and plain text | No thumbnail |
| Matroska with VP9 and Opus | No decoder or compatible thumbnail provider produced a frame in this build and configuration |

The trial used the currently installed Quick Look and Core Audio support. FFmpeg 9.1 generated the test inputs, and the extension rendered them through macOS frameworks. Coverage on other Macs depends on the system and installed providers. Remote references, unsupported container/codec combinations, corrupted media, and items beyond the prototype limits can keep the normal icon.

## Reproduce the checks

The targeted R5 repair passed all 75 Swift package tests, both M11 replay cases, the M12 callback replay, the local renderer matrix and strict signature checks on the development-signed app and embedded extension. The renderer and extension callback returned no thumbnail for the retained 1,283,745-byte JPEG, SHA-256 `8eebaca52a41079378ad610d6396fc113bcc5c05c8b4fe2210808c7b372e312e`. It keeps the first 1,283,743 bytes of the synthetic lighthouse and its original final two bytes. All 320 intact M9 JPEGs passed the completeness check. The optimized local validation run took 5.57 seconds in total with a median of 16.5 ms per image. That measures completeness validation alone. The historical Finder browse and physical replacement trials remain the evidence for UI behavior. After the last observation, cleanup confirmed all 340 expected filenames and SHA-256 hashes, removed those files from the exact phone fixture, and confirmed the directory was absent on the same authorized USB transport. The existing Finder domain, M4 recovery folder and recovered item, and both preexisting ADB listeners were checked before and after cleanup.

Run the package suite and callback replay from the repository root. The replay uses the extension’s thumbnail callback with isolated staging, a controllable renderer and the scripted ADB peer. It verifies cancellation during reception and while the decoder is held, confirms stage ownership and independent completion before releasing the held decoder, and checks eventual cleanup. It exercises stable fallback for incomplete PNG and JPEG data, a symlink beside a valid item, and valid and corrupt originals superseded during local generation. A mixed batch holds its first error callback while a normal lookup publishes a regular photo at a queued link’s path. The old request must report a stale version, an unchanged link must complete with no image, and a new request must render the photo. The callback replay generates its damaged JPEG by default. To use the retained acceptance fixture, set `ADB_M12_DAMAGED_JPEG` to its absolute path. The peer sends the bytes in ADB `DATA` packets of up to 65,536 bytes.

```sh
swift test --disable-sandbox
sh Verification/M11/check-extension.sh --disable-sandbox
sh Verification/M12/check-extension.sh --disable-sandbox
```

Generate the synthetic images and mixed fixtures in a uniquely named folder. Use the original local M9 JPEGs for a byte-for-byte replay, or regenerate the same scenes with the included M9 generator and lighthouse at zero-based index 281.

```sh
trial=$(mktemp -d /tmp/adb-m12-trial.XXXXXXXX)
fixture="$trial/M12-mixed-media-${trial##*.}"
swift Verification/M12/make-baseline-jpegs.swift "$fixture" 281
sh Verification/M12/make-media-fixtures.sh "$fixture" "$trial/replacement.png"
ffmpeg -v error -f lavfi -i 'testsrc2=duration=1:size=160x120:rate=8' \
  -f lavfi -i 'sine=duration=1:frequency=440' -c:v ffv1 -c:a pcm_s16le "$trial/ffv1-movie.mov"
swiftc FileProviderExtension/MediaThumbnail.swift FileProviderExtension/AudioThumbnail.swift \
  FileProviderExtension/ThumbnailImageData.swift FileProviderExtension/ThumbnailJPEGScan.swift \
  Verification/M12/ImageFixtures.swift Verification/M12/check-renderer.swift -o "$trial/check-renderer"
"$trial/check-renderer" "$fixture" "$trial/ffv1-movie.mov"
```

The renderer recreates the damaged lighthouse by default. With `ADB_M12_DAMAGED_JPEG` set it verifies the retained bytes against a separately generated cut. For additional intact JPEG controls, `jpegtran` can convert the original with `-progressive`, `-restart 3B`, or `-scans` with a file containing `0; 1; 2;`. Pass the resulting JPEG paths after the MOV path.

The renderer check expects results from the development Mac, including Matroska fallback. Set `ADB_PRINT_MEDIA_SUPPORT=1` to print the local results and requested-size fit without requiring those decoder names. Access to the normal macOS media services is necessary. A parent process sandbox can block AVFoundation or Core Audio even when the real Finder extension can use them.

Build and development-sign both targets using the [local build instructions](../../README.md#build-and-run-locally). Use a previously authorized physical device and the existing ADB server. Reserve only the new exact fixture name, seed `.nomedia`, and upload only that folder. Open its exact visible path through the signed Finder domain in Icon view with previews enabled. Ask the observer to locate the lighthouse and recognizable items from the mixed samples on first open, after scrolling, and on revisit. Direct observation is the evidence for what Finder displays. The callback log records work in the extension.

For the in-place comparison, prepare two visually distinct PNGs of the same length outside the fixture directory. Record the SHA-256, byte length, filesystem, inode, modification time and change time of the exact owned `0001.png`. Write the first replacement without truncating or swapping its inode, then restore its original modification time. Check the metadata and the new hash before refreshing Android Devices. Observe the small icon with Quick Look closed. Repeat the same in-place write with the second image and set a genuinely newer modification time. Record hashes and metadata again, refresh, and observe the small icon before opening Quick Look. The historic preserved-time cases kept the old icon, and the advanced-time cases displayed the replacement.

```sh
/usr/bin/log stream --style compact --level info \
  --predicate 'subsystem == "org.adbexplorer.ADBExplorer" AND category == "Thumbnails"'
```

Use the [fixture verifier](verify-fixture.py) to compare the exact directory and hashes over the checked USB transport. Its `retire` action verifies the fixture before removing its named files, removes the now-empty directory, and proves the exact path is absent. If the file was changed, pass `--replacement` with the local PNG most recently written successfully to the phone. For the historical paired trial this was the orange-red PNG, with the hash above. Use the original corpus hashes when the phone file is still the original.
