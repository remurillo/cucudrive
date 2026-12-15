#!/usr/bin/env bash
# Compila CucuDrive para Android ARM64 (edición directa APK para cucudrive.com, sin credenciales OAuth):
#   app/packaging/build-apk.sh → dist/cucu-drive-public_<versión>.apk
set -euo pipefail
if [[ ${1:-} == --public ]]; then shift; fi

cd "$(dirname "$0")/.."
export PATH=$HOME/flutter/bin:$PATH
export ANDROID_HOME=${ANDROID_HOME:-$HOME/Android/Sdk}
version=$(sed -n 's/^version: *\([^+]*\).*/\1/p' pubspec.yaml)
file_prefix="cucu-drive-public"
dart_defines=(--dart-define=APP_VERSION="$version")
oauth_env=${CUCUDRIVE_OAUTH_ENV:-$HOME/.config/cucudrive-firma/oauth-personal.env}

flutter build apk --release --flavor direct --target-platform android-arm64 "${dart_defines[@]}"
apk_out="build/app/outputs/flutter-apk/app-direct-release.apk"

if [[ -f "$oauth_env" ]]; then
  # Verificación de seguridad: garantizar que ninguna credencial privada quedó en el APK
  # shellcheck disable=SC1090
  source "$oauth_env"
  python3 -I - "$apk_out" "${OAUTH_CLIENT_SECRET:-}" "${OAUTH_PROJECT_ID:-}" <<'PY'
import sys, zipfile
apk = sys.argv[1]
needles = [s.encode() for s in sys.argv[2:] if s]
with zipfile.ZipFile(apk, "r") as zf:
    data = zf.read("lib/arm64-v8a/libapp.so")
    for n in needles:
        if n in data:
            sys.stderr.write("ERROR: dato privado personal detectado en el APK.\n")
            sys.exit(1)
PY
fi

mkdir -p dist
cp -f "$apk_out" "dist/${file_prefix}_${version}.apk"
cp -f "$apk_out" "../${file_prefix}_${version}.apk"
echo "✓ dist/${file_prefix}_${version}.apk"
