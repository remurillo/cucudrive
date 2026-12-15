#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/flutter/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TV_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$TV_DIR/dist"

cd "$TV_DIR"

VERSION="$(grep -E '^version:' pubspec.yaml | head -n 1 | awk '{print $2}' | cut -d'+' -f1)"
mkdir -p "$DIST_DIR"

echo "==> Compilando CucuDrive TV v${VERSION} (Android TV APK)..."
flutter pub get
flutter build apk --release --dart-define=APP_VERSION="$VERSION"

OUT_APK="$DIST_DIR/cucu-drive-tv_${VERSION}_android-tv.apk"
cp build/app/outputs/flutter-apk/app-release.apk "$OUT_APK"

echo "==> APK Android TV generado en: $OUT_APK"
ls -lh "$OUT_APK"
