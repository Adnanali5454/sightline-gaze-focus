#!/bin/bash
# Privacy gate. Fails the build if app sources use network APIs, APIs that persist camera frames or
# images, or read key codes/characters outside the shortcut modules. Sightline makes zero network
# requests, keeps frames in memory only, and records keystroke timestamps only.
set -euo pipefail
cd "$(dirname "$0")/.."

GREP=/usr/bin/grep
fail=0

# check <description> <pattern> [path-allowlist-pattern]
check() {
    local hits
    hits=$("$GREP" -rnE --include='*.swift' "$2" Sources | "$GREP" -vE '^[^:]+:[0-9]+:[[:space:]]*(//|\*|/\*)' || true)
    if [ -n "${3:-}" ] && [ -n "$hits" ]; then
        hits=$(echo "$hits" | "$GREP" -vE "$3" || true)
    fi
    if [ -n "$hits" ]; then
        echo "privacy check FAILED: $1"
        echo "$hits"
        fail=1
    fi
}

check "network APIs are not allowed (Sightline makes zero network requests)" \
    '\bURLSession|\bURLRequest\b|\bNWConnection\b|\bNWListener\b|\bNWBrowser\b|\bNWPathMonitor\b|^[[:space:]]*(@preconcurrency[[:space:]]+)?import[[:space:]]+(Network|WebKit|CFNetwork)\b|\bCFSocket|\bCFStreamCreatePairWithSocket|\bNSURLConnection\b|\bWKWebView\b|\bgetaddrinfo\b' \
    '/AIOSHook/'

check "persisting camera frames or images is not allowed" \
    '\bCGImageDestination|\bAVAssetWriter\b|\bAVCaptureMovieFileOutput\b|\bAVCapturePhotoOutput\b|\bAVCaptureStillImageOutput\b|\bjpegData\b|\bpngData\b|\btiffRepresentation\b|representation\(using:|write(JPEG|PNG|HEIF|HEIF10|TIFF|OpenEXR)Representation'

check "key codes and characters may only be read by the shortcut recorder and hotkey modules" \
    '\.keyCode\b|\.characters\b|charactersIgnoringModifiers' \
    '(Hotkey|ShortcutRecorder)[A-Za-z]*\.swift:'

if "$GREP" -q 'com.apple.security.network' Resources/Sightline.entitlements; then
    echo "privacy check FAILED: a network entitlement is present in Resources/Sightline.entitlements"
    fail=1
fi

if [ $fail -ne 0 ]; then
    exit 1
fi
echo "privacy check passed"
