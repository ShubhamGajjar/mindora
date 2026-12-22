#!/usr/bin/env bash
# Signs the newest release DMG and adds it to the update feed (U1, docs/RELEASES.md).
#
#   scripts/make-appcast.sh [path/to/Mindora-<version>.dmg]
#
# Writes releases/updates/appcast.xml beside a copy of the DMG, and copies the feed to appcast.xml at
# the repository's root, which is what MINDORA_APPCAST_URL serves once committed and pushed. The
# DMG goes on the GitHub release for its tag (v<version>), where the feed points.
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
repo=$(setting MINDORA_GITHUB_REPO)
[[ -n "$repo" ]] || { echo "Set MINDORA_GITHUB_REPO (owner/name) in Mindora.xcconfig." >&2; exit 1; }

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

version=${name#Mindora-}
version=${version%.dmg}
prefix="https://github.com/$repo/releases/download/v$version/"

updates=releases/updates
mkdir -p "$updates"
# The feed's history: kept here, and seeded from the published feed when this Mac has none yet.
[[ -f "$updates/appcast.xml" || ! -f appcast.xml ]] || cp appcast.xml "$updates/appcast.xml"
cp -f "$dmg" "$updates/"

"$tools/generate_appcast" ${feed_channel[@]+"${feed_channel[@]}"} --download-url-prefix "$prefix" "$updates"
# The name the update window shows: generate_appcast takes macOS's plain version (1.5.0); a
# pre-release says what it is ("1.5.0 Beta 1"). Only the label changes: the build number still
# decides what's newer.
label=$(echo "$version" | sed -E 's/^([0-9.]+)-beta\.([0-9]+)$/\1 Beta \2/; s/^([0-9.]+)-rc\.([0-9]+)$/\1 Release Candidate \2/')
NAME="$name" LABEL="$label" perl -0pi -e 's{(<item>(?:(?!</item>).)*?)<sparkle:shortVersionString>[^<]*</sparkle:shortVersionString>((?:(?!</item>).)*?\Q$ENV{NAME}\E)}{$1<sparkle:shortVersionString>$ENV{LABEL}</sparkle:shortVersionString>$2}s' "$updates/appcast.xml"
cp "$updates/appcast.xml" appcast.xml
echo "Feed: appcast.xml ($name on $channel, downloading from $prefix)."
echo "Upload the DMG, zip and checksums to the v$version release first, then commit and push appcast.xml."
