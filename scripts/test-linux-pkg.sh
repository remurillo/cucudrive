#!/usr/bin/env bash
# CucuDrive — Validación de instalación y compatibilidad multi-distro (.deb y .rpm)
# Verifica dependencias del gestor de paquetes, librerías compartidas (ldd),
# lanzador .desktop, iconos, bandeja y extensión de Nautilus en cada distribución Linux.
set -euo pipefail

PKG_PATH="${1:-}"
DISTRO_LABEL="${DISTRO_LABEL:-$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Linux}" || echo "Linux")}"

if [[ -z "${PKG_PATH}" || ! -f "${PKG_PATH}" ]]; then
  echo "Uso: $0 <ruta-al-paquete.deb|.rpm>" >&2
  exit 1
fi

FAILURES=0
SUMMARY_ROWS=()

log_step() {
  printf '\n=== %s ===\n' "$1"
}

record_check() {
  local name="$1"
  local status="$2"
  local detail="${3:-}"
  SUMMARY_ROWS+=("| ${DISTRO_LABEL} | ${name} | ${status} | ${detail} |")
  if [[ "${status}" != "PASS" ]]; then
    FAILURES=$((FAILURES + 1))
  fi
}

log_step "1. Instalando paquete $(basename "${PKG_PATH}") en ${DISTRO_LABEL}"
if [[ "${PKG_PATH}" == *.deb ]]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends python3 desktop-file-utils >/dev/null
  if apt-get install -y "${PKG_PATH}"; then
    record_check "Instalación APT (.deb)" "PASS" "$(basename "${PKG_PATH}")"
  else
    record_check "Instalación APT (.deb)" "FAIL" "Error resolviendo dependencias"
  fi
elif [[ "${PKG_PATH}" == *.rpm ]]; then
  dnf install -y -q --setopt=install_weak_deps=False python3 desktop-file-utils >/dev/null
  if dnf install -y "${PKG_PATH}"; then
    record_check "Instalación DNF (.rpm)" "PASS" "$(basename "${PKG_PATH}")"
  else
    record_check "Instalación DNF (.rpm)" "FAIL" "Error resolviendo dependencias"
  fi
else
  echo "Formato no soportado: ${PKG_PATH}" >&2
  exit 1
fi

log_step "2. Verificando binario, enlace y librerías compartidas (ldd)"
if [[ -x /opt/cucu-drive/cucu_drive && -L /usr/bin/cucu-drive ]]; then
  record_check "Binario y enlace" "PASS" "/usr/bin/cucu-drive -> /opt/cucu-drive/cucu_drive"
else
  record_check "Binario y enlace" "FAIL" "Falta /opt/cucu-drive/cucu_drive o /usr/bin/cucu-drive"
fi

MISSING_LIBS=""
while IFS= read -r target; do
  [[ -f "${target}" ]] || continue
  # libdartjni.so es un asset JNI opcional (solo JVM/Android), no usado en escritorio Linux
  [[ "$(basename "${target}")" == "libdartjni.so" ]] && continue
  LDD_OUT="$(LD_LIBRARY_PATH="/opt/cucu-drive/lib:${LD_LIBRARY_PATH:-}" ldd "${target}" 2>&1 || true)"
  if grep -q "not found" <<< "${LDD_OUT}"; then
    MISSING_LIBS+="${target}: $(grep "not found" <<< "${LDD_OUT}" | tr '\n' '; ') "
  fi
done < <(printf '%s\n' /opt/cucu-drive/cucu_drive; find /opt/cucu-drive/lib -maxdepth 1 -name '*.so*' 2>/dev/null)

if [[ -z "${MISSING_LIBS}" ]]; then
  GLIBC_VER="$(ldd --version 2>/dev/null | head -n 1 || echo glibc)"
  echo "ldd: todas las librerías resueltas (${GLIBC_VER})"
  record_check "Librerías compartidas (ldd)" "PASS" "${GLIBC_VER}"
else
  echo "Librerías faltantes:"
  echo "${MISSING_LIBS}"
  record_check "Librerías compartidas (ldd)" "FAIL" "$(echo "${MISSING_LIBS}" | cut -c1-160 | tr '|' '/')"
fi

log_step "3. Verificando .desktop, iconos y extensión de Nautilus"
DESK_FILE="/usr/share/applications/com.cucudrive.app.desktop"
if [[ -f "${DESK_FILE}" ]] && desktop-file-validate "${DESK_FILE}"; then
  record_check "Archivo .desktop" "PASS" "desktop-file-validate OK"
else
  record_check "Archivo .desktop" "FAIL" "inválido o ausente"
fi

ICON_OK=1
for f in \
  /usr/share/icons/hicolor/512x512/apps/cucu-drive.png \
  /usr/share/icons/hicolor/24x24/apps/cucu-tray-ok.png \
  /usr/share/icons/hicolor/48x48/apps/cucu-tray-ok.png \
  /usr/share/icons/hicolor/scalable/emblems/emblem-cucudrive-ok.svg; do
  if [[ ! -f "${f}" ]]; then
    echo "Falta icono: ${f}"
    ICON_OK=0
  fi
done
if (( ICON_OK == 1 )); then
  record_check "Iconos y emblemas" "PASS" "app + tray + emblems OK"
else
  record_check "Iconos y emblemas" "FAIL" "faltan iconos en /usr/share/icons"
fi

NAUTILUS_EXT="/usr/share/nautilus-python/extensions/cucudrive-nautilus.py"
if [[ -f "${NAUTILUS_EXT}" ]] && python3 -m py_compile "${NAUTILUS_EXT}"; then
  record_check "Extensión Nautilus (Python)" "PASS" "py_compile OK"
else
  record_check "Extensión Nautilus (Python)" "FAIL" "error de sintaxis o ausente"
fi

log_step "Resumen de compatibilidad (${DISTRO_LABEL})"
{
  echo "| Distro | Comprobación | Estado | Detalle |"
  echo "|--------|--------------|--------|---------|"
  for row in "${SUMMARY_ROWS[@]}"; do
    echo "${row}"
  done
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"

if (( FAILURES > 0 )); then
  echo "Se detectaron ${FAILURES} fallos en ${DISTRO_LABEL}." >&2
  exit 1
fi
echo "Todas las comprobaciones pasaron en ${DISTRO_LABEL}."
