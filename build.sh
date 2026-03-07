#!/bin/bash
set -euo pipefail

# 前置检查
command -v zig >/dev/null 2>&1 || { echo "Error: zig not found. Install: https://ziglang.org/download/"; exit 1; }
command -v swiftc >/dev/null 2>&1 || { echo "Error: swiftc not found. Install Xcode or Xcode Command Line Tools."; exit 1; }
[[ "$(uname)" == "Darwin" ]] || { echo "Error: macOS required (uses Cocoa, Metal)."; exit 1; }

ROOT="$(cd "$(dirname "$0")" && pwd)"

# Sparkle framework
SPARKLE_VERSION="2.9.0"
SPARKLE_DIR="$ROOT/vendor/Sparkle"

if [ ! -d "$SPARKLE_DIR/Sparkle.framework" ]; then
    echo "==> Downloading Sparkle $SPARKLE_VERSION..."
    mkdir -p "$SPARKLE_DIR"
    curl -L -o "/tmp/Sparkle-${SPARKLE_VERSION}.tar.xz" \
        "https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
    tar -xf "/tmp/Sparkle-${SPARKLE_VERSION}.tar.xz" -C "$SPARKLE_DIR"
    rm "/tmp/Sparkle-${SPARKLE_VERSION}.tar.xz"
fi

BUILD_DIR="$ROOT/build"
APP_BUNDLE="$BUILD_DIR/Inert.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"

# Clean
rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR"

# Step 1: Build Zig static library
echo "==> Building Zig core..."
zig build -Doptimize=ReleaseFast
ZIG_LIB="$ROOT/zig-out/lib/libinert.a"

# Step 2: Compile Swift app
echo "==> Compiling Swift shell..."
SWIFT_FILES=(
    "$ROOT/macos/InertApp/AppDelegate.swift"
    "$ROOT/macos/InertApp/TerminalView.swift"
    "$ROOT/macos/InertApp/KeyHandler.swift"
    "$ROOT/macos/InertApp/MetalRenderer.swift"
)

swiftc \
    -O \
    -import-objc-header "$ROOT/include/inert.h" \
    -L "$ROOT/zig-out/lib" \
    -linert \
    -lc \
    -framework Cocoa \
    -framework Metal \
    -framework QuartzCore \
    -framework CoreText \
    -framework CoreGraphics \
    -framework CoreFoundation \
    -F "$SPARKLE_DIR" \
    -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$MACOS_DIR/Inert" \
    "${SWIFT_FILES[@]}"

# Step 3: Assemble app bundle
echo "==> Assembling Inert.app..."
cp "$ROOT/macos/InertApp/Info.plist" "$CONTENTS/Info.plist"

# Embed Sparkle.framework
FRAMEWORKS_DIR="$CONTENTS/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"
cp -a "$SPARKLE_DIR/Sparkle.framework" "$FRAMEWORKS_DIR/"

echo "==> Done: $APP_BUNDLE"
echo ""
echo "Run with:"
echo "  open $APP_BUNDLE"
echo "  # or directly:"
echo "  $MACOS_DIR/Inert"
