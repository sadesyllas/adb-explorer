# M14 Brass Scout icon verification

The approved Brass Scout tile retains the source artwork’s fedora, face, earpiece, and teal background. The app catalog has transparent corners and approximately 10% padding on each side. Its seven PNG sizes cover the ten standard macOS icon slots from 16 to 1024 pixels. The provider catalog traces the matching silhouette as a monochrome Symbol Image Set. The eye and hatband cutouts are transparent so Finder can apply its usual sidebar tint.

## Signed bundle

Built source `ffb7f10` in Debug using the project’s documented Apple Development signing workflow. Xcode 27.2 (27B52) built the app and embedded provider for macOS 13.0. Strict verification passed for both signatures.

| Bundle | Observed resources and metadata |
| --- | --- |
| App | `CFBundleIconFile` and `CFBundleIconName` both select `AppIcon`. `Contents/Resources` contains `AppIcon.icns` and `Assets.car`. The catalog lists all ten macOS icon slots. |
| File Provider | `CFBundleIcons.CFBundlePrimaryIcon.CFBundleSymbolName` selects `BrassScout`. The provider’s `Assets.car` contains that name as a version 3 vector glyph with monochrome renditions. |

`NSWorkspace.shared.icon(forFile:)` on the signed app rendered Brass Scout at 16 and 192 pixels. Loading `BrassScout` from the signed extension with `Bundle.image(forResource:)` returned a template image. At a 13-point symbol configuration, all three scale requests rendered the fedora, earpiece, and face with two open eye cutouts. A rendered alpha check found the four separate shapes and exactly two enclosed holes in each case.

On macOS 27.2.1 (26B131), ordinary Quit and an atomic signed bundle swap kept the existing app path, Finder mount, and port 5037 listener PID 96530. The relaunched app retained port 5037 as the selection and logged reuse of its sole registered domain. The signed app and provider were active with CDHashes `643c7b8fd9c65c54fd76a921213f053694e4e5dc` and `9fda73e2296868c7ce49c321e0f9615707e9ee3c`. The prior signed bundle is under `DerivedData/M14-pre-icons.gb6oTd`.

All 114 tests passed in `swift test`.

## Live Finder

The user confirmed the approved app artwork looked fine in both the small Finder list and 192-point icon views. With the signed app and provider active, the user saw a folder on the existing **Android Devices** sidebar row and confirmed Brass Scout on the separate fresh fixture row.

The mounted domain and PlugInKit both resolved the expected `org.adbexplorer.ADBExplorer.FileProvider` identifier and embedded extension path. A read-only Launch Services lookup reported that the extension could provide icon resources and returned `CFBundleSymbolName = BrassScout` in the registered icon dictionary. Finder’s Favorites snapshot had zero matches for the name or mount path. Apple's FruitBasket sample uses the same nesting and its provider ships the custom symbol in its own asset catalog. The sample also has a nested `CFBundleIconFile` for its provider raster app icon. The fresh fixture displayed Brass Scout using the current plist and catalog, without a separate provider raster app icon. [Apple sample](https://developer.apple.com/documentation/fileprovider/synchronizing-files-using-file-provider-extensions)

## Status item build and deployment

Source `c7e7ee9` builds one shared Brass Scout source into both targets. The regular menu bar button requests the monochrome symbol at 16 points. The existing isolated trial button retains its wrench. Strict signature verification passed. The deployed app and provider returned AppKit templates with 17 × 15 point bounds and byte-identical 2× raster output. Both eyes and the brim remain visible at that scale.

Ordinary Quit and an atomic bundle swap installed the updated build in the existing development path. The app and its provider ran as PIDs 26751 and 26757 with CDHashes `e19c986bb8ec7cc121cb0a7c1f02fb0c60c56ab0` and `9fda73e2296868c7ce49c321e0f9615707e9ee3c`. The app again reused its sole registered domain. The mount inode, selected port 5037, and listener PID 96530 stayed the same. The previous signed bundle is under `DerivedData/M14-pre-menubar.txkfS3`.

The user saw Brass Scout in the live regular menu bar, clicked it, and used **Open in Finder** successfully. The session lacked the system permission to capture the menu bar or control it through System Events. For reopening, dismissal, and control operation, the signed M16 native-panel replays exercised those paths. The M14 app diff against reviewed M16 leaves the status button’s target and action, panel toggle, keyboard behavior and Finder action intact. [M16 menu interaction evidence](../M16/README.md#r1-keyboard-compatibility)

## Empty sidebar fixture

A signed fixture under the previously enabled M8 fixture identity registered a fresh **M14 Brass Scout Trial** domain and started its provider. It used private store names, a separate preference suite, and an empty ADB port allowlist. Icon Services resolved each signed extension bundle path to `BrassScout`. The user’s sidebar observation differed between the existing and fresh locations despite the bundle lookup succeeding for both. The trial also had a different bundle and domain identity and a different build number. This comparison therefore demonstrates that Finder can display the custom symbol on the installed macOS, with the cause of the existing row’s folder icon still unresolved.

The regular build 1 archive and the successful build 14 fixture have the same Brass Scout vector rendition SHA in the app and provider catalogs. Both compile a regular-weight, medium-scale, monochrome version 3 template at 11, 13 and 17 points. Both hosts select the color `AppIcon`. Each provider has the same `CFBundleIcons.CFBundlePrimaryIcon.CFBundleSymbolName` dictionary and the same File Provider extension configuration. Both use the same signing team and equivalent role entitlements after normalizing the fixture’s App Group suffix. Build 2 has a larger rendition with the same template metadata. The differing bundle IDs, App Groups, bundle paths, build versions, and domain age prevent this comparison from identifying the cause.

After the live check, ordinary Quit stopped the wrench host. The fixture removed only `adb-explorer-m14-sidebar-probe` using `preserveDirtyUserData` and exited. Its mount and running app disappeared. PlugInKit again pointed to the earlier dormant M8 fixture bundle. The regular mount inode and port 5037 listener PID stayed the same.

## Optical sizing and in-place update

The user asked for a larger glyph in both surfaces. The shared outline grew by 14% around its center, with the guides widened to leave optical margins. The menu bar still configures the image at 16 points and uses the same square status button. These are ink bounds measured at half coverage from 4× AppKit rasters with regular weight and medium scale.

| Comparison | Brass Scout before | Brass Scout after | Representative macOS symbols |
| --- | --- | --- | --- |
| Finder, 13 pt | 12.50 × 10.25 pt | 13.75 × 11.75 pt | Folder 14.50 × 11.75 pt, Home 15.50 × 13.25 pt, Recents 13.00 × 13.00 pt |
| Menu bar, 16 pt | 15.00 × 12.75 pt | 17.00 × 14.50 pt | Wi-Fi 16.25 × 12.75 pt, Spotlight 16.50 × 15.50 pt |

The Finder comparison matches the folder glyph’s vertical center at +0.12 pt from the render center. The status item comparison matches Spotlight’s at +0.25 pt. The signed app and extension again returned byte-identical template renders at the menu bar size.

App and provider bundle build numbers increased from 1 to 2 for a regular in-place upgrade with the same bundle IDs and domain. Both signed and targeted macOS 13.0. After the swap, Launch Services resolved the symbol at the regular embedded provider path, and the app reused the single existing mount. The signed app and provider ran as PIDs 27656 and 27667 with CDHashes `214eb9267f691d67b0b014c135f206254c59c659` and `3a2f2935aae429d941f121709a9c518eacebb22b`. Port 5037 remained selected on the same daemon. The previous signed bundle is under `DerivedData/M14-pre-size.TQpMa6`. The user still saw a folder on that build’s existing sidebar row and asked for the menu icon to be about 1.5 times its visible size. [Finder sidebar icon guide](https://developer.apple.com/documentation/fileprovider/setting-the-finder-sidebar-icon) · [Bundle build version](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleversion)

## Menu-only sizing

The regular status button now uses the native variable width and a symbol configuration of up to 23 points, bounded by the system status bar thickness. Its target, action, tooltip, and accessibility name are unchanged. The trial keeps its square button and wrench. The signed provider asset catalog and the app’s color icon resource are byte-identical to the previous install.

The system reported a 22-point status bar. An offscreen native `NSStatusBarButton` in a 22-point frame drew 24.50 × 20.75 pt of ink at 4×, compared with 17.25 × 11.50 pt on the previous native button. The vertical margins measured 0.50 and 0.75 pt. The new button also drew with clear top and bottom edges at 1× and 2×. A 24-point configuration touched the top edge in the same test. The status button remained a template and the regular variable-length item reserved a 44-point wide frame in the native size probe. This is native button drawing in an offscreen context. The live menu bar still needs visual confirmation.

The signed build was deployed using the existing app path, mount, selected ADB port and daemon. The previous signed bundle is under `DerivedData/M14-pre-23pt.AA7SFK`.

## Same-domain update probe

Apple’s macOS SDK header for `NSFileProviderManager.add` says an existing identifier updates the display name and hidden state in place. The File Provider sidebar documentation describes how to specify an icon. Neither document promises an icon refresh for an already registered domain.

A separate signed, hidden fixture added back the exact domain object retrieved from File Provider without changing any fields. The add emitted `NSFileProviderDomainDidChange`. The probe confirmed that the display name, hidden, enabled and disconnected states, mount URL and inode, and backing-store identity all matched across the call. It removed its own empty domain and exited without installing a status item or using ADB. The pre-existing dormant fixture registration was restored. The notification and unchanged state establish a same-field update for the test domain. They do not establish that Finder reloads sidebar icon pixels. [Apple’s domain add API](https://developer.apple.com/documentation/fileprovider/nsfileprovidermanager/add(_:completionhandler:))

The first local signed diagnostic stopped before the regular domain’s add because its startup preflight failed. A second diagnostic ran a separate read-only preflight with named checks. The `NSFileProviderDomain` initially reported no backing-store identity. It became available on the third read, about 0.7 seconds after launch. The domain’s expected identity, display name, enabled and connected state, mount URL and inode all passed. A separate read-only File Provider lookup confirmed the same active provider and mounted domain.

The apply pass rechecked those fields, then passed the exact existing regular domain object to `add` once without changing it. The diagnostic observed `NSFileProviderDomainDidChange` 8 milliseconds later. The same domain fields, mount URL and inode, and backing-store identity all matched after the call. The normal signed app was restored in the same transaction, and no diagnostic code is installed in it. The app again reused its sole registered domain. The saved port 5037 and listener PID 96530 stayed the same. The user confirmed that the regular Finder row still showed the folder after republication.

## Finder-only relaunch

The Finder process started November 12, before the existing domain was mounted on November 30. Opening new Finder windows and relaunching the app and File Provider had reused that same Finder process. This left a process-local presentation difference untested.

With the user’s authorization and no active Finder copies, a normal Quit closed Finder and opening the existing mount started a new Finder process. The Finder PID changed from 1340 to 30517. Window 77442 opened **Android Devices** with the sidebar visible. The same enabled domain, embedded provider path, mount inode 21589950, app PID 29802, selected port 5037, and listener PID 96530 remained in place. The user confirmed the fedora and two eyes on the regular **Android Devices** row under **Locations**. That is the observed result after this relaunch, following the earlier app upgrade and domain republication. It does not establish that a Finder relaunch is generally required.

## 20-point menu bar trial

The user found the live 23-point glyph crowded. The normal signed app now uses a configuration of up to 20 points. The existing status item action, accessibility name and template tint behavior carry over. The standalone button measurements use the same conservative 22-point frame and 4× drawing check as above.

| Symbol configuration | Native ink bounds | Top and bottom margins |
| --- | --- | --- |
| 16 pt, previously small | 17.25 × 11.50 pt | 5.00 / 5.50 pt |
| 20 pt, current | 22.50 × 19.25 pt | 1.25 / 1.50 pt |
| 23 pt, crowded live | 24.50 × 20.75 pt | 0.50 / 0.75 pt |

At 1× and 2×, the 20-point render also kept both vertical frame edges clear. The color app icon and provider catalog match the prior build byte for byte. The deployed normal app and provider target macOS 13.0 and ran after republication as PIDs 29802 and 29809 with CDHashes `f9350432f360bb1daabae486519b8ccf359cb2e0` and `3a2f2935aae429d941f121709a9c518eacebb22b`. The user subsequently asked to try 18 points and reported that both the menu rendering and the visible Finder glyph needed refinement.

The standalone package test rerun passed all 114 tests after an earlier run failed in an existing ADB server discovery case.

## Independent menu and sidebar sizing

The app loads the original monochrome vector template as an `NSSymbolImageRep`, including at the requested 18 logical points. That configuration is nominally 36 pixels at 2×. The native status button’s previous drawing policy visibly clipped the faceplate at 18 points in offscreen drawing. Letting AppKit scale the symbol proportionally to fit kept the fedora, earpiece, rounded faceplate and both eyes. The app still hands the native vector template to the button. The 1× and 2× draws used their respective backing resolutions.

The File Provider embeds a separate `BrassScoutSidebar` vector template. Its contour is 20% larger around the same center, with separate margin guides sized for Finder. The app keeps the previous contour and its variable-width status item. All sizes below are ink bounds measured at half coverage, in logical points. The sidebar is a 13-point AppKit comparison of the bundled provider glyphs.

| Surface | Backing scale | Previous drawing | Updated drawing |
| --- | --- | --- | --- |
| Menu bar at 18 pt | 1× | 19.00 × 13.00 pt, clipped | 19.00 × 17.00 pt |
| Menu bar at 18 pt | 2× | 19.00 × 12.50 pt, clipped | 19.00 × 16.50 pt |
| Sidebar at 13 pt | 1× | 14.00 × 12.00 pt | 16.00 × 13.00 pt |
| Sidebar at 13 pt | 2× | 13.50 × 11.50 pt | 16.50 × 14.00 pt |

Both updated menu renders kept clear top and bottom edges in a 22-point frame. The 4× sidebar measurement grew from 13.75 × 11.75 pt to 16.75 × 14.50 pt. Both compiled catalogs contain vector glyphs, and `CFBundleSymbolName` in the provider and Icon Services both resolve `BrassScoutSidebar`. The approved color `AppIcon.icns` matches the prior signed bundle byte for byte.

Signed build 3 targets macOS 13.0. The regular app and provider ran after ordinary Quit and the atomic swap as PIDs 30869 and 30879 with CDHashes `5b9ba99a65ebf03641fb43602e5d71b510474f16` and `a304a06fb7b5e842bb81029351f92ed19f5994c3`. Finder PID 30517 and its **Android Devices** window stayed open. The original domain, mount inode, and ADB listener stayed in place. The prior signed bundle is under `DerivedData/M14-pre-18-sidebar.FwwuPl`. The user confirmed the live 18-point menu icon’s size and sharpness. The **Android Devices** row under **Locations** still looked like the earlier small Scout in that running Finder. That observation does not distinguish an earlier cached rendition from Finder fitting the larger rendition to the same bounds.

The user authorized a second normal Finder-only relaunch while no copies were running. Finder PID 31279 opened **Android Devices** window 77463 with the sidebar visible. The same app, enabled domain, mount inode 21589950, and ADB listener PID 96530 stayed in place. Icon Services confirmed the active build 3 provider selects `BrassScoutSidebar`. The user confirmed that the glyph appeared larger and asked for another increase. All 114 Swift tests passed on build 3 source.

## Larger Finder-only variant

Build 4 increases only the dedicated provider contour by a further 20% around its center. The side bearings leave room for the enlarged glyph even when a sidebar cell scales it down. The color app icon is byte-identical to build 3, and the 18-point menu code and vector rendition are unchanged.

A native AppKit source list compared build 3 and build 4 in proportional-fit icon cells. Each cell used the provider glyph at 13 points and sat alongside system symbols for Home, Documents and Network. These measurements show the drawn ink in the cells and do not measure a live Finder row.

| Icon cell | 1× build 3 → build 4 | 2× build 3 → build 4 |
| --- | --- | --- |
| 18 pt | 15 × 12 → 16 × 14 pt | 15.5 × 12.5 → 17 × 14 pt |
| 20 pt | 16 × 14 → 18 × 15 pt | 16.5 × 14 → 19 × 15.5 pt |
| 22 pt | 16 × 14 → 19 × 17 pt | 16.5 × 14 → 20 × 17 pt |

Both eyes stayed open at each backing scale in the 22-point cell. At 2×, their enclosed areas increased from 24 and 26 pixels to 37 and 44 pixels. In the narrower cells the new glyph still grew, with at least half a point on each horizontal side at half coverage.

The strictly verified app and provider target macOS 13.0. They ran as PIDs 31544 and 31552 with CDHashes `d45cc5b341fb5e407b532ab2f3f2439d815de1cd` and `07c5af7b2e60bd735db639e1b4584852996bb209`. The previous signed bundle is under `DerivedData/M14-pre-larger-sidebar.LMIigE`. At the user’s request, an ordinary Finder-only relaunch changed Finder PID 31279 to 31681 and reopened the same enabled **Android Devices** domain in window 77477. Icon Services resolved the installed build 4 sidebar template, and the original mount inode, saved port 5037, and ADB listener PID remained the same. The user asked to see two more pixels. All 114 Swift tests passed on build 4 source.

## Two-pixel sidebar comparison

The regular **Android Devices** window was wholly on the external 1× display. The signed build 5 candidate scales the same provider contour by 12% around its center. The status button code and its vector rendition are unchanged. The color `AppIcon.icns` is byte-identical.

At 1×, a 24-point native AppKit source-list icon cell drew the build 4 glyph 17 physical pixels tall and the build 5 glyph 19 pixels tall. A matched 22-point cell drew both at 17 pixels, and matched 18- and 20-point cells also held their previous heights. At 2×, the respective gains were zero pixels in the 18-, 20-, and 22-point cells and four pixels in the 24-point cell. These are offscreen observations in representative source-list cells. The actual live Finder cell size remains unknown.

A separate unregistered asset test reduced only the side bearings. It still drew 17 pixels of height at 1× in the 22-point cell and moved the visible ink onto a side edge. At 2×, it gained one physical pixel of height while reaching the edge. Build 5 keeps the safe side bearings and the approved unstretched shape.

The strictly verified build 5 app and provider target macOS 13.0. They ran at the regular path as PIDs 32051 and 32058 with CDHashes `9a7c8d614ef17bc854c211b0a1e24aa1cbd15614` and `7a8e1c6adb8753510e4b51c2c32bc0947834d2f1`. The same Finder process, one original enabled domain and mount inode, and ADB listener remained in place. The previous signed bundle is under `DerivedData/M14-pre-two-pixels.7GHiIi`. The user has the native-size and magnified offscreen A/B available to judge the candidate before another live Finder trial.

The user requested that live trial and confirmed no Finder copies were running. A graceful Finder-only relaunch changed PID 31681 to 32257 and opened the original **Android Devices** location in window 77500 with the sidebar visible. Icon Services resolved the installed build 5 symbol. The signed app, sole enabled domain, mount inode 21589950, ADB listener PID 96530, and selected port 5037 stayed in place. The live size awaits the user’s observation.

## Sidebar midpoint

The user asked to see the midpoint between the 17- and 19-pixel comparisons. Build 6 uses the midpoint of the two vector contours and their side bearings. It preserves the approved shape, open eyes, status item, and color icon. The installed app’s menu glyph rendition hash and color icon bytes match build 5.

The matched 24-point AppKit cell drew 17, 18, and 19 physical pixels of height at 1× for builds 4, 6, and 5 respectively. At 2×, it drew 34, 36, and 38 pixels. In the 22-point cell, the same order measured 17, 16, and 17 pixels at 1× and 34, 33, and 34 pixels at 2×. The native source-list icon cells reproduce proportional fitting at the named size. Finder’s live cell may use different geometry. The user received a matched 1× triptych with neighboring folder icons and a 5× pixel zoom.

Signed build 6 targets macOS 13.0. The regular app and provider ran as PIDs 32675 and 32682 with CDHashes `30987d219519e8a5bff6cc9b88d7c5bfb2ada623` and `7d1b52a0bcf05784ec26f9b85cfb06399f515d0e`. The user requested to see that installed midpoint. A graceful Finder-only relaunch changed PID 32257 to 33038 and opened **Android Devices** in window 77524 with the sidebar visible. The same enabled domain, mount inode 21589950, ADB listener PID 96530, and saved port 5037 stayed in place. All 114 Swift tests passed on build 6 source. The user approved this observed sidebar size and requested the M14 review.

The approved app icon, 18-point native menu bar item, and Finder sidebar midpoint are in the deployed signed build 6. The code and assets for this build are at `a5069bb`. The sidebar size approval is a live observation of **Locations**. The backing-scale measurements above describe the AppKit comparison cells.

## Independent review

On macOS 27.2.1 the reviewer built a clean Git archive of `7d816a3` with the shared Debug scheme, Apple Development signing, temporary DerivedData and a separate bundle identifier. Both fresh bundles passed strict signature verification. Their plists and Mach-O binaries specify macOS 13.0. The color `AppIcon.icns` bytes and every named icon rendition in the compiled catalogs matched installed build 6. AppKit returned native vector templates for the 18-point status image and the separate provider symbol. Icon Services rendered the same 16- and 192-pixel color images as the earlier signed app.

The reviewer reproduced 18 and 36 physical pixels of sidebar ink at 1× and 2× in the 24-point AppKit comparison cell. The 22-point cell gave 16 and 33 pixels. The user approved the actual Finder sidebar and menu bar on the running Mac and used the regular status item to open **Android Devices**. The status button’s accessibility label, tooltip, target and action match reviewed M16. Its signed panel replays cover dismissal, reopening and keyboard operation on both presentation paths. A native macOS 13 menu or Finder run remains unverified. [M16 keyboard and interaction results](../M16/README.md#r1-keyboard-compatibility)

Read-only checks confirmed the same running app, embedded provider, Finder, ADB process and domain mount inode recorded for build 6. The source-build check never launched the temporary app. Two package runs from the temporary checkout encountered loopback failures, including “Address already in use.” The standalone `swift test --disable-sandbox --no-parallel` run from the project checkout passed all 114 tests.

## Repeat

Build the signed app as described in the [project README](../../README.md#build-and-run-locally). Set `app` to the built bundle path and run:

```sh
provider="$app/Contents/PlugIns/ADBExplorerFileProvider.appex"
codesign --verify --strict --deep "$app"
codesign --verify --strict "$provider"
plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist"
plutil -extract LSMinimumSystemVersion raw "$provider/Contents/Info.plist"
plutil -extract CFBundleIconFile raw "$app/Contents/Info.plist"
plutil -extract CFBundleIconName raw "$app/Contents/Info.plist"
plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleSymbolName raw "$provider/Contents/Info.plist"
assetutil --info "$app/Contents/Resources/Assets.car"
assetutil --info "$provider/Contents/Resources/Assets.car"
```

In Finder, open the app’s containing folder, use a small list icon, and then use a large icon in icon view. Launch the signed app and use **Open in Finder** to inspect **Android Devices** in the sidebar with the provider active. [Apple’s File Provider sidebar icon guide](https://developer.apple.com/documentation/fileprovider/setting-the-finder-sidebar-icon)
