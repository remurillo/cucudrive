#!/usr/bin/env bash
# Compila CucuDrive para Fedora / RHEL / derivados RPM (edición única sin credenciales OAuth incrustadas):
#   app/packaging/build-rpm.sh → dist/cucu-drive-public_<versión>-1.x86_64.rpm
set -euo pipefail
if [[ ${1:-} == --public ]]; then shift; fi

command -v rpmbuild >/dev/null 2>&1 || {
  echo "ERROR: Falta 'rpmbuild'. Instálalo en Ubuntu con: sudo apt install -y rpm" >&2
  exit 1
}

cd "$(dirname "$0")/.."
export PATH=$HOME/flutter/bin:$PATH

VERSION=$(sed -n 's/^version: *\([0-9.]*\).*/\1/p' pubspec.yaml)
ARCH=x86_64
PKG=cucu-drive
FILE_PREFIX="${PKG}-public"
OUT=dist

DART_DEFINES=(
  --dart-define=APP_VERSION="$VERSION"
  --dart-define=LINUX_PKG=rpm
)
OAUTH_ENV=${CUCUDRIVE_OAUTH_ENV:-$HOME/.config/cucudrive-firma/oauth-personal.env}

flutter build linux --release "${DART_DEFINES[@]}"
BUNDLE="$(pwd)/build/linux/x64/release/bundle"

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

TOPDIR=$(mktemp -d)
trap 'rm -rf "$TOPDIR"' EXIT
mkdir -p "$TOPDIR"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

ASSETS_DIR="$(pwd)/assets"
PKG_DIR="$(pwd)/packaging"
SPEC="$TOPDIR/SPECS/${PKG}.spec"

# Importante:
# - AutoReqProv: no evita dependencias falsas de librerías internas de Flutter (libapp.so / libflutter_linux_gtk.so)
#   o sonames específicos de Ubuntu al empaquetar desde Ubuntu.
# - __os_install_post %{nil} evita que brp-strip corrompa el snapshot ELF AOT de Dart (libapp.so).
cat > "$SPEC" <<SPEC
%define debug_package %{nil}
%define __os_install_post %{nil}
%define _build_id_links none

Name:           ${PKG}
Version:        ${VERSION}
Release:        1
Summary:        Cliente gratuito de sincronización y backups de Google Drive para Linux
License:        GPL-3.0-only
URL:            https://cucudrive.com
AutoReqProv:    no
Requires:       gtk3
Requires:       libstdc++
Recommends:     libappindicator-gtk3
Recommends:     gnome-shell-extension-appindicator
Recommends:     nautilus-python

%description
CucuDrive sincroniza ~/CucuDrive en tiempo real mediante inotify y Google Drive API v3,
monta la unidad virtual CucuDriveCloud en Nautilus y realiza copias de seguridad versionadas
con deduplicación y cifrado AES-256-GCM directamente en tu propia cuenta de Google Drive.

%install
rm -rf %{buildroot}
install -d %{buildroot}/opt/${PKG}
install -d %{buildroot}/usr/bin
install -d %{buildroot}/usr/share/applications
install -d %{buildroot}/usr/share/icons/hicolor/512x512/apps
install -d %{buildroot}/usr/share/icons/hicolor/24x24/apps
install -d %{buildroot}/usr/share/icons/hicolor/48x48/apps
install -d %{buildroot}/usr/share/icons/hicolor/scalable/emblems
install -d %{buildroot}/usr/share/nautilus-python/extensions
install -d %{buildroot}/usr/share/cucudrive/apt

cp -a "${BUNDLE}/." %{buildroot}/opt/${PKG}/
ln -s "/opt/${PKG}/cucu_drive" %{buildroot}/usr/bin/cucu-drive
install -m 644 "${ASSETS_DIR}/icon.png" %{buildroot}/usr/share/icons/hicolor/512x512/apps/cucu-drive.png
install -m 644 "${PKG_DIR}/apt/cucudrive-gpg.asc" %{buildroot}/usr/share/cucudrive/apt/RPM-GPG-KEY-cucudrive

for kind in ok syncing error paused; do
  install -m 644 "${ASSETS_DIR}/tray/cucu-tray-\${kind}-24.png" %{buildroot}/usr/share/icons/hicolor/24x24/apps/cucu-tray-\${kind}.png
  install -m 644 "${ASSETS_DIR}/tray/cucu-tray-\${kind}.png" %{buildroot}/usr/share/icons/hicolor/48x48/apps/cucu-tray-\${kind}.png
  install -m 644 "${ASSETS_DIR}/nautilus/emblem-cucudrive-\${kind}.svg" %{buildroot}/usr/share/icons/hicolor/scalable/emblems/emblem-cucudrive-\${kind}.svg
done
install -m 644 "${PKG_DIR}/cucudrive-nautilus.py" %{buildroot}/usr/share/nautilus-python/extensions/cucudrive-nautilus.py

cat > %{buildroot}/usr/share/applications/com.cucudrive.app.desktop <<'DESK'
[Desktop Entry]
Type=Application
Name=CucuDrive
Comment=Sincronización inteligente de Google Drive para Linux
Exec=/opt/cucu-drive/cucu_drive
Icon=cucu-drive
StartupNotify=true
Terminal=false
Categories=Network;FileTransfer;Utility;
StartupWMClass=com.cucudrive.app
DESK

%files
/opt/${PKG}
/usr/bin/cucu-drive
/usr/share/applications/com.cucudrive.app.desktop
/usr/share/icons/hicolor/512x512/apps/cucu-drive.png
/usr/share/icons/hicolor/24x24/apps/cucu-tray-*.png
/usr/share/icons/hicolor/48x48/apps/cucu-tray-*.png
/usr/share/icons/hicolor/scalable/emblems/emblem-cucudrive-*.svg
/usr/share/nautilus-python/extensions/cucudrive-nautilus.py
/usr/share/cucudrive/apt/RPM-GPG-KEY-cucudrive

%post -p /bin/bash
if [[ -f /usr/share/cucudrive/apt/RPM-GPG-KEY-cucudrive ]]; then
  install -d -m 0755 /etc/pki/rpm-gpg /etc/yum.repos.d
  install -m 0644 /usr/share/cucudrive/apt/RPM-GPG-KEY-cucudrive /etc/pki/rpm-gpg/RPM-GPG-KEY-cucudrive
  if [[ ! -f /etc/yum.repos.d/cucudrive.repo ]]; then
    cat > /etc/yum.repos.d/cucudrive.repo <<'REPOEOF'
[cucudrive]
name=CucuDrive Official Repository
baseurl=https://repo.cucudrive.com/rpm/
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-cucudrive
REPOEOF
    chmod 0644 /etc/yum.repos.d/cucudrive.repo
  fi
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -f -t /usr/share/icons/hicolor >/dev/null 2>&1 || true
fi
SPEC

rpmbuild -bb --define "_rpmformat 4" --target "$ARCH" --define "_topdir $TOPDIR" "$SPEC"

BUILT_RPM=$(find "$TOPDIR/RPMS" -name '*.rpm' | head -n 1)
[[ -f "$BUILT_RPM" ]] || { echo "ERROR: No se encontró el archivo .rpm generado." >&2; exit 1; }

mkdir -p "$OUT"
FINAL_NAME="${FILE_PREFIX}_${VERSION}-1.${ARCH}.rpm"
cp -f "$BUILT_RPM" "$OUT/$FINAL_NAME"
cp -f "$BUILT_RPM" "../$FINAL_NAME"
echo "✓ $OUT/$FINAL_NAME"
echo "✓ ../$FINAL_NAME"
