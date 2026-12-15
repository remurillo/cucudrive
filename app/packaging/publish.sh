#!/usr/bin/env bash
# Publica la versión de pubspec.yaml para que CucuDrive se actualice solo (lib/update.dart).
# Edición única pública (sin credenciales incrustadas), compatible con todos los manifiestos
# `latest-*-public.json` de https://cucudrive.com/app/.
#
#   app/packaging/publish.sh deb "Novedades"         → .deb (Ubuntu / Debian)
#   app/packaging/publish.sh rpm "Novedades"         → .rpm (Fedora)
#   app/packaging/publish.sh apk "Novedades"         → .apk (Android ARM64)
#   app/packaging/publish.sh tv "Novedades"          → .apk (CucuDrive TV / Android TV)
#   app/packaging/publish.sh todo "Novedades"        → las 3 plataformas (.deb + .rpm + .apk)
#   app/packaging/publish.sh --local DIR deb "Prueba" → lo deja en DIR/ (pruebas)
#
# Firma con la clave privada de ~/.config/cucudrive-firma/update-signing-key.pem (CUCUDRIVE_CLAVE para
# otra ruta); la pública va dentro de la app (lib/update.dart).
set -euo pipefail
cd "$(dirname "$0")/.."

LOCAL=
if [[ ${1:-} == --local ]]; then LOCAL=${2:?falta DIR}; shift 2; fi
QUE=${1:?Uso: publish.sh [--local DIR] deb|rpm|apk|todo "Novedades"}
NOTAS=${2:-}
CLAVE=${CUCUDRIVE_CLAVE:-$HOME/.config/cucudrive-firma/update-signing-key.pem}

# Servidor de publicación: fuera del repositorio, en un fichero local (o como variables de entorno):
#   CUCUDRIVE_HOST_PUBLICO=usuario@servidor
#   CUCUDRIVE_REMOTO_PUBLICO=/var/www/cucudrive.com/app   (opcional)
CONFIG_PUBLICAR=${CUCUDRIVE_PUBLICAR_ENV:-$HOME/.config/cucudrive-firma/publicar.env}
# shellcheck disable=SC1090
[[ -f $CONFIG_PUBLICAR ]] && source "$CONFIG_PUBLICAR"
HOST_PUBLICO=${CUCUDRIVE_HOST_PUBLICO:-}
REMOTO_PUBLICO=${CUCUDRIVE_REMOTO_PUBLICO:-/var/www/cucudrive.com/app}
if [[ -z $LOCAL && -z $HOST_PUBLICO ]]; then
	echo "Falta el servidor: define CUCUDRIVE_HOST_PUBLICO=usuario@servidor en $CONFIG_PUBLICAR"
	exit 1
fi

case $QUE in
	tv|android-tv)
		if [[ -n $LOCAL ]]; then
			exec ../tv/packaging/publish-tv.sh --local "$LOCAL" "$NOTAS"
		else
			exec ../tv/packaging/publish-tv.sh "$NOTAS"
		fi
		;;
	deb|deb-publico) PLATS=(linux-amd64-deb-public) ;;
	rpm|rpm-publico) PLATS=(linux-amd64-rpm-public) ;;
	apk|apk-publico) PLATS=(android-arm64-public) ;;
	todo|publico) PLATS=(linux-amd64-deb-public linux-amd64-rpm-public android-arm64-public) ;;
	*) echo "Qué publicar: deb, rpm, apk, tv o todo"; exit 1 ;;
esac

[[ -f $CLAVE ]] || { echo "Falta la clave de firma: $CLAVE"; exit 1; }
quiere=$(sed -n "s/^const updatePublicKey = '\([0-9a-f]*\)';/\1/p" lib/update.dart)
tiene=$(openssl pkey -in "$CLAVE" -pubout -outform DER | tail -c 32 | xxd -p -c 64)
[[ $quiere == "$tiene" ]] || { echo "La clave $CLAVE no es la de la app (lib/update.dart)"; exit 1; }

VERSION=$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' pubspec.yaml)
SAL=$(mktemp -d)
trap 'rm -rf "$SAL"' EXIT
SUBIR=()
for plat in "${PLATS[@]}"; do
	case $plat in
		linux-amd64-deb-public)
			f=dist/cucu-drive-public_${VERSION}_amd64.deb
			[[ -f $f ]] || packaging/build-deb.sh
			;;
		linux-amd64-rpm-public)
			f=dist/cucu-drive-public_${VERSION}-1.x86_64.rpm
			[[ -f $f ]] || packaging/build-rpm.sh
			;;
		android-arm64-public)
			f=dist/cucu-drive-public_${VERSION}.apk
			[[ -f $f ]] || packaging/build-apk.sh
			;;
	esac
	cp "$f" "$SAL/"
	python3 -I - "$SAL" "$VERSION" "$NOTAS" "$(basename "$f")" "$plat" <<'PY'
import hashlib, json, os, sys, time
sal, version, notas, nombre, plat = sys.argv[1:6]
p = os.path.join(sal, nombre)
h = hashlib.sha256()
with open(p, "rb") as f:
    for trozo in iter(lambda: f.read(1 << 20), b""):
        h.update(trozo)
m = {"version": version, "notes": notas, "published": int(time.time() * 1000),
     "file": {"name": nombre, "sha256": h.hexdigest(), "size": os.path.getsize(p)}}
open(os.path.join(sal, f"latest-{plat}.json"), "w").write(json.dumps(m, ensure_ascii=False, indent=1) + "\n")
PY
	openssl pkeyutl -sign -inkey "$CLAVE" -rawin -in "$SAL/latest-$plat.json" -out "$SAL/latest-$plat.json.sig"
	openssl pkey -in "$CLAVE" -pubout -out "$SAL/pub.pem"
	openssl pkeyutl -verify -pubin -inkey "$SAL/pub.pem" -rawin -in "$SAL/latest-$plat.json" -sigfile "$SAL/latest-$plat.json.sig" >/dev/null
	rm "$SAL/pub.pem"
	SUBIR+=("$plat:$(basename "$f")")
done
chmod 644 "$SAL"/*

if [[ -n $LOCAL ]]; then
	mkdir -p "$LOCAL"
	cp "$SAL"/* "$LOCAL/"
	echo "✓ versión $VERSION ($QUE) en $LOCAL/"
	exit 0
fi

subir_a() {
	local host=$1 dest=$2 plat=$3 nombre=$4 patron=$5 chown_www=${6:-0}
	ssh "$host" "install -d -m 755 '$dest'"
	scp -q "$SAL/$nombre" "$host:$dest/"
	scp -q "$SAL/latest-$plat.json" "$host:$dest/latest-$plat.json.new"
	scp -q "$SAL/latest-$plat.json.sig" "$host:$dest/latest-$plat.json.sig.new"
	ssh "$host" "cd '$dest' && chmod 644 * && mv latest-$plat.json.sig.new latest-$plat.json.sig && mv latest-$plat.json.new latest-$plat.json \
		&& find . -maxdepth 1 -name '$patron' ! -name '$nombre' -delete \
		&& { [[ $chown_www -eq 1 ]] && chown -R www-data:www-data '$dest' || true; }"
}

for par in "${SUBIR[@]}"; do
	plat=${par%%:*} nombre=${par#*:}
	ext=${nombre##*.}
	patron="cucu-drive-public_*.$ext"
	echo ">> $HOST_PUBLICO ($REMOTO_PUBLICO) [$plat]"
	subir_a "$HOST_PUBLICO" "$REMOTO_PUBLICO" "$plat" "$nombre" "$patron" 1
done
echo "✓ versión $VERSION ($QUE) publicada. CucuDrive la verá en unas horas (o en Ajustes → Actualizaciones → Buscar ahora)."
