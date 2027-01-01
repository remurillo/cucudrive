# SPDX-License-Identifier: GPL-2.0-or-later
#
# CucuDrive Nautilus Extension — insignias de estado de sincronización (check verde / sincronizando / error)
# sobre ~/CucuDrive y sus archivos y subcarpetas.
#
# Extensión independiente para GNOME Files (Nautilus 4.1, 4.0 y 3.0) compatible con Ubuntu, Debian y Fedora.
# Se comunica exclusivamente leyendo el archivo de estado ligero:
#   $XDG_DATA_HOME/cucudrive/nautilus_badges.json (por defecto ~/.local/share/cucudrive/nautilus_badges.json)
#
# Copyright (C) 2026 CucuSoftware (cucusoftware.com / cucudrive.com)
# Este script se distribuye bajo la licencia GNU General Public License v2 o posterior.

import fnmatch
import json
import os
import shutil
import subprocess
import urllib.parse
import weakref

import gi

for _ver in ("4.1", "4.0", "3.0"):
    try:
        gi.require_version("Nautilus", _ver)
        break
    except ValueError:
        continue

from gi.repository import Gio, GObject, Nautilus  # noqa: E402

_IGNORED_SUFFIXES = (".cucutmp", ".tmp", ".swp", ".swx", ".part", ".crdownload", ".kdbx.lock", "~")
_IGNORED_NAMES = {".DS_Store", "Thumbs.db", "desktop.ini"}


def _state_file_path():
    xdg = os.environ.get("XDG_DATA_HOME", "").strip()
    base = xdg if xdg else os.path.join(os.path.expanduser("~"), ".local", "share")
    return os.path.join(base, "cucudrive", "nautilus_badges.json")


class CucuDriveBadgeProvider(GObject.GObject, Nautilus.InfoProvider, Nautilus.MenuProvider):
    """Añade emblemas de estado de CucuDrive y menú contextual de Historial de versiones en Nautilus."""

    def __init__(self):
        super().__init__()
        self._state_path = _state_file_path()
        self._cached_sig = None
        self._cached_state = None
        self._tracked_files = weakref.WeakSet()
        self._monitor = None
        self._start_state_monitor()

    def _start_state_monitor(self):
        try:
            gfile = Gio.File.new_for_path(self._state_path)
            monitor = gfile.monitor_file(Gio.FileMonitorFlags.NONE, None)
            monitor.connect("changed", self._on_state_file_changed)
            self._monitor = monitor
        except Exception:
            self._monitor = None

    def _on_state_file_changed(self, _monitor, _file, _other, event_type):
        if event_type in (
            Gio.FileMonitorEvent.CHANGES_DONE_HINT,
            Gio.FileMonitorEvent.CREATED,
            Gio.FileMonitorEvent.MOVED_IN,
            Gio.FileMonitorEvent.ATTRIBUTE_CHANGED,
            Gio.FileMonitorEvent.DELETED,
        ):
            self._cached_sig = None
            for fi in list(self._tracked_files):
                try:
                    fi.invalidate_extension_info()
                except Exception:
                    pass

    def _load_state(self):
        try:
            st = os.stat(self._state_path)
            sig = (st.st_mtime_ns, st.st_size)
            if sig == self._cached_sig:
                return self._cached_state
            with open(self._state_path, "r", encoding="utf-8") as fh:
                raw = json.load(fh)
            sync_path = os.path.realpath(raw.get("syncPath", "")).rstrip(os.sep)
            state = {
                "mode": raw.get("mode", "all"),
                "useCustomFolderIcon": bool(raw.get("useCustomFolderIcon", False)),
                "syncPath": sync_path,
                "syncPrefix": (sync_path + os.sep) if sync_path else "",
                "globalState": raw.get("globalState", "ok"),
                "omitted": tuple(raw.get("omittedFolders") or ()),
                "excludes": tuple(raw.get("excludePatterns") or ()),
                "inFlight": set(raw.get("inFlight") or ()),
                "errors": set(raw.get("errors") or ()),
            }
            self._cached_sig = sig
            self._cached_state = state
            return state
        except Exception:
            self._cached_sig = None
            self._cached_state = None
            return None

    @staticmethod
    def _is_ignored(name):
        if not name or name.startswith(".") or name.startswith("~"):
            return True
        if name in _IGNORED_NAMES:
            return True
        lower = name.lower()
        for suf in _IGNORED_SUFFIXES:
            if lower.endswith(suf):
                return True
        return False

    @staticmethod
    def _is_omitted(rel_lower, omitted_tuple):
        for om in omitted_tuple:
            if rel_lower == om or rel_lower.startswith(om + "/"):
                return True
        return False

    @staticmethod
    def _is_excluded(rel_lower, parts_lower, exclude_tuple):
        if not exclude_tuple:
            return False
        base_name = parts_lower[-1]
        for pat in exclude_tuple:
            if not pat:
                continue
            has_wildcard = ("*" in pat) or ("?" in pat)
            has_slash = "/" in pat
            if not has_wildcard and not has_slash:
                if base_name == pat or pat in parts_lower:
                    return True
            elif not has_wildcard and has_slash:
                if rel_lower == pat or rel_lower.startswith(pat + "/"):
                    return True
            elif has_slash:
                if fnmatch.fnmatchcase(rel_lower, pat):
                    return True
                acc = ""
                for seg in parts_lower[:-1]:
                    acc = seg if not acc else (acc + "/" + seg)
                    if fnmatch.fnmatchcase(acc, pat):
                        return True
            else:
                if fnmatch.fnmatchcase(base_name, pat):
                    return True
                for seg in parts_lower:
                    if fnmatch.fnmatchcase(seg, pat):
                        return True
        return False

    @staticmethod
    def _emblem_for_global(global_state):
        if global_state == "error":
            return "emblem-cucudrive-error"
        if global_state == "syncing":
            return "emblem-cucudrive-syncing"
        if global_state == "paused":
            return "emblem-cucudrive-paused"
        return "emblem-cucudrive-ok"

    def update_file_info(self, file_info):
        try:
            if file_info.get_uri_scheme() != "file":
                return Nautilus.OperationResult.COMPLETE

            state = self._load_state()
            if not state:
                return Nautilus.OperationResult.COMPLETE

            sync_path = state["syncPath"]
            prefix = state["syncPrefix"]
            if not sync_path or not prefix:
                return Nautilus.OperationResult.COMPLETE

            uri = file_info.get_uri()
            parsed = urllib.parse.urlparse(uri)
            local_path = urllib.parse.unquote(parsed.path).rstrip(os.sep)

            is_root = local_path == sync_path
            is_inside = local_path.startswith(prefix)
            if not is_root and not is_inside:
                return Nautilus.OperationResult.COMPLETE

            # Registrar el archivo/carpeta para refresco en vivo al cambiar ajustes o estado
            self._tracked_files.add(file_info)

            mode = state["mode"]
            if mode == "disabled":
                return Nautilus.OperationResult.COMPLETE

            if is_root:
                # Si el usuario conserva el color/icono nativo de su tema, mostramos el emblema sobre la carpeta raíz.
                # Si activó el icono azul propio (gio), no duplicamos el check.
                if not state["useCustomFolderIcon"]:
                    file_info.add_emblem(self._emblem_for_global(state["globalState"]))
                return Nautilus.OperationResult.COMPLETE

            if mode != "all":
                return Nautilus.OperationResult.COMPLETE

            rel = local_path[len(prefix):].replace(os.sep, "/").strip("/")
            if not rel:
                return Nautilus.OperationResult.COMPLETE

            parts = rel.split("/")
            if any(self._is_ignored(part) for part in parts):
                return Nautilus.OperationResult.COMPLETE

            rel_lower = rel.lower()
            parts_lower = [part.lower() for part in parts]
            if self._is_omitted(rel_lower, state["omitted"]):
                return Nautilus.OperationResult.COMPLETE
            if self._is_excluded(rel_lower, parts_lower, state["excludes"]):
                return Nautilus.OperationResult.COMPLETE

            if rel in state["errors"]:
                file_info.add_emblem("emblem-cucudrive-error")
            elif rel in state["inFlight"]:
                file_info.add_emblem("emblem-cucudrive-syncing")
            elif state["globalState"] == "paused":
                file_info.add_emblem("emblem-cucudrive-paused")
            else:
                file_info.add_emblem("emblem-cucudrive-ok")
        except Exception:
            pass
        return Nautilus.OperationResult.COMPLETE

    def _resolve_synced_target(self, file_info):
        """Resuelve un elemento dentro de ~/CucuDrive.
        Devuelve `(is_root, is_dir, rel_path)` si está sincronizado, o `None` en caso contrario.
        """
        if file_info is None or file_info.get_uri_scheme() != "file":
            return None
        state = self._load_state()
        if not state:
            return None
        sync_path = state["syncPath"]
        prefix = state["syncPrefix"]
        if not sync_path or not prefix:
            return None
        parsed = urllib.parse.urlparse(file_info.get_uri())
        local_path = urllib.parse.unquote(parsed.path).rstrip(os.sep)
        if local_path == sync_path:
            return (True, True, "")
        if not local_path.startswith(prefix):
            return None
        rel = local_path[len(prefix):].replace(os.sep, "/").strip("/")
        if not rel:
            return None
        parts = rel.split("/")
        if any(self._is_ignored(part) for part in parts):
            return None
        rel_lower = rel.lower()
        parts_lower = [part.lower() for part in parts]
        if self._is_omitted(rel_lower, state["omitted"]):
            return None
        if self._is_excluded(rel_lower, parts_lower, state["excludes"]):
            return None
        return (False, bool(file_info.is_directory()), rel)

    def _launch_cucudrive(self, cli_args):
        try:
            exe = shutil.which("cucu-drive")
            if not exe and os.path.isfile("/opt/cucu-drive/cucu_drive"):
                exe = "/opt/cucu-drive/cucu_drive"
            if not exe:
                return
            subprocess.Popen(
                [exe, *cli_args],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except Exception:
            pass

    def _on_action_activate(self, _menu_item, cli_args):
        self._launch_cucudrive(cli_args)

    def _build_submenu_for_target(self, is_root, is_dir, rel, suffix):
        submenu = Nautilus.Menu()

        open_web = Nautilus.MenuItem(
            name=f"CucuDrive::OpenWeb_{suffix}",
            label="Abrir en Google Drive Web",
            tip="Abre este elemento directamente en Google Drive en tu navegador",
        )
        open_web.connect("activate", self._on_action_activate, [f"--open-web={rel}"])
        submenu.append_item(open_web)

        if not is_root:
            copy_link = Nautilus.MenuItem(
                name=f"CucuDrive::CopyLink_{suffix}",
                label="Copiar enlace compartido",
                tip="Habilita el enlace compartido de Google Drive y lo copia al portapapeles",
            )
            copy_link.connect("activate", self._on_action_activate, ["--copy-link", rel])
            submenu.append_item(copy_link)

        if not is_dir:
            versions = Nautilus.MenuItem(
                name=f"CucuDrive::Versions_{suffix}",
                label="Historial de versiones…",
                tip="Ver, descargar o restaurar versiones anteriores en Google Drive",
            )
            versions.connect("activate", self._on_action_activate, ["--versions", rel])
            submenu.append_item(versions)
        elif not is_root:
            exclude = Nautilus.MenuItem(
                name=f"CucuDrive::ExcludeFolder_{suffix}",
                label="Excluir carpeta de la sincronización",
                tip="Deja de sincronizar esta carpeta sin borrar sus archivos",
            )
            exclude.connect("activate", self._on_action_activate, ["--exclude-folder", rel])
            submenu.append_item(exclude)

        sync_now = Nautilus.MenuItem(
            name=f"CucuDrive::SyncNow_{suffix}",
            label="Sincronizar ahora",
            tip="Fuerza una sincronización inmediata de CucuDrive",
        )
        sync_now.connect("activate", self._on_action_activate, ["--sync-now"])
        submenu.append_item(sync_now)

        top = Nautilus.MenuItem(
            name=f"CucuDrive::Submenu_{suffix}",
            label="CucuDrive",
            tip="Acciones rápidas de Google Drive con CucuDrive",
            icon="cucu-drive",
        )
        top.set_submenu(submenu)
        return [top]

    def get_file_items(self, *args):
        """Compatible con Nautilus 4.0/4.1 `(self, files)` y Nautilus 3.0 `(self, window, files)`."""
        try:
            files = args[-1] if args else []
            if not files or len(files) != 1:
                return []
            resolved = self._resolve_synced_target(files[0])
            if not resolved:
                return []
            is_root, is_dir, rel = resolved
            return self._build_submenu_for_target(is_root, is_dir, rel, "File")
        except Exception:
            return []

    def get_background_items(self, *args):
        """Menú contextual al hacer clic derecho sobre el fondo de una carpeta sincronizada."""
        try:
            current_folder = args[-1] if args else None
            resolved = self._resolve_synced_target(current_folder)
            if not resolved:
                return []
            is_root, is_dir, rel = resolved
            return self._build_submenu_for_target(is_root, is_dir, rel, "Bg")
        except Exception:
            return []
