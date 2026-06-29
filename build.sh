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
    # Link against the system SDK explicitly so libSystem resolves.
    zig build-exe src/main.zig -lc -O ReleaseSafe \
        -femit-bin=build/tetride-mac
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
