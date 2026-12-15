#!/bin/bash
# Debugging aid: forget Sightline's Camera, Accessibility and event permissions so macOS asks again.
set -u
BUNDLE_ID=dev.sightline.app
for service in Camera Accessibility ListenEvent PostEvent; do
    tccutil reset "$service" "$BUNDLE_ID" || true
done
echo "Reset TCC permissions for $BUNDLE_ID. Relaunch Sightline to be asked again."
