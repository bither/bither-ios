#!/bin/sh
set -eu

# Build the locked OpenSSL 1.0.1j release for arm64 iOS Simulator only.
# Output defaults outside the checkout; no Pod files or sources are modified.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
DEST=${1:-"$(dirname "$ROOT")/verification/openssl-1.0.1j"}
WORK=${TMPDIR:-/tmp}/bither-openssl-1.0.1j-$$
ARCHIVE="$WORK/openssl-1.0.1j.tar.gz"
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
mkdir -p "$WORK" "$DEST"
URL=https://www.openssl.org/source/old/1.0.1/openssl-1.0.1j.tar.gz
curl -fL "$URL" -o "$ARCHIVE"
echo '1b60ca8789ba6f03e8ef20da2293b8dc131c39d83814e775069f02d26354edf3  '"$ARCHIVE" | shasum -a 256 -c -
tar -xzf "$ARCHIVE" -C "$WORK"
cd "$WORK/openssl-1.0.1j"
./Configure BSD-generic64 no-asm no-shared no-dso
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
CC="$(xcrun -f clang) -arch arm64 -isysroot $SDK -mios-simulator-version-min=15.6 -Wno-error=implicit-function-declaration"
make -j8 build_libs CC="$CC"
install -m 0644 libcrypto.a "$DEST/libcrypto.a"
install -m 0644 libssl.a "$DEST/libssl.a"
printf 'Simulator archives written to %s\n' "$DEST"
