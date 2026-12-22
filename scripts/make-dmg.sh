#!/bin/bash
# Packs a built Mindora.app into a drag-to-Applications disk image (docs/RELEASES.md): the app,
# an Applications link and "Read Me First", on the background from Apps/macOS/DMG, named by the
# version (Mindora-1.5.0-beta.1.dmg). First it checks the bundle is self-contained: everything it
# links outside the bundle must be part of macOS.
# Usage: scripts/make-dmg.sh <path/to/Mindora.app> <output folder>
set -euo pipefail
app=$1
out_dir=$2
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
assets="$root/Apps/macOS/DMG"
plist="$app/Contents/Info.plist"

read_key() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
marketing=$(read_key CFBundleShortVersionString)
channel=$(read_key MindoraChannel)
prerelease=$(read_key MindoraPrerelease)
build=$(read_key CFBundleVersion)
# 1.5.0 + beta + 1 = 1.5.0-beta.1; stable (or no channel) is just 1.5.0 (MindoraVersion.semver).
if [[ -n "$channel" && "$channel" != "stable" ]]; then
  version="$marketing-$channel.${prerelease:-1}"
  case "$channel" in alpha) label="Alpha";; beta) label="Beta";; rc) label="Release Candidate";; *) label="$channel";; esac
  display="$marketing $label ${prerelease:-1}"
else
  version="$marketing"
  display="$marketing"
fi
dmg="$out_dir/Mindora-$version.dmg"

# Self-containment, for every Mach-O anywhere in the bundle (the app, the engine helper, the
# widget extension, frameworks, the MediaRemote adapter): no links to Homebrew, /usr/local or other
# machine-specific paths, and no run-path search lists that reach outside the bundle (review fix:
# only two folders were looked at, and @rpath was trusted without its paths).
outside=""
while IFS= read -r -d '' file; do
  file -b "$file" | grep -q "Mach-O" || continue
  links=$(otool -L "$file" 2>/dev/null | awk '/^\t/ {print $1}' \
    | grep -vE '^(/System/|/usr/lib/|@rpath/|@executable_path/|@loader_path/)' || true)
  rpaths=$(otool -l "$file" 2>/dev/null | awk '/cmd LC_RPATH/ {getline; getline; print $2}' \
    | grep -vE '^(@executable_path|@loader_path|/usr/lib/|/System/)' || true)
  [[ -n "$links$rpaths" ]] && outside+="${file#$app/}: $links $rpaths"$'\n'
done < <(find "$app/Contents" -type f -print0)
if [[ -n "$outside" ]]; then
  echo "Mindora.app reaches outside macOS and its own bundle:" >&2
  echo "$outside" >&2
  exit 1
fi
codesign --verify --deep --strict "$app"

staging=$(mktemp -d)
# The staging folder goes, and the signing keychain locks again, however the script ends.
trap 'rm -rf "$staging"; security lock-keychain "$HOME/Library/Keychains/mindora-beta.keychain-db" 2>/dev/null || true' EXIT
ditto "$app" "$staging/Mindora.app"

# Signing the copy that's shared (REL1, docs/RELEASES.md). MINDORA_DMG_SIGNING picks how:
#   beta (the default): the "Mindora Beta" certificate from scripts/make-beta-certificate.sh, with
#     no email or Apple account in it; testers' permissions carry over between updates, since
#     macOS remembers them for the app ID plus this certificate. macOS asks you before it's used;
#   developer: the build's own signature, the developer's Apple Development certificate, which
#     names their Apple ID; only when asked for by name (review fix: it used to be the silent
#     fallback without the beta keychain);
#   adhoc: no identity at all; testers grant permissions again after every update.
# beta and adhoc drop get-task-allow (a development build's "debuggers may attach").
signing=${MINDORA_DMG_SIGNING:-beta}
beta_keychain="$HOME/Library/Keychains/mindora-beta.keychain-db"
if [[ "$signing" == beta && ! -f "$beta_keychain" ]]; then
  echo "No \"Mindora Beta\" certificate on this Mac: run scripts/make-beta-certificate.sh first" >&2
  echo "(or MINDORA_DMG_SIGNING=adhoc for an unsigned copy, or =developer for your Apple certificate)." >&2
  exit 1
fi
resign() {
  local target=$1 identity=$2
  local entitlements; entitlements=$(mktemp)
  local args=(--force --timestamp=none --sign "$identity")
  [[ "$identity" == "-" ]] || args+=(--keychain "$beta_keychain")
  if codesign -d --entitlements :- "$target" >"$entitlements" 2>/dev/null && [[ -s "$entitlements" ]]; then
    /usr/libexec/PlistBuddy -c "Delete :com.apple.security.get-task-allow" "$entitlements" >/dev/null 2>&1 || true
    if plutil -convert xml1 -o - "$entitlements" | grep -q "<key>"; then args+=(--entitlements "$entitlements"); fi
  fi
  local out
  if ! out=$(codesign "${args[@]}" "$target" 2>&1); then
    rm -f "$entitlements"
    echo "Couldn't sign ${target#$staging/}: $out" >&2
    return 1
  fi
  rm -f "$entitlements"
}
case "$signing" in
  beta|adhoc)
    identity="-"
    if [[ "$signing" == beta ]]; then
      identity="Mindora Beta"
      echo "Signing with \"Mindora Beta\": macOS asks you to allow reading its keychain's password…"
      password=$(security find-generic-password -s dev.mindora.beta-signing -w 2>/dev/null) \
        || { echo "Couldn't read the Mindora Beta keychain's password (denied, or the login Keychain was reset)." >&2; exit 1; }
      # On stdin, never on a command line (review fix: the process list showed it).
      printf 'unlock-keychain -p %s %s\n' "$password" "$beta_keychain" | security -i >/dev/null
      unset password
    fi
    # Inside out: frameworks, libraries, the engine helper, the widget extension and Sparkle's
    # helpers (its Updater.app and Autoupdate tool, U1), then the app.
    while IFS= read -r -d '' code; do
      resign "$code" "$identity"
    done < <(find "$staging/Mindora.app/Contents" -depth \( -name "*.framework" -o -name "*.dylib" -o -name "*.xpc" -o -name "*.appex" \
      -o -name "*.app" -o -path "*/Sparkle.framework/Versions/*/Autoupdate" \) -print0)
    resign "$staging/Mindora.app" "$identity"
    codesign --verify --deep --strict "$staging/Mindora.app"
    # Nothing in the shared copy may still name the developer's Apple certificate.
    leftover=$(find "$staging/Mindora.app" \( -name "*.framework" -o -name "*.dylib" -o -name "*.xpc" -o -name "*.appex" -o -name "*.app" \
      -o -path "*/Sparkle.framework/Versions/*/Autoupdate" \) -print0 \
      | xargs -0 -I{} codesign -dv --verbose=2 {} 2>&1 | grep '^Authority=' | grep -v "^Authority=Mindora Beta$" || true)
    if [[ -n "$leftover" ]]; then
      echo "The shared copy still carries another signature: $leftover" >&2
      exit 1
    fi
    # macOS keeps a user's permissions (microphone, accessibility…) for the app's designated
    # requirement. It must name this certificate, not one build's hash, or every update would ask
    # for everything again. Checked, never assumed.
    if [[ "$signing" == beta ]]; then
      leaf=$(security find-certificate -c "Mindora Beta" -Z "$beta_keychain" | awk '/SHA-1 hash:/ {print tolower($3)}')
      requirement=$(codesign -d -r - "$staging/Mindora.app" 2>&1 | grep '^designated' || true)
      if [[ -z "$leaf" || "$requirement" != *"certificate leaf = H\"$leaf\""* ]]; then
        echo "Mindora.app's designated requirement doesn't name the Mindora Beta certificate ($leaf): $requirement" >&2
        exit 1
      fi
    fi
    # Hardened Runtime stays off with a self-made certificate: its library validation needs a Team
    # ID, which only Apple's certificates carry, and would refuse Sparkle and the engine at launch.
    if codesign -dv "$staging/Mindora.app" 2>&1 | grep -q 'flags=.*runtime'; then
      echo "Mindora.app has Hardened Runtime on, which a self-made certificate can't launch with." >&2
      exit 1
    fi
    ;;
  developer) ;;
  *) echo "MINDORA_DMG_SIGNING must be beta, developer or adhoc, not '$signing'" >&2; exit 1 ;;
esac
readme="$staging/Read Me First.rtf"
/usr/bin/python3 "$here/readme-to-rtf.py" "$assets/ReadMe.md" "$readme"
mkdir -p "$out_dir"
rm -f "$dmg"

# The laid-out window needs dmgbuild (BSD), kept in .build/dmg-tools; set up on first use.
tools="$root/.build/dmg-tools"
if [[ ! -x "$tools/bin/dmgbuild" ]]; then
  echo "Setting up dmgbuild in $tools (once)…"
  /usr/bin/python3 -m venv "$tools" && "$tools/bin/pip" install --quiet --disable-pip-version-check "dmgbuild>=1.6" || true
fi
if [[ -x "$tools/bin/dmgbuild" ]]; then
  background="$staging/background.tiff"
  tiffutil -cathidpicheck "$assets/background.png" "$assets/background@2x.png" -out "$background" >/dev/null
  icon="$app/Contents/Resources/MindoraIcon.icns"
  "$tools/bin/dmgbuild" -s "$here/dmg-settings.py" \
    -D app="$staging/Mindora.app" -D readme="$readme" -D background="$background" -D icon="$icon" \
    "Mindora $display" "$dmg" >/dev/null
else
  # No dmgbuild (offline): a plain window with the same three items.
  echo "dmgbuild isn't available: making a plain disk image." >&2
  ln -s /Applications "$staging/Applications"
  hdiutil create -volname "Mindora $display" -srcfolder "$staging" -ov -format ULFO "$dmg" >/dev/null
fi
hdiutil verify "$dmg" >/dev/null

# The same app as a zip, for the one-line installer (scripts/install.sh). ditto, not zip: plain zip
# can store a framework's symlinks as files, which breaks Sparkle's signature.
zip="$out_dir/Mindora-$version.zip"
rm -f "$zip"
ditto -c -k --keepParent "$staging/Mindora.app" "$zip"
# One checksum file per release, uploaded with the DMG and zip; the installer checks against it.
sums="$out_dir/Mindora-$version-SHA256SUMS.txt"
(cd "$out_dir" && shasum -a 256 "$(basename "$dmg")" "$(basename "$zip")") >"$sums"
echo "$dmg ($(du -h "$dmg" | cut -f1)), Mindora $display (build $build), signed: $signing"
echo "$zip and $(basename "$sums") beside it"
