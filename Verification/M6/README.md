# M6 Finder mutations

## Permanent deletion checkpoint

The provider advertises permanent deletion for regular files and directories on writable exported volumes. The phone, volume, and domain roots remain protected. The deletion command checks the device, exported mount, parent identity and source metadata. Directory removal avoids symbolic links and refuses nested mount points. The provider reports a lost reply as unconfirmed and rechecks the source on a later presentation. A confirmed deletion retires the cached subtree and asks File Provider to refresh the parent and working set. Recreating the same byte path receives a new Finder ID.

The scripted ADB peer exercised a quoted directory name, lost exit acknowledgement and replay, a replacement source, and denied writes. The state test covers deletion of a visited nonempty directory, directory and working-set removals, and new IDs after relaunch. The in-process File Provider replay covers a quoted file name, the permanent-delete callback, a surviving sibling, published removals, unsupported Trash, and protection for a volume root. The final serial Swift package suite passed all 95 tests and both M6 File Provider replays passed. Earlier package runs hit the existing loopback address-in-use failure.

```sh
swift test --disable-sandbox --no-parallel
sh Verification/M6/check-extension.sh --disable-sandbox --no-parallel
```

## Physical Android deletion

The authorized USB phone on the existing port 5037 listener was tested through the production `ADBFileSystem.delete` implementation. A fresh UUID-named directory under `/storage/emulated/0/Download` held a regular file, two nonempty directories and a sibling control. The files and nested directories used names containing spaces and apostrophes. The probe checked the exact directory entries and fixture bytes before deletion. It confirmed the regular-file deletion in about 0.27 s and the uninterrupted nonempty-directory deletion in about 0.44 s, including independent ADB checks that the requested entries were absent.

A loopback relay matched the second directory's exact parent and name, received Android's successful shell exit frame, and withheld that frame. ADBKit returned an unconfirmed result in about 0.38 s. Direct ADB stat checks found the directory and its child absent before replay. Replaying with the original metadata confirmed absence in about 0.28 s. The sibling's bytes and metadata matched throughout. Production deletion removed the disposable control and empty fixture, and direct ADB confirmed the fixture path was absent.

The first trial exposed that Android 14 Toybox `find -delete` prints deleted paths by default. ADBKit treated that stdout as an unconfirmed result after the directory had already been removed. The command now suppresses `find` stdout and retains its exit status and diagnostics. The final phone trial used a fresh fixture with that fix. The trial compiled a temporary driver with the production Swift sources and used the same exit-frame interception technique as M5. [Android 14 Toybox find](https://android.googlesource.com/platform/external/toybox/+/android-14.0.0_r1/toys/posix/find.c) · [M5 relay procedure](../M5/README.md#repeat-the-checks)

## Signed Finder trial

Xcode 27.2 built the Apple Development app and the embedded extension. Both passed strict signature verification. The extension's code-directory hash was `f529497cfbcb50e769e93579f5a8c2254e7d4b88`. The trial temporarily ran that bundle from the existing development app path. It used the existing Android Devices domain on macOS 27.2.1 and the authorized Samsung on ADB port 5037.

Finder Apple events renamed a quoted regular file, moved a quoted nonempty folder to another folder, and permanently deleted a disposable file. Direct ADB verified the exact destination names, retained device inodes and bytes for the renamed file and moved subtree, physical absence of the deleted file, and unchanged control bytes. File Provider reported the deletion capability and omitted Trash for the exact deletion target. The unified log showed three confirmed callbacks from the installed extension path. The original signed app returned to its prior path with the same hash, the test fixture was removed, and the registered domain and ADB listeners stayed in place.

## Rename and move on Android

The probe used production ADBKit and a UUID-named Download fixture on the authorized Samsung. It renamed a regular file containing spaces and quotes, confirmed its original inode and bytes, and then attempted a move onto an existing file. Both files retained their original contents and metadata after the collision. It reparented a nonempty directory with an exact quoted name. The scoped relay received Android's successful exit frame and withheld it. Direct ADB checked both parents, the directory, and its child before replay. ADBKit reported an unconfirmed outcome, and replay with the original metadata confirmed the same directory inode at the destination. The scoped fixture was then removed and its absence confirmed.

The File Provider callback replay verified the same file ID and content version, a changed parent and filename, updates from both folder anchors and the working set, and no content-fetch request. The state replay also verified stable descendant IDs and paths after relaunch. The scripted ADB peer verified collision and known cross-filesystem error handling.

The approved Android move uses the exact target and rejects parent mounts with distinct mount IDs or filesystem numbers before dispatch. Android 14's Toybox checks the destination again before calling `rename`. A destination can appear between the check and the call. Android 14 MediaProvider FUSE declines `RENAME_NOREPLACE`, and M5 observed that the phone's shared volume refuses hard links. Toybox can fall back to copying after an unexpected `EXDEV` even within a checked mount. Success requires finding the original inode at the exact destination, and the handset trial exercised the ordinary rename path. `M6-D1` · [Android 14 Toybox move](https://android.googlesource.com/platform/external/toybox/+/android-14.0.0_r1/toys/posix/cp.c) · [Android 14 MediaProvider FUSE](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/refs/tags/android-14.0.0_r1/jni/FuseDaemon.cpp) · [M5 publication verification](../M5/README.md#publication-repair-verification)

The Android 6.0.1 and 8.1 Toybox move applets also fall back to copying after `EXDEV`. Their options lack an exact-target argument, so an existing destination directory can change where `mv` places the item. Checking the stock Toybox and Toolbox applet lists for those releases and Android 14 yielded no separate rename-only applet. [Android 6.0.1 Toybox move](https://android.googlesource.com/platform/external/toybox/+/android-6.0.1_r1/toys/posix/cp.c) · [Android 8.1 Toybox move](https://android.googlesource.com/platform/external/toybox/+/android-8.1.0_r1/toys/posix/cp.c)

## Review repairs

After the R1–R5 repairs, the serial package suite passed all 95 tests and the replay script passed all 10 M6 callback tests. A repeat was needed after the existing loopback address-in-use failure.

### Directory deletion and terminal replies (R1 and R2)

The provider now uses Android `rmdir` for a nonrecursive directory request and reserves tree removal for the explicit recursive option. On the Samsung, `rmdir` removed a verified empty directory and rejected a verified nonempty one. A child created after the observed version changed the parent timestamp. Retrying the nonrecursive operation with that original observation rejected the removal and preserved the child. Explicit recursive deletion removed only the scoped trees. The sibling's bytes and metadata matched throughout and the exact fixture was removed.

The callback replay checks `directoryNotEmpty`, working-set removals for explicit recursive deletion, success on replay of a retired ID after relaunch, and preservation of its replacement. A stale base or confirmed permission refusal carries the current item in a deletion rejection. Disconnection and an unconfirmed outcome remain distinct File Provider errors. [Apple delete callback](https://developer.apple.com/documentation/fileprovider/nsfileproviderreplicatedextension/deleteitem(identifier:baseversion:options:request:completionhandler:))

### Move identity and live replay (R3 and R4)

Before a move with usable inode evidence, the provider records the original item and exact target. A later directory refresh can preserve that ID using read-only evidence. The rename replay dropped the shell exit, reopened the persisted store, refreshed the directory and checked the working set, then retried with the original ID and version. A separate destination inode kept its own ID. A cross-folder replay refreshed the source before the target and verified both folder listings and the working set. Replaying a known placement checked the live item and distinguished an unchanged file, a missing path and a replacement without sending another move or requesting contents.

### Combined edit and move (R5)

The provider applies the exact same-volume move and then uses the existing version-checked staged save. The replay verifies the file ID and prior content version after the move, returns contents as pending when staging fails, and checks the exact uploaded and published bytes when the same callback succeeds on replay. A collision stops the combined request before any bytes are staged. `M6-D2`

In the signed recheck, a coordinated edit and rename on the mounted fixture produced one combined File Provider callback. The repaired extension logged confirmation, and direct ADB matched the edited bytes at the exact renamed path. The same trial confirmed the ordinary Finder rename, nonempty-folder move, and permanent delete. Both development signatures passed strict verification. The final extension hash was `52f089832a9a744e6dc887587a496bf4c15a2c3d`. The final runner waited for the upload stage to disappear, restored the original signed host with its recorded hash, and verified the fixture was absent. An earlier runner restored the host as soon as the edited bytes appeared, so its remaining owned stage was verified and removed from that disposable fixture separately.

### Permission changes and interrupted directory moves

The callback regressions at `83ea160` use the production browser, persistent store and File Provider extension with a scripted ADB peer. After a denied removal, the peer continued to report the original directory and refused list access. Both the initial callback and a retry after relaunch failed. A later retry confirmed absence at the original location, and a new folder at that name received a fresh ID. In the control where read access returned, Finder received a deletion rejection carrying the current item. Move replay also checked the directory itself, returning a readable empty folder and declining the same inode when its listing was denied.

The interrupted-move replay withheld the final reply for a directory containing a previously visited child. Looking up the old name retired both entries from the visible cache. After the store reopened, a new folder and file at the old location received separate IDs. Once the renamed directory appeared, the provider checked the child at its new location, restored its original ID, and retained that ID in the working set. A separate replay replaced the moved file with an unreadable directory. Its former ID stayed out of the working set.

The final serial run passed all 95 package tests and 14 M6 callback replays in one temporary package prepared by the callback script. Earlier attempts hit the existing loopback address-in-use failure. The 18 M5 callback replays also passed during the repair.

Xcode built the takeover source with Apple Development signing. The app and extension passed strict signature verification, with extension hash `58d62785584933bbb3bf04ef891e77532d0282a8`. The mounted Finder and Samsung observations above apply to their recorded builds. The permission changes and callback orderings in this section were exercised locally.

### Lost-reply directory confirmation

The independent reviewer's original callbacks reproduced both failures on the pre-repair source. After a lost delete reply and a denied ordinary lookup, the relaunched provider returned success for a directory the peer still reported present. After a lost rename reply, an immediate retry returned the moved directory even though the peer denied a listing at its new name.

At `4e87e2f`, the provider persists the source and parent identities before a delete can suspend. The recursive-delete regression drops the shell exit, retires the directory through an ordinary lookup, and retries through a freshly opened provider. The retry checks the original directory on Android and returns `cannotSynchronize` while the peer denies list access. A later read confirms absence. The next duplicate completes without another device request.

The rename regression also drops the exit and reopens the provider before any parent refresh. Android's replay reports the original inode at the exact destination. Finder receives an error and no item while the peer denies list access there. After the same empty directory becomes listable, a fresh retry returns its original ID, correct parent and new name without requesting contents.

The final serial run passed all 95 package tests and 16 M6 callback tests in a temporary package assembled as in `check-extension.sh`. Xcode built the repair with Apple Development signing. The app and its embedded provider both passed strict signature verification. The extension hash was `1f4f856a587ef1433327e8418b23197ebc73fe6c`. The two new interruption sequences used the scripted ADB peer. The signed Finder and Samsung mutation trials above apply to their recorded builds.

### First deletion after an inaccessible-directory lookup

On the pre-repair source at `ddc314f`, the independent reviewer's original regression reproduced a successful delete callback after an ordinary Finder lookup hid a known directory. A separate ADB stat still identified the original inode. The genuinely unknown-ID control passed on that source.

The repair at `31481db` preserves an original directory and its parent when a successful stat is followed by a list denial. The directory disappears from Finder as before. A subsequent deletion checks the original location in its device and volume. A proven absence or different inode confirms that the original is gone. When the original is listable again, the ordinary deletion path checks the Finder version and honors the recursive option. Inconclusive identity or continued denial leaves the request unconfirmed. The evidence survives extension relaunch and introduces no background device requests. `M6-D6`

Six focused callback regressions cover the same-provider lookup and delete, a genuinely unknown identifier, relaunch after hiding, nonrecursive refusal for a nonempty directory, recursive removal and duplicate acknowledgement, and rejection of a stale base version. The fixtures also cover directory enumeration, a child lookup denied at its parent, and a parent refresh. In the replacement cases, independent scripted ADB stats verify that the replacement inode survives at the exact original path. A replacement discovered by a parent refresh receives a fresh Finder ID.

The exact permission changes and callback orderings above used the production File Provider and browser with a scripted ADB peer. Xcode built the repair with Apple Development signing. The app and its embedded provider both passed strict signature verification, with extension hash `8b782609266019de1a864c9b6c885f1137ba7873`. Physical Finder and Samsung mutation coverage applies to the signed builds identified above.

The final serial runs passed all 95 package tests, all 22 M6 callback tests, and all 18 M5 callback regressions for shared browsing and import code. Earlier package runs encountered the intermittent loopback address-in-use error. The final runs used `swift test --disable-sandbox --no-parallel` and the M5 and M6 callback scripts with the same options.

### Directory identity with legacy LIST and modern stat

The independent reviewer's paired reproduction failed on the mixed protocol at `6fa9248`. The production File Provider enumerator issued an ID and version for an empty directory. After list access was denied and then restored, a relaunched provider refused that version. A separate `LST2` still reported filesystem 27, inode 77. With modern listing and stat, the same callback reached the scoped `rmdir` and a separate stat confirmed absence.

At `e7aa9d5`, on a device with `stat_v2` and legacy LIST, enumeration stats each displayed directory to check list access. The repair keeps the inode, filesystem and full version evidence from that probe alongside the version Finder receives. Repeated enumeration and unchanged rechecks preserve that version across relaunch. A distinguishable ctime or inode change can now advance the version even when LIST returns the same name and mtime. A first positive stat for a row from an older store establishes a new version. Continued denial or a peer without enough identity evidence still leaves the original request unconfirmed. `M6-D8`

Five callback tests exercise the production enumerator, item lookup, stored item versions and permanent deletion. The paired mixed and modern checks keep the first emitted version across repeated enumeration and relaunch, then verify the exact scoped removal command and independently stat the path. Separate checks verify a replacement inode survives, an old version cannot remove a changed directory, and the newly issued version can remove it. The legacy-only and older-store controls exercise recovery with and without a published inode.

The callback controls used the production File Provider and a scripted ADB peer. Xcode built the repair with Apple Development signing, and the app and embedded provider passed strict signature verification. The extension hash was `10a85eb1f0319518fbd1963a4c6fc088f4e73e68`. The real Finder and Samsung observations apply to the earlier builds identified above.

The final serial runs passed all 95 package tests, 27 M6 callbacks and 18 M5 regression callbacks. Earlier runs encountered the intermittent loopback address-in-use error. The final commands were `swift test --disable-sandbox --no-parallel` and the M5 and M6 callback scripts with the same options.

### Accepted risk on legacy delete retry (R7)

M6 closed with R1–R6 resolved. The user accepted R7 for the first release after reviewing the empty-folder reproduction and possible recursive impact. The decision applies to a same-build retry of an interrupted deletion on a peer using legacy LIST and legacy STAT when the saved source metadata cannot distinguish a replacement at the original path. `M6-D12`

In the independent review at `798b394`, the production File Provider enumerated an empty folder from a fresh store, issued a nonrecursive delete, and received no exit acknowledgement after the original was removed. The same build reopened its store and retried the exact Finder ID and version before another folder enumeration. A different empty directory now occupied the same path, with the same size and whole-second mtime. The store held no source filesystem or inode. The retry ran `rmdir`, reported success, and a direct filesystem check confirmed the replacement was gone. In the control with legacy LIST and modern stat, the provider retained the original inode, returned `deletionRejected`, and the replacement survived.

Both replays used a scripted ADB peer running the emitted shell commands against disposable directories on the Mac. The signed Finder and Samsung trials above cover ordinary mutations. For an explicit recursive request, the same source check precedes tree removal, so a matching replacement could also lose its contents. That consequence follows from the code. The R7 reproduction exercised only nonrecursive deletion. [Directory deletion implementation](../../Sources/ADBKit/ADBFileWrites.swift)
