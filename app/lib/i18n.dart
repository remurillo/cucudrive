import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// Metadatos de un idioma disponible (integrado en `assets/idiomas/*.conf` o
/// añadido por el usuario en `<supportDir>/idiomas/*.conf`).
class CucuLanguageInfo {
  const CucuLanguageInfo({
    required this.code,
    required this.name,
    required this.nativeName,
    this.isExternal = false,
    this.filePath,
  });

  final String code;
  final String name;
  final String nativeName;
  final bool isExternal;
  final String? filePath;
}

/// Motor ligero de internacionalización basado en ficheros `.conf` simples (`clave = valor`)
/// dentro de la carpeta `idiomas/`.
///
/// - Español (`es.conf`) es el idioma maestro y por defecto.
/// - Inglés (`en.conf`) viene integrado de serie.
/// - Cualquier usuario puede añadir nuevos idiomas (p. ej. `fr.conf`, `de.conf`, `ca.conf`)
///   copiando `es.conf` dentro de `<supportDir>/idiomas/` sin recompilar la aplicación.
/// - Si falta alguna clave en un idioma secundario, cae automáticamente a `es.conf`.
class CucuI18n extends ChangeNotifier {
  CucuI18n._();

  static final CucuI18n instance = CucuI18n._();

  static const String defaultCode = 'es';
  static const String autoCode = 'auto';
  static const List<String> _builtInCodes = ['es', 'en'];

  final Map<String, Map<String, String>> _dictionaries = {};
  final Map<String, CucuLanguageInfo> _languages = {};

  Directory? _userIdiomasDir;
  String _selectedCode = defaultCode; // 'es', 'en', 'auto', o cualquier código externo
  String _resolvedCode = defaultCode;
  bool _initialized = false;

  bool get initialized => _initialized;
  String get selectedCode => _selectedCode;
  String get resolvedCode => _resolvedCode;
  Directory? get userIdiomasDir => _userIdiomasDir;

  List<CucuLanguageInfo> get availableLanguages {
    final list = _languages.values.toList();
    list.sort((a, b) {
      if (a.code == defaultCode) return -1;
      if (b.code == defaultCode) return 1;
      if (a.code == 'en') return -1;
      if (b.code == 'en') return 1;
      return a.nativeName.toLowerCase().compareTo(b.nativeName.toLowerCase());
    });
    return list;
  }

  /// Parsea el contenido de un archivo `.conf` con formato `clave = valor`.
  /// Admite comentarios `# ...`, líneas en blanco y secuencias `\n` y `\t`.
  static Map<String, String> parseConf(String raw) {
    final map = <String, String>{};
    for (final rawLine in raw.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) continue;
      final eq = line.indexOf('=');
      if (eq <= 0) continue;
      final key = line.substring(0, eq).trim();
      if (key.isEmpty) continue;
      var value = line.substring(eq + 1).trim();
      if (value.length >= 2 &&
          ((value.startsWith('"') && value.endsWith('"')) ||
              (value.startsWith("'") && value.endsWith("'")))) {
        value = value.substring(1, value.length - 1);
      }
      value = value.replaceAll(r'\n', '\n').replaceAll(r'\t', '\t');
      map[key] = value;
    }
    return map;
  }

  /// Carga los diccionarios integrados (`assets/idiomas/*.conf`) y los externos en
  /// `<supportDir>/idiomas/*.conf`, aplicando [savedCode] (por defecto `'es'`).
  Future<void> init({
    Directory? supportDir,
    String? savedCode,
  }) async {
    if (supportDir != null) {
      _userIdiomasDir = Directory(p.join(supportDir.path, 'idiomas'));
    }

    _dictionaries.clear();
    _languages.clear();

    // 1. Cargar idiomas integrados (es.conf, en.conf)
    for (final code in _builtInCodes) {
      final content = await _loadBuiltInConf(code);
      if (content != null) {
        _registerConf(code, content, isExternal: false);
      }
    }

    // 2. Cargar idiomas externos de la carpeta del usuario `<supportDir>/idiomas/*.conf`
    await reloadExternalLanguages(notify: false);

    _initialized = true;
    final desired = (savedCode != null && savedCode.trim().isNotEmpty)
        ? savedCode.trim().toLowerCase()
        : defaultCode;
    _applyCode(desired);
    notifyListeners();
  }

  /// Reescanea la carpeta `<supportDir>/idiomas/` en busca de nuevos ficheros `*.conf`.
  Future<void> reloadExternalLanguages({bool notify = true}) async {
    final dir = _userIdiomasDir;
    if (dir == null) return;
    try {
      if (!await dir.exists()) return;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.toLowerCase().endsWith('.conf')) continue;
        final stem = name.substring(0, name.length - 5).trim().toLowerCase();
        if (stem.isEmpty || stem.startsWith('plantilla')) continue;
        try {
          final content = await entity.readAsString();
          _registerConf(
            stem,
            content,
            isExternal: true,
            filePath: entity.path,
          );
        } catch (_) {}
      }
    } catch (_) {}
    _applyCode(_selectedCode);
    if (notify) notifyListeners();
  }

  /// Exporta `es.conf` a `<supportDir>/idiomas/plantilla_es.conf` para que cualquier
  /// usuario pueda copiarlo (por ejemplo como `fr.conf`) y traducirlo fácilmente.
  Future<File> exportTemplateFile() async {
    final dir = _userIdiomasDir;
    if (dir == null) {
      throw StateError('No se ha configurado el directorio de idiomas del usuario.');
    }
    await dir.create(recursive: true);
    final raw = await _loadBuiltInConf(defaultCode) ?? '';
    final out = File(p.join(dir.path, 'plantilla_es.conf'));
    await out.writeAsString(raw, flush: true);
    return out;
  }

  void setLanguage(String code) {
    final clean = code.trim().toLowerCase();
    _applyCode(clean.isEmpty ? defaultCode : clean);
    notifyListeners();
  }

  void _applyCode(String desired) {
    _selectedCode = desired;
    if (desired == autoCode) {
      final sys = _detectSystemLanguageCode();
      _resolvedCode = _dictionaries.containsKey(sys) ? sys : defaultCode;
    } else if (_dictionaries.containsKey(desired)) {
      _resolvedCode = desired;
    } else {
      _resolvedCode = defaultCode;
    }
  }

  String _detectSystemLanguageCode() {
    try {
      final raw = Platform.localeName.trim().toLowerCase();
      if (raw.isNotEmpty) {
        final primary = raw.split(RegExp(r'[-_.]')).first;
        if (primary.isNotEmpty) return primary;
      }
    } catch (_) {}
    return defaultCode;
  }

  void _registerConf(
    String fallbackCode,
    String rawContent, {
    required bool isExternal,
    String? filePath,
  }) {
    final map = parseConf(rawContent);
    if (map.isEmpty) return;
    final code = (map['meta.code']?.trim().toLowerCase().isNotEmpty == true)
        ? map['meta.code']!.trim().toLowerCase()
        : fallbackCode;
    final name = map['meta.name']?.trim().isNotEmpty == true
        ? map['meta.name']!.trim()
        : code.toUpperCase();
    final nativeName = map['meta.native_name']?.trim().isNotEmpty == true
        ? map['meta.native_name']!.trim()
        : name;

    // Si un archivo externo sobrescribe un idioma integrado, fusionar sobre el integrado
    // para conservar cualquier clave no sobrescrita.
    if (isExternal && _dictionaries.containsKey(code)) {
      _dictionaries[code] = {..._dictionaries[code]!, ...map};
    } else {
      _dictionaries[code] = map;
    }
    _languages[code] = CucuLanguageInfo(
      code: code,
      name: name,
      nativeName: nativeName,
      isExternal: isExternal,
      filePath: filePath,
    );
  }

  Future<String?> _loadBuiltInConf(String code) async {
    final assetPath = 'assets/idiomas/$code.conf';
    try {
      return await rootBundle.loadString(assetPath);
    } catch (_) {
      // Respaldo para tests unitarios sin WidgetsFlutterBinding
      for (final candidate in [
        assetPath,
        p.join('app', assetPath),
      ]) {
        final f = File(candidate);
        if (f.existsSync()) {
          try {
            return f.readAsStringSync();
          } catch (_) {}
        }
      }
      return null;
    }
  }

  /// Traduce [key] en el idioma activo, cayendo automáticamente a `es.conf` y luego a [fallback].
  String translate(
    String key, {
    Map<String, Object?>? params,
    String? fallback,
  }) {
    final activeMap = _dictionaries[_resolvedCode];
    final esMap = _dictionaries[defaultCode];
    var text = activeMap?[key] ?? esMap?[key] ?? fallback ?? key;
    if (params != null && params.isNotEmpty) {
      params.forEach((k, v) {
        text = text.replaceAll('{$k}', '${v ?? ''}');
      });
    }
    return text;
  }

  /// Indica si actualmente se está mostrando español (útil para atajos de pluralización o formato).
  bool get isSpanish => _resolvedCode == 'es';
}

/// Atajo global conciso para traducir cualquier cadena mediante `idiomas/<codigo>.conf`.
String tr(
  String key, [
  Map<String, Object?>? params,
  String? fallback,
]) =>
    CucuI18n.instance.translate(key, params: params, fallback: fallback);
