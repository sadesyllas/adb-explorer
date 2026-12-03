#!/bin/sh
set -eu

: "${TLA2TOOLS_JAR:?Set TLA2TOOLS_JAR to the absolute path of tla2tools.jar}"
cd "$(dirname "$0")"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

tlc() {
    java -Xmx2g -XX:+UseParallelGC -cp "$TLA2TOOLS_JAR" tlc2.TLC \
        -seed 10 -fp 0 -metadir "$scratch/states" -noGenerateSpecTE "$@"
}

read_config() {
    sed -e "s/^    WorldChanges = .*/    WorldChanges = $1/" \
        -e "s/^    OriginalSize = .*/    OriginalSize = $2/" \
        -e "s/^    AllowUSBSerialReuse = .*/    AllowUSBSerialReuse = $3/" M4Read.cfg
}

baseline() {
    printf '\n%s\n' 'M4Read, default bounds'
    tlc -workers 2 M4Read
    printf '\n%s\n' 'M4Read, two remote changes'
    read_config 2 1 FALSE > "$scratch/two-changes.cfg"
    tlc -workers 2 -config "$scratch/two-changes.cfg" M4Read
    printf '\n%s\n' 'M4Read, initially empty file'
    read_config 1 0 FALSE > "$scratch/empty.cfg"
    tlc -workers 2 -config "$scratch/empty.cfg" M4Read
    printf '\n%s\n' 'M4Lookup'
    tlc -workers 2 M4Lookup
}

witness() {
    model=$1
    config=$2
    invariant=$3
    label=${4:-$invariant}
    status=0
    tlc -workers 1 -config "$config" -inv "$invariant" -difftrace \
        -dumpTrace json "$scratch/trace.json" "$model" > "$scratch/trace.log" 2>&1 || status=$?
    if [ "$status" -ne 12 ] || ! grep -Fq "Invariant $invariant is violated." "$scratch/trace.log"; then
        cat "$scratch/trace.log" >&2
        printf '%s\n' "Expected TLC to refute $invariant (exit 12), got $status." >&2
        exit 1
    fi
    printf '\n%s\n' "$label"
    python3 compact-trace.py "$scratch/trace.json"
    grep -F 'states generated,' "$scratch/trace.log"
    rm "$scratch/trace.json"
}

traces() {
    for invariant in NoSuccessfulRead NoInterruptedRead NoInitialStaleRejection \
        NoReplacementSocketRejection NoReplacementMountBytesOnDisk NoStaleVersionRejection \
        NoPostCheckRefreshRejection NoCleanupFailure NoSuccessAfterCancel AuthorizedAtHandoff \
        ExportedAtHandoff ParentListableAtHandoff BytesMatchInitialRevision AbsoluteLegacyLength \
        NoSameLowBitsRewrite; do
        witness M4Read M4Read.cfg "$invariant"
    done
    read_config 1 0 FALSE > "$scratch/empty.cfg"
    witness M4Read "$scratch/empty.cfg" NoSuccessfulRead NoSuccessfulRead-Empty
    read_config 1 1 TRUE | sed '/^    NoForeignBytes$/d' > "$scratch/usb-serial-reuse.cfg"
    witness M4Read "$scratch/usb-serial-reuse.cfg" NoForeignBytes
    for invariant in LookupDoesNotRegressCache LookupReturnsLatestListing NoRetiredLookup; do
        witness M4Lookup M4Lookup.cfg "$invariant"
    done
}

case ${1:-safety} in
    safety) baseline ;;
    traces) traces ;;
    *) printf 'Usage: %s [safety|traces]\n' "$0" >&2; exit 2 ;;
esac
