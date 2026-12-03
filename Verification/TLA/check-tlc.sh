#!/bin/sh
set -eu

: "${TLA2TOOLS_JAR:?Set TLA2TOOLS_JAR to the absolute path of tla2tools.jar}"
if [ "$#" -lt 1 ]; then
    printf 'Usage: %s NEW_LOG_DIRECTORY [MODEL ...]\n' "$0" >&2
    exit 2
fi
mkdir "$1"
output=$(cd "$1" && pwd)
shift
cd "$(dirname "$0")"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

if [ "$#" -eq 0 ]; then
    set -- ./*.cfg
fi
models="$*"
java -version > "$output/java.txt" 2>&1
shasum -a 256 "$TLA2TOOLS_JAR" > "$output/jar.txt"
printf 'Model\tCheck\tOutcome\tGenerated\tDistinct\tDepth\n' > "$output/results.tsv"
tab=$(printf '\t')

run() {
    check=$1
    property=$2
    expected=$3
    shift 3
    report="$output/$model.$check.log"
    status=0
    java -Xmx1g -XX:+UseParallelGC -cp "$TLA2TOOLS_JAR" tlc2.TLC \
        -workers 1 -seed 10 -fp 0 -metadir "$scratch/$model.$check" \
        -noGenerateSpecTE -config "$configuration" "$@" "$model" > "$report" 2>&1 || status=$?
    case $expected in
        0) message='Model checking completed. No error has been found.' ;;
        12) message="Invariant $property is violated." ;;
    esac
    if [ "$status" -ne "$expected" ] || ! grep -Fq "$message" "$report"; then
        cat "$report" >&2
        printf '%s: expected exit %s, received %s\n' "$model.$check" "$expected" "$status" >&2
        exit 1
    fi
    if [ "$expected" -eq 0 ]; then
        grep -Fq ', 0 states left on queue.' "$report"
        outcome=pass
    else
        case "$check" in
            control-*) outcome=control ;;
            open-*) outcome=violation ;;
            *) outcome=witness ;;
        esac
    fi
    row=$(awk -v model="$model" -v check="$check" -v result="$outcome" \
        '/^[0-9]+ states generated, [0-9]+ distinct states found/ { generated=$1; distinct=$4 }
         /^The depth of the complete state graph search is/ { depth=$10; sub(/\.$/, "", depth) }
         /^State [0-9]+:/ { depth=$2; sub(/:$/, "", depth) }
         END {
             if (generated == "" || distinct == "" || depth == "") exit 1
             printf "%s\t%s\t%s\t%s\t%s\t%s\n", model, check, result, generated, distinct, depth
         }' "$report")
    printf '%s\n' "$row" | tee -a "$output/results.tsv"
}

for entry in $models; do
    model=${entry#./}
    model=${model%.cfg}
    case "$model" in
        ''|*[!A-Za-z0-9]*) printf 'Invalid model: %s\n' "$model" >&2; exit 2 ;;
    esac
    configuration="$model.cfg"
    run safety '' 0
    while IFS="$tab" read -r witness_model witness_property; do
        if [ "$witness_model" = "$model" ]; then
            run "$witness_property" "$witness_property" 12 -inv "$witness_property" -difftrace
        fi
    done < witnesses.tsv
    if [ -f violations.tsv ]; then
        while IFS="$tab" read -r violation_model violation_property; do
            if [ "$violation_model" = "$model" ]; then
                run "open-$violation_property" "$violation_property" 12 -inv "$violation_property" -difftrace
            fi
        done < violations.tsv
    fi
    while IFS="$tab" read -r control_model control_property fault; do
        if [ "$control_model" = "$model" ]; then
            configuration="$scratch/$model.$fault.cfg"
            # Select the defective transition and check just its named safeguard.
            # Other safeguards may also detect the same injected defect.
            awk -v fault="$fault" -v property="$control_property" \
                '/^CONSTANT Control = / { print "CONSTANT Control = \"" fault "\""; next }
                 /^INVARIANTS$/ { print "INVARIANT " property; exit }
                 { print }' "$model.cfg" > "$configuration"
            run "control-$fault" "$control_property" 12 -difftrace
        fi
    done < controls.tsv
done
