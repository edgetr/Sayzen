#!/bin/sh
# Builds and signs the keychain helper into build/keychain/ and records its code hash in
# build/keychain/cdhash. Every release ships the committed binary unchanged (scripts/build-app.sh copies
# it into Contents/MacOS and signs the app around it), so rebuild it only to change the helper: a new
# binary has a new code hash, and every Mac asks once more for keychain access. scripts/release.mjs
# checks the shipped hash against build/keychain/cdhash.
#
# The fixed module name and target make a build from the same source and toolchain the same bytes, to
# compare with the committed one. The signature (Sayzen certificate, fixed identifier, hardened runtime,
# no timestamp) covers only those bytes and the identifier, so signing them again gives the same code
# hash; the CMS envelope around it carries a signing time and differs, which macOS does not record.
set -eu
cd "$(dirname "$0")/../.."
IDENTITY="${SAYZEN_SIGN_IDENTITY:-3A5A9AAABB4F9D1720F898D4E8805C75A7424076}"
mkdir -p build/keychain
xcrun swiftc -O -target arm64-apple-macos14.0 -module-name SayzenKeychain -framework Security \
  -o build/keychain/sayzen-keychain native/keychain/main.swift
codesign --force --sign "$IDENTITY" --identifier com.sayzen.mac.keychain --options runtime --timestamp=none \
  build/keychain/sayzen-keychain
codesign -d -vvv build/keychain/sayzen-keychain 2>&1 | sed -n 's/^CDHash=//p' > build/keychain/cdhash
echo "sayzen-keychain $(cat build/keychain/cdhash)"
