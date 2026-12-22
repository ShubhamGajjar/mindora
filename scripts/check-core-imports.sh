#!/bin/bash
# MindoraCore must stay platform-neutral (PLAN.md D2): it may import only the
# modules below. Add one only if it also builds on Linux (and ideally Windows).
set -euo pipefail
cd "$(dirname "$0")/.."

allowed=(Foundation FoundationNetworking Dispatch Synchronization Observation GRDB Logging)

is_allowed() {
  local module
  for module in "${allowed[@]}"; do
    [[ "$module" == "$1" ]] && return 0
  done
  return 1
}

kinds='(typealias|struct|class|enum|protocol|let|var|func)'
pattern="^[[:space:]]*(@[[:alnum:]_]+[[:space:]]+)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]+(${kinds}[[:space:]]+)?[[:alnum:]_]+"

status=0
while IFS= read -r hit; do
  file=${hit%%:*}
  rest=${hit#*:}
  line=${rest%%:*}
  module=$(sed -E "s/.*import[[:space:]]+(${kinds}[[:space:]]+)?//" <<<"${rest#*:}")
  if ! is_allowed "$module"; then
    echo "$file:$line: MindoraCore must not import $module (allowed: ${allowed[*]})"
    status=1
  fi
done < <(grep -rnoE --include='*.swift' "$pattern" Sources/MindoraCore || true)

if (( status == 0 )); then
  echo "MindoraCore imports OK (only ${allowed[*]})"
fi
exit "$status"
