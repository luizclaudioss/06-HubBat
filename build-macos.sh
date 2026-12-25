#!/bin/sh
# Builds the native macOS hubbat application (build/macos/hubbat.app) using Apple Clang
# and macOS system frameworks only.
#   ./build-macos.sh          build build/macos/hubbat.app
#   ./build-macos.sh test     run all macOS and portable unit/integration tests
#   ./build-macos.sh verify   verify architecture, linkage, plist, codesign, CLI, and app lifecycle
#   ./build-macos.sh clean    remove build artifacts
set -e
cd "$(dirname "$0")"
has_j=0
for arg in "$@"; do
    case "$arg" in
        -j|-j*) has_j=1 ;;
    esac
done
if [ "$has_j" -eq 0 ]; then
    jobs="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
    exec make -j"$jobs" -f macos/Makefile.macos "$@"
fi
exec make -f macos/Makefile.macos "$@"
