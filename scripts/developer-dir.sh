#!/bin/bash
# Prints the developer directory of a full Xcode install: xcode-select's choice
# when it is an Xcode, otherwise /Applications/Xcode*.app. This lets builds work
# while xcode-select still points at the Command Line Tools.
set -euo pipefail

selected=$(xcode-select -p 2>/dev/null || true)
if [[ "$selected" == *.app/Contents/Developer ]]; then
  echo "$selected"
  exit 0
fi
for app in /Applications/Xcode.app /Applications/Xcode-beta.app; do
  if [[ -d "$app/Contents/Developer" ]]; then
    echo "$app/Contents/Developer"
    exit 0
  fi
done
echo "$selected"
