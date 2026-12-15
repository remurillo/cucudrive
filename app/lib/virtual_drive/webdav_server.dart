import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../drive_client.dart';
import '../models.dart';

/// Servicio de Unidad Virtual **CucuDriveCloud** basado en un servidor WebDAV local
/// (`127.0.0.1`) en Dart puro, sin dependencias externas.
///
/// En Ubuntu Desktop se monta automáticamente en Nautilus mediante `gio mount` y un
/// marcador GTK (`CucuDriveCloud`), permitiendo navegar, abrir y editar **todo** el
/// árbol de Google Drive bajo demanda (incluso carpetas omitidas en `~/CucuDrive`)
/// con caché local LRU configurable y convivencia completa con la sincronización local.
class CucuVirtualDriveService extends ChangeNotifier {
  CucuVirtualDriveService({
    required this.supportDir,
    required this.backendProvider,
    required this.remoteRootFolderProvider,
    this.mountName = defaultMountName,
    this.bookmarkLabel,
    this.cacheDirName = 'virtual_drive_cache',
    this.tmpDirName = 'virtual_drive_tmp',
    this.preferredPort = 47392,
    this.cacheLimitBytes = 1024 * 1024 * 1024, // 1 GiB por defecto
    this.onCloudWrite,
    this.onActivity,
    this.onLog,
  });

  final Directory supportDir;
  final DriveBackend? Function() backendProvider;
  final String Function() remoteRootFolderProvider;
  final String mountName;
  final String? bookmarkLabel;
  final String cacheDirName;
  final String tmpDirName;
  final int preferredPort;
  int cacheLimitBytes;
  final void Function(String relativePath)? onCloudWrite;
  final VoidCallback? onActivity;
  final void Function(String message)? onLog;

  static const String defaultMountName = 'CucuDriveCloud';
  String get _mountPrefix => '/$mountName';
  String get _effectiveBookmarkLabel => bookmarkLabel ?? mountName;
  static const Duration _dirCacheTtl = Duration(seconds: 15);

  HttpServer? _server;
  bool _isStarting = false;
  bool _isMountedInOs = false;
  String? _lastError;
  int _cacheUsedBytes = 0;

  final Map<String, ({DateTime fetchedAt, List<RemoteDriveItem> items})> _dirCache = {};
  final Map<String, Future<File>> _inFlightDownloads = {};
  final Map<String, ({String token, String owner, DateTime expiresAt})> _locks = {};
  int _lockCounter = 0;

  bool get isRunning => _server != null;
  bool get isStarting => _isStarting;
  bool get isMountedInOs => _isMountedInOs;
  int? get port => _server?.port;
  String? get lastError => _lastError;
  int get cacheUsedBytes => _cacheUsedBytes;

  String? get httpUrl => _server == null ? null : 'http://127.0.0.1:${_server!.port}$_mountPrefix/';
  String? get davUrl => _server == null ? null : 'dav://127.0.0.1:${_server!.port}$_mountPrefix';

  Directory get _cacheDir => Directory(p.join(supportDir.path, cacheDirName));
  Directory get _tmpDir => Directory(p.join(supportDir.path, tmpDirName));

  void _log(String msg) => onLog?.call('[VIRTUAL-DRIVE] $msg');

  /// Invalida la caché de metadatos de carpetas (llamar tras cambios desde Sync).
  void invalidateMetadataCache([String? folderRelativePath]) {
    if (folderRelativePath == null) {
      _dirCache.clear();
    } else {
      final norm = _normalizeRelPath(folderRelativePath);
      _dirCache.remove(norm);
      final parent = _parentRelPath(norm);
      _dirCache.remove(parent);
    }
  }

  void setCacheLimitBytes(int bytes) {
    cacheLimitBytes = bytes.clamp(64 * 1024 * 1024, 50 * 1024 * 1024 * 1024);
    unawaited(_enforceCacheLimit());
  }

  /// Inicia el servidor WebDAV local y, en Linux Desktop real, monta `CucuDriveCloud` en Nautilus.
  Future<void> mount({bool integrateWithDesktop = true}) async {
    if (_server != null || _isStarting) return;
    final backend = backendProvider();
    if (backend == null) {
      _lastError = 'Conecta primero tu cuenta de Google Drive.';
      notifyListeners();
      throw StateError(_lastError!);
    }

    _isStarting = true;
    _lastError = null;
    notifyListeners();

    try {
      await _cacheDir.create(recursive: true);
      await _tmpDir.create(recursive: true);
      await _recalculateCacheSize();

      HttpServer server;
      try {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, preferredPort);
      } on SocketException {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      }
      _server = server;
      server.listen(
        _handleRequest,
        onError: (Object err) => _log('Error en socket WebDAV: $err'),
      );
      _log('Servidor WebDAV escuchando en $httpUrl');

      final isTestEnv = Platform.environment.containsKey('FLUTTER_TEST');
      if (integrateWithDesktop && Platform.isLinux && !isTestEnv) {
        await _mountInGnome(davUrl!);
      }
      _isStarting = false;
      notifyListeners();
    } catch (e) {
      _isStarting = false;
      _lastError = '$e';
      notifyListeners();
      rethrow;
    }
  }

  /// Desmonta `CucuDriveCloud` del gestor de archivos y detiene el servidor WebDAV local.
  Future<void> unmount({bool integrateWithDesktop = true}) async {
    final activeDav = davUrl;
    final srv = _server;
    _server = null;
    _isMountedInOs = false;
    _dirCache.clear();
    _locks.clear();
    notifyListeners();

    final isTestEnv = Platform.environment.containsKey('FLUTTER_TEST');
    if (integrateWithDesktop && Platform.isLinux && !isTestEnv && activeDav != null) {
      await _unmountFromGnome(activeDav);
    }
    if (srv != null) {
      try {
        await srv.close(force: true);
      } catch (_) {}
      _log('Servidor WebDAV detenido.');
    }
  }

  /// Desmonta de forma síncrona (ideal durante el cierre de la app antes de salir del proceso)
  /// eliminando el marcador GTK, desmontando GVFS y vaciando caché/temporales.
  void unmountAndWipeSync({bool integrateWithDesktop = true}) {
    final activeDav = davUrl;
    final srv = _server;
    _server = null;
    _isMountedInOs = false;
    _dirCache.clear();
    _locks.clear();

    final isTestEnv = Platform.environment.containsKey('FLUTTER_TEST');
    if (integrateWithDesktop && Platform.isLinux && !isTestEnv && activeDav != null) {
      try {
        Process.runSync('gio', ['mount', '-u', activeDav]);
      } catch (_) {}
      try {
        final home = Platform.environment['HOME'];
        if (home != null && home.isNotEmpty) {
          final file = File(p.join(home, '.config', 'gtk-3.0', 'bookmarks'));
          if (file.existsSync()) {
            final cleaned = file
                .readAsLinesSync()
                .where((l) =>
                    !l.trim().endsWith(' $_effectiveBookmarkLabel') &&
                    !l.contains('/$mountName'))
                .toList();
            file.writeAsStringSync('${cleaned.join('\n')}${cleaned.isEmpty ? '' : '\n'}');
          }
        }
      } catch (_) {}
    }

    for (final dir in [_cacheDir, _tmpDir]) {
      try {
        if (dir.existsSync()) {
          for (final entity in dir.listSync()) {
            try {
              entity.deleteSync(recursive: true);
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
    _cacheUsedBytes = 0;

    if (srv != null) {
      unawaited(srv.close(force: true));
    }
  }

  /// Abre `CucuDriveCloud` en Nautilus / gestor de archivos nativo de Linux.
  Future<bool> openInFileManager() async {
    final targetDav = davUrl;
    if (targetDav == null) return false;
    if (!Platform.isLinux) return false;
    try {
      // Si GVFS ya tiene el punto de montaje listo, abrirlo directo; si no, xdg-open dav://...
      final uid = Platform.environment['UID'] ??
          (await Process.run('id', ['-u'])).stdout.toString().trim();
      final gvfsPath =
          '/run/user/$uid/gvfs/dav:host=127.0.0.1,port=$port,ssl=false,prefix=%2F$mountName';
      if (await Directory(gvfsPath).exists()) {
        await Process.start('xdg-open', [gvfsPath], mode: ProcessStartMode.detached);
        return true;
      }
      await _mountInGnome(targetDav);
      if (await Directory(gvfsPath).exists()) {
        await Process.start('xdg-open', [gvfsPath], mode: ProcessStartMode.detached);
        return true;
      }
      await Process.start('xdg-open', [targetDav], mode: ProcessStartMode.detached);
      return true;
    } catch (e) {
      _log('No se pudo abrir $mountName en el explorador: $e');
      return false;
    }
  }

  /// Vacía por completo la caché local de lectura y los archivos temporales de la unidad virtual.
  Future<void> clearCache() async {
    _dirCache.clear();
    for (final dir in [_cacheDir, _tmpDir]) {
      if (await dir.exists()) {
        await for (final entity in dir.list()) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      }
    }
    _cacheUsedBytes = 0;
    notifyListeners();
  }

  @override
  void dispose() {
    final srv = _server;
    _server = null;
    if (srv != null) {
      unawaited(srv.close(force: true));
    }
    super.dispose();
  }

  // ===========================================================================
  // Integración GNOME / Nautilus (gio mount + GTK bookmarks)
  // ===========================================================================

  Future<void> _mountInGnome(String targetDav) async {
    try {
      final res = await Process.run('gio', ['mount', targetDav])
          .timeout(const Duration(seconds: 6));
      _isMountedInOs = res.exitCode == 0 ||
          res.stderr.toString().toLowerCase().contains('already mounted') ||
          res.stderr.toString().toLowerCase().contains('ya está montada');
    } catch (e) {
      _log('Aviso montando con gio (seguirá accesible por WebDAV): $e');
    }
    await _syncGtkBookmark(targetDav, add: true);
  }

  Future<void> _unmountFromGnome(String targetDav) async {
    try {
      await Process.run('gio', ['mount', '-u', targetDav])
          .timeout(const Duration(seconds: 4));
    } catch (_) {}
    await _syncGtkBookmark(targetDav, add: false);
  }

  Future<void> _syncGtkBookmark(String targetDav, {required bool add}) async {
    try {
      final home = Platform.environment['HOME'];
      if (home == null || home.isEmpty) return;
      final file = File(p.join(home, '.config', 'gtk-3.0', 'bookmarks'));
      final lines = file.existsSync() ? await file.readAsLines() : <String>[];
      final cleaned = lines
          .where((l) =>
              !l.trim().endsWith(' $_effectiveBookmarkLabel') &&
              !l.contains('/$mountName'))
          .toList();
      if (add) {
        cleaned.add('$targetDav $_effectiveBookmarkLabel');
      }
      await file.parent.create(recursive: true);
      await file.writeAsString('${cleaned.join('\n')}${cleaned.isEmpty ? '' : '\n'}');
    } catch (_) {}
  }

  // ===========================================================================
  // Manejador HTTP / WebDAV (RFC 4918)
  // ===========================================================================

  Future<void> _handleRequest(HttpRequest req) async {
    onActivity?.call();
    final method = req.method.toUpperCase();
    try {
      final rawPath = Uri.decodeComponent(req.uri.path);
      final relPath = _extractRelativePath(rawPath);
      if (relPath == null) {
        // Redirigir `/` a `/CucuDriveCloud/` o responder OPTIONS en `/`
        if (method == 'OPTIONS') {
          _writeOptions(req.response);
          await req.response.close();
          return;
        }
        if (method == 'PROPFIND' && (rawPath == '/' || rawPath.isEmpty)) {
          await _handlePropfind(req, '');
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }

      switch (method) {
        case 'OPTIONS':
          _writeOptions(req.response);
          await req.response.close();
        case 'PROPFIND':
          await _handlePropfind(req, relPath);
        case 'GET':
          await _handleGetOrHead(req, relPath, headOnly: false);
        case 'HEAD':
          await _handleGetOrHead(req, relPath, headOnly: true);
        case 'PUT':
          await _handlePut(req, relPath);
        case 'MKCOL':
          await _handleMkcol(req, relPath);
        case 'DELETE':
          await _handleDelete(req, relPath);
        case 'MOVE':
          await _handleMove(req, relPath);
        case 'COPY':
          await _handleCopy(req, relPath);
        case 'LOCK':
          await _handleLock(req, relPath);
        case 'UNLOCK':
          await _handleUnlock(req, relPath);
        case 'PROPPATCH':
          await _handleProppatch(req, relPath);
        default:
          req.response.statusCode = HttpStatus.methodNotAllowed;
          await req.response.close();
      }
    } catch (e) {
      _log('Error atendiendo $method ${req.uri.path}: $e');
      try {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.write('Error interno en $mountName: $e');
        await req.response.close();
      } catch (_) {}
    }
  }

  void _writeOptions(HttpResponse res) {
    res.statusCode = HttpStatus.ok;
    res.headers.set('DAV', '1, 2');
    res.headers.set(
      'Allow',
      'OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, MKCOL, MOVE, COPY, PROPPATCH, LOCK, UNLOCK',
    );
    res.headers.set('MS-Author-Via', 'DAV');
    res.headers.set('Accept-Ranges', 'bytes');
  }

  String? _extractRelativePath(String decodedPath) {
    var clean = decodedPath;
    if (clean == _mountPrefix || clean == '$_mountPrefix/') {
      return '';
    }
    if (clean.startsWith('$_mountPrefix/')) {
      clean = clean.substring(_mountPrefix.length + 1);
      return _normalizeRelPath(clean);
    }
    if (clean == '/' || clean.isEmpty) {
      return null;
    }
    // También admitir acceso directo sin prefijo si algún cliente WebDAV omite /CucuDriveCloud
    return _normalizeRelPath(clean);
  }

  String _normalizeRelPath(String raw) {
    final parts = raw
        .replaceAll(r'\', '/')
        .split('/')
        .where((s) => s.isNotEmpty && s != '.' && s != '..')
        .toList();
    return parts.join('/');
  }

  String _parentRelPath(String relPath) {
    final idx = relPath.lastIndexOf('/');
    return idx <= 0 ? '' : relPath.substring(0, idx);
  }

  String _encodeHref(String relPath, {required bool isFolder}) {
    if (relPath.isEmpty) return '$_mountPrefix/';
    final encoded = relPath.split('/').map(Uri.encodeComponent).join('/');
    return isFolder ? '$_mountPrefix/$encoded/' : '$_mountPrefix/$encoded';
  }

  Future<List<RemoteDriveItem>> _listFolderCached(String folderRel) async {
    final norm = _normalizeRelPath(folderRel);
    final cached = _dirCache[norm];
    if (cached != null && DateTime.now().difference(cached.fetchedAt) < _dirCacheTtl) {
      return cached.items;
    }
    final backend = backendProvider();
    if (backend == null) {
      throw StateError('Cuenta de Google Drive no conectada.');
    }
    final items = await backend.listFolderChildren(
      norm,
      remoteRootFolderName: remoteRootFolderProvider(),
    );
    _dirCache[norm] = (fetchedAt: DateTime.now(), items: items);
    return items;
  }

  Future<RemoteDriveItem?> _resolveItem(String relPath) async {
    final norm = _normalizeRelPath(relPath);
    if (norm.isEmpty) return null;
    final parent = _parentRelPath(norm);
    final name = p.posix.basename(norm);
    final children = await _listFolderCached(parent);
    for (final item in children) {
      if (item.name == name) return item;
    }
    return null;
  }

  Future<void> _handlePropfind(HttpRequest req, String relPath) async {
    final depthHeader = (req.headers.value('depth') ?? '1').trim().toLowerCase();
    final depth = depthHeader == '0' ? 0 : 1;

    final responses = <String>[];
    if (relPath.isEmpty) {
      responses.add(
        _propfindResponseXml(
          href: _encodeHref('', isFolder: true),
          displayName: mountName,
          isFolder: true,
          size: 0,
          modifiedAt: DateTime.now().toUtc(),
          etag: '"root-$mountName"',
          contentType: null,
        ),
      );
      if (depth >= 1) {
        final children = await _listFolderCached('');
        for (final child in children) {
          responses.add(_itemPropfindXml(child));
        }
      }
    } else {
      final item = await _resolveItem(relPath);
      if (item == null) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      responses.add(_itemPropfindXml(item));
      if (item.isFolder && depth >= 1) {
        final children = await _listFolderCached(relPath);
        for (final child in children) {
          responses.add(_itemPropfindXml(child));
        }
      }
    }

    final xml = '<?xml version="1.0" encoding="utf-8"?>\n'
        '<D:multistatus xmlns:D="DAV:">\n'
        '${responses.join('\n')}\n'
        '</D:multistatus>\n';
    final bytes = utf8.encode(xml);
    req.response.statusCode = 207; // Multi-Status
    req.response.headers.set(HttpHeaders.contentTypeHeader, 'application/xml; charset="utf-8"');
    req.response.headers.contentLength = bytes.length;
    req.response.add(bytes);
    await req.response.close();
  }

  String _itemPropfindXml(RemoteDriveItem item) {
    return _propfindResponseXml(
      href: _encodeHref(item.relativePath, isFolder: item.isFolder),
      displayName: item.name,
      isFolder: item.isFolder,
      size: item.isFolder ? 0 : item.size,
      modifiedAt: item.modifiedAt.toUtc(),
      etag: '"${item.md5Checksum ?? item.id}"',
      contentType: item.isFolder ? null : _guessMime(item.name),
    );
  }

  String _propfindResponseXml({
    required String href,
    required String displayName,
    required bool isFolder,
    required int size,
    required DateTime modifiedAt,
    required String etag,
    required String? contentType,
  }) {
    final httpDate = HttpDate.format(modifiedAt.toUtc());
    final isoDate = modifiedAt.toUtc().toIso8601String();
    final resType = isFolder ? '<D:collection/>' : '';
    final extraProps = isFolder
        ? ''
        : '<D:getcontentlength>$size</D:getcontentlength>'
            '<D:getcontenttype>${_escapeXml(contentType ?? 'application/octet-stream')}</D:getcontenttype>';

    return '<D:response>'
        '<D:href>${_escapeXml(href)}</D:href>'
        '<D:propstat>'
        '<D:prop>'
        '<D:displayname>${_escapeXml(displayName)}</D:displayname>'
        '<D:resourcetype>$resType</D:resourcetype>'
        '<D:getlastmodified>$httpDate</D:getlastmodified>'
        '<D:creationdate>$isoDate</D:creationdate>'
        '<D:getetag>${_escapeXml(etag)}</D:getetag>'
        '$extraProps'
        '<D:supportedlock>'
        '<D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry>'
        '</D:supportedlock>'
        '</D:prop>'
        '<D:status>HTTP/1.1 200 OK</D:status>'
        '</D:propstat>'
        '</D:response>';
  }

  Future<void> _handleGetOrHead(
    HttpRequest req,
    String relPath, {
    required bool headOnly,
  }) async {
    if (relPath.isEmpty) {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8');
      if (!headOnly) req.response.write('$mountName WebDAV activo');
      await req.response.close();
      return;
    }

    final item = await _resolveItem(relPath);
    if (item == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    if (item.isFolder) {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8');
      await req.response.close();
      return;
    }

    final mime = _guessMime(item.name);
    req.response.headers.set(HttpHeaders.contentTypeHeader, mime);
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    req.response.headers.set(HttpHeaders.etagHeader, '"${item.md5Checksum ?? item.id}"');
    req.response.headers.set(HttpHeaders.lastModifiedHeader, HttpDate.format(item.modifiedAt.toUtc()));

    if (headOnly) {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = item.size;
      await req.response.close();
      return;
    }

    final cachedFile = await _ensureCachedFile(item);
    final totalSize = await cachedFile.length();
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring('bytes='.length).split(',').first.trim();
      final dash = spec.indexOf('-');
      if (dash >= 0) {
        final startStr = spec.substring(0, dash).trim();
        final endStr = spec.substring(dash + 1).trim();
        int start;
        int end;
        if (startStr.isEmpty) {
          final suffix = int.tryParse(endStr) ?? 0;
          start = (totalSize - suffix).clamp(0, totalSize);
          end = totalSize > 0 ? totalSize - 1 : 0;
        } else {
          start = int.tryParse(startStr) ?? 0;
          end = endStr.isEmpty
              ? (totalSize > 0 ? totalSize - 1 : 0)
              : (int.tryParse(endStr) ?? (totalSize - 1));
        }
        if (start >= totalSize && totalSize > 0) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
          await req.response.close();
          return;
        }
        end = end.clamp(start, totalSize > 0 ? totalSize - 1 : 0);
        final length = totalSize == 0 ? 0 : (end - start + 1);
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalSize');
        req.response.headers.contentLength = length;
        if (length > 0) {
          await req.response.addStream(cachedFile.openRead(start, end + 1));
        }
        await req.response.close();
        return;
      }
    }

    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentLength = totalSize;
    await req.response.addStream(cachedFile.openRead());
    await req.response.close();
  }

  Future<File> _ensureCachedFile(RemoteDriveItem item) async {
    final safeId = item.id.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final versionKey = (item.md5Checksum != null && item.md5Checksum!.isNotEmpty)
        ? item.md5Checksum!
        : '${item.modifiedAt.millisecondsSinceEpoch}_${item.size}';
    final cacheFile = File(p.join(_cacheDir.path, '${safeId}_$versionKey.bin'));
    if (await cacheFile.exists()) {
      try {
        await cacheFile.setLastModified(DateTime.now());
      } catch (_) {}
      return cacheFile;
    }

    final existing = _inFlightDownloads[cacheFile.path];
    if (existing != null) return existing;

    final future = () async {
      final backend = backendProvider();
      if (backend == null) {
        throw StateError('Cuenta de Google Drive no conectada.');
      }
      await _cacheDir.create(recursive: true);
      final tmp = File('${cacheFile.path}.part');
      await backend.downloadFile(
        driveFileId: item.id,
        targetFile: tmp,
        expectedSize: item.size,
      );
      if (await tmp.exists()) {
        await tmp.rename(cacheFile.path);
      }
      await _recalculateCacheSize();
      await _enforceCacheLimit(keepPath: cacheFile.path);
      return cacheFile;
    }();

    _inFlightDownloads[cacheFile.path] = future;
    try {
      return await future;
    } finally {
      _inFlightDownloads.remove(cacheFile.path);
    }
  }

  Future<void> _handlePut(HttpRequest req, String relPath) async {
    if (relPath.isEmpty) {
      req.response.statusCode = HttpStatus.methodNotAllowed;
      await req.response.close();
      return;
    }
    final backend = backendProvider();
    if (backend == null) {
      req.response.statusCode = HttpStatus.serviceUnavailable;
      await req.response.close();
      return;
    }

    await _tmpDir.create(recursive: true);
    final tmpFile = File(
      p.join(_tmpDir.path, 'put_${DateTime.now().microsecondsSinceEpoch}.tmp'),
    );
    final sink = tmpFile.openWrite();
    try {
      await sink.addStream(req);
      await sink.flush();
      await sink.close();

      final existing = await _resolveItem(relPath);
      final uploaded = await backend.uploadFile(
        localFile: tmpFile,
        relativePath: relPath,
        existingDriveId: existing?.id,
        remoteRootFolderName: remoteRootFolderProvider(),
      );

      // Guardar en caché local para lectura inmediata sin redescargar
      final safeId = uploaded.id.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final versionKey = (uploaded.md5Checksum != null && uploaded.md5Checksum!.isNotEmpty)
          ? uploaded.md5Checksum!
          : '${uploaded.modifiedAt.millisecondsSinceEpoch}_${uploaded.size}';
      final cacheFile = File(p.join(_cacheDir.path, '${safeId}_$versionKey.bin'));
      await _cacheDir.create(recursive: true);
      await tmpFile.copy(cacheFile.path);
      await _recalculateCacheSize();
      await _enforceCacheLimit(keepPath: cacheFile.path);

      invalidateMetadataCache(relPath);
      onCloudWrite?.call(relPath);

      req.response.statusCode = existing == null ? HttpStatus.created : HttpStatus.noContent;
      req.response.headers.set(HttpHeaders.etagHeader, '"${uploaded.md5Checksum ?? uploaded.id}"');
      await req.response.close();
    } finally {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
    }
  }

  Future<void> _handleMkcol(HttpRequest req, String relPath) async {
    if (relPath.isEmpty) {
      req.response.statusCode = HttpStatus.methodNotAllowed;
      await req.response.close();
      return;
    }
    final backend = backendProvider();
    if (backend == null) {
      req.response.statusCode = HttpStatus.serviceUnavailable;
      await req.response.close();
      return;
    }
    final existing = await _resolveItem(relPath);
    if (existing != null) {
      req.response.statusCode = HttpStatus.methodNotAllowed;
      await req.response.close();
      return;
    }
    await backend.ensureRemoteFolder(
      relPath,
      remoteRootFolderName: remoteRootFolderProvider(),
    );
    invalidateMetadataCache(relPath);
    onCloudWrite?.call(relPath);
    req.response.statusCode = HttpStatus.created;
    await req.response.close();
  }

  Future<void> _handleDelete(HttpRequest req, String relPath) async {
    if (relPath.isEmpty) {
      req.response.statusCode = HttpStatus.forbidden;
      await req.response.close();
      return;
    }
    final backend = backendProvider();
    if (backend == null) {
      req.response.statusCode = HttpStatus.serviceUnavailable;
      await req.response.close();
      return;
    }
    final item = await _resolveItem(relPath);
    if (item == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    await backend.trashRemoteItem(item.id);
    invalidateMetadataCache(relPath);
    if (item.isFolder) {
      _dirCache.removeWhere((k, _) => k == relPath || k.startsWith('$relPath/'));
    }
    onCloudWrite?.call(relPath);
    req.response.statusCode = HttpStatus.noContent;
    await req.response.close();
  }

  Future<void> _handleMove(HttpRequest req, String relPath) async {
    final destHeader = req.headers.value('destination');
    if (destHeader == null || destHeader.isEmpty || relPath.isEmpty) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final backend = backendProvider();
    if (backend == null) {
      req.response.statusCode = HttpStatus.serviceUnavailable;
      await req.response.close();
      return;
    }
    final destUri = Uri.parse(destHeader);
    final destRel = _extractRelativePath(Uri.decodeComponent(destUri.path));
    if (destRel == null || destRel.isEmpty) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final src = await _resolveItem(relPath);
    if (src == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final existingDest = await _resolveItem(destRel);
    final overwrite = (req.headers.value('overwrite') ?? 'T').toUpperCase() != 'F';
    if (existingDest != null) {
      if (!overwrite) {
        req.response.statusCode = HttpStatus.preconditionFailed;
        await req.response.close();
        return;
      }
      if (existingDest.id != src.id) {
        await backend.trashRemoteItem(existingDest.id);
      }
    }

    await backend.moveRemoteItem(
      driveFileId: src.id,
      newRelativePath: destRel,
      remoteRootFolderName: remoteRootFolderProvider(),
    );
    invalidateMetadataCache(relPath);
    invalidateMetadataCache(destRel);
    if (src.isFolder) _dirCache.clear();
    onCloudWrite?.call(destRel);

    req.response.statusCode = existingDest == null ? HttpStatus.created : HttpStatus.noContent;
    await req.response.close();
  }

  Future<void> _handleCopy(HttpRequest req, String relPath) async {
    final destHeader = req.headers.value('destination');
    if (destHeader == null || destHeader.isEmpty || relPath.isEmpty) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final backend = backendProvider();
    if (backend == null) {
      req.response.statusCode = HttpStatus.serviceUnavailable;
      await req.response.close();
      return;
    }
    final destUri = Uri.parse(destHeader);
    final destRel = _extractRelativePath(Uri.decodeComponent(destUri.path));
    if (destRel == null || destRel.isEmpty) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final src = await _resolveItem(relPath);
    if (src == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final existingDest = await _resolveItem(destRel);
    if (src.isFolder) {
      await backend.ensureRemoteFolder(
        destRel,
        remoteRootFolderName: remoteRootFolderProvider(),
      );
    } else {
      final cached = await _ensureCachedFile(src);
      await backend.uploadFile(
        localFile: cached,
        relativePath: destRel,
        existingDriveId: existingDest?.id,
        remoteRootFolderName: remoteRootFolderProvider(),
      );
    }
    invalidateMetadataCache(destRel);
    onCloudWrite?.call(destRel);
    req.response.statusCode = existingDest == null ? HttpStatus.created : HttpStatus.noContent;
    await req.response.close();
  }

  Future<void> _handleLock(HttpRequest req, String relPath) async {
    // Consumir cuerpo XML opcional
    await req.drain<void>();
    _lockCounter++;
    final token = 'opaquelocktoken:cucudrive-${DateTime.now().millisecondsSinceEpoch}-$_lockCounter';
    _locks[relPath] = (
      token: token,
      owner: 'CucuDrive',
      expiresAt: DateTime.now().add(const Duration(minutes: 30)),
    );
    final xml = '<?xml version="1.0" encoding="utf-8"?>\n'
        '<D:prop xmlns:D="DAV:"><D:lockdiscovery><D:activelock>'
        '<D:locktype><D:write/></D:locktype>'
        '<D:lockscope><D:exclusive/></D:lockscope>'
        '<D:depth>0</D:depth>'
        '<D:timeout>Second-1800</D:timeout>'
        '<D:locktoken><D:href>$token</D:href></D:locktoken>'
        '</D:activelock></D:lockdiscovery></D:prop>\n';
    final bytes = utf8.encode(xml);
    req.response.statusCode = HttpStatus.ok;
    req.response.headers.set('Lock-Token', '<$token>');
    req.response.headers.set(HttpHeaders.contentTypeHeader, 'application/xml; charset="utf-8"');
    req.response.headers.contentLength = bytes.length;
    req.response.add(bytes);
    await req.response.close();
  }

  Future<void> _handleUnlock(HttpRequest req, String relPath) async {
    _locks.remove(relPath);
    req.response.statusCode = HttpStatus.noContent;
    await req.response.close();
  }

  Future<void> _handleProppatch(HttpRequest req, String relPath) async {
    await req.drain<void>();
    final href = _encodeHref(relPath, isFolder: false);
    final xml = '<?xml version="1.0" encoding="utf-8"?>\n'
        '<D:multistatus xmlns:D="DAV:"><D:response>'
        '<D:href>${_escapeXml(href)}</D:href>'
        '<D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
        '</D:response></D:multistatus>\n';
    final bytes = utf8.encode(xml);
    req.response.statusCode = 207;
    req.response.headers.set(HttpHeaders.contentTypeHeader, 'application/xml; charset="utf-8"');
    req.response.headers.contentLength = bytes.length;
    req.response.add(bytes);
    await req.response.close();
  }

  // ===========================================================================
  // Caché LRU en disco y utilidades
  // ===========================================================================

  Future<void> _recalculateCacheSize() async {
    if (!await _cacheDir.exists()) {
      _cacheUsedBytes = 0;
      return;
    }
    var total = 0;
    await for (final entity in _cacheDir.list()) {
      if (entity is File) {
        try {
          total += await entity.length();
        } catch (_) {}
      }
    }
    _cacheUsedBytes = total;
    notifyListeners();
  }

  Future<void> _enforceCacheLimit({String? keepPath}) async {
    if (!await _cacheDir.exists()) return;
    final files = <({File file, int size, DateTime mtime})>[];
    var total = 0;
    await for (final entity in _cacheDir.list()) {
      if (entity is File && entity.path.endsWith('.bin')) {
        try {
          final st = await entity.stat();
          total += st.size;
          files.add((file: entity, size: st.size, mtime: st.modified));
        } catch (_) {}
      }
    }
    if (total <= cacheLimitBytes) {
      _cacheUsedBytes = total;
      return;
    }
    files.sort((a, b) => a.mtime.compareTo(b.mtime));
    for (final entry in files) {
      if (total <= cacheLimitBytes) break;
      if (keepPath != null && entry.file.path == keepPath) continue;
      try {
        await entry.file.delete();
        total -= entry.size;
      } catch (_) {}
    }
    _cacheUsedBytes = total.clamp(0, total);
    notifyListeners();
  }

  static String _escapeXml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  static String _guessMime(String name) {
    final ext = p.extension(name).toLowerCase();
    return switch (ext) {
      '.txt' || '.log' || '.md' => 'text/plain; charset=utf-8',
      '.json' => 'application/json',
      '.pdf' => 'application/pdf',
      '.png' => 'image/png',
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.webp' => 'image/webp',
      '.gif' => 'image/gif',
      '.svg' => 'image/svg+xml',
      '.mp4' => 'video/mp4',
      '.mkv' => 'video/x-matroska',
      '.webm' => 'video/webm',
      '.mp3' => 'audio/mpeg',
      '.wav' => 'audio/wav',
      '.zip' => 'application/zip',
      '.odt' => 'application/vnd.oasis.opendocument.text',
      '.ods' => 'application/vnd.oasis.opendocument.spreadsheet',
      '.docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      '.xlsx' => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      _ => 'application/octet-stream',
    };
  }
}
