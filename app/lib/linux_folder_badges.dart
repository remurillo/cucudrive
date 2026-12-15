import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import 'models.dart';

/// Integración nativa con el explorador de archivos Linux (Nautilus / GNOME Files / Nemo / Caja):
///
/// 1. Modo nativo (por defecto, `useCustomFolderIcon = false`): conserva el color y tema de carpeta
///    del usuario y muestra el check verde mediante la extensión `cucudrive-nautilus.py` sobre la carpeta
///    raíz (`rootOnly` / `all`) y sobre cada archivo y subcarpeta (`all`).
/// 2. Icono azul propio de CucuDrive (`useCustomFolderIcon = true`, o fallback automático si no existe
///    `python3-nautilus` / `nautilus-python`): aplica el SVG de carpeta con check verde arriba a la
///    derecha mediante `gio set ... metadata::custom-icon` (incluido de serie en Ubuntu, Debian y Fedora).
class LinuxFolderBadges {
  LinuxFolderBadges({
    required this.supportDir,
    this.enableSystemGio = true,
  });

  final Directory supportDir;
  final bool enableSystemGio;

  String? _lastAppliedFolderPath;
  FolderBadgeMode? _lastAppliedMode;
  String? _lastAppliedStateKind;
  bool? _lastAppliedCustomIcon;
  String? _lastWrittenJson;
  Future<void>? _deployFuture;
  bool _disposed = false;

  static const _states = ['ok', 'syncing', 'paused', 'error'];

  void dispose() {
    _disposed = true;
  }

  /// Comprueba si `python3-nautilus` / `nautilus-python` está presente en el sistema.
  static bool isNautilusPythonInstalled() {
    if (!Platform.isLinux) return false;
    const candidates = [
      '/usr/lib/x86_64-linux-gnu/nautilus/extensions-4/libnautilus-python.so',
      '/usr/lib/aarch64-linux-gnu/nautilus/extensions-4/libnautilus-python.so',
      '/usr/lib64/nautilus/extensions-4/libnautilus-python.so',
      '/usr/lib/nautilus/extensions-4/libnautilus-python.so',
      '/usr/lib/x86_64-linux-gnu/nautilus/extensions-3.0/libnautilus-python.so',
      '/usr/lib64/nautilus/extensions-3.0/libnautilus-python.so',
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) return true;
    }
    return false;
  }

  /// Comprueba si la extensión de CucuDrive para Nautilus está instalada en el sistema o usuario.
  static bool isExtensionInstalled() {
    if (!Platform.isLinux) return false;
    final home = Platform.environment['HOME'] ?? '';
    final candidates = [
      '/usr/share/nautilus-python/extensions/cucudrive-nautilus.py',
      if (home.isNotEmpty) '$home/.local/share/nautilus-python/extensions/cucudrive-nautilus.py',
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) return true;
    }
    return false;
  }

  /// Indica si Nautilus puede mostrar emblemas nativos conservando el color de carpeta del usuario.
  static bool get hasNativeEmblemExtension =>
      isNautilusPythonInstalled() && isExtensionInstalled();

  /// Reinicia el servicio en segundo plano de Nautilus (`nautilus -q`) para recargar la extensión.
  static Future<bool> restartNautilus() async {
    if (!Platform.isLinux) return false;
    try {
      final res = await Process.run('nautilus', ['-q']);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Directory get _iconsDir => Directory(p.join(supportDir.path, 'icons'));
  File get stateFile => File(p.join(supportDir.path, 'nautilus_badges.json'));

  /// Despliega los SVG de carpeta en `<supportDir>/icons/` y los emblemas en
  /// `~/.local/share/icons/hicolor/scalable/emblems/`. Reutiliza el mismo Future si ya está en curso
  /// para evitar carreras en el arranque.
  Future<void> deployAssets() {
    if (!Platform.isLinux || !enableSystemGio || _disposed) {
      return Future<void>.value();
    }
    return _deployFuture ??= _deployAssetsInternal();
  }

  Future<void> _deployAssetsInternal() async {
    try {
      await _iconsDir.create(recursive: true);
      for (final kind in _states) {
        if (_disposed) return;
        final fileName = 'cucu-folder-$kind.svg';
        final target = File(p.join(_iconsDir.path, fileName));
        if (!await target.exists()) {
          try {
            final bytes = await rootBundle.load('assets/nautilus/$fileName');
            await target.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
          } catch (_) {}
        }
      }

      final home = Platform.environment['HOME'] ?? '';
      if (home.isNotEmpty && !_disposed) {
        final emblemsDir = Directory(
          p.join(home, '.local', 'share', 'icons', 'hicolor', 'scalable', 'emblems'),
        );
        await emblemsDir.create(recursive: true);
        var wroteAny = false;
        for (final kind in _states) {
          if (_disposed) return;
          final fileName = 'emblem-cucudrive-$kind.svg';
          final target = File(p.join(emblemsDir.path, fileName));
          if (!await target.exists()) {
            try {
              final bytes = await rootBundle.load('assets/nautilus/$fileName');
              await target.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
              wroteAny = true;
            } catch (_) {}
          }
        }
        if (wroteAny && !_disposed) {
          try {
            await Process.run('gtk-update-icon-cache', [
              '-f',
              '-t',
              p.join(home, '.local', 'share', 'icons', 'hicolor'),
            ]);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// Actualiza el icono de la carpeta raíz (`gio set`) y el archivo ligero de estado para Nautilus.
  Future<void> update({
    required String syncFolderPath,
    required FolderBadgeMode mode,
    required bool useCustomFolderIcon,
    required String globalState,
    required List<String> omittedFolders,
    List<String> excludePatterns = const [],
    required Iterable<String> inFlightPaths,
    required Iterable<String> errorPaths,
  }) async {
    if (!Platform.isLinux || _disposed) return;
    final cleanState = _states.contains(globalState) ? globalState : 'ok';
    final cleanFolder = p.normalize(syncFolderPath);

    // Si no está instalada la extensión de Nautilus en el sistema, usar automáticamente
    // el icono `gio` en la carpeta principal para que siempre funcione sin instalar nada extra.
    final effectiveCustomIcon = mode != FolderBadgeMode.disabled &&
        (useCustomFolderIcon || !hasNativeEmblemExtension);

    // 1. Escribir el estado ligero para la extensión de Nautilus (cucudrive-nautilus.py)
    final inFlightWithParents = _expandWithAncestors(inFlightPaths);
    final errorsWithParents = _expandWithAncestors(errorPaths);
    final payload = <String, dynamic>{
      'version': 1,
      'mode': mode.name,
      'useCustomFolderIcon': effectiveCustomIcon,
      'syncPath': cleanFolder,
      'globalState': cleanState,
      'omittedFolders': omittedFolders.map((e) => e.toLowerCase()).toList()..sort(),
      'excludePatterns': excludePatterns.map((e) => e.toLowerCase()).toList()..sort(),
      'inFlight': inFlightWithParents.toList()..sort(),
      'errors': errorsWithParents.toList()..sort(),
    };
    final encoded = jsonEncode(payload);
    if (encoded != _lastWrittenJson && !_disposed) {
      _lastWrittenJson = encoded;
      try {
        supportDir.createSync(recursive: true);
        final tmp = File('${stateFile.path}.tmp');
        tmp.writeAsStringSync(encoded, flush: true);
        tmp.renameSync(stateFile.path);
      } catch (_) {}
    }

    // 2. Aplicar o retirar el icono personalizado de la carpeta raíz mediante `gio set`
    if (!enableSystemGio || _disposed) return;

    // Si cambió la ruta de la carpeta sincronizada, limpiar el icono de la ruta anterior
    if (_lastAppliedFolderPath != null &&
        _lastAppliedFolderPath != cleanFolder &&
        Directory(_lastAppliedFolderPath!).existsSync()) {
      await _runGioUnset(_lastAppliedFolderPath!);
    }

    if (_lastAppliedFolderPath == cleanFolder &&
        _lastAppliedMode == mode &&
        _lastAppliedStateKind == cleanState &&
        _lastAppliedCustomIcon == effectiveCustomIcon) {
      return;
    }

    if (!Directory(cleanFolder).existsSync()) return;

    if (!effectiveCustomIcon) {
      await _runGioUnset(cleanFolder);
      _lastAppliedFolderPath = cleanFolder;
      _lastAppliedMode = mode;
      _lastAppliedStateKind = cleanState;
      _lastAppliedCustomIcon = false;
      return;
    }

    // Esperar a que los SVG existan en disco antes de aplicar y cachear el estado
    await deployAssets();
    if (_disposed) return;
    final iconFile = File(p.join(_iconsDir.path, 'cucu-folder-$cleanState.svg'));
    if (!iconFile.existsSync()) return;

    try {
      final res = await Process.run('gio', [
        'set',
        '-t',
        'string',
        cleanFolder,
        'metadata::custom-icon',
        Uri.file(iconFile.path).toString(),
      ]);
      if (res.exitCode == 0) {
        _lastAppliedFolderPath = cleanFolder;
        _lastAppliedMode = mode;
        _lastAppliedStateKind = cleanState;
        _lastAppliedCustomIcon = true;
      }
    } catch (_) {}
  }

  Future<void> _runGioUnset(String folderPath) async {
    try {
      await Process.run('gio', [
        'set',
        '-t',
        'unset',
        folderPath,
        'metadata::custom-icon',
      ]);
    } catch (_) {}
  }

  Set<String> _expandWithAncestors(Iterable<String> relPaths) {
    final out = <String>{};
    for (final raw in relPaths) {
      final clean = raw.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
      if (clean.isEmpty) continue;
      out.add(clean);
      var idx = clean.lastIndexOf('/');
      while (idx > 0) {
        out.add(clean.substring(0, idx));
        idx = clean.lastIndexOf('/', idx - 1);
      }
    }
    return out;
  }
}
