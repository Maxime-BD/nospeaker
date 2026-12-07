#!/bin/sh
# Builds trackpad-music (live mode) for this Mac.
#
#   ./build.sh     build ./trackpad-music, signed for this Mac only
set -e
cd "$(dirname "$0")"

fail() {
    printf '\n  trackpad-music: %s\n\n' "$1" >&2
    exit 1
}

[ "$(uname -s)" = "Darwin" ] || fail "this builds on macOS only (it drives a Mac's trackpad)."

# /usr/bin/swiftc exists even without developer tools (it only offers to install them), so ask xcode-select.
{ xcode-select -p >/dev/null 2>&1 && command -v swiftc >/dev/null 2>&1; } || fail "Swift isn't installed. Install Apple's Command Line Tools:

    xcode-select --install

  then run ./build.sh again."

# Swift 5.7 or newer (Xcode 14 or later).
version=$(swiftc --version 2>/dev/null | sed -n 's/.*Swift version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
set -- $version
if [ -z "$1" ] || [ "$1" -lt 5 ] || { [ "$1" -eq 5 ] && [ "$2" -lt 7 ]; }; then
    fail "this needs Swift 5.7 or newer, and found ${1:-?}.${2:-?}. Update Xcode or the Command Line Tools
  (Software Update, or: xcode-select --install)."
fi

arch=$(uname -m)
echo "building trackpad-music for $arch…"
swiftc -O -target "$arch-apple-macos13" trackpadmusic.swift -o trackpad-music \
    || fail "the build failed (errors above). Make sure Xcode or the Command Line Tools are up to date."
codesign -s - -f trackpad-music 2>/dev/null
echo "built ./trackpad-music. Run it with: ./trackpad-music --list"
