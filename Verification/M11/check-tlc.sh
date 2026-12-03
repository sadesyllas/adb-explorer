#!/bin/sh
set -eu

: "${TLA2TOOLS_JAR:?Set TLA2TOOLS_JAR to the absolute path of tla2tools.jar}"
cd "$(dirname "$0")"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

tlc() {
    java -Xmx1g -XX:+UseParallelGC -cp "$TLA2TOOLS_JAR" tlc2.TLC \
        -workers 1 -seed 10 -fp 0 -metadir "$scratch/states" -noGenerateSpecTE "$@"
}

witness() {
    model=$1
    property=$2
    status=0
    tlc -config "$model.cfg" -inv "$property" -difftrace "$model" > "$scratch/$property.log" 2>&1 || status=$?
    cat "$scratch/$property.log"
    if [ "$status" -ne 12 ] || ! grep -Fq "Invariant $property is violated." "$scratch/$property.log"; then
        printf '%s\n' "Expected TLC to refute $property (exit 12), got $status." >&2
        exit 1
    fi
}

(cd ../M4
    witness M4Lookup LookupDoesNotRegressCache
    witness M4Lookup LookupReturnsLatestListing
)
tlc -config M11Lookup.cfg M11Lookup
for property in NoCurrentSuccess NoRefreshedSuccess NoReconfirmedSuccess NoFreshStatPublishes \
    NoRetiredRejection NoReappearedRejection NoSupersededParentDenial NoReconfirmedListingProtectsBranch \
    NoAccessProbeProtectsBranch NoUnchallengedDenialRetiresBranch NoDirectDenialAfterFolderAccess \
    NoUnchallengedDirectDenialRetiresFolder CallbackUsesLatestListing; do
    witness M11Lookup "$property"
done
