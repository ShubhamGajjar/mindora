#!/bin/sh
# Installs Mindora from its GitHub releases. Short and readable on purpose: read it before you run it.
#
#   curl -fsSL https://raw.githubusercontent.com/ShubhamGajjar/mindora/main/scripts/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/ShubhamGajjar/mindora/main/scripts/install.sh | sh -s -- --beta
#
# What it does:
#   1. finds the newest release (stable; with --beta, betas too; with no stable yet, the newest beta);
#   2. downloads its zip and checksums over HTTPS and checks the SHA-256;
#   3. checks the app is signed by Mindora's own certificate, pinned here, and refuses anything else;
#   4. puts Mindora.app in /Applications (or ~/Applications), replacing an older copy, and opens it.
# It needs nothing but macOS: curl, shasum, ditto and codesign are built in. Files downloaded this way
# aren't quarantined, so macOS doesn't ask to approve the app; Mindora updates itself from then on.
set -eu

repo="ShubhamGajjar/mindora"
# The "Mindora Beta" certificate every release is signed with (its SHA-1, as macOS's code
# requirements name certificates). A different signer means it isn't a real Mindora release.
requirement='identifier "dev.shubhamgajjar.Mindora" and certificate leaf = H"2cc5c138074aef340c29f1656d45d2e64ff07022"'

beta=0
[ "${1:-}" = "--beta" ] && beta=1

say() { printf '%s\n' "$*"; }
fail() { printf 'Mindora install: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "Mindora runs on macOS only."
[ "$(uname -m)" = "arm64" ] || fail "Mindora needs a Mac with Apple Silicon."
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 27 ] || fail "Mindora needs macOS 27 or later (this Mac has $(sw_vers -productVersion))."

api="https://api.github.com/repos/$repo/releases"
releases=$(curl -fsSL "$api?per_page=20") || fail "couldn't reach GitHub."
# Each release's tag, newest first; stable tags have no "-" (v1.5.0), pre-releases do (v1.5.0-beta.1).
tags=$(printf '%s' "$releases" | grep -o '"tag_name": *"v[^"]*"' | sed 's/.*"\(v[^"]*\)"/\1/')
[ -n "$tags" ] || fail "no releases found."
stable=$(printf '%s\n' "$tags" | grep -v -- - | head -n 1 || true)
newest=$(printf '%s\n' "$tags" | head -n 1)
if [ "$beta" = 1 ] || [ -z "$stable" ]; then tag=$newest; else tag=$stable; fi
[ -z "$stable" ] && [ "$beta" = 0 ] && say "No stable release yet: installing the newest beta, $tag."
version=${tag#v}

base="https://github.com/$repo/releases/download/$tag"
zip="Mindora-$version.zip"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
say "Downloading Mindora $version…"
curl -fL --progress-bar -o "$work/$zip" "$base/$zip" || fail "couldn't download $zip."
curl -fsSL -o "$work/sums.txt" "$base/Mindora-$version-SHA256SUMS.txt" || fail "couldn't download the checksums."

expected=$(grep " $zip\$" "$work/sums.txt" | cut -d' ' -f1)
actual=$(shasum -a 256 "$work/$zip" | cut -d' ' -f1)
[ -n "$expected" ] && [ "$expected" = "$actual" ] || fail "the download's checksum doesn't match; nothing was installed."

ditto -x -k "$work/$zip" "$work/unpacked" || fail "couldn't unpack $zip."
app="$work/unpacked/Mindora.app"
[ -d "$app" ] || fail "the zip has no Mindora.app."
codesign --verify --strict -R="$requirement" "$app" 2>/dev/null || fail "Mindora.app isn't signed by Mindora's certificate; nothing was installed."

if [ -w /Applications ]; then dest=/Applications; else dest="$HOME/Applications"; mkdir -p "$dest"; fi
if pgrep -x Mindora >/dev/null 2>&1; then
    say "Quitting the running Mindora…"
    osascript -e 'tell application id "dev.shubhamgajjar.Mindora" to quit' >/dev/null 2>&1 || true
    sleep 2
fi
rm -rf "$dest/Mindora.app.new"
ditto "$app" "$dest/Mindora.app.new"
rm -rf "$dest/Mindora.app"
mv "$dest/Mindora.app.new" "$dest/Mindora.app"
say "Installed Mindora $version in $dest. Opening it…"
open "$dest/Mindora.app"
