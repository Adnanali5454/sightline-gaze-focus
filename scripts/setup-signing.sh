#!/bin/bash
# Creates (once) a local code-signing identity for Sightline and prints its SHA-1.
#
# Why: macOS ties Camera and Accessibility permissions to the app's code signature. Ad-hoc signatures
# change on every build, which silently revokes those permissions. A self-signed certificate gives a
# designated requirement pinned to one certificate ("certificate leaf = H..."), so permissions survive
# rebuilds. It never needs to be trusted: codesign signs with it, and locally built apps are not subject
# to Gatekeeper.
#
# The identity lives in its own keychain (never the login keychain), with a random password stored next
# to it, so signing never shows a keychain prompt. Nothing here needs admin rights or user interaction.
set -euo pipefail

DIR="$HOME/Library/Application Support/Sightline Build"
KEYCHAIN="$DIR/signing.keychain-db"
PASSWORD_FILE="$DIR/keychain-password"
HASH_FILE="$DIR/identity-sha1"
NAME="Sightline Local Code Signing"

mkdir -p "$DIR"
chmod 700 "$DIR"

if [ -f "$KEYCHAIN" ] && [ -f "$PASSWORD_FILE" ] && [ -f "$HASH_FILE" ]; then
    security unlock-keychain -p "$(cat "$PASSWORD_FILE")" "$KEYCHAIN"
    if security find-identity -p codesigning "$KEYCHAIN" | grep -q "$(cat "$HASH_FILE")"; then
        echo "Signing identity ready: $NAME ($(cat "$HASH_FILE"))"
        exit 0
    fi
    echo "Signing keychain exists but the identity is missing; recreating it." >&2
    rm -f "$KEYCHAIN"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASSWORD=$(openssl rand -hex 24)
P12_PASSWORD=$(openssl rand -hex 16)
printf '%s' "$PASSWORD" > "$PASSWORD_FILE"
chmod 600 "$PASSWORD_FILE"

# Keep the user's keychain search list exactly as it was (create-keychain may append to it).
ORIGINAL_SEARCH_LIST=()
while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%\"}"
    line="${line#\"}"
    [ -n "$line" ] && ORIGINAL_SEARCH_LIST+=("$line")
done < <(security list-keychains -d user)

security create-keychain -p "$PASSWORD" "$KEYCHAIN"
security list-keychains -d user -s "${ORIGINAL_SEARCH_LIST[@]}"
security set-keychain-settings "$KEYCHAIN"   # no auto-lock
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"

cat > "$WORK/cert.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = $NAME
[ ext ]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
    -days 7300 -config "$WORK/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -out "$WORK/identity.p12" \
    -passout "pass:$P12_PASSWORD" -name "$NAME"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null

HASH=$(security find-identity -p codesigning "$KEYCHAIN" | awk -v n="\"$NAME\"" 'index($0, n) { print $2; exit }')
if [ -z "$HASH" ]; then
    echo "error: could not find the new signing identity" >&2
    exit 1
fi
printf '%s' "$HASH" > "$HASH_FILE"
echo "Created signing identity: $NAME ($HASH)"
