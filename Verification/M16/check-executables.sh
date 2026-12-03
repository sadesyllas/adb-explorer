#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
m16_adb=${1:-"$HOME/Library/Android/sdk/platform-tools/adb"}
m16_scratch=$(mktemp -d)
trap 'rm -rf "$m16_scratch"' EXIT
clang -x c - -o "$m16_scratch/adb" <<'C'
#include <arpa/inet.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    struct sockaddr_in local = {
        .sin_len = sizeof(local), .sin_family = AF_INET,
        .sin_port = htons(atoi(argv[1])), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)
    };
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0 || bind(listener, (struct sockaddr *)&local, sizeof(local)) || listen(listener, 8)) return 1;
    for (;;) pause();
}
C
swiftc -emit-library -emit-module -module-name ADBKit Sources/ADBKit/*.swift \
    -emit-module-path "$m16_scratch/ADBKit.swiftmodule" -o "$m16_scratch/libADBKit.dylib"
swiftc -I "$m16_scratch" -L "$m16_scratch" -lADBKit -Xlinker -rpath -Xlinker "$m16_scratch" \
    App/ADBConnectionController.swift Verification/M16/ExecutableProbe.swift -o "$m16_scratch/executable-probe"
PATH=/usr/bin:/bin ADB_USB=0 ADB_MDNS=0 ADB_LOCAL_TRANSPORT_MAX_PORT=5554 \
    ANDROID_USER_HOME="$m16_scratch" ANDROID_SDK_HOME="$m16_scratch" ADB_VENDOR_KEYS="$m16_scratch" \
    "$m16_scratch/executable-probe" "$m16_adb" "$m16_scratch/adb"
