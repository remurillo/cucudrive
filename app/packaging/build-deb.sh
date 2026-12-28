#!/usr/bin/env bash
# Compila CucuDrive para Ubuntu/Debian (64 bits, edición única sin credenciales OAuth incrustadas):
#   app/packaging/build-deb.sh → dist/cucu-drive-public_<versión>_amd64.deb
set -euo pipefail
if [[ ${1:-} == --public ]]; then shift; fi

cd "$(dirname "$0")/.."
export PATH=$HOME/flutter/bin:$PATH

VERSION=$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' pubspec.yaml)
ARCH=amd64
PKG=cucu-drive
FILE_PREFIX="${PKG}-public"
OUT=dist
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

DART_DEFINES=(--dart-define=APP_VERSION="$VERSION")
OAUTH_ENV=${CUCUDRIVE_OAUTH_ENV:-$HOME/.config/cucudrive-firma/oauth-personal.env}

flutter build linux --release "${DART_DEFINES[@]}"
BUNDLE=build/linux/x64/release/bundle

if [[ -f "$OAUTH_ENV" ]]; then
  # Verificación de seguridad: garantizar que ninguna credencial privada quedó en el binario
  # shellcheck disable=SC1090
  source "$OAUTH_ENV"
  for needle in "${OAUTH_CLIENT_SECRET:-}" "${OAUTH_PROJECT_ID:-}"; do
    if [[ -n "$needle" ]] && grep -aFq "$needle" "$BUNDLE/lib/libapp.so"; then
      echo "ERROR: Se detectaron datos privados personales dentro del binario. Compilación abortada." >&2
      exit 1
    fi
  done
fi

install -d "$ROOT/DEBIAN" "$ROOT/opt/$PKG" "$ROOT/usr/bin" \
	"$ROOT/usr/share/applications" "$ROOT/usr/share/icons/hicolor/512x512/apps" \
	"$ROOT/usr/share/icons/hicolor/24x24/apps" "$ROOT/usr/share/icons/hicolor/48x48/apps" \
	"$ROOT/usr/share/icons/hicolor/scalable/emblems" \
	"$ROOT/usr/share/nautilus-python/extensions" \
	"$ROOT/usr/share/cucudrive/apt"
cp -a "$BUNDLE/." "$ROOT/opt/$PKG/"
ln -s "/opt/$PKG/cucu_drive" "$ROOT/usr/bin/cucu-drive"
install -m 644 assets/icon.png "$ROOT/usr/share/icons/hicolor/512x512/apps/cucu-drive.png"
install -m 644 packaging/apt/cucudrive.gpg "$ROOT/usr/share/cucudrive/apt/cucudrive.gpg"

for kind in ok syncing error paused; do
  install -m 644 "assets/tray/cucu-tray-$kind-24.png" "$ROOT/usr/share/icons/hicolor/24x24/apps/cucu-tray-$kind.png"
  install -m 644 "assets/tray/cucu-tray-$kind.png" "$ROOT/usr/share/icons/hicolor/48x48/apps/cucu-tray-$kind.png"
  install -m 644 "assets/nautilus/emblem-cucudrive-$kind.svg" "$ROOT/usr/share/icons/hicolor/scalable/emblems/emblem-cucudrive-$kind.svg"
done
install -m 644 packaging/cucudrive-nautilus.py "$ROOT/usr/share/nautilus-python/extensions/cucudrive-nautilus.py"

# El nombre del fichero = id de la app (Wayland/GNOME): así Ubuntu la reconoce al anclarla al dock.
cat > "$ROOT/usr/share/applications/com.cucudrive.app.desktop" <<DESK
[Desktop Entry]
Type=Application
Name=CucuDrive
Comment=Sincronización inteligente de Google Drive para Ubuntu
Exec=/opt/$PKG/cucu_drive
Icon=cucu-drive
StartupNotify=true
Terminal=false
Categories=Network;FileTransfer;Utility;
StartupWMClass=com.cucudrive.app
DESK

SIZE=$(du -sk "$ROOT/opt" | cut -f1)
cat > "$ROOT/DEBIAN/control" <<CTRL
Package: $PKG
Version: $VERSION
Section: utils
Priority: optional
Architecture: $ARCH
Installed-Size: $SIZE
Depends: libgtk-3-0t64 | libgtk-3-0, libayatana-appindicator3-1 | libappindicator3-1, libstdc++6
Recommends: python3-nautilus
Maintainer: CucuDrive <hola@cucudrive.com>
Description: CucuDrive - cliente de sincronización inteligente de Google Drive para Ubuntu
 Sincroniza ~/CucuDrive en tiempo real mediante inotify y Google Drive API v3.
 Compara hashes MD5 para evitar volver a subir archivos que ya existen en la nube.
CTRL

cat > "$ROOT/DEBIAN/postinst" <<'POST'
#!/usr/bin/env bash
set -e
# Configurar repositorio APT oficial firmado de CucuDrive (solo Debian/Ubuntu)
if command -v apt-get >/dev/null 2>&1 && [[ -f /usr/share/cucudrive/apt/cucudrive.gpg ]]; then
  install -d -m 0755 /usr/share/keyrings
  install -m 0644 /usr/share/cucudrive/apt/cucudrive.gpg /usr/share/keyrings/cucudrive.gpg
  if [[ ! -f /etc/apt/sources.list.d/cucudrive.list ]]; then
    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/cucudrive.gpg] https://repo.cucudrive.com/apt stable main" > /etc/apt/sources.list.d/cucudrive.list
    chmod 0644 /etc/apt/sources.list.d/cucudrive.list
  fi
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -f -t /usr/share/icons/hicolor >/dev/null 2>&1 || true
fi
POST
chmod 755 "$ROOT/DEBIAN/postinst"

mkdir -p "$OUT"
dpkg-deb --root-owner-group --build "$ROOT" "$OUT/${FILE_PREFIX}_${VERSION}_${ARCH}.deb"
cp -f "$OUT/${FILE_PREFIX}_${VERSION}_${ARCH}.deb" "../${FILE_PREFIX}_${VERSION}_${ARCH}.deb"
echo "✓ $OUT/${FILE_PREFIX}_${VERSION}_${ARCH}.deb"
