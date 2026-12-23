#!/bin/bash
#
# Builds whisper.cpp for iOS (device arm64 + simulator arm64) as ONE static
# xcframework: whisper.cpp/build-ios/WhisperCpp.xcframework.
#
# Only the iOS target (WhispererIOS) links it. The macOS app keeps linking
# whisper.cpp/build-static/*.a built by scripts/build-whisper-macos.sh.
#
# WHISPER_COREML stays OFF for the same reason as macOS: the fixed-shape
# MLMultiArray Core ML encoder is incompatible with audio_ctx. See CLAUDE.md,
# "No Core ML / ANE on the whisper.cpp path".

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC_DIR="$REPO_ROOT/whisper.cpp"
OUT_DIR="$SRC_DIR/build-ios"
IOS_MIN="${IOS_MIN:-26.0}"

CMAKE="${CMAKE:-$(command -v cmake || true)}"
for candidate in /opt/homebrew/bin/cmake /usr/local/bin/cmake /Applications/CMake.app/Contents/bin/cmake; do
    [ -n "$CMAKE" ] && break
    [ -x "$candidate" ] && CMAKE="$candidate"
done
[ -z "$CMAKE" ] && { echo "error: cmake not found" >&2; exit 1; }
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

build_slice() {
    local name=$1 sysroot=$2
    local dir="$OUT_DIR/$name"
    "$CMAKE" -B "$dir" -S "$SRC_DIR" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$sysroot" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN" \
        -DBUILD_SHARED_LIBS=OFF \
        -DWHISPER_BUILD_EXAMPLES=OFF \
        -DWHISPER_BUILD_TESTS=OFF \
        -DWHISPER_BUILD_SERVER=OFF \
        -DGGML_METAL=ON \
        -DGGML_METAL_EMBED_LIBRARY=ON \
        -DGGML_ACCELERATE=ON \
        -DGGML_BLAS=ON \
        -DGGML_OPENMP=OFF \
        -DGGML_NATIVE=OFF \
        -DWHISPER_COREML=OFF
    "$CMAKE" --build "$dir" --config Release -j"$(sysctl -n hw.ncpu)"

    local libs=(
        "$dir/src/libwhisper.a"
        "$dir/ggml/src/libggml.a"
        "$dir/ggml/src/libggml-base.a"
        "$dir/ggml/src/libggml-cpu.a"
        "$dir/ggml/src/ggml-metal/libggml-metal.a"
        "$dir/ggml/src/ggml-blas/libggml-blas.a"
    )
    for lib in "${libs[@]}"; do [ -f "$lib" ] || { echo "MISSING: $lib" >&2; exit 1; }; done
    xcrun libtool -static -o "$dir/libwhispercpp.a" "${libs[@]}" 2>/dev/null
    if nm "$dir/libwhispercpp.a" 2>/dev/null | grep -q "whisper_coreml"; then
        echo "error: Core ML symbols leaked into $name" >&2; exit 1
    fi
}

rm -rf "$OUT_DIR"
build_slice device iphoneos
build_slice simulator iphonesimulator

HDR="$OUT_DIR/headers"
mkdir -p "$HDR"
cp "$SRC_DIR/include/whisper.h" "$HDR/"
cp "$SRC_DIR"/ggml/include/*.h "$HDR/"

xcodebuild -create-xcframework \
    -library "$OUT_DIR/device/libwhispercpp.a" -headers "$HDR" \
    -library "$OUT_DIR/simulator/libwhispercpp.a" -headers "$HDR" \
    -output "$OUT_DIR/WhisperCpp.xcframework"

echo "OK: $OUT_DIR/WhisperCpp.xcframework (Core ML symbols absent)"
