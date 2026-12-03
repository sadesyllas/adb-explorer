# M15 Finder refresh on the selected ADB server

## Deployed failure

On macOS 27.2.1 (26B131), Finder showed only Download in the open Internal Storage folder. An independent ADB listing on the authorized Samsung on port 5037 returned 18 top-level entries, including DCIM and Download. A refresh reached the signed File Provider and returned error `-1004` before an ADB command. A standalone signed probe could verify a freshly discovered listener. The probe ran under a different launcher.

A temporary diagnostic build at source `f888f00` added logging at proof publication and at each provider verification guard. Xcode 27.2 built it for macOS 13.0 with the existing Apple Development identity, App Group and provider entitlements. After ordinary Quit, the signed build replaced the bundle at `DerivedData/Build/Products/Debug/Android Devices.app`. The previous bundle is preserved in `DerivedData/M15-rollback.8LpvpT/Android Devices.app`. Launch reused the registered domain, kept ADB PID 96530 listening on 5037, and triggered provider folder reconciliation.

| Observation | Result |
| --- | --- |
| Host | PID 99825, CDHash `54822bec6eca42014438e1f41ce9f873e2510463`. It saw one transport and published listener generation `4009320` on 5037. |
| Deployed provider | PID 99827, CDHash `08e80b02b4e73944f341a7e24140322faaf749fa`. It ran from the regular app’s embedded `.appex` and read the same generation. |
| Verification guard | Boot and both `net.inet.tcp.pcblist64` calls succeeded. Two well-formed responses contained one and two TCP records respectively. Neither had an eligible listener for the published port. |

The provider’s TCP table view lacked the record required for its pre-command verification. The host had already published the live listener’s generation. The diagnostic recorded socket metadata and counts only.

A second signed build queried the known selected daemon and its listening descriptor from the real extension, PID 1660. The SDK’s `proc_pidinfo(PROC_PIDTBSDINFO)` succeeded with 136 bytes. `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)` returned zero bytes and `EPERM` on all three observed callbacks. Basic process metadata cannot establish which process owns a newly connected TCP socket. The TCP table still omitted the matching listener.

A temporary XPC probe embedded in the signed extension ran on demand as PID 1808. It used the existing App Sandbox, App Group and outgoing network capabilities. The extension and service required each other’s signing identity. The service could not verify the selected listener generation on either callback. The probe sent no ADB commands. The shared server kept its PID and listening socket throughout both checks.

## Host-assisted verification

The restricted File Provider service successfully authenticated both signed peers. Repeating the TCP table check in the running menu app still returned false, after the proposed listener matched both the App Group snapshot and the host’s tracked server. Checking the selected ADB process’s descriptors independently verified the accepted half of the same loopback connection. That path restored live enumeration. The shipped code omits the diagnostic table check in the host and the temporary XPC probe.

For each new Finder TCP socket, the extension first tries its direct listener proof. When that fails, it submits the published identity and this socket’s loopback source port through the authenticated service. The menu app validates the current published and tracked listener, then checks that its process accepted the exact connection. Neither side caches an authorization for a later socket. The provider sends ADB bytes on its original socket only after one verification path succeeds.

## Signed Finder and physical phone

Verified implementation `abff94a` with Xcode 27.2 and macOS 27.2.1 (26B131). Both bundles target macOS 13.0 and passed strict Apple Development signature checks. The running host and provider mapped the executable inodes in the regular bundle at `DerivedData/Build/Products/Debug/Android Devices.app`. Their CDHashes were `85e1e7e51f7969124aa67ccc4860b027e64603a9` and `e00b4b5434d4964ff3bd5248d6c450e0ef2b8a8b`. The app and extension kept their existing entitlements. The original bundle is available at the rollback path above.

| Check | Result |
| --- | --- |
| Initial and restored folder | The open Internal Storage mount went from one entry to 18, including DCIM and Download. All 18 names matched the independent ADB listing after NFC normalization. The deployed extension recorded successful working-set reconciliation. |
| Phone-side addition and removal | A uniquely named empty folder appeared on the phone and was absent from the mount. The user's **Refresh Android Devices** click made it visible in the same Finder folder, bringing the count to 19. Removing the exact folder on the phone and using the same action brought the mount back to 18. |
| Ordinary Quit | Final host PID 4720 exited. ADB PID 96530 stayed on the same socket at `127.0.0.1:5037`. The mount continued to expose cached DCIM and Download. The exact test file's metadata was present and marked dataless. |
| Uncached read after Quit | Reading the owned dataless file via the mount returned exit status 1 and zero stdout bytes without timing out. The actual provider, PID 4722, returned `serverUnreachable` (`-1004`) with “Reopen Android Devices to access live files on this device.” This error is returned by the pre-command verifier. The scripted no-host check separately observes that the peer receives zero bytes from that connection. |
| Reopen and reconcile | A second uniquely named folder added while the app was quit remained absent from Finder until relaunch. Relaunch reused the same domain and made it visible in the same open Internal Storage folder. The previously dataless file returned its expected 21 bytes with SHA-256 `d454686f23ee444d954ed097c61ddeb40e504ed55f30b5d4cdfddd8e6ecdb61a`. |
| Cleanup | All owned fixtures were removed by exact path and are absent from both phone and mount. All 18 baseline entries remain. The regular app and provider remain running as PIDs 5199 and 5201, and the original ADB socket remains available. |

## Listener and regression replays

```sh
swift test --disable-sandbox --no-parallel
sh Verification/M8/check-controller.sh --disable-sandbox --no-parallel
python3 Verification/M8/check-provider-listener.py
for milestone in M5 M6 M8 M11 M12; do
  sh "Verification/$milestone/check-extension.sh" --disable-sandbox --no-parallel || exit 1
done
```

All 113 package tests, the M8 controller replay and 50 File Provider callback replays passed on the final source. An earlier package run hit the intermittent loopback address-in-use failure in a delayed-lookup fixture. The full rerun passed. The signed standalone M8 probe retained access to its original listener after the publisher exited and sent no ADB commands to its replacement.

The package replay `testProviderRetainsOriginalListenerAfterQuitAndRejectsReusedPort` exercised the host's exact-connection check against an accepted socket. The same proof failed after that socket closed. A replacement on the same port was identified as a forward and saw three connects with zero ADB bytes. The cases exercised direct verification, a running host that refused the replacement, and an unavailable host. The M8 controller replay also rejected the advertised forward when its originating server's table could no longer be fetched. All replacement and forward checks used disposable peers.

## R1 listener attribution

At `c3a8577` the host inspects the selected process’s socket descriptors after the TCP handshake. A distinct listener eligible for the selected IPv4 loopback address makes that connection unverified. A duplicated file descriptor shares its socket generation and does not add another candidate. Darwin uses its IPv4 capability flag for IPv4-mapped and dual-stack sockets, so the check includes those listeners even when their reported socket family is IPv6. [Darwin socket metadata](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/socket_info.c) · [Darwin TCP bind behavior](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/netinet/tcp_usrreq.c)

The focused replay `testHostAttributesConnectionOnlyToUniqueEligibleListener` accepted the selected listener with a duplicated descriptor and an IPv6-only sibling. It refused a distinct IPv4 loopback, IPv4 wildcard and dual-stack wildcard listener while the selected listener remained open. The ADB client then reached host confirmation with two eligible listeners and closed the test connection with zero protocol bytes.

All 114 package tests passed. The M8 signed standalone replay preserved its original listener after the publisher exited and sent no commands to its replacement. The M8 controller and provider callback replays also passed.

Xcode 27.2 built the repair with the existing Apple Development identity and entitlements. After ordinary Quit, the replacement was swapped into the regular path. The earlier signed bundle is preserved at `DerivedData/M15-pre-r1.aVOt1v/Android Devices.app`. Strict signature checks passed. The new host and provider CDHashes are `f50a366c8932ac48a3f095cc2f14d7d863f61f12` and `bfe8457e3be32b93d85572fb0679ddd9373db171`. The running host and provider, PIDs 7675 and 7677, mapped the matching executables.

The host reused the same registered domain and authenticated the provider connection. The deployed extension completed two fresh working-set reconciliations. The open Internal Storage mount still matched all 18 entries from the independent phone listing after NFC normalization, including DCIM and Download. ADB kept PID 96530 and its socket at `127.0.0.1:5037`. The earlier phone add/remove and uncached Quit/reopen observations were recorded on `abff94a`. The repair deployment repeated ordinary Quit and initial reconciliation with the same mount and listener.
