#!/usr/bin/env bash
# Writes the Homebrew cask for the newest release DMG, for the tap repository
# (github.com/<owner>/homebrew-mindora, Casks/). Betas and release candidates go in mindora@beta.rb,
# stable releases in mindora.rb. Copy the file into the tap and push it after the release is up.
#
#   scripts/make-cask.sh [path/to/Mindora-<version>.dmg]
#
# Users install with `brew install --cask <owner>/mindora/mindora` (or mindora@beta). Mindora
# updates itself (Sparkle), so the cask says auto_updates and Homebrew leaves updating to it.
set -euo pipefail
cd "$(dirname "$0")/.."

setting() { sed -n "s/^$1 *= *//p" Apps/macOS/Config/Mindora.xcconfig | head -1; }
repo=$(setting MINDORA_GITHUB_REPO)
owner=${repo%%/*}
[[ -n "$repo" ]] || { echo "Set MINDORA_GITHUB_REPO in Mindora.xcconfig." >&2; exit 1; }

dmg=${1:-$(ls -t .build/Mindora-*.dmg 2>/dev/null | head -1)}
[[ -f "$dmg" ]] || { echo "No DMG: run make dmg first." >&2; exit 1; }
name=$(basename "$dmg")
version=${name#Mindora-}
version=${version%.dmg}
case "$version" in
  *-beta.*|*-rc.*) token="mindora@beta"; other="mindora"; what="Mindora's betas and release candidates" ;;
  *-alpha.*) echo "Alphas aren't published." >&2; exit 1 ;;
  *) token="mindora"; other="mindora@beta"; what="Mindora" ;;
esac
sha=$(shasum -a 256 "$dmg" | cut -d' ' -f1)

out=releases/homebrew/Casks
mkdir -p "$out"
file="$out/$token.rb"
cat >"$file" <<CASK
cask "$token" do
  version "$version"
  sha256 "$sha"

  url "https://github.com/$repo/releases/download/v#{version}/Mindora-#{version}.dmg"
  name "Mindora"
  desc "Private, local-first assistant: meeting notes, dictation, autocomplete, notch"
  homepage "https://github.com/$repo"

  # Mindora updates itself through its own updater (Settings > General > Updates).
  auto_updates true
  depends_on arch: :arm64
  conflicts_with cask: "$other"

  app "Mindora.app"

  zap trash: [
    "~/Library/Application Support/Mindora",
    "~/Library/Caches/dev.shubhamgajjar.Mindora",
    "~/Library/HTTPStorages/dev.shubhamgajjar.Mindora",
    "~/Library/Preferences/dev.shubhamgajjar.Mindora.plist",
  ]

  caveats <<~EOS
    Mindora needs macOS 27 or later on Apple Silicon.

    Mindora isn't notarized by Apple, so macOS blocks it the first time you open it.
    Allow it once in System Settings > Privacy & Security > Open Anyway, or run:
      xattr -dr com.apple.quarantine "#{appdir}/Mindora.app"

    "brew uninstall --zap" also deletes your meetings, recordings and settings.
  EOS
end
CASK
echo "$file ($what $version). Copy it into $owner/homebrew-mindora/Casks/ and push."
