#!/usr/bin/env bash
# Publica CucuDrive TV (Android TV APK) en https://repo.cucudrive.com/app/
# generando `latest-android-tv.json` y su firma Ed25519 `latest-android-tv.json.sig`.
#
#   tv/packaging/publish-tv.sh "Novedades"
#   tv/packaging/publish-tv.sh --local DIR "Prueba"
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TV_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$TV_DIR"

LOCAL=
if [[ ${1:-} == --local ]]; then LOCAL=${2:?falta DIR}; shift 2; fi
NOTAS=${1:-}

CLAVE=${CUCUDRIVE_CLAVE:-$HOME/.config/cucudrive-firma/update-signing-key.pem}
CONFIG_PUBLICAR=${CUCUDRIVE_PUBLICAR_ENV:-$HOME/.config/cucudrive-firma/publicar.env}
# shellcheck disable=SC1090
[[ -f $CONFIG_PUBLICAR ]] && source "$CONFIG_PUBLICAR"
HOST_PUBLICO=${CUCUDRIVE_HOST_PUBLICO:-}
REMOTO_PUBLICO=${CUCUDRIVE_REMOTO_PUBLICO:-/var/www/repo.cucudrive.com/app}

if [[ -z $LOCAL && -z $HOST_PUBLICO ]]; then
  echo "Falta el servidor: define CUCUDRIVE_HOST_PUBLICO=usuario@servidor en $CONFIG_PUBLICAR" >&2
  exit 1
fi

[[ -f $CLAVE ]] || { echo "Falta la clave de firma: $CLAVE" >&2; exit 1; }
quiere=$(sed -n "s/^[[:space:]]*'\([0-9a-f]\{64\}\)';/\1/p" lib/tv_update.dart | head -n 1)
tiene=$(openssl pkey -in "$CLAVE" -pubout -outform DER | tail -c 32 | xxd -p -c 64)
[[ $quiere == "$tiene" ]] || { echo "La clave $CLAVE no coincide con tvUpdatePublicKey (lib/tv_update.dart)" >&2; exit 1; }

VERSION=$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' pubspec.yaml)
APK="dist/cucu-drive-tv_${VERSION}_android-tv.apk"
[[ -f $APK ]] || ./packaging/build-tv-apk.sh

PLAT="android-tv"
SAL=$(mktemp -d)
trap 'rm -rf "$SAL"' EXIT
cp "$APK" "$SAL/"

python3 -I - "$SAL" "$VERSION" "$NOTAS" "$(basename "$APK")" "$PLAT" <<'PY'
import hashlib, json, os, sys, time
sal, version, notas, nombre, plat = sys.argv[1:6]
p = os.path.join(sal, nombre)
h = hashlib.sha256()
with open(p, "rb") as f:
    for trozo in iter(lambda: f.read(1 << 20), b""):
        h.update(trozo)
m = {
    "version": version,
    "notes": notas,
    "published": int(time.time() * 1000),
    "file": {"name": nombre, "sha256": h.hexdigest(), "size": os.path.getsize(p)},
}
open(os.path.join(sal, f"latest-{plat}.json"), "w").write(json.dumps(m, ensure_ascii=False, indent=1) + "\n")
PY

openssl pkeyutl -sign -inkey "$CLAVE" -rawin -in "$SAL/latest-$PLAT.json" -out "$SAL/latest-$PLAT.json.sig"
openssl pkey -in "$CLAVE" -pubout -out "$SAL/pub.pem"
openssl pkeyutl -verify -pubin -inkey "$SAL/pub.pem" -rawin -in "$SAL/latest-$PLAT.json" -sigfile "$SAL/latest-$PLAT.json.sig" >/dev/null
rm "$SAL/pub.pem"
chmod 644 "$SAL"/*

if [[ -n $LOCAL ]]; then
  mkdir -p "$LOCAL"
  cp "$SAL"/* "$LOCAL/"
  echo "✓ CucuDrive TV v$VERSION en $LOCAL/"
  exit 0
fi

NOMBRE="$(basename "$APK")"
echo ">> $HOST_PUBLICO ($REMOTO_PUBLICO) [$PLAT]"
ssh "$HOST_PUBLICO" "install -d -m 755 '$REMOTO_PUBLICO'"
scp -q "$SAL/$NOMBRE" "$HOST_PUBLICO:$REMOTO_PUBLICO/"
scp -q "$SAL/latest-$PLAT.json" "$HOST_PUBLICO:$REMOTO_PUBLICO/latest-$PLAT.json.new"
scp -q "$SAL/latest-$PLAT.json.sig" "$HOST_PUBLICO:$REMOTO_PUBLICO/latest-$PLAT.json.sig.new"
ssh "$HOST_PUBLICO" "cd '$REMOTO_PUBLICO' && chmod 644 * \
  && mv latest-$PLAT.json.sig.new latest-$PLAT.json.sig \
  && mv latest-$PLAT.json.new latest-$PLAT.json \
  && find . -maxdepth 1 -name 'cucu-drive-tv_*_android-tv.apk' ! -name '$NOMBRE' -delete \
  && chown -R www-data:www-data '$REMOTO_PUBLICO' 2>/dev/null || true"

echo "✓ CucuDrive TV v$VERSION publicada en https://repo.cucudrive.com/app/latest-$PLAT.json"
