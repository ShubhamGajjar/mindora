#!/bin/bash
# Builds MediaRemoteAdapter.framework from Vendor/mediaremote-adapter (N1) with clang, no CMake.
#   scripts/build-mediaremote-adapter.sh            build into .build/mediaremote-adapter (cached)
#   scripts/build-mediaremote-adapter.sh <dest>     then copy the framework, the Perl script and
#                                                   LICENSE into <dest> and sign the framework
#                                                   with $EXPANDED_CODE_SIGN_IDENTITY (ad hoc if unset)
# Nothing links against the framework: /usr/bin/perl loads it (see the vendored README).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/Vendor/mediaremote-adapter"
out="$root/.build/mediaremote-adapter"
fw="$out/MediaRemoteAdapter.framework"
binary="$fw/Versions/A/MediaRemoteAdapter"

newest_source=$(find "$src/src" "$src/include" -type f -newer "$binary" 2>/dev/null | head -1 || true)
if [ ! -f "$binary" ] || [ -n "$newest_source" ]; then
  rm -rf "$fw"
  mkdir -p "$fw/Versions/A/Resources"
  sources=()
  while IFS= read -r file; do sources+=("$file"); done < <(find "$src/src/adapter" "$src/src/private" "$src/src/utility" -name '*.m' | sort)
  xcrun clang -dynamiclib -arch arm64 -mmacosx-version-min=27.0 -fobjc-arc -fvisibility=default -O2 \
    -I "$src/include" -I "$src/src" \
    -framework Foundation -framework AppKit -framework UniformTypeIdentifiers \
    -install_name @rpath/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter \
    -o "$binary" "${sources[@]}"
  cat > "$fw/Versions/A/Resources/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>MediaRemoteAdapter</string>
  <key>CFBundleIdentifier</key><string>dev.mindora.MediaRemoteAdapter</string>
  <key>CFBundleName</key><string>MediaRemoteAdapter</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>0.9.1</string>
  <key>CFBundleVersion</key><string>0.9.1</string>
</dict></plist>
PLIST
  ln -sfn A "$fw/Versions/Current"
  ln -sfn Versions/Current/MediaRemoteAdapter "$fw/MediaRemoteAdapter"
  ln -sfn Versions/Current/Resources "$fw/Resources"
fi

[ $# -ge 1 ] || exit 0
dest="$1"
identity="${EXPANDED_CODE_SIGN_IDENTITY:-}"
[ -n "$identity" ] || identity="-"
# Copied and signed only when something changed: this runs on every build, and replacing an
# identical copy after Xcode had sealed the app (a build with nothing else to do) broke the app's
# signature ("a sealed resource is missing or invalid", REL1). The stamp lives outside the bundle.
fingerprint=$(cat "$binary" "$fw/Versions/A/Resources/Info.plist" "$src/bin/mediaremote-adapter.pl" "$src/LICENSE" | shasum | cut -d' ' -f1)
stamp="$out/installed-$(printf '%s' "$dest" | shasum | cut -c1-16)"
if [ -f "$dest/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter" ] && [ -f "$stamp" ] \
  && [ "$(cat "$stamp")" = "$fingerprint $identity" ]; then
  exit 0
fi
mkdir -p "$dest"
rm -rf "$dest/MediaRemoteAdapter.framework"
cp -R "$fw" "$dest/"
cp "$src/bin/mediaremote-adapter.pl" "$src/LICENSE" "$dest/"
codesign --force --timestamp=none --sign "$identity" "$dest/MediaRemoteAdapter.framework"
printf '%s' "$fingerprint $identity" > "$stamp"
