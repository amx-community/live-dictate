#!/usr/bin/env bash
# One-time: create a STABLE self-signed code-signing identity ("live-dictate-dev")
# in your login keychain, so the app's code identity stays the same across
# rebuilds and macOS does NOT drop the Microphone/Accessibility grants every time
# you run ./build.sh.
#
# Why: ad-hoc signatures (`codesign -s -`) have no stable identity — every build
# changes the cdhash, so TCC treats the new binary as a different app and the
# permission you granted no longer matches. A self-signed cert gives a stable
# "designated requirement", which TCC keys on → the grant persists across rebuilds.
# The cert does NOT need to be trusted (signing ≠ Gatekeeper trust), so no sudo.
# The key never leaves your keychain; nothing is written into this repository.
#
# Run ONCE:   scripts/make-signing-cert.sh
# It may ask for your LOGIN keychain password (to let codesign use the key
# without a popup on every build) — that's why you run it yourself in a terminal.
set -euo pipefail

CN="${LIVE_DICTATE_SIGN_IDENTITY:-live-dictate-dev}"
KEYCHAIN="$(security default-keychain | tr -d ' "')"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# No -v: an untrusted self-signed identity is not "valid" for -v, but codesign
# can still use it (build.sh looks it up the same way).
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$CN\""; then
  echo "✓ Code-signing identity '$CN' already exists — nothing to do."
  security find-identity -p codesigning | grep "\"$CN\"" | sort -u
  exit 0
fi

echo "Creating self-signed code-signing cert '$CN' …"

cat > "$WORK/ext.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = $CN
[v3]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
  -days 3650 -config "$WORK/ext.cnf" >/dev/null 2>&1

# Import cert + private key SEPARATELY as PEM. This sidesteps the OpenSSL-3
# PKCS#12 MAC-verification failure that Apple's `security import` hits on a
# Homebrew-OpenSSL .p12. The keychain pairs the cert with its matching key (by
# public key) to form a usable code-signing identity. Pre-authorize codesign.
security import "$WORK/cert.pem" -k "$KEYCHAIN" -T /usr/bin/codesign
security import "$WORK/key.pem"  -k "$KEYCHAIN" -T /usr/bin/codesign

# Let codesign use the key non-interactively (asks for the keychain password once).
echo "→ set-key-partition-list may prompt for your login-keychain password:"
security set-key-partition-list -S apple-tool:,apple: -k "" "$KEYCHAIN" >/dev/null 2>&1 \
  || security set-key-partition-list -S apple-tool:,apple: "$KEYCHAIN" \
  || echo "  (skipped — codesign may show a one-time keychain popup on first build; click Always Allow)"

echo
echo "✓ Done. ./build.sh now signs 'build/Live Dictate.app' with '$CN'."
security find-identity -p codesigning | grep "\"$CN\"" | sort -u || true
