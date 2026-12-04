#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
IDENTITY="${KHU_SIGN_IDENTITY:-KH Studio Local Signing}"
[ -n "$IDENTITY" ] && [ "$IDENTITY" != "-" ] || { echo 'A stable signing identity is required' >&2; exit 1; }
mkdir -p build
# Versioned shared inputs keep isolated builds and scoped test receipts reproducible.
python3 -B -I packaging/generate-ui.py
CORE=(Sources/KHUStub/*.swift Sources/KHUpdaterCore/*.swift build/Changelog.swift)
FLOOR="apple-macos13.0" # Match the app’s declared minimum, not this build Mac’s OS.
ARCHS="arm64 x86_64"    # Both slices: a launchd job on the other architecture must still run.

# swiftc's -target is single-arch (a second -target silently wins), so compile each arch
# into a thin sibling and merge. The kit and launcher both consume these binaries.
universal() {
  local out="$1"; shift
  local thin=() arch
  for arch in $ARCHS; do
    swiftc -parse-as-library -O -target "${arch}-${FLOOR}" -o "${out}.${arch}" "$@"
    thin+=("${out}.${arch}")
  done
  lipo -create "${thin[@]}" -output "$out"
  codesign --force --sign "$IDENTITY" --timestamp=none "$out"
  codesign --verify --strict "$out"
}
# Sparkle 2, weak-linked (docs/SPARKLE-INTEGRATION.md): one build/khu binary serves the app, the
# agent's base/versions/<v> copy and base/bin/khu, and only the bundled .app carries the framework.
# A weak link keeps every standalone copy launching, so the shipped linkage is asserted in the gate.
SPARKLE=(-F vendor/khsparkle -Xlinker -weak_framework -Xlinker Sparkle
         -Xlinker -rpath -Xlinker @executable_path/../Frameworks
         -import-objc-header vendor/khsparkle/khsparkle.h vendor/khsparkle/libkhsparkle.a)
case "${1:-build}" in
  build)
    universal build/khu "${CORE[@]}" Sources/khu/*.swift "${SPARKLE[@]}"
    universal build/khu-stub Sources/KHUStub/*.swift Sources/khu-stub/*.swift
    echo "built build/khu build/khu-stub (universal: $(lipo -archs build/khu))"
    ;;
  test)
    python3 -B -I Tests/test_startup_refusal.py --output "${TMPDIR:-/tmp}/khu-startup-refusal-$(uuidgen)"
    universal build/khu "${CORE[@]}" Sources/khu/*.swift "${SPARKLE[@]}"
    # ConnectionWindow.swift is compiled with the tests so the first-run window's states are
    # checked headlessly, without a desktop (its test-only surface is behind KHU_TESTS).
    swiftc -parse-as-library -O -target "$(uname -m)-${FLOOR}" -D KHU_TESTS -o build/khu-tests "${CORE[@]}" Sources/khu/ConnectionWindow.swift Tests/Runner/*.swift "${SPARKLE[@]}"
    ./build/khu-tests
    ;;
  test-cli)
    # For the Python fixtures that enrol a Mac against a key they generate: only a test build can
    # name that key (`KHU_TEST_KEY`). Production `build.sh build` has no such switch.
    swiftc -parse-as-library -O -target "$(uname -m)-${FLOOR}" -D KHU_TESTS -o build/khu-test-cli "${CORE[@]}" Sources/khu/*.swift "${SPARKLE[@]}"
    echo "built build/khu-test-cli (test build: KHU_TEST_KEY names the key its fixtures sign with)"
    ;;
  *)
    echo "usage: $0 [build|test|test-cli]" >&2; exit 2 ;;
esac