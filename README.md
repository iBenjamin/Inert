# Inert

GPU-accelerated terminal emulator for macOS. Zig core + Metal renderer + Swift shell.

## Requirements

- macOS 15.0+
- Zig 0.15+
- Xcode Command Line Tools (provides swiftc)

## Build

    ./build.sh

## Run

    open build/Inert.app

## Architecture

    src/       — Zig: VT parser, grid, terminal state, PTY
    include/   — C API header
    macos/     — Swift: NSView, Metal renderer, key/mouse input
