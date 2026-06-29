#!/usr/bin/env bash
# Build tetride for the target (Linux 32-bit ARM, fully static) and host (macOS).
# Usage:
#   ./build.sh arm       # cross-compile to arm-linux-musleabihf (the Pi target)
#   ./build.sh mac       # native macOS build (host)
#   ./build.sh           # default: arm
set -euo pipefail

cd "$(dirname "$0")"
TARGET="${1:-arm}"
STRIP="${STRIP:-/opt/homebrew/opt/llvm@20/bin/llvm-strip}"

build_arm() {
    echo ">> cross-compiling: arm-linux-musleabihf (static)"
    zig build-exe src/main.zig \
        -target arm-linux-musleabihf -lc \
        -O ReleaseSafe \
        -femit-bin=build/tetride-arm
    if [[ -x "$STRIP" ]]; then
        "$STRIP" -s build/tetride-arm -o build/tetride-arm
    fi
    echo ">> done:"
    ls -lh build/tetride-arm
    file build/tetride-arm
}

build_mac() {
    echo ">> native build: macOS (host)"
    # Zig 0.15.x can't link against the macOS 26 (Tahoe) SDK's TBD v4 stubs,
    # so libSystem resolves to nothing. Pin to the 15.4 SDK sysroot, whose
    # stubs Zig parses correctly. (Falls back to the 15.0 SDK, then default.)
    local sdk=""
    for cand in \
        /Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk \
        /Library/Developer/CommandLineTools/SDKs/MacOSX15.sdk; do
        if [[ -d "$cand" ]]; then sdk="$cand"; break; fi
    done
    if [[ -n "$sdk" ]]; then
        echo "   using SDK sysroot: $sdk"
        zig build-exe src/main.zig -lc -O ReleaseSafe \
            --sysroot "$sdk" -femit-bin=build/tetride-mac
    else
        echo "   (no 15.x SDK found; trying default sysroot)"
        zig build-exe src/main.zig -lc -O ReleaseSafe \
            -femit-bin=build/tetride-mac
    fi
    echo ">> done:"
    ls -lh build/tetride-mac
    file build/tetride-mac
}

mkdir -p build
case "$TARGET" in
    arm) build_arm ;;
    mac) build_mac ;;
    *)  echo "unknown target: $TARGET (use 'arm' or 'mac')"; exit 1 ;;
esac
