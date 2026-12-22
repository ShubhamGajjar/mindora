#!/bin/bash
# Makes the "Mindora Beta" code-signing identity that shared builds are signed with (REL1,
# docs/RELEASES.md), once per Mac: a self-made certificate with no email or Apple account in it,
# so testers don't see the developer's Apple ID, and permissions carry over between updates
# (macOS remembers them for the app ID plus this certificate).
#
# The private key lives in its own keychain, ~/Library/Keychains/mindora-beta.keychain-db, off
# the keychain search list, so Xcode never picks it for everyday builds. It locks itself after five
# minutes and on sleep. Its password is kept in the login Keychain (service
# dev.mindora.beta-signing) with no app trusted to read it, so macOS asks you each time a build
# signs; never in a file, and never on a command line. Anyone with this key could sign an app a
# tester's Mac treats as Mindora: keep the keychain to yourself, and back it up (Time Machine does).
# A new certificate means every tester grants permissions again, so this script never replaces an
# existing one unless you pass --force.
#
# Usage: scripts/make-beta-certificate.sh [--force]
set -euo pipefail
# macOS's own LibreSSL: its PKCS#12 files are what `security import` reads (OpenSSL 3 and later
# write a newer format it rejects as a wrong password).
openssl=/usr/bin/openssl
name="Mindora Beta"
keychain="$HOME/Library/Keychains/mindora-beta.keychain-db"
service="dev.mindora.beta-signing"
force=false
[[ "${1:-}" == "--force" ]] && force=true

# Runs `security` commands given on stdin, so passwords never appear in the process list.
secure() { security -i >/dev/null; }

if [[ -f "$keychain" ]] && ! $force; then
  if password=$(security find-generic-password -s "$service" -w 2>/dev/null); then
    printf 'unlock-keychain -p %s %s\n' "$password" "$keychain" | secure
    if security find-identity -p codesigning "$keychain" | grep -q "\"$name\""; then
      security lock-keychain "$keychain"
      echo "The \"$name\" identity is already set up in $keychain."
      exit 0
    fi
  fi
  echo "The \"$name\" keychain exists at $keychain, but its password or identity can't be read" >&2
  echo "(a locked or reset login Keychain?). Fix that rather than replace it: a new certificate" >&2
  echo "means every tester grants permissions again. To replace it anyway: $0 --force" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"
password=$("$openssl" rand -hex 24)
export MINDORA_P12_PASS=$("$openssl" rand -hex 16)

# A code-signing certificate for ten years: no email, no organisation, just the name.
cat > "$work/cert.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
"$openssl" req -new -x509 -newkey rsa:2048 -nodes -days 3650 -config "$work/cert.cnf" \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
"$openssl" pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -name "$name" \
  -out "$work/identity.p12" -passout env:MINDORA_P12_PASS 2>/dev/null

# Its own keychain, locking after five minutes and on sleep; codesign may use the key while it's
# unlocked. The password goes in the login Keychain with no trusted app (-T ""), so each read asks.
if [[ -f "$keychain" ]]; then security delete-keychain "$keychain"; fi
{
  printf 'add-generic-password -U -s %s -a keychain -l "Mindora Beta signing keychain" -T "" -w %s\n' "$service" "$password"
  printf 'create-keychain -p %s %s\n' "$password" "$keychain"
  printf 'unlock-keychain -p %s %s\n' "$password" "$keychain"
  printf 'import %s -k %s -P %s -T /usr/bin/codesign\n' "$work/identity.p12" "$keychain" "$MINDORA_P12_PASS"
  printf 'set-key-partition-list -S apple-tool:,apple:,codesign: -s -k %s %s\n' "$password" "$keychain"
} | secure
security set-keychain-settings -l -u -t 300 "$keychain"
# Off the search list, so only make-dmg (which names it) uses it. create-keychain doesn't add it on
# current macOS; if an older one did, it's taken off (the list is only touched then).
if security list-keychains -d user | grep -q "mindora-beta.keychain-db"; then
  security list-keychains -d user -s $(security list-keychains -d user | tr -d '"' | grep -v "mindora-beta.keychain-db")
fi
security find-identity -p codesigning "$keychain" | grep -q "\"$name\"" \
  || { echo "The identity didn't import." >&2; exit 1; }
security lock-keychain "$keychain"
echo "Made the \"$name\" identity in $keychain (locked; make dmg unlocks it, asking you first)."
