#!/usr/bin/env bash
# Publica la versión de pubspec.yaml en modo híbrido en https://repo.cucudrive.com:
#   - /app/  → manifiestos Ed25519 (`latest-*.json` + `.sig`) + .deb / .rpm / .apk (auto-updater + Android + TV)
#   - /apt/  → repositorio APT oficial firmado con GPG para Debian / Ubuntu
#   - /rpm/  → repositorio DNF/RPM oficial firmado con GPG para Fedora / RHEL
#
#   app/packaging/publish.sh deb "Novedades"         → .deb + repo APT
#   app/packaging/publish.sh rpm "Novedades"         → .rpm + repo DNF/RPM
#   app/packaging/publish.sh apk "Novedades"         → .apk (Android ARM64)
#   app/packaging/publish.sh tv "Novedades"          → .apk (CucuDrive TV / Android TV)
#   app/packaging/publish.sh todo "Novedades"        → las 3 plataformas (.deb + .rpm + .apk) + repos APT/RPM
#   app/packaging/publish.sh --local DIR deb "Prueba" → lo deja en DIR/ (pruebas)
#
# Firma los manifiestos con ~/.config/cucudrive-firma/update-signing-key.pem (Ed25519)
# y los repositorios APT/RPM con ~/.config/cucudrive-firma/apt-gpg (GPG).
set -euo pipefail
cd "$(dirname "$0")/.."

LOCAL=
if [[ ${1:-} == --local ]]; then LOCAL=${2:?falta DIR}; shift 2; fi
QUE=${1:?Uso: publish.sh [--local DIR] deb|rpm|apk|tv|todo "Novedades"}
NOTAS=${2:-}
CLAVE=${CUCUDRIVE_CLAVE:-$HOME/.config/cucudrive-firma/update-signing-key.pem}
GPG_DIR=${CUCUDRIVE_GPG_DIR:-$HOME/.config/cucudrive-firma/apt-gpg}
GPG_KEY_UID="packages@cucudrive.com"

# Servidor de publicación: fuera del repositorio, en un fichero local (o como variables de entorno):
#   CUCUDRIVE_HOST_PUBLICO=usuario@servidor
#   CUCUDRIVE_REMOTO_REPO=/var/www/repo.cucudrive.com   (opcional)
CONFIG_PUBLICAR=${CUCUDRIVE_PUBLICAR_ENV:-$HOME/.config/cucudrive-firma/publicar.env}
# shellcheck disable=SC1090
[[ -f $CONFIG_PUBLICAR ]] && source "$CONFIG_PUBLICAR"
HOST_PUBLICO=${CUCUDRIVE_HOST_PUBLICO:-}
REMOTO_REPO=${CUCUDRIVE_REMOTO_REPO:-/var/www/repo.cucudrive.com}
REMOTO_PUBLICO=${CUCUDRIVE_REMOTO_PUBLICO:-${REMOTO_REPO}/app}
if [[ -z $LOCAL && -z $HOST_PUBLICO ]]; then
	echo "Falta el servidor: define CUCUDRIVE_HOST_PUBLICO=usuario@servidor en $CONFIG_PUBLICAR"
	exit 1
fi

PUB_APT=0
PUB_RPM=0
case $QUE in
	tv|android-tv)
		if [[ -n $LOCAL ]]; then
			exec ../tv/packaging/publish-tv.sh --local "$LOCAL" "$NOTAS"
		else
			exec ../tv/packaging/publish-tv.sh "$NOTAS"
		fi
		;;
	deb|deb-publico) PLATS=(linux-amd64-deb-public); PUB_APT=1 ;;
	rpm|rpm-publico) PLATS=(linux-amd64-rpm-public); PUB_RPM=1 ;;
	apk|apk-publico) PLATS=(android-arm64-public) ;;
	todo|publico) PLATS=(linux-amd64-deb-public linux-amd64-rpm-public android-arm64-public); PUB_APT=1; PUB_RPM=1 ;;
	*) echo "Qué publicar: deb, rpm, apk, tv o todo"; exit 1 ;;
esac

[[ -f $CLAVE ]] || { echo "Falta la clave de firma Ed25519: $CLAVE"; exit 1; }
quiere=$(sed -n "s/^const updatePublicKey = '\([0-9a-f]*\)';/\1/p" lib/update.dart)
tiene=$(openssl pkey -in "$CLAVE" -pubout -outform DER | tail -c 32 | xxd -p -c 64)
[[ $quiere == "$tiene" ]] || { echo "La clave $CLAVE no es la de la app (lib/update.dart)"; exit 1; }

if (( PUB_APT || PUB_RPM )); then
	[[ -d $GPG_DIR ]] || { echo "Falta la clave GPG de repositorios Linux en: $GPG_DIR"; exit 1; }
fi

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
			# Firmar el .rpm con GPG ANTES de calcular el SHA-256 del manifiesto Ed25519
			# para que /app/ y /rpm/ sirvan exactamente el mismo paquete firmado.
			GNUPGHOME="$GPG_DIR" rpmsign --addsign \
				--define "_gpg_name ${GPG_KEY_UID}" \
				--define "_gpg_sign_cmd_extra_args --batch --pinentry-mode loopback --passphrase ''" \
				"$f" >/dev/null
			cp -f "$f" "../$(basename "$f")" 2>/dev/null || true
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

# Construir repositorios APT y DNF/RPM firmados con GPG si procede
REPO_STAGE=""
if (( PUB_APT || PUB_RPM )); then
	REPO_STAGE=$(mktemp -d)
	trap 'rm -rf "$SAL" "$REPO_STAGE"' EXIT
	chmod 0755 "$REPO_STAGE"
	shopt -s nullglob

	GNUPGHOME="$GPG_DIR" gpg --batch --yes --armor --export "$GPG_KEY_UID" > "$REPO_STAGE/gpg.key"
	GNUPGHOME="$GPG_DIR" gpg --batch --yes --export "$GPG_KEY_UID" > "$REPO_STAGE/cucudrive.gpg"

	cat > "$REPO_STAGE/index.html" <<'HTML'
<!doctype html>
<html lang="es">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <meta name="robots" content="noindex, nofollow">
  <title>CucuDrive — Repositorio oficial de paquetes</title>
  <style>
    body{font-family:system-ui,-apple-system,sans-serif;max-width:760px;margin:48px auto;padding:0 20px;background:#0b1020;color:#e2e8f0;line-height:1.6}
    h1{font-size:1.5rem;margin-bottom:.4rem}
    p,li{color:#cbd5e1}
    a{color:#38bdf8}
    pre{background:#111827;border:1px solid #1e293b;border-radius:8px;padding:12px 14px;overflow-x:auto;font-size:.9rem}
    code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
  </style>
</head>
<body>
  <h1>Repositorio oficial de paquetes de CucuDrive</h1>
  <p>Este servidor aloja los repositorios firmados con GPG para <strong>Debian / Ubuntu (APT)</strong> y <strong>Fedora / RHEL (DNF)</strong>, además de los manifiestos firmados con Ed25519 para actualizaciones directas y Android / Android TV.</p>
  <p>Instalación recomendada en Linux:</p>
  <pre><code>wget -qO- https://cucudrive.com/install.sh | bash</code></pre>
  <ul>
    <li>APT (Debian / Ubuntu): <code>https://repo.cucudrive.com/apt</code> · clave <a href="/apt/cucudrive.gpg">cucudrive.gpg</a></li>
    <li>DNF / RPM (Fedora / RHEL): <code>https://repo.cucudrive.com/rpm/</code> · clave <a href="/rpm/gpg.key">gpg.key</a></li>
    <li>Manifiestos Ed25519 (PC / Android / TV): <code>https://repo.cucudrive.com/app/</code></li>
    <li>Web oficial: <a href="https://cucudrive.com">https://cucudrive.com</a></li>
  </ul>
</body>
</html>
HTML

	if (( PUB_APT )); then
		APT_STAGE="$REPO_STAGE/apt"
		mkdir -p "$APT_STAGE/pool/main" "$APT_STAGE/dists/stable/main/binary-amd64"
		DEBS=(dist/cucu-drive-public_*_amd64.deb)
		if [[ ${#DEBS[@]} -gt 0 ]]; then
			echo "-> Generando repositorio APT con ${#DEBS[@]} paquete(s) .deb..."
			for deb in "${DEBS[@]}"; do
				cp -f "$deb" "$APT_STAGE/pool/main/"
			done
			cp -f "$REPO_STAGE/cucudrive.gpg" "$APT_STAGE/cucudrive.gpg"
			cp -f "$REPO_STAGE/gpg.key" "$APT_STAGE/gpg.key"
			(
				cd "$APT_STAGE"
				dpkg-scanpackages --multiversion --arch amd64 pool/main > dists/stable/main/binary-amd64/Packages
				gzip -9c dists/stable/main/binary-amd64/Packages > dists/stable/main/binary-amd64/Packages.gz
			)
			python3 - "$APT_STAGE/dists/stable" <<'PY'
import datetime, hashlib, pathlib, sys

base = pathlib.Path(sys.argv[1])
files = sorted(
    [p for p in base.rglob("*") if p.is_file() and p.name not in {"Release", "Release.gpg", "InRelease"}],
    key=lambda p: p.relative_to(base).as_posix(),
)
now = datetime.datetime.now(datetime.timezone.utc).strftime("%a, %d %b %Y %H:%M:%S UTC")
lines = [
    "Origin: CucuDrive",
    "Label: CucuDrive APT Repository",
    "Suite: stable",
    "Codename: stable",
    "Version: 1.0",
    "Architectures: amd64",
    "Components: main",
    "Description: Repositorio oficial APT de CucuDrive (repo.cucudrive.com)",
    f"Date: {now}",
]
for label, algo in [("MD5Sum", hashlib.md5), ("SHA1", hashlib.sha1), ("SHA256", hashlib.sha256), ("SHA512", hashlib.sha512)]:
    lines.append(f"{label}:")
    for p in files:
        data = p.read_bytes()
        rel = p.relative_to(base).as_posix()
        lines.append(f" {algo(data).hexdigest()} {len(data):>16d} {rel}")
(base / "Release").write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
			GNUPGHOME="$GPG_DIR" gpg --batch --yes --digest-algo SHA256 -abs -u "$GPG_KEY_UID" \
				-o "$APT_STAGE/dists/stable/Release.gpg" "$APT_STAGE/dists/stable/Release"
			GNUPGHOME="$GPG_DIR" gpg --batch --yes --digest-algo SHA256 --clearsign -u "$GPG_KEY_UID" \
				-o "$APT_STAGE/dists/stable/InRelease" "$APT_STAGE/dists/stable/Release"
		fi
	fi

	if (( PUB_RPM )); then
		RPM_STAGE="$REPO_STAGE/rpm"
		mkdir -p "$RPM_STAGE"
		RPMS=(dist/cucu-drive-public_*-1.x86_64.rpm)
		if [[ ${#RPMS[@]} -gt 0 ]]; then
			echo "-> Generando repositorio DNF/RPM con ${#RPMS[@]} paquete(s) .rpm..."
			for rpmf in "${RPMS[@]}"; do
				dst="$RPM_STAGE/$(basename "$rpmf")"
				cp -f "$rpmf" "$dst"
				GNUPGHOME="$GPG_DIR" rpmsign --addsign \
					--define "_gpg_name ${GPG_KEY_UID}" \
					--define "_gpg_sign_cmd_extra_args --batch --pinentry-mode loopback --passphrase ''" \
					"$dst" >/dev/null
			done
			python3 packaging/build-rpm-repo.py "$RPM_STAGE"
			GNUPGHOME="$GPG_DIR" gpg --batch --yes --digest-algo SHA256 --armor --detach-sign -u "$GPG_KEY_UID" \
				-o "$RPM_STAGE/repodata/repomd.xml.asc" "$RPM_STAGE/repodata/repomd.xml"
			cp -f "$REPO_STAGE/gpg.key" "$RPM_STAGE/gpg.key"
			LATEST_RPM_STAGE="$(ls -1t "$RPM_STAGE"/cucu-drive-public_*-1.x86_64.rpm 2>/dev/null | head -n 1 || true)"
			if [[ -n "$LATEST_RPM_STAGE" ]]; then
				ln -sfn "$(basename "$LATEST_RPM_STAGE")" "$RPM_STAGE/cucu-drive-latest.x86_64.rpm"
			fi
		fi
	fi
fi

if [[ -n $LOCAL ]]; then
	mkdir -p "$LOCAL/app"
	cp "$SAL"/* "$LOCAL/app/"
	[[ -n $REPO_STAGE ]] && cp -a "$REPO_STAGE/." "$LOCAL/"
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

if [[ -n $REPO_STAGE ]]; then
	echo ">> Publicando repositorios APT/RPM en $HOST_PUBLICO ($REMOTO_REPO)..."
	ssh "$HOST_PUBLICO" "mkdir -p '$REMOTO_REPO/apt' '$REMOTO_REPO/rpm'"
	scp -q "$REPO_STAGE/index.html" "$REPO_STAGE/cucudrive.gpg" "$REPO_STAGE/gpg.key" "$HOST_PUBLICO:$REMOTO_REPO/"
	if (( PUB_APT )) && [[ -d "$REPO_STAGE/apt" ]]; then
		rsync -az --delete "$REPO_STAGE/apt/" "$HOST_PUBLICO:$REMOTO_REPO/apt/"
	fi
	if (( PUB_RPM )) && [[ -d "$REPO_STAGE/rpm" ]]; then
		rsync -az --delete "$REPO_STAGE/rpm/" "$HOST_PUBLICO:$REMOTO_REPO/rpm/"
	fi
	ssh "$HOST_PUBLICO" "chown -R www-data:www-data '$REMOTO_REPO' && chmod -R a+rX '$REMOTO_REPO'"
fi

echo "✓ versión $VERSION ($QUE) publicada en https://repo.cucudrive.com/ (app + repos APT/RPM firmados)."
