#!/bin/sh
# Vérifie que le binaire se lancera sur iOS 12.2 : cible minimale exacte et
# aucun framework iOS 13+ lié en dur (dyld refuserait de charger l'app).
set -e
BIN="$1"
MINOS=$(otool -l "$BIN" | grep -A4 LC_BUILD_VERSION | awk '/minos/{print $2; exit}')
echo "Cible minimale : $MINOS"
if [ "$MINOS" != "12.2" ]; then
  echo "::error::Cible minimale $MINOS, attendu 12.2"; exit 1
fi
if otool -L "$BIN" | grep -E "CryptoKit|Combine|SwiftUI|NearbyInteraction|BackgroundTasks|Observation|PushToTalk" | grep -v weak; then
  echo "::error::Framework iOS 13+ lié en dur"; exit 1
fi
echo "OK : aucun framework iOS 13+ lié en dur"
