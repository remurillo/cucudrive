import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// Caché local en disco de miniaturas de Google Drive (máx. 100 MB con limpieza LRU)
/// para que las carpetas de fotos y vídeos carguen casi al instante al volver a abrirlas.
class TvThumbnailCache {
  TvThumbnailCache({
    required this.cacheDir,
    this.maxBytes = 100 * 1024 * 1024,
    this.targetBytesAfterPrune = 80 * 1024 * 1024,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final Directory cacheDir;
  final int maxBytes;
  final int targetBytesAfterPrune;
  final http.Client _http;

  final Map<String, Future<File?>> _inFlight = {};
  int _writesSincePrune = 0;
  bool _pruning = false;

  String _cacheKey(String fileId, String url) {
    final raw = fileId.isNotEmpty ? 'id:$fileId:$url' : url;
    return sha256.convert(utf8.encode(raw)).toString();
  }

  File fileFor(String fileId, String url) {
    return File(p.join(cacheDir.path, '${_cacheKey(fileId, url)}.img'));
  }

  /// Comprueba de forma síncrona si ya existe una miniatura válida en disco.
  File? peekSync(String fileId, String url) {
    try {
      final f = fileFor(fileId, url);
      if (f.existsSync() && f.lengthSync() > 0) {
        return f;
      }
    } catch (_) {}
    return null;
  }

  /// Devuelve el archivo en caché o lo descarga guardándolo de forma atómica.
  Future<File?> getOrFetch({
    required String fileId,
    required String url,
    required Map<String, String> headers,
  }) {
    final existing = peekSync(fileId, url);
    if (existing != null) {
      // Actualizar mtime en segundo plano para política LRU sin bloquear la UI
      unawaited(existing.setLastModified(DateTime.now()).catchError((_) => existing));
      return Future.value(existing);
    }

    final key = _cacheKey(fileId, url);
    return _inFlight.putIfAbsent(key, () async {
      try {
        await cacheDir.create(recursive: true);
        final resp = await _http
            .get(Uri.parse(url), headers: headers)
            .timeout(const Duration(seconds: 15));
        if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) return null;
        final dest = fileFor(fileId, url);
        final tmp = File('${dest.path}.tmp');
        await tmp.writeAsBytes(resp.bodyBytes, flush: true);
        final saved = await tmp.rename(dest.path);
        _writesSincePrune++;
        if (_writesSincePrune >= 20) {
          _writesSincePrune = 0;
          unawaited(pruneIfNeeded());
        }
        return saved;
      } catch (_) {
        return null;
      } finally {
        _inFlight.remove(key);
      }
    });
  }

  /// Calcula el tamaño total actual ocupado por la caché de miniaturas en bytes.
  Future<int> totalSizeBytes() async {
    try {
      if (!await cacheDir.exists()) return 0;
      var total = 0;
      await for (final entity in cacheDir.list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.img')) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Elimina las miniaturas más antiguas (LRU) si la caché supera [maxBytes].
  Future<void> pruneIfNeeded() async {
    if (_pruning) return;
    _pruning = true;
    try {
      if (!await cacheDir.exists()) return;
      final entries = <({File file, int size, DateTime modified})>[];
      var total = 0;
      await for (final entity in cacheDir.list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.img')) {
          try {
            final stat = await entity.stat();
            entries.add((file: entity, size: stat.size, modified: stat.modified));
            total += stat.size;
          } catch (_) {}
        }
      }
      if (total <= maxBytes) return;

      // Más antiguas primero
      entries.sort((a, b) => a.modified.compareTo(b.modified));
      for (final entry in entries) {
        if (total <= targetBytesAfterPrune) break;
        try {
          await entry.file.delete();
          total -= entry.size;
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      _pruning = false;
    }
  }

  /// Borra toda la caché local de miniaturas.
  Future<void> clear() async {
    try {
      if (!await cacheDir.exists()) return;
      await for (final entity in cacheDir.list(followLinks: false)) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  void dispose() {
    _http.close();
  }
}

/// Widget que muestra una miniatura usando primero la caché local en disco (carga instantánea)
/// y cayendo de forma segura a red o a un placeholder si no existe caché.
class TvCachedThumbnail extends StatefulWidget {
  const TvCachedThumbnail({
    super.key,
    required this.fileId,
    required this.url,
    required this.headers,
    required this.placeholder,
    this.cache,
    this.fit = BoxFit.cover,
  });

  final String fileId;
  final String url;
  final Map<String, String> headers;
  final Widget placeholder;
  final TvThumbnailCache? cache;
  final BoxFit fit;

  @override
  State<TvCachedThumbnail> createState() => _TvCachedThumbnailState();
}

class _TvCachedThumbnailState extends State<TvCachedThumbnail> {
  File? _file;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(covariant TvCachedThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.fileId != widget.fileId ||
        oldWidget.cache != widget.cache) {
      _file = null;
      _failed = false;
      _resolve();
    }
  }

  void _resolve() {
    final cache = widget.cache;
    if (cache == null) return;
    final hit = cache.peekSync(widget.fileId, widget.url);
    if (hit != null) {
      _file = hit;
      return;
    }
    cache
        .getOrFetch(
      fileId: widget.fileId,
      url: widget.url,
      headers: widget.headers,
    )
        .then((f) {
      if (!mounted) return;
      setState(() {
        _file = f;
        _failed = f == null;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.cache != null) {
      final f = _file;
      if (f != null) {
        return Image.file(
          f,
          fit: widget.fit,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => widget.placeholder,
        );
      }
      if (_failed) return widget.placeholder;
      return widget.placeholder;
    }

    return Image.network(
      widget.url,
      headers: widget.headers,
      fit: widget.fit,
      errorBuilder: (_, _, _) => widget.placeholder,
    );
  }
}
