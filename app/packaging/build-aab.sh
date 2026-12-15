#!/usr/bin/env bash
# Compila CucuDrive para Google Play Store (Android App Bundle .aab, flavor `play`):
#   app/packaging/build-aab.sh → dist/cucu-drive-play_<versión>.aab
#
# Características de la build `play`:
#   - Sin REQUEST_INSTALL_PACKAGES (Google Play gestiona las actualizaciones)
#   - Sin MANAGE_EXTERNAL_STORAGE (solo READ_MEDIA_IMAGES / READ_MEDIA_VIDEO vía MediaStore)
#   - Sin FOREGROUND_SERVICE_SPECIAL_USE (solo dataSync durante transferencias activas)
#   - Sin REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
#   - Firma automáticamente con app/android/key.properties si existe
set -euo pipefail

cd "$(dirname "$0")/.."
export PATH=$HOME/flutter/bin:$PATH
export ANDROID_HOME=${ANDROID_HOME:-$HOME/Android/Sdk}
version=$(sed -n 's/^version: *\([^+]*\).*/\1/p' pubspec.yaml)
file_prefix="cucu-drive-play"
dart_defines=(
  --dart-define=APP_VERSION="$version"
  --dart-define=PLAY_STORE=true
)
oauth_env=${CUCUDRIVE_OAUTH_ENV:-$HOME/.config/cucudrive-firma/oauth-personal.env}

if [[ ! -f android/key.properties ]]; then
  echo "AVISO: No existe app/android/key.properties; el .aab se firmará con clave debug (solo apto para pruebas locales, no para subir a Google Play)." >&2
fi

flutter build appbundle --release --flavor play "${dart_defines[@]}"
aab_out="build/app/outputs/bundle/playRelease/app-play-release.aab"

# 1. Auditoría automática del manifiesto mezclado: bloquear cualquier permiso incompatible con Google Play
merged_manifest="build/app/intermediates/merged_manifest/playRelease/processPlayReleaseMainManifest/AndroidManifest.xml"
if [[ -f "$merged_manifest" ]]; then
  for forbidden in \
    MANAGE_EXTERNAL_STORAGE \
    REQUEST_INSTALL_PACKAGES \
    FOREGROUND_SERVICE_SPECIAL_USE \
    REQUEST_IGNORE_BATTERY_OPTIMIZATIONS; do
    if grep -q "$forbidden" "$merged_manifest"; then
      echo "ERROR: El manifiesto de Google Play contiene el permiso prohibido '$forbidden'." >&2
      exit 1
    fi
  done
  echo "✓ Manifiesto Play auditado: 0 permisos restringidos (sin MANAGE_EXTERNAL_STORAGE, REQUEST_INSTALL_PACKAGES, SPECIAL_USE ni BATTERY_OPTIMIZATIONS)"
fi

# 2. Verificación de seguridad: garantizar que ninguna credencial privada quedó en el AAB
if [[ -f "$oauth_env" ]]; then
  # shellcheck disable=SC1090
  source "$oauth_env"
  python3 -I - "$aab_out" "${OAUTH_CLIENT_SECRET:-}" "${OAUTH_PROJECT_ID:-}" <<'PY'
import sys, zipfile
aab = sys.argv[1]
needles = [s.encode() for s in sys.argv[2:] if s]
with zipfile.ZipFile(aab, "r") as zf:
    for name in zf.namelist():
        if name.endswith("libapp.so"):
            data = zf.read(name)
            for n in needles:
                if n in data:
                    sys.stderr.write(f"ERROR: dato privado personal detectado en {name}.\n")
                    sys.exit(1)
PY
fi

mkdir -p dist
cp -f "$aab_out" "dist/${file_prefix}_${version}.aab"
cp -f "$aab_out" "../${file_prefix}_${version}.aab"
echo "✓ dist/${file_prefix}_${version}.aab"
echo "✓ ../${file_prefix}_${version}.aab"
