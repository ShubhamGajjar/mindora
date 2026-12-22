#!/usr/bin/env bash
# Signs the newest release DMG and adds it to the update feed (U1, docs/RELEASES.md).
#
#   scripts/make-appcast.sh [path/to/Mindora-<version>.dmg]
#
# Writes releases/updates/appcast.xml beside a copy of the DMG. Upload both: the DMG to the release
# (its URL must start with MINDORA_DOWNLOAD_URL_PREFIX), appcast.xml to MINDORA_APPCAST_URL.
# releases/ is git-ignored and outside .build, so `make clean` keeps the feed's history: every
# release stays in it (review fix: a feed rebuilt from one DMG dropped the stable release).
# The channel comes from the DMG's own name (Mindora-1.6.0-beta.2.dmg): betas and release
# candidates go on `beta`, alphas on `alpha`, stable on none.
# The EdDSA private key is read from the login Keychain (`make update-keys` makes it once).
set -euo pipefail
cd "$(dirname "$0")/.."

tools=".build/xcode/SourcePackages/artifacts/sparkle/Sparkle/bin"
[[ -x "$tools/generate_appcast" ]] || { echo "Sparkle's tools aren't here yet: run make build once." >&2; exit 1; }

setting() { sed -n "s/^$1 *= *//p" Apps/macOS/Config/Mindora.xcconfig | head -1; }
prefix=${MINDORA_DOWNLOAD_URL_PREFIX:-$(setting MINDORA_DOWNLOAD_URL_PREFIX)}
# The xcconfig spells // as /$()/ (// starts a comment there); Xcode expands $() to nothing.
prefix=${prefix//\$\(\)/}
[[ -n "$prefix" ]] || { echo "Set MINDORA_DOWNLOAD_URL_PREFIX (where the DMGs are downloaded from) in Mindora.xcconfig." >&2; exit 1; }

dmg=${1:-$(ls -t .build/Mindora-*.dmg 2>/dev/null | head -1)}
[[ -f "$dmg" ]] || { echo "No DMG: run make dmg first." >&2; exit 1; }

# From the file being published, not the xcconfig as it is now (review fix: a beta published after
# the xcconfig moved on to stable went out to everyone).
name=$(basename "$dmg")
case "$name" in
  Mindora-*-beta.*.dmg|Mindora-*-rc.*.dmg) channel=beta; feed_channel=(--channel beta) ;;
  Mindora-*-alpha.*.dmg) channel=alpha; feed_channel=(--channel alpha) ;;
  Mindora-[0-9]*.[0-9]*.[0-9]*.dmg) channel=stable; feed_channel=() ;;
  *) echo "Can't tell the channel from the name $name (expected Mindora-<version>.dmg)." >&2; exit 1 ;;
esac

updates=releases/updates
mkdir -p "$updates"
cp -f "$dmg" "$updates/"

"$tools/generate_appcast" ${feed_channel[@]+"${feed_channel[@]}"} --download-url-prefix "$prefix" "$updates"
echo "Feed: $updates/appcast.xml ($name on ${channel}). Upload it with the DMG."
