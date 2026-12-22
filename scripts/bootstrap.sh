#!/bin/bash
# Checks the tools Mindora needs and says how to fix anything missing.
set -uo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(scripts/developer-dir.sh)}"

missing=0
ok() { printf '  ✓ %-9s %s\n' "$1" "$2"; }
bad() { printf '  ✗ %-9s %s\n' "$1" "$2"; missing=1; }
note() { printf '  · %s\n' "$1"; }

echo "Mindora toolchain"

xcode=$(xcodebuild -version 2>/dev/null | head -1)
if [[ "$xcode" =~ ^Xcode\ ([0-9]+) ]] && (( BASH_REMATCH[1] >= 27 )); then
  ok Xcode "${xcode#Xcode }"
else
  bad Xcode "need Xcode 27 or later in /Applications (found: ${xcode:-none})"
fi

if swift=$(swift --version 2>/dev/null | grep -oE 'Swift version [0-9.]+'); then
  ok Swift "${swift#Swift version }"
else
  bad Swift "not found; install Xcode"
fi

if command -v xcodegen >/dev/null 2>&1; then
  ok XcodeGen "$(xcodegen --version | sed 's/Version: //')"
else
  bad XcodeGen "brew install xcodegen"
fi

local_config=Apps/macOS/Config/Local.xcconfig
if team=$(sed -nE 's/^MINDORA_DEVELOPMENT_TEAM *= *([A-Z0-9]{10}).*/\1/p' "$local_config" 2>/dev/null) && [[ -n "$team" ]]; then
  ok Signing "Apple Development, team $team"
else
  note "Builds are ad-hoc signed, so macOS forgets Mindora's permissions after every rebuild."
  note "  Add your Apple ID in Xcode, then create $local_config (see Config/Mindora.xcconfig)."
fi

# Ask without DEVELOPER_DIR, which xcode-select -p would otherwise just echo back.
if [[ "$(env -u DEVELOPER_DIR xcode-select -p 2>/dev/null)" != *.app/Contents/Developer ]]; then
  note "xcode-select points at the Command Line Tools; make uses $DEVELOPER_DIR instead."
  note "Optional, for your own shells: sudo xcode-select -s $DEVELOPER_DIR"
fi
if ! xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
  note "Xcode's first-launch setup hasn't run. macOS builds work without it; iPhone builds (Phase 6) need it:"
  note "  sudo xcodebuild -runFirstLaunch"
fi

if (( missing )); then
  echo "Fix the ✗ items, then run make bootstrap again."
  exit 1
fi
