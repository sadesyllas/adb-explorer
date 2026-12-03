# M10 TLC results

The four baseline runs finished on November 30, 2026. TLC reported `Model checking completed. No error has been found.` for each run and exited successfully. These are finite model checks for the read path in reviewed Swift commit `f379ea9533dd10ad4ba60ae8f16731c8dce73fc0`.

```sh
export JAVA_HOME=$(/usr/libexec/java_home -v 17)
export PATH="$JAVA_HOME/bin:$PATH"
export TLA2TOOLS_JAR="$HOME/.local/share/lib/tla2tools.jar"
sh Verification/M4/check-tlc.sh safety
```

TLC2 `2026.11.28.004411` (`40a7882`) ran with Eclipse Adoptium OpenJDK `17.0.21.1` on arm64 macOS. TLC used breadth-first search, two workers, seed `10`, fingerprint polynomial index `0`, a `2g` JVM heap limit, and the parallel garbage collector. Each run used a temporary state directory. TLC uses state fingerprints, so a fingerprint collision remains possible.

| Model and configuration | Generated | Distinct | Queue at completion | Search depth |
| --- | ---: | ---: | ---: | ---: |
| `M4Read` with `M4Read.cfg` | 339,744 | 140,804 | 0 | 31 |
| `M4Read` with `WorldChanges = 2` | 3,598,809 | 1,366,957 | 0 | 33 |
| `M4Read` with `OriginalSize = 0` | 246,124 | 101,769 | 0 | 31 |
| `M4Lookup` with `M4Lookup.cfg` | 130 | 80 | 0 | 9 |

All three `M4Read` runs used `LowBits = 1`, `MaxFrame = 2`, `MaxCount = 3`, and `AllowUSBSerialReuse = FALSE`. The default configuration uses `OriginalSize = 1` and `WorldChanges = 1`. It checks `StageOwnership`, `ReceiveEvidence`, `NoReadForInitiallyStaleID`, `NoForeignBytes`, and `NoReplacementMountBytesAtHandoff`. Each variant changes only the named bound. `M4Lookup` has a fixed finite domain of an old version, a new version, and an absent item. Its baseline checks `RetiredAtCommitStaysAbsent`.

| Input | SHA-256 |
| --- | --- |
| `tla2tools.jar` | `df7cef5d37bcca879817424c001696e07fd094d68a72690449af3045fd972469` |
| `check-tlc.sh` | `b792e09b2a9d8904dcef38acb478fde70f1efea04b60f148603e647b6d6884fb` |
| `M4Read.tla` | `147c755eb2466ca528a1f755b6e6a8752ce963cf36dd81ac843146e1a008f243` |
| `M4Read.cfg` | `f4aa9e5a6a7fa4729e3154da9b9b7d7c5c9cb2ea6347cb0401f8131289fa72c8` |
| Generated `two-changes.cfg` | `4ba96cfa96948e2d4f10789f9904c8d898894e03132953f5bfdb6f8c0afb3823` |
| Generated `empty.cfg` | `c7a8edbb7ea27384465913969acc4077a71f6032ba30b70354ea2d2088dc6179` |
| `M4Lookup.tla` | `f10aeaa086b3b2555317dad09a4a508dc0bd21ba2e9ca927914841a7c0b85431` |
| `M4Lookup.cfg` | `61f98ffae56272259e350f288e2d9506e526593004d9e3017758fc150c352848` |
