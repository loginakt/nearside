#!/bin/bash
# Downloads the prebuilt libraries and XcodeGen, checks that they are the exact files expected, and creates the project.
set -euo pipefail
cd "$(dirname "$0")/.."

download() { # url, sha256, folder
  [ -f "$3/.sha256" ] && [ "$(cat "$3/.sha256")" = "$2" ] && return
  local zip; zip=$(mktemp)
  curl -fsSL --retry 3 "$1" -o "$zip"
  echo "$2  $zip" | shasum -a 256 -c - >/dev/null
  rm -rf "$3"; mkdir -p "$3"
  unzip -q "$zip" -d "$3"
  rm "$zip"
  echo "$2" > "$3/.sha256"
}

# The connection library, at one exact version. Git checks every file against that version's ID.
version=44e770af3c04c440bca21856785bde3e936bf163
library=Vendor/moonlight-common-c
if [ "$(git -C "$library" rev-parse HEAD 2>/dev/null)" != "$version" ]; then
  rm -rf "$library"
  git clone -q --no-checkout https://github.com/moonlight-stream/moonlight-common-c.git "$library"
  git -C "$library" checkout -q "$version"
  git -C "$library" submodule -q update --init --recursive
fi

# OpenSSL, expat and opus, built by the Moonlight project.
download https://github.com/moonlight-stream/moonlight-mobile-deps/releases/download/v4/moonlight-apple-deps.zip \
  977ad42fa611ee7556b742b1c6aa7e4661a8b4fa8ddcb076e231806f9c9e8e27 Vendor/apple-deps
download https://github.com/yonaskolb/XcodeGen/releases/download/2.49.1/xcodegen.zip \
  85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b Vendor/xcodegen

swift Scripts/make-icon.swift App/Resources/Assets.xcassets
Vendor/xcodegen/xcodegen/bin/xcodegen generate --quiet
