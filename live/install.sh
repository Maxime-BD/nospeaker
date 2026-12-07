#!/bin/sh
# Installs the built trackpad-music onto your PATH.
#
#   ./build.sh && ./install.sh      installs to ~/.local/bin/trackpad-music
set -e
cd "$(dirname "$0")"

[ -x trackpad-music ] || {
    printf '\n  trackpad-music: build it first:  ./build.sh\n\n' >&2
    exit 1
}

target="${PREFIX:-$HOME/.local}/bin"
mkdir -p "$target"
cp -f trackpad-music "$target/trackpad-music"
echo "installed $target/trackpad-music"

case ":$PATH:" in
    *":$target:"*) ;;
    *) echo "add it to your PATH if needed:  export PATH=\"$target:\$PATH\"" ;;
esac
