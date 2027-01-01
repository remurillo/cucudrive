import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import 'md5_util.dart';
import 'models.dart';

/// Credenciales de cliente OAuth 2.0 (integradas de serie para CucuDrive).
class OAuthClientConfig {
  const OAuthClientConfig({
    required this.clientId,
    required this.clientSecret,
    this.projectId,
  });

  /// Sin credenciales OAuth integradas: cada usuario importa su propio `credentials.json`.
  static const defaultBuiltIn = OAuthClientConfig(
    clientId: '',
    clientSecret: '',
  );

  final String clientId;
  final String clientSecret;
  final String? projectId;

  bool get isValid => clientId.trim().isNotEmpty && clientSecret.trim().isNotEmpty;

  Map<String, dynamic> toJson() => {
    'clientId': clientId,
    'clientSecret': clientSecret,
    'projectId': projectId,
  };

  /// Admite tanto nuestro formato interno como el archivo `credentials.json`
  /// descargado directamente desde Google Cloud Console (`installed` o `web`).
  factory OAuthClientConfig.fromJson(Map<String, dynamic> json) {
    final block = (json['installed'] as Map<String, dynamic>?) ??
        (json['web'] as Map<String, dynamic>?) ??
        json;
    return OAuthClientConfig(
      clientId: (block['client_id'] ?? block['clientId'] ?? '').toString().trim(),
      clientSecret: (block['client_secret'] ?? block['clientSecret'] ?? '').toString().trim(),
      projectId: (block['project_id'] ?? block['projectId'])?.toString(),
    );
  }
}

/// Excepción específica cuando Google revoca o caduca el Refresh Token (error OAuth 400: invalid_grant).
class OAuthTokenExpiredException implements Exception {
  const OAuthTokenExpiredException([
    this.message =
        'Tu sesión de Google Drive ha caducado o el token ha sido revocado en Google Cloud. Por favor, vuelve a iniciar sesión en la pestaña Cuenta.',
  ]);

  final String message;

  @override
  String toString() => message;
}

/// Tokens OAuth 2.0 obtenidos tras autorizar la cuenta de Google.
class OAuthTokens {
  const OAuthTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;

  bool get isExpired =>
      accessToken.isEmpty ||
      DateTime.now().isAfter(expiresAt.subtract(const Duration(minutes: 2)));

  Map<String, dynamic> toJson() => {
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'expiresAt': expiresAt.toIso8601String(),
  };

  factory OAuthTokens.fromJson(Map<String, dynamic> json) {
    return OAuthTokens(
      accessToken: json['accessToken'] as String? ?? '',
      refreshToken: json['refreshToken'] as String? ?? '',
      expiresAt: DateTime.tryParse(json['expiresAt'] as String? ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

class DriveChangeItem {
  final String fileId;
  final bool removed;
  final String? name;
  final String? mimeType;
  final bool trashed;
  final int size;
  final DateTime? modifiedTime;
  final String? md5Checksum;
  final List<String> parents;

  const DriveChangeItem({
    required this.fileId,
    required this.removed,
    this.name,
    this.mimeType,
    this.trashed = false,
    this.size = 0,
    this.modifiedTime,
    this.md5Checksum,
    this.parents = const [],
  });

  bool get isFolder => mimeType == 'application/vnd.google-apps.folder';
}

/// Interfaz común para Google Drive API v3 real y la nube local de prueba.
abstract class DriveBackend {
  Future<({String email, String displayName, int usedBytes, int totalBytes, int trashBytes})>
      getAccountAbout();

  /// Vacía permanentemente la papelera de Google Drive del usuario (libera cuota).
  Future<void> emptyDriveTrash();

  Future<String> getStartPageToken();

  Future<String> getRootFolderId(String remoteRootFolderName);

  /// ID de la carpeta raíz en caché (si ya se ha resuelto con la API).
  String? get cachedRootFolderId;

  Future<({bool hasChanges, String newPageToken, List<DriveChangeItem> changes})> checkChangesSince(String pageToken);

  /// Lista recursivamente el árbol remoto dentro de `remoteRootFolderName`
  /// (o de la raíz si está vacío). Devuelve mapa por `relativePath`.
  Future<Map<String, RemoteDriveItem>> listRemoteTree({
    required String remoteRootFolderName,
    List<String>? omittedFolders,
    List<String>? excludePatterns,
  });

  /// Lista los elementos directos (no recursivo) dentro de una carpeta remota dada por su ruta relativa.
  /// Si `folderRelativePath` está vacío, lista los elementos de la raíz de CucuDrive.
  Future<List<RemoteDriveItem>> listFolderChildren(
    String folderRelativePath, {
    required String remoteRootFolderName,
  });

  /// Garantiza que existe la ruta de carpetas relativas en Drive y devuelve su item.
  Future<RemoteDriveItem> ensureRemoteFolder(
    String relativePath, {
    required String remoteRootFolderName,
  });

  /// Sube o actualiza un archivo binario en Drive en streaming y devuelve sus metadatos remotos (con `md5Checksum`).
  Future<RemoteDriveItem> uploadFile({
    required File localFile,
    required String relativePath,
    String? existingDriveId,
    required String remoteRootFolderName,
    bool skipRemoteExistenceCheck = false,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  });

  /// Descarga un archivo binario de Drive en streaming a `targetFile`.
  Future<void> downloadFile({
    required String driveFileId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  });

  /// Lista las revisiones históricas conservadas por Google Drive para `driveFileId`
  /// (ordenadas de más reciente a más antigua).
  Future<List<DriveFileRevision>> listFileRevisions(String driveFileId);

  /// Descarga una revisión histórica concreta de `driveFileId` en streaming a `targetFile`.
  Future<void> downloadFileRevision({
    required String driveFileId,
    required String revisionId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  });

  /// Habilita permiso compartido (`anyone`) con rol lectura o edición si es posible y devuelve el enlace de Google Drive.
  Future<({String url, bool publicShared})> createOrGetShareLink(
    String driveFileId, {
    bool isFolder = false,
    bool allowEdit = false,
  });

  /// Lista los permisos y enlaces compartidos activos de `driveFileId` en Google Drive.
  Future<List<DrivePermissionItem>> listFilePermissions(String driveFileId);

  /// Revoca un permiso o enlace compartido concreto de `driveFileId` en Google Drive.
  Future<void> deleteFilePermission({
    required String driveFileId,
    required String permissionId,
  });

  /// Envía un archivo o carpeta remota a la papelera de Drive (`trashed = true`).
  Future<void> trashRemoteItem(String driveFileId);

  /// Renombra o mueve un archivo/carpeta remota a una nueva ruta relativa dentro de `remoteRootFolderName`.
  Future<void> moveRemoteItem({
    required String driveFileId,
    required String newRelativePath,
    required String remoteRootFolderName,
  });
}

/// Excepción lanzada cuando un archivo o carpeta ya no existe en Google Drive (404 / 410).
class DriveItemNotFoundException implements Exception {
  const DriveItemNotFoundException(this.driveFileId);
  final String driveFileId;

  @override
  String toString() =>
      'DriveItemNotFoundException: El elemento $driveFileId no existe en Google Drive (404/410)';
}

/// Excepción HTTP interna para clasificar códigos recuperables (429/5xx/401) vs fatales.
class _DriveHttpException implements Exception {
  const _DriveHttpException(this.statusCode, this.body, {this.retryAfter});
  final int statusCode;
  final String body;
  final Duration? retryAfter;

  @override
  String toString() => 'HTTP $statusCode: $body';
}

/// Cliente directo de Google Drive API v3 por HTTPS (sin dependencias externas).
class GoogleDriveApiClient implements DriveBackend {
  GoogleDriveApiClient({
    required this.clientConfig,
    required this.tokens,
    required this.onTokensUpdated,
    this.uploadSessionsFile,
    this.onLog,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final OAuthClientConfig clientConfig;
  OAuthTokens tokens;
  final void Function(OAuthTokens) onTokensUpdated;
  final File? uploadSessionsFile;
  final void Function(String message)? onLog;
  final http.Client _http;

  void dispose() {
    try {
      _http.close();
    } catch (_) {}
  }

  /// Escapa correctamente literales para cláusulas `q` de Google Drive API v3
  /// (`\` primero y después `'`).
  static String escapeDriveQueryValue(String value) =>
      value.replaceAll(r'\', r'\\').replaceAll("'", r"\'");

  Map<String, dynamic> _loadSessions() {
    if (uploadSessionsFile == null || !uploadSessionsFile!.existsSync()) return {};
    try {
      final str = uploadSessionsFile!.readAsStringSync();
      return jsonDecode(str) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  void _saveSessions(Map<String, dynamic> map) {
    if (uploadSessionsFile == null) return;
    try {
      if (!uploadSessionsFile!.parent.existsSync()) {
        uploadSessionsFile!.parent.createSync(recursive: true);
      }
      final tmp = File('${uploadSessionsFile!.path}.tmp');
      tmp.writeAsStringSync(jsonEncode(map), flush: true);
      tmp.renameSync(uploadSessionsFile!.path);
    } catch (_) {}
  }

  void clearUploadSession(String relativePath) {
    final sMap = _loadSessions();
    if (sMap.containsKey(relativePath)) {
      sMap.remove(relativePath);
      _saveSessions(sMap);
    }
  }

  String? _cachedRootFolderId;
  final Map<String, String> _rootFolderIdsByName = {};

  @override
  String? get cachedRootFolderId => _cachedRootFolderId;
  final Set<String> _loadedTreeRoots = {};
  final Map<String, String> _folderIdByRelPath = {};
  final Map<String, Future<String>> _folderEnsureInFlight = {};
  Future<void>? _tokenRefreshFuture;

  String _folderCacheKey(String remoteRootFolderName, String relPath) =>
      '${remoteRootFolderName.trim()}::$relPath';

  /// Flujo interactivo OAuth 2.0 en escritorio (servidor loopback en localhost).
  static Future<OAuthTokens> authorizeInteractive(OAuthClientConfig config) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final redirectUri = 'http://localhost:${server.port}';

    final authUrl = Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
      'client_id': config.clientId,
      'redirect_uri': redirectUri,
      'response_type': 'code',
      'scope': 'https://www.googleapis.com/auth/drive',
      'access_type': 'offline',
      'prompt': 'consent',
    });

    if (Platform.isAndroid) {
      final opened = await const MethodChannel('cucu/android')
              .invokeMethod<bool>('openUrl', authUrl.toString()) ??
          false;
      if (!opened) {
        await launchUrl(authUrl, mode: LaunchMode.externalApplication);
      }
    } else {
      await launchUrl(authUrl, mode: LaunchMode.externalApplication);
    }

    String? code;
    try {
      await for (final request in server.timeout(const Duration(minutes: 4))) {
        final qp = request.uri.queryParameters;
        if (qp.containsKey('error')) {
          request.response
            ..statusCode = HttpStatus.badRequest
            ..headers.contentType = ContentType.html
            ..write(_htmlResponse(
              title: 'Autorización cancelada',
              body: 'Google devolvió: ${qp['error']}. Puedes cerrar esta pestaña.',
              ok: false,
            ));
          await request.response.close();
          throw Exception('Autorización OAuth cancelada: ${qp['error']}');
        }
        if (qp.containsKey('code')) {
          code = qp['code'];
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.html
            ..write(_htmlResponse(
              title: '¡CucuDrive conectado con éxito!',
              body: 'Tu cuenta de Google Drive ya está vinculada. Puedes cerrar esta pestaña y volver a CucuDrive.',
              ok: true,
            ));
          await request.response.close();
          break;
        } else {
          request.response
            ..statusCode = HttpStatus.notFound
            ..close();
        }
      }
    } finally {
      await server.close(force: true);
    }

    if (code == null || code.isEmpty) {
      throw Exception('No se recibió código de autorización de Google.');
    }

    final resp = await http.post(
      Uri.parse('https://oauth2.googleapis.com/token'),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'code': code,
        'client_id': config.clientId,
        'client_secret': config.clientSecret,
        'redirect_uri': redirectUri,
        'grant_type': 'authorization_code',
      },
    );

    if (resp.statusCode != 200) {
      throw Exception('Error canjeando token OAuth (${resp.statusCode}): ${resp.body}');
    }

    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3599;
    return OAuthTokens(
      accessToken: data['access_token'] as String,
      refreshToken: data['refresh_token'] as String? ?? '',
      expiresAt: DateTime.now().add(Duration(seconds: expiresIn)),
    );
  }

  static String _htmlResponse({required String title, required String body, required bool ok}) {
    final badgeColor = ok ? '#22C55E' : '#EF4444';
    return '''<!DOCTYPE html>
<html lang="es">
<head>
<meta charset="utf-8">
<title>$title</title>
<style>
  body { background:#0F172A; color:#E2E8F0; font-family:system-ui,-apple-system,sans-serif;
         display:flex; align-items:center; justify-content:center; height:100vh; margin:0; }
  .card { background:#1E293B; border:1px solid #334155; border-radius:16px; padding:32px;
          max-width:440px; text-align:center; box-shadow:0 12px 32px rgba(0,0,0,0.35); }
  .dot { width:48px; height:48px; border-radius:50%; background:$badgeColor; color:#fff;
         display:inline-flex; align-items:center; justify-content:center; font-size:24px; margin-bottom:16px; }
  h1 { font-size:20px; margin:0 0 10px; color:#F8FAFC; }
  p { font-size:14px; color:#94A3B8; line-height:1.5; margin:0; }
</style>
</head>
<body>
  <div class="card">
    <div class="dot">${ok ? '✓' : '!'}</div>
    <h1>$title</h1>
    <p>$body</p>
  </div>
</body>
</html>''';
  }

  Future<void> _refreshAccessToken() async {
    final resp = await _http.post(
      Uri.parse('https://oauth2.googleapis.com/token'),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'client_id': clientConfig.clientId,
        'client_secret': clientConfig.clientSecret,
        'refresh_token': tokens.refreshToken,
        'grant_type': 'refresh_token',
      },
    ).timeout(const Duration(seconds: 25));
    if (resp.statusCode == 200) {
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3599;
      tokens = OAuthTokens(
        accessToken: data['access_token'] as String,
        refreshToken: (data['refresh_token'] as String?) ?? tokens.refreshToken,
        expiresAt: DateTime.now().add(Duration(seconds: expiresIn)),
      );
      onTokensUpdated(tokens);
    } else {
      if (resp.body.contains('invalid_grant')) {
        throw const OAuthTokenExpiredException();
      }
      throw _DriveHttpException(
        resp.statusCode,
        'No se pudo renovar el token OAuth (${resp.statusCode}): ${resp.body}',
      );
    }
  }

  Future<Map<String, String>> _authHeaders({bool forceRefresh = false}) async {
    if ((forceRefresh || tokens.isExpired) && tokens.refreshToken.isNotEmpty) {
      _tokenRefreshFuture ??= _refreshAccessToken().whenComplete(() {
        _tokenRefreshFuture = null;
      });
      await _tokenRefreshFuture;
    }
    return {'Authorization': 'Bearer ${tokens.accessToken}'};
  }

  Duration? _parseRetryAfter(Map<String, String> headers) {
    final raw = headers['retry-after'];
    if (raw == null || raw.isEmpty) return null;
    final secs = int.tryParse(raw.trim());
    if (secs != null && secs > 0) {
      return Duration(seconds: secs.clamp(1, 30));
    }
    return null;
  }

  /// Ejecuta una petición HTTP autenticada con timeout, refresco reactivo ante 401
  /// y clasificación de códigos recuperables para `_withRetry`.
  Future<http.Response> _authedRequest(
    Future<http.Response> Function(Map<String, String> headers) send, {
    Duration timeout = const Duration(seconds: 35),
  }) async {
    var headers = await _authHeaders();
    var resp = await send(headers).timeout(timeout);
    if (resp.statusCode == 401 && tokens.refreshToken.isNotEmpty) {
      headers = await _authHeaders(forceRefresh: true);
      resp = await send(headers).timeout(timeout);
    }
    return resp;
  }

  @override
  Future<({String email, String displayName, int usedBytes, int totalBytes, int trashBytes})>
      getAccountAbout() async {
    return _withRetry(() async {
      final uri = Uri.https('www.googleapis.com', '/drive/v3/about', {
        'fields': 'user(displayName,emailAddress),storageQuota(limit,usage,usageInDriveTrash)',
      });
      final resp = await _authedRequest((h) => _http.get(uri, headers: h));
      if (resp.statusCode != 200) {
        throw _DriveHttpException(
          resp.statusCode,
          'Error consultando cuenta Drive (${resp.statusCode}): ${resp.body}',
          retryAfter: _parseRetryAfter(resp.headers),
        );
      }
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final user = data['user'] as Map<String, dynamic>? ?? {};
      final quota = data['storageQuota'] as Map<String, dynamic>? ?? {};
      return (
        email: user['emailAddress']?.toString() ?? 'Cuenta Google',
        displayName: user['displayName']?.toString() ?? 'Usuario Drive',
        usedBytes: int.tryParse(quota['usage']?.toString() ?? '0') ?? 0,
        totalBytes: int.tryParse(quota['limit']?.toString() ?? '0') ?? (15 * 1024 * 1024 * 1024),
        trashBytes: int.tryParse(quota['usageInDriveTrash']?.toString() ?? '0') ?? 0,
      );
    });
  }

  @override
  Future<void> emptyDriveTrash() async {
    await _withRetry(() async {
      final uri = Uri.https('www.googleapis.com', '/drive/v3/files/trash');
      final resp = await _authedRequest(
        (h) => _http.delete(uri, headers: h),
        timeout: const Duration(seconds: 60),
      );
      if (resp.statusCode == 204 || resp.statusCode == 200) {
        return;
      }
      throw _DriveHttpException(
        resp.statusCode,
        'Error vaciando papelera de Google Drive (${resp.statusCode}): ${resp.body}',
        retryAfter: _parseRetryAfter(resp.headers),
      );
    });
  }

  @override
  Future<String> getStartPageToken() async {
    return _withRetry(() async {
      final uri = Uri.https('www.googleapis.com', '/drive/v3/changes/startPageToken');
      final resp = await _authedRequest((h) => _http.get(uri, headers: h));
      if (resp.statusCode != 200) {
        throw _DriveHttpException(
          resp.statusCode,
          'Error obteniendo startPageToken (${resp.statusCode}): ${resp.body}',
          retryAfter: _parseRetryAfter(resp.headers),
        );
      }
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      return data['startPageToken']?.toString() ?? '1';
    });
  }

  @override
  Future<String> getRootFolderId(String remoteRootFolderName) => _ensureRootSyncFolder(remoteRootFolderName);

  @override
  Future<({bool hasChanges, String newPageToken, List<DriveChangeItem> changes})> checkChangesSince(String pageToken) async {
    var currentToken = pageToken;
    var hasChanges = false;
    final allChanges = <DriveChangeItem>[];

    while (true) {
      final uri = Uri.https('www.googleapis.com', '/drive/v3/changes', {
        'pageToken': currentToken,
        'includeRemoved': 'true',
        'fields': 'newStartPageToken,nextPageToken,changes(fileId,removed,file(id,name,mimeType,trashed,size,modifiedTime,md5Checksum,parents))',
      });
      final resp = await _withRetry(() async {
        final r = await _authedRequest((h) => _http.get(uri, headers: h));
        if (r.statusCode != 200) {
          throw _DriveHttpException(
            r.statusCode,
            'Error en changes.list (${r.statusCode}): ${r.body}',
            retryAfter: _parseRetryAfter(r.headers),
          );
        }
        return r;
      });
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final changes = data['changes'] as List<dynamic>? ?? const [];
      if (changes.isNotEmpty) {
        hasChanges = true;
        for (final raw in changes) {
          if (raw is! Map<String, dynamic>) continue;
          final fileId = raw['fileId']?.toString() ?? '';
          final removed = raw['removed'] as bool? ?? false;
          final f = raw['file'] as Map<String, dynamic>?;
          final name = f?['name']?.toString();
          final mimeType = f?['mimeType']?.toString();
          final trashed = f?['trashed'] as bool? ?? false;
          final size = int.tryParse(f?['size']?.toString() ?? '0') ?? 0;
          final modStr = f?['modifiedTime']?.toString();
          final modifiedTime = modStr != null ? DateTime.tryParse(modStr) : null;
          final md5 = f?['md5Checksum']?.toString();
          final parentsList = f?['parents'] as List<dynamic>? ?? const [];
          final parents = parentsList.map((p) => p.toString()).toList();

          allChanges.add(DriveChangeItem(
            fileId: fileId,
            removed: removed,
            name: name,
            mimeType: mimeType,
            trashed: trashed,
            size: size,
            modifiedTime: modifiedTime,
            md5Checksum: md5,
            parents: parents,
          ));
        }
      }
      if (data['nextPageToken'] != null) {
        currentToken = data['nextPageToken'].toString();
      } else {
        currentToken = data['newStartPageToken']?.toString() ?? currentToken;
        break;
      }
    }
    return (hasChanges: hasChanges, newPageToken: currentToken, changes: allChanges);
  }

  Future<String> _ensureRootSyncFolder(String remoteRootFolderName) async {
    final cleanName = remoteRootFolderName.trim();
    if (cleanName.isEmpty || cleanName == '/') {
      const rootCacheKey = '/';
      final cachedRoot = _rootFolderIdsByName[rootCacheKey];
      if (cachedRoot != null) {
        return cachedRoot;
      }
      // Google Drive API v3 acepta 'root' en consultas, pero devuelve en `parents`
      // el ID real opaco de «Mi unidad» (p. ej. "0AJ..."), nunca el literal 'root'.
      // Resolvemos ese ID real una sola vez para que `listRemoteTree` y los deltas
      // (`changes.list`) emparejen correctamente los archivos y carpetas de la raíz.
      return _withRetry(() async {
        final uri = Uri.https('www.googleapis.com', '/drive/v3/files/root', {
          'fields': 'id',
        });
        final resp = await _authedRequest((h) => _http.get(uri, headers: h));
        if (resp.statusCode == 200) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final id = data['id']?.toString().trim() ?? '';
          if (id.isNotEmpty) {
            _rootFolderIdsByName[rootCacheKey] = id;
            _cachedRootFolderId = id;
            return id;
          }
        } else {
          throw _DriveHttpException(
            resp.statusCode,
            'Error resolviendo el ID real de Mi unidad (${resp.statusCode}): ${resp.body}',
            retryAfter: _parseRetryAfter(resp.headers),
          );
        }
        return 'root';
      });
    }
    final cached = _rootFolderIdsByName[cleanName];
    if (cached != null) {
      return cached;
    }

    return _withRetry(() async {
      final escaped = escapeDriveQueryValue(cleanName);
      final q = "name = '$escaped' and 'root' in parents and mimeType = 'application/vnd.google-apps.folder' and trashed = false";
      final searchUri = Uri.https('www.googleapis.com', '/drive/v3/files', {
        'q': q,
        'fields': 'files(id,name)',
        'pageSize': '5',
      });
      final resp = await _authedRequest((h) => _http.get(searchUri, headers: h));
      if (resp.statusCode == 200) {
        final files = (jsonDecode(resp.body) as Map<String, dynamic>)['files'] as List<dynamic>? ?? [];
        if (files.isNotEmpty) {
          final id = (files.first as Map<String, dynamic>)['id'].toString();
          _rootFolderIdsByName[cleanName] = id;
          if (!cleanName.startsWith('CucuDrive Backups')) {
            _cachedRootFolderId = id;
          }
          return id;
        }
      } else {
        throw _DriveHttpException(
          resp.statusCode,
          'Error buscando carpeta raíz $cleanName (${resp.statusCode}): ${resp.body}',
          retryAfter: _parseRetryAfter(resp.headers),
        );
      }

      // Crear carpeta raíz en Drive si aún no existe.
      final createResp = await _authedRequest(
        (h) => _http.post(
          Uri.https('www.googleapis.com', '/drive/v3/files', {'fields': 'id,name'}),
          headers: {...h, 'Content-Type': 'application/json; charset=UTF-8'},
          body: jsonEncode({
            'name': cleanName,
            'mimeType': 'application/vnd.google-apps.folder',
            'parents': ['root'],
          }),
        ),
      );
      if (createResp.statusCode != 200) {
        throw _DriveHttpException(
          createResp.statusCode,
          'No se pudo crear carpeta raíz $cleanName en Drive: ${createResp.body}',
          retryAfter: _parseRetryAfter(createResp.headers),
        );
      }
      final created = jsonDecode(createResp.body) as Map<String, dynamic>;
      final id = created['id'].toString();
      _rootFolderIdsByName[cleanName] = id;
      if (!cleanName.startsWith('CucuDrive Backups')) {
        _cachedRootFolderId = id;
      }
      return id;
    });
  }

  /// Regla única y compartida para ignorar archivos/carpetas ocultas, temporales
  /// o nombres con caracteres de ruta inseguros tanto en disco local como en Google Drive.
  /// Garantiza simetría estricta entre `_scanLocalTree` y `listRemoteTree` para que
  /// nunca se descargue un elemento oculto y luego se borre de la nube por ser ignorado en local.
  static bool isIgnoredSyncName(String name) {
    if (name.isEmpty || name == '.' || name == '..') return true;
    if (name.contains('/') || name.contains(r'\') || name.contains('\u0000')) return true;
    if (name.startsWith('.') ||
        name.startsWith('~') ||
        name.endsWith('~') ||
        name.endsWith('.cucutmp') ||
        name.endsWith('.tmp') ||
        name.endsWith('.swp') ||
        name.endsWith('.swx') ||
        name.endsWith('.part') ||
        name.endsWith('.crdownload') ||
        name.endsWith('.kdbx.lock')) {
      return true;
    }
    return false;
  }

  /// Comprueba si cualquier segmento de una ruta relativa debe ignorarse.
  static bool isIgnoredRelPath(String relPath) {
    if (relPath.isEmpty) return true;
    for (final seg in relPath.split('/')) {
      if (isIgnoredSyncName(seg)) return true;
    }
    return false;
  }

  static const String internalBackupsRootFolder = 'CucuDrive Backups';
  static const String internalVaultRootFolder = 'CucuDrive Bóveda';

  /// Indica si [remoteRootFolderName] apunta a toda «Mi unidad» (`/` o vacío).
  static bool isWholeDriveRoot(String remoteRootFolderName) {
    final clean = remoteRootFolderName.trim();
    return clean.isEmpty || clean == '/';
  }

  /// Cuando la sincronización apunta a toda «Mi unidad» (`/`), excluye automáticamente
  /// las carpetas internas (`CucuDrive Backups` y `CucuDrive Bóveda`) para evitar descargar
  /// contenedores `.cucupack` o archivos cifrados al equipo o interferir con sus motores.
  static bool isAutoProtectedBackupPath(String relPath, String remoteRootFolderName) {
    if (!isWholeDriveRoot(remoteRootFolderName)) return false;
    return isPathOmittedByList(
      relPath,
      const [internalBackupsRootFolder, internalVaultRootFolder],
    );
  }

  /// Comprueba si una ruta relativa coincide con alguna de las carpetas omitidas
  /// (ya sea la carpeta raíz en sí misma o cualquier archivo/subcarpeta dentro de ella).
  static bool isPathOmittedByList(String relPath, List<String>? omittedFolders) {
    if (omittedFolders == null || omittedFolders.isEmpty) return false;
    final cleanRel = relPath.trim().replaceAll(r'\', '/');
    final segments = cleanRel.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return false;
    final topFolder = segments.first.toLowerCase();
    for (final omitted in omittedFolders) {
      final cleanOmitted = omitted.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '').toLowerCase();
      if (cleanOmitted.isEmpty) continue;
      if (topFolder == cleanOmitted ||
          cleanRel.toLowerCase() == cleanOmitted ||
          cleanRel.toLowerCase().startsWith('$cleanOmitted/')) {
        return true;
      }
    }
    return false;
  }

  /// Comprueba si una ruta relativa coincide con algún patrón de exclusión de sincronización
  /// (extensiones `*.iso`, comodines `temp*`, nombres exactos `node_modules`/`secretos.kdbx`,
  /// o rutas relativas anidadas `Proyectos/temp/*`). Comparación insensible a mayúsculas.
  static bool isPathExcludedByPatterns(String relPath, List<String>? excludePatterns) {
    if (excludePatterns == null || excludePatterns.isEmpty) return false;
    final cleanRel = relPath.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
    if (cleanRel.isEmpty) return false;
    final lowerRel = cleanRel.toLowerCase();
    final segments = lowerRel.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return false;
    final baseName = segments.last;

    for (final rawPat in excludePatterns) {
      final pat = rawPat
          .trim()
          .replaceAll(r'\', '/')
          .replaceAll(RegExp(r'^/+|/+$'), '')
          .toLowerCase();
      if (pat.isEmpty) continue;

      final hasWildcard = pat.contains('*') || pat.contains('?');
      final hasSlash = pat.contains('/');

      if (!hasWildcard && !hasSlash) {
        if (baseName == pat || segments.contains(pat)) return true;
        continue;
      }

      if (!hasWildcard && hasSlash) {
        if (lowerRel == pat || lowerRel.startsWith('$pat/')) return true;
        continue;
      }

      // Patrón con comodines (* o ?)
      final regex = _globToRegExp(pat, hasSlash: hasSlash);
      if (hasSlash) {
        if (regex.hasMatch(lowerRel)) return true;
        var acc = '';
        for (var i = 0; i < segments.length - 1; i++) {
          acc = i == 0 ? segments[i] : '$acc/${segments[i]}';
          if (regex.hasMatch(acc)) return true;
        }
      } else {
        if (regex.hasMatch(baseName)) return true;
        for (final seg in segments) {
          if (regex.hasMatch(seg)) return true;
        }
      }
    }
    return false;
  }

  static RegExp _globToRegExp(String pattern, {required bool hasSlash}) {
    final buf = StringBuffer('^');
    var i = 0;
    while (i < pattern.length) {
      final ch = pattern[i];
      if (ch == '*') {
        if (hasSlash && i + 1 < pattern.length && pattern[i + 1] == '*') {
          buf.write('.*');
          i += 2;
          if (i < pattern.length && pattern[i] == '/') i++;
          continue;
        }
        buf.write(hasSlash ? '[^/]*' : '.*');
      } else if (ch == '?') {
        buf.write(hasSlash ? '[^/]' : '.');
      } else {
        buf.write(RegExp.escape(ch));
      }
      i++;
    }
    buf.write(r'$');
    return RegExp(buf.toString());
  }

  @override
  Future<Map<String, RemoteDriveItem>> listRemoteTree({
    required String remoteRootFolderName,
    List<String>? omittedFolders,
    List<String>? excludePatterns,
  }) async {
    final rootId = await _ensureRootSyncFolder(remoteRootFolderName);
    final rootPrefix = '${remoteRootFolderName.trim()}::';

    final result = <String, RemoteDriveItem>{};
    _folderIdByRelPath.removeWhere((k, _) => k.startsWith(rootPrefix));
    _folderIdByRelPath[_folderCacheKey(remoteRootFolderName, '')] = rootId;

    // Recorrido en anchura (BFS) en paralelo (hasta 4 lotes simultáneos de 25 carpetas)
    // consultando ÚNICAMENTE los descendientes de CucuDrive, en lugar de descargar todo
    // el Google Drive personal del usuario.
    final queue = Queue<({String id, String prefix})>()..add((id: rootId, prefix: ''));
    final wakeups = <Completer<void>>[];
    var activeWorkers = 0;
    Object? firstError;
    StackTrace? firstStack;

    void notifyWaiters() {
      while (wakeups.isNotEmpty) {
        final c = wakeups.removeLast();
        if (!c.isCompleted) c.complete();
      }
    }

    Future<void> worker() async {
      while (firstError == null) {
        if (queue.isEmpty) {
          if (activeWorkers == 0) break;
          final c = Completer<void>();
          wakeups.add(c);
          await c.future;
          continue;
        }

        final batch = <({String id, String prefix})>[];
        while (queue.isNotEmpty && batch.length < 25) {
          batch.add(queue.removeFirst());
        }
        if (batch.isEmpty) continue;

        activeWorkers++;
        try {
          final prefixById = {for (final f in batch) f.id: f.prefix};
          final parentClauses = batch.map((f) => "'${f.id}' in parents").join(' or ');
          final q = '($parentClauses) and trashed = false';

          String? pageToken;
          do {
            if (firstError != null) break;
            final params = <String, String>{
              'q': q,
              'fields': 'nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum,parents,thumbnailLink)',
              'pageSize': '1000',
            };
            if (pageToken != null) params['pageToken'] = pageToken;
            final uri = Uri.https('www.googleapis.com', '/drive/v3/files', params);
            final resp = await _withRetry(() async {
              final r = await _authedRequest((h) => _http.get(uri, headers: h));
              if (r.statusCode != 200) {
                throw _DriveHttpException(
                  r.statusCode,
                  'Error listando archivos de Drive (${r.statusCode}): ${r.body}',
                  retryAfter: _parseRetryAfter(r.headers),
                );
              }
              return r;
            });
            final data = jsonDecode(resp.body) as Map<String, dynamic>;
            final files = data['files'] as List<dynamic>? ?? const [];
            var addedSubfolders = false;
            for (final childRaw in files) {
              final child = childRaw as Map<String, dynamic>;
              final id = child['id'].toString();
              final name = child['name']?.toString() ?? id;
              final mime = child['mimeType']?.toString() ?? '';
              final isFolder = mime == 'application/vnd.google-apps.folder';
              final isGoogleNative = !isFolder && mime.startsWith('application/vnd.google-apps.');
              if (isGoogleNative) continue;
              if (isIgnoredSyncName(name)) continue;

              final parents = (child['parents'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? const [];
              final matchingParent = parents.where((p) => prefixById.containsKey(p)).firstOrNull;
              if (matchingParent == null) continue;
              final parentId = matchingParent;
              final prefix = prefixById[parentId] ?? '';
              final relPath = prefix.isEmpty ? name : '$prefix/$name';

              if (isAutoProtectedBackupPath(relPath, remoteRootFolderName) ||
                  isPathOmittedByList(relPath, omittedFolders) ||
                  isPathExcludedByPatterns(relPath, excludePatterns)) {
                continue;
              }

              final size = int.tryParse(child['size']?.toString() ?? '0') ?? 0;
              final mtime = DateTime.tryParse(child['modifiedTime']?.toString() ?? '') ?? DateTime.now();
              final md5Hex = child['md5Checksum']?.toString().toLowerCase();
              final thumb = child['thumbnailLink']?.toString();

              final item = RemoteDriveItem(
                id: id,
                name: name,
                relativePath: relPath,
                isFolder: isFolder,
                size: size,
                modifiedAt: mtime,
                md5Checksum: md5Hex,
                parentId: parentId,
                thumbnailLink: thumb,
              );
              final existing = result[relPath];
              if (existing != null) {
                onLog?.call(
                  '[DRIVE DUPLICATE] Nombre duplicado en Google Drive "$relPath" (ids: ${existing.id} y $id); conservando el más reciente.',
                );
                // Resolución determinista: preferir el más reciente (o el primero si empatan)
                // y evitar encolar dos carpetas homónimas distintas en la cola.
                if (!mtime.isAfter(existing.modifiedAt)) {
                  continue;
                }
              }

              result[relPath] = item;
              if (isFolder) {
                _folderIdByRelPath[_folderCacheKey(remoteRootFolderName, relPath)] = id;
                if (existing != null && existing.isFolder) {
                  queue.removeWhere((f) => f.id == existing.id);
                }
                queue.add((id: id, prefix: relPath));
                addedSubfolders = true;
              }
            }
            if (addedSubfolders) {
              notifyWaiters();
            }
            pageToken = data['nextPageToken']?.toString();
          } while (pageToken != null);
        } catch (e, st) {
          firstError ??= e;
          firstStack ??= st;
        } finally {
          activeWorkers--;
          notifyWaiters();
        }
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }

    _loadedTreeRoots.add(remoteRootFolderName.trim());
    return result;
  }

  @override
  Future<List<RemoteDriveItem>> listFolderChildren(
    String folderRelativePath, {
    required String remoteRootFolderName,
  }) async {
    final cleanRel = folderRelativePath.replaceAll(RegExp(r'^/+|/+$'), '');
    final rootId = await _ensureRootSyncFolder(remoteRootFolderName);
    _folderIdByRelPath[_folderCacheKey(remoteRootFolderName, '')] = rootId;

    String folderId;
    if (cleanRel.isEmpty) {
      folderId = rootId;
    } else {
      final cachedId = _folderIdByRelPath[_folderCacheKey(remoteRootFolderName, cleanRel)];
      if (cachedId != null) {
        folderId = cachedId;
      } else {
        final folder = await ensureRemoteFolder(cleanRel, remoteRootFolderName: remoteRootFolderName);
        folderId = folder.id;
      }
    }

    final q = "'$folderId' in parents and trashed = false";
    final result = <RemoteDriveItem>[];
    String? pageToken;

    do {
      final params = <String, String>{
        'q': q,
        'fields': 'nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum,parents,thumbnailLink)',
        'pageSize': '1000',
      };
      if (pageToken != null) params['pageToken'] = pageToken;
      final uri = Uri.https('www.googleapis.com', '/drive/v3/files', params);
      final resp = await _withRetry(() async {
        final r = await _authedRequest((h) => _http.get(uri, headers: h));
        if (r.statusCode != 200) {
          throw _DriveHttpException(
            r.statusCode,
            'Error listando carpeta $cleanRel en Drive (${r.statusCode}): ${r.body}',
            retryAfter: _parseRetryAfter(r.headers),
          );
        }
        return r;
      });
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final files = data['files'] as List<dynamic>? ?? const [];
      for (final childRaw in files) {
        final child = childRaw as Map<String, dynamic>;
        final id = child['id'].toString();
        final name = child['name']?.toString() ?? id;
        final mime = child['mimeType']?.toString() ?? '';
        final isFolder = mime == 'application/vnd.google-apps.folder';
        final isGoogleNative = !isFolder && mime.startsWith('application/vnd.google-apps.');
        if (isGoogleNative) continue;
        if (isIgnoredSyncName(name)) continue;

        final relPath = cleanRel.isEmpty ? name : '$cleanRel/$name';
        final size = int.tryParse(child['size']?.toString() ?? '0') ?? 0;
        final mtime = DateTime.tryParse(child['modifiedTime']?.toString() ?? '') ?? DateTime.now();
        final md5Hex = child['md5Checksum']?.toString().toLowerCase();
        final thumb = child['thumbnailLink']?.toString();

        final item = RemoteDriveItem(
          id: id,
          name: name,
          relativePath: relPath,
          isFolder: isFolder,
          size: size,
          modifiedAt: mtime,
          md5Checksum: md5Hex,
          parentId: folderId,
          thumbnailLink: thumb,
        );
        result.add(item);
        if (isFolder) {
          _folderIdByRelPath[_folderCacheKey(remoteRootFolderName, relPath)] = id;
        }
      }
      pageToken = data['nextPageToken']?.toString();
    } while (pageToken != null);

    return result;
  }

  @override
  Future<RemoteDriveItem> ensureRemoteFolder(
    String relativePath, {
    required String remoteRootFolderName,
  }) async {
    final rootId = await _ensureRootSyncFolder(remoteRootFolderName);
    final rootClean = remoteRootFolderName.trim();
    _folderIdByRelPath[_folderCacheKey(remoteRootFolderName, '')] = rootId;

    final segments = relativePath.split('/').where((s) => s.isNotEmpty).toList();
    var currentRel = '';
    var parentId = rootId;

    for (final seg in segments) {
      currentRel = currentRel.isEmpty ? seg : '$currentRel/$seg';
      final cacheKey = _folderCacheKey(remoteRootFolderName, currentRel);
      final cachedId = _folderIdByRelPath[cacheKey];
      if (cachedId != null) {
        parentId = cachedId;
        continue;
      }

      final relKey = cacheKey;
      final currentParentId = parentId;
      final inFlight = _folderEnsureInFlight.putIfAbsent(relKey, () async {
        try {
          return await _withRetry(() async {
            if (!_loadedTreeRoots.contains(rootClean) || !_folderIdByRelPath.containsKey(relKey)) {
              final escaped = escapeDriveQueryValue(seg);
              final q =
                  "name = '$escaped' and '$currentParentId' in parents and mimeType = 'application/vnd.google-apps.folder'";
              final searchUri = Uri.https('www.googleapis.com', '/drive/v3/files', {
                'q': q,
                'fields': 'files(id,name,modifiedTime,trashed)',
                'pageSize': '5',
                'supportsAllDrives': 'true',
                'includeItemsFromAllDrives': 'true',
              });
              final searchResp = await _authedRequest((h) => _http.get(searchUri, headers: h));
              if (searchResp.statusCode == 200) {
                final files = (jsonDecode(searchResp.body) as Map<String, dynamic>)['files']
                        as List<dynamic>? ??
                    [];
                if (files.isNotEmpty) {
                  // Preferir carpeta activa (no en papelera) si existe alguna
                  final existing = files
                      .cast<Map<String, dynamic>>()
                      .firstWhere((f) => f['trashed'] != true, orElse: () => files.first as Map<String, dynamic>);
                  final id = existing['id'].toString();
                  final isTrashed = existing['trashed'] == true;
                  if (isTrashed) {
                    try {
                      await _authedRequest(
                        (h) => _http.patch(
                          Uri.https('www.googleapis.com', '/drive/v3/files/$id', {'supportsAllDrives': 'true'}),
                          headers: {...h, 'Content-Type': 'application/json; charset=UTF-8'},
                          body: jsonEncode({'trashed': false}),
                        ),
                      );
                    } catch (_) {}
                  }
                  _folderIdByRelPath[relKey] = id;
                  return id;
                }
              } else {
                throw _DriveHttpException(
                  searchResp.statusCode,
                  'Error buscando carpeta $relKey en Drive (${searchResp.statusCode}): ${searchResp.body}',
                  retryAfter: _parseRetryAfter(searchResp.headers),
                );
              }
            }

            // Crear carpeta en Drive
            final createResp = await _authedRequest(
              (h) => _http.post(
                Uri.https('www.googleapis.com', '/drive/v3/files', {'fields': 'id,name,modifiedTime'}),
                headers: {...h, 'Content-Type': 'application/json; charset=UTF-8'},
                body: jsonEncode({
                  'name': seg,
                  'mimeType': 'application/vnd.google-apps.folder',
                  'parents': [currentParentId],
                }),
              ),
            );
            if (createResp.statusCode != 200) {
              throw _DriveHttpException(
                createResp.statusCode,
                'Error creando carpeta $relKey en Drive: ${createResp.body}',
                retryAfter: _parseRetryAfter(createResp.headers),
              );
            }
            final created = jsonDecode(createResp.body) as Map<String, dynamic>;
            final id = created['id'].toString();
            _folderIdByRelPath[relKey] = id;
            return id;
          });
        } finally {
          _folderEnsureInFlight.remove(relKey);
        }
      });
      parentId = await inFlight;
    }

    return RemoteDriveItem(
      id: parentId,
      name: segments.isEmpty ? remoteRootFolderName : segments.last,
      relativePath: relativePath,
      isFolder: true,
      size: 0,
      modifiedAt: DateTime.now(),
    );
  }

  bool _isRetryableError(Object e) {
    if (e is OAuthTokenExpiredException || e is DriveItemNotFoundException) {
      return false;
    }
    if (e is _DriveHttpException) {
      if (e.statusCode == 400 || e.statusCode == 404 || e.statusCode == 410 || e.statusCode == 401) {
        return false;
      }
      if (e.statusCode == 403) {
        final lower = e.body.toLowerCase();
        return lower.contains('ratelimitexceeded') ||
            lower.contains('userratelimitexceeded') ||
            lower.contains('sharingratelimitexceeded') ||
            lower.contains('backenderror');
      }
      return e.statusCode == 408 || e.statusCode == 429 || e.statusCode >= 500;
    }
    final s = e.toString();
    if (s.contains('(404)') || s.contains('(410)') || s.contains('invalid_grant')) {
      return false;
    }
    return true;
  }

  Future<T> _withRetry<T>(Future<T> Function() action, {int maxAttempts = 5}) async {
    var attempt = 0;
    while (true) {
      attempt++;
      try {
        return await action();
      } catch (e) {
        if (!_isRetryableError(e) || attempt >= maxAttempts) {
          rethrow;
        }
        Duration wait;
        if (e is _DriveHttpException && e.retryAfter != null) {
          wait = e.retryAfter!;
        } else {
          final baseMs = 800 * (1 << (attempt - 1));
          final jitterMs = DateTime.now().microsecondsSinceEpoch % 350;
          wait = Duration(milliseconds: (baseMs + jitterMs).clamp(500, 16000));
        }
        await Future<void>.delayed(wait);
      }
    }
  }

  String _guessMimeType(String name) {
    final ext = p.extension(name).toLowerCase();
    switch (ext) {
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.png':
        return 'image/png';
      case '.gif':
        return 'image/gif';
      case '.webp':
        return 'image/webp';
      case '.heic':
        return 'image/heic';
      case '.mp4':
        return 'video/mp4';
      case '.mov':
        return 'video/quicktime';
      case '.mkv':
        return 'video/x-matroska';
      case '.avi':
        return 'video/x-msvideo';
      case '.pdf':
        return 'application/pdf';
      case '.txt':
        return 'text/plain';
      case '.json':
        return 'application/json';
      case '.zip':
        return 'application/zip';
      default:
        return 'application/octet-stream';
    }
  }

  @override
  Future<RemoteDriveItem> uploadFile({
    required File localFile,
    required String relativePath,
    String? existingDriveId,
    required String remoteRootFolderName,
    bool skipRemoteExistenceCheck = false,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    var uploadAttempt = 0;
    return _withRetry(() async {
      uploadAttempt++;
      final fileName = p.basename(relativePath);
      final dirRel = p.posix.dirname(relativePath);
      final parentRel = dirRel == '.' ? '' : dirRel;

      String parentId;
      if (parentRel.isEmpty) {
        parentId = await _ensureRootSyncFolder(remoteRootFolderName);
      } else {
        final cachedParentId = _folderIdByRelPath[_folderCacheKey(remoteRootFolderName, parentRel)];
        if (cachedParentId != null) {
          parentId = cachedParentId;
        } else {
          final folder =
              await ensureRemoteFolder(parentRel, remoteRootFolderName: remoteRootFolderName);
          parentId = folder.id;
        }
      }

      var stat = await localFile.stat();
      var totalBytes = stat.size;

      // En Android, si un archivo de cámara recién creado (<= 10s) tiene 0 bytes,
      // esperamos brevemente a que el hardware termine de escribir el búfer JPEG.
      // En escritorio o para archivos normales, un archivo de 0 bytes es completamente
      // legítimo (p. ej. .gitkeep, sesiones web, ficheros vacíos) y se sube normalmente a Google Drive.
      final now = DateTime.now();
      if (Platform.isAndroid &&
          now.difference(stat.modified).inSeconds.abs() <= 10 &&
          totalBytes == 0) {
        var prevSize = totalBytes;
        for (var i = 0; i < 6; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          stat = await localFile.stat();
          totalBytes = stat.size;
          if (totalBytes > 0 && totalBytes == prevSize) break;
          prevSize = totalBytes;
        }
      }

      final mime = _guessMimeType(fileName);
      final mtimeIso = stat.modified.toUtc().toIso8601String();

      // Comprobar si el targetFileId conocido sigue activo (no en papelera ni eliminado).
      // Si el llamador acaba de verificar el árbol remoto en esta misma pasada (skipRemoteExistenceCheck)
      // y es el primer intento, evitamos peticiones GET redundantes.
      var targetFileId = existingDriveId;
      final shouldCheckRemote = !skipRemoteExistenceCheck || uploadAttempt > 1;
      if (shouldCheckRemote && targetFileId != null && targetFileId.isNotEmpty) {
        final chkResp = await _authedRequest(
          (h) => _http.get(
            Uri.https('www.googleapis.com', '/drive/v3/files/$targetFileId', {'fields': 'id,trashed'}),
            headers: h,
          ),
          timeout: const Duration(seconds: 15),
        );
        if (chkResp.statusCode == 200) {
          final data = jsonDecode(chkResp.body) as Map<String, dynamic>;
          if (data['trashed'] == true) {
            targetFileId = null;
          }
        } else if (chkResp.statusCode == 404 || chkResp.statusCode == 410) {
          targetFileId = null;
        } else {
          throw _DriveHttpException(
            chkResp.statusCode,
            'Error comprobando archivo remoto $targetFileId (${chkResp.statusCode}): ${chkResp.body}',
            retryAfter: _parseRetryAfter(chkResp.headers),
          );
        }
      }

      if (shouldCheckRemote && (targetFileId == null || targetFileId.isEmpty)) {
        final escaped = escapeDriveQueryValue(fileName);
        final q =
            "name = '$escaped' and '$parentId' in parents and mimeType != 'application/vnd.google-apps.folder' and trashed = false";
        final searchUri = Uri.https('www.googleapis.com', '/drive/v3/files', {
          'q': q,
          'fields': 'files(id,name,mimeType,size,modifiedTime)',
          'pageSize': '10',
        });
        final searchResp = await _authedRequest(
          (h) => _http.get(searchUri, headers: h),
          timeout: const Duration(seconds: 20),
        );
        if (searchResp.statusCode == 200) {
          final data = jsonDecode(searchResp.body) as Map<String, dynamic>;
          final files = (data['files'] as List<dynamic>? ?? [])
              .cast<Map<String, dynamic>>()
              .where((f) {
            final m = f['mimeType']?.toString() ?? '';
            return !m.startsWith('application/vnd.google-apps.');
          }).toList();
          if (files.isNotEmpty) {
            // Reutilizar el archivo existente en Drive sin enviar otros duplicados del usuario a la papelera
            targetFileId = files.first['id'].toString();
          }
        } else {
          throw _DriveHttpException(
            searchResp.statusCode,
            'Error buscando archivo existente $relativePath (${searchResp.statusCode}): ${searchResp.body}',
            retryAfter: _parseRetryAfter(searchResp.headers),
          );
        }
      }

      // Ruta rápida multipart para archivos pequeños (≤ 2 MiB): envía metadatos + binario en
      // una única petición HTTP en vez de iniciar sesión resumable + PUT (hasta 3× más rápido).
      const multipartLimitBytes = 2 * 1024 * 1024;
      final sessions = _loadSessions();
      final savedSession = sessions[relativePath] as Map<String, dynamic>?;
      if (totalBytes > 0 && totalBytes <= multipartLimitBytes && savedSession == null) {
        final fileBytes = await localFile.readAsBytes();
        if (fileBytes.length != totalBytes) {
          throw Exception(
            'El archivo local $relativePath cambió de tamaño al leerlo (${fileBytes.length} de $totalBytes bytes).',
          );
        }
        onProgress?.call(0, totalBytes);
        final boundary = 'cucudrive_mp_${DateTime.now().microsecondsSinceEpoch}';
        final isPatch = targetFileId != null && targetFileId.isNotEmpty;

        Uint8List buildMultipartBody({required String targetParentId, required bool patchMode}) {
          final meta = patchMode
              ? {'name': fileName, 'modifiedTime': mtimeIso}
              : {'name': fileName, 'parents': [targetParentId], 'modifiedTime': mtimeIso};
          final bb = BytesBuilder(copy: false)
            ..add(utf8.encode('--$boundary\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n'))
            ..add(utf8.encode(jsonEncode(meta)))
            ..add(utf8.encode('\r\n--$boundary\r\nContent-Type: $mime\r\n\r\n'))
            ..add(fileBytes)
            ..add(utf8.encode('\r\n--$boundary--'));
          return bb.takeBytes();
        }

        Future<http.Response> sendMultipart({required String? fileId, required String targetParentId}) {
          final patchMode = fileId != null && fileId.isNotEmpty;
          final bodyBytes = buildMultipartBody(targetParentId: targetParentId, patchMode: patchMode);
          final uri = patchMode
              ? Uri.https('www.googleapis.com', '/upload/drive/v3/files/$fileId', {
                  'uploadType': 'multipart',
                  'fields': 'id,name,size,modifiedTime,md5Checksum,thumbnailLink',
                })
              : Uri.https('www.googleapis.com', '/upload/drive/v3/files', {
                  'uploadType': 'multipart',
                  'fields': 'id,name,size,modifiedTime,md5Checksum,thumbnailLink',
                });
          return _authedRequest(
            (h) => patchMode
                ? _http.patch(
                    uri,
                    headers: {
                      ...h,
                      'Content-Type': 'multipart/related; boundary=$boundary',
                      'Content-Length': '${bodyBytes.length}',
                    },
                    body: bodyBytes,
                  )
                : _http.post(
                    uri,
                    headers: {
                      ...h,
                      'Content-Type': 'multipart/related; boundary=$boundary',
                      'Content-Length': '${bodyBytes.length}',
                    },
                    body: bodyBytes,
                  ),
            timeout: const Duration(seconds: 60),
          );
        }

        var mpResp = await sendMultipart(fileId: targetFileId, targetParentId: parentId);
        if (isPatch && (mpResp.statusCode == 404 || mpResp.statusCode == 410)) {
          targetFileId = null;
          mpResp = await sendMultipart(fileId: null, targetParentId: parentId);
        } else if (!isPatch && (mpResp.statusCode == 403 || mpResp.statusCode == 404)) {
          _folderIdByRelPath.remove(_folderCacheKey(remoteRootFolderName, parentRel));
          final freshFolder =
              await ensureRemoteFolder(parentRel, remoteRootFolderName: remoteRootFolderName);
          parentId = freshFolder.id;
          mpResp = await sendMultipart(fileId: null, targetParentId: parentId);
        }

        if (mpResp.statusCode != 200 && mpResp.statusCode != 201) {
          throw _DriveHttpException(
            mpResp.statusCode,
            'Error subiendo multipart $relativePath (${mpResp.statusCode}): ${mpResp.body}',
            retryAfter: _parseRetryAfter(mpResp.headers),
          );
        }
        onProgress?.call(totalBytes, totalBytes);
        final data = jsonDecode(mpResp.body) as Map<String, dynamic>;
        return RemoteDriveItem(
          id: data['id'].toString(),
          name: data['name']?.toString() ?? fileName,
          relativePath: relativePath,
          isFolder: false,
          size: int.tryParse(data['size']?.toString() ?? '$totalBytes') ?? totalBytes,
          modifiedAt: DateTime.tryParse(data['modifiedTime']?.toString() ?? '') ?? stat.modified,
          md5Checksum: data['md5Checksum']?.toString().toLowerCase(),
          parentId: parentId,
          thumbnailLink: data['thumbnailLink']?.toString(),
        );
      }

      // Subida mediante Google Drive Resumable Upload API con persistencia de sesión:
      // Si la aplicación se cierra, mata o reinicia a mitad de la subida de un archivo grande,
      // la sesión se recupera desde disco y Google Drive informa del último byte recibido (HTTP 308).
      Uri? sessionUri;
      int resumeStart = 0;

      if (savedSession != null) {
        final savedUriStr = savedSession['sessionUri']?.toString() ?? '';
        final savedSize = savedSession['fileSize'] as int?;
        final savedMtime = savedSession['mtimeMs'] as int?;
        final savedStartedMs = savedSession['startedAtMs'] as int? ?? 0;
        final nowMs = DateTime.now().millisecondsSinceEpoch;

        // Las sesiones de Google Drive expiran a los 7 días. Usamos 5 días de margen.
        final isSessionFresh = (nowMs - savedStartedMs) < (5 * 24 * 3600 * 1000);
        final isSameFile = (savedSize == totalBytes) &&
            (savedMtime != null && (savedMtime - stat.modified.millisecondsSinceEpoch).abs() < 1000);

        if (savedUriStr.isNotEmpty && isSessionFresh && isSameFile && totalBytes > 0) {
          final candidateUri = Uri.tryParse(savedUriStr);
          if (candidateUri != null) {
            try {
              final statusResp = await _http.put(
                candidateUri,
                headers: {
                  'Content-Range': 'bytes */$totalBytes',
                  'Content-Length': '0',
                },
              ).timeout(const Duration(seconds: 25));

              if (statusResp.statusCode == 308) {
                final rangeHeader = statusResp.headers['range'];
                if (rangeHeader != null) {
                  final match = RegExp(r'bytes=0-(\d+)').firstMatch(rangeHeader);
                  if (match != null) {
                    final confirmedByte = int.parse(match.group(1)!);
                    resumeStart = confirmedByte + 1;
                    sessionUri = candidateUri;
                    onLog?.call(
                        '[RESUME] Reanudando subida previa de $relativePath desde byte $resumeStart de $totalBytes (${((resumeStart / totalBytes) * 100).toStringAsFixed(1)}%)');
                  }
                } else {
                  resumeStart = 0;
                  sessionUri = candidateUri;
                }
              } else if (statusResp.statusCode == 200 || statusResp.statusCode == 201) {
                sessions.remove(relativePath);
                _saveSessions(sessions);
                final data = jsonDecode(statusResp.body) as Map<String, dynamic>;
                return RemoteDriveItem(
                  id: data['id'].toString(),
                  name: data['name']?.toString() ?? fileName,
                  relativePath: relativePath,
                  isFolder: false,
                  size: int.tryParse(data['size']?.toString() ?? '$totalBytes') ?? totalBytes,
                  modifiedAt: DateTime.tryParse(data['modifiedTime']?.toString() ?? '') ?? stat.modified,
                  md5Checksum: data['md5Checksum']?.toString().toLowerCase(),
                  parentId: parentId,
                  thumbnailLink: data['thumbnailLink']?.toString(),
                );
              } else {
                sessions.remove(relativePath);
                _saveSessions(sessions);
              }
            } catch (_) {
              sessions.remove(relativePath);
              _saveSessions(sessions);
            }
          }
        } else {
          sessions.remove(relativePath);
          _saveSessions(sessions);
        }
      }

      if (sessionUri == null && targetFileId != null && targetFileId.isNotEmpty) {
        final initUri =
            Uri.https('www.googleapis.com', '/upload/drive/v3/files/$targetFileId', {
          'uploadType': 'resumable',
          'fields': 'id,name,size,modifiedTime,md5Checksum,thumbnailLink',
        });
        final initResp = await _authedRequest(
          (h) => _http.patch(
            initUri,
            headers: {
              ...h,
              'Content-Type': 'application/json; charset=UTF-8',
              'X-Upload-Content-Type': mime,
              'X-Upload-Content-Length': '$totalBytes',
            },
            body: jsonEncode({
              'name': fileName,
              'modifiedTime': mtimeIso,
            }),
          ),
          timeout: const Duration(seconds: 35),
        );

        if (initResp.statusCode == 200) {
          final loc = initResp.headers['location'];
          if (loc != null && loc.isNotEmpty) {
            sessionUri = Uri.parse(loc);
          }
        } else if (initResp.statusCode == 404 || initResp.statusCode == 410) {
          // El archivo fue eliminado entre tanto en Drive -> crear uno nuevo con POST
          targetFileId = null;
        } else {
          // Error transitorio (429/5xx/etc.): NO caer a POST (crearía duplicado); reintentar PATCH
          throw _DriveHttpException(
            initResp.statusCode,
            'Error iniciando PATCH resumable de $relativePath (${initResp.statusCode}): ${initResp.body}',
            retryAfter: _parseRetryAfter(initResp.headers),
          );
        }
      }

      // Si no existía o el archivo devolvió 404/410, creamos un archivo nuevo con POST
      if (sessionUri == null) {
        final initUri = Uri.https('www.googleapis.com', '/upload/drive/v3/files', {
          'uploadType': 'resumable',
          'fields': 'id,name,size,modifiedTime,md5Checksum,thumbnailLink',
        });
        final initResp = await _authedRequest(
          (h) => _http.post(
            initUri,
            headers: {
              ...h,
              'Content-Type': 'application/json; charset=UTF-8',
              'X-Upload-Content-Type': mime,
              'X-Upload-Content-Length': '$totalBytes',
            },
            body: jsonEncode({
              'name': fileName,
              'parents': [parentId],
              'modifiedTime': mtimeIso,
            }),
          ),
          timeout: const Duration(seconds: 35),
        );

        if (initResp.statusCode == 403 || initResp.statusCode == 404) {
          // Si la carpeta destino está en la papelera o fue movida en Google Drive,
          // invalidar caché, asegurar de nuevo la ruta (lo que des-papeliza la carpeta si estaba en papelera)
          // y reintentar de inmediato la subida.
          _folderIdByRelPath.remove(_folderCacheKey(remoteRootFolderName, parentRel));
          final freshFolder =
              await ensureRemoteFolder(parentRel, remoteRootFolderName: remoteRootFolderName);
          parentId = freshFolder.id;
          final retryResp = await _authedRequest(
            (h) => _http.post(
              initUri,
              headers: {
                ...h,
                'Content-Type': 'application/json; charset=UTF-8',
                'X-Upload-Content-Type': mime,
                'X-Upload-Content-Length': '$totalBytes',
              },
              body: jsonEncode({
                'name': fileName,
                'parents': [parentId],
                'modifiedTime': mtimeIso,
              }),
            ),
            timeout: const Duration(seconds: 35),
          );
          if (retryResp.statusCode == 200) {
            final loc = retryResp.headers['location'];
            if (loc != null && loc.isNotEmpty) {
              sessionUri = Uri.parse(loc);
            }
          } else {
            throw _DriveHttpException(
              retryResp.statusCode,
              'Error iniciando sesión de subida de $relativePath tras reintento de carpeta (${retryResp.statusCode}): ${retryResp.body}',
              retryAfter: _parseRetryAfter(retryResp.headers),
            );
          }
        } else if (initResp.statusCode != 200) {
          throw _DriveHttpException(
            initResp.statusCode,
            'Error iniciando sesión de subida de $relativePath (${initResp.statusCode}): ${initResp.body}',
            retryAfter: _parseRetryAfter(initResp.headers),
          );
        } else {
          final loc = initResp.headers['location'];
          if (loc == null || loc.isEmpty) {
            throw Exception('No se recibió cabecera Location para subida de $relativePath');
          }
          sessionUri = Uri.parse(loc);
        }
      }

      if (sessionUri == null) {
        throw Exception('No se recibió URL de sesión válida para subida de $relativePath');
      }
      final uploadSessionUri = sessionUri;

      // Persistir la sesión activa inmediatamente para reanudación tras cierre o fallo
      if (totalBytes > 0) {
        final sMap = _loadSessions();
        sMap[relativePath] = {
          'sessionUri': uploadSessionUri.toString(),
          'fileSize': totalBytes,
          'mtimeMs': stat.modified.millisecondsSinceEpoch,
          'startedAtMs': DateTime.now().millisecondsSinceEpoch,
        };
        _saveSessions(sMap);
      }

      // Subida mediante Google Drive Resumable Upload por bloques (chunks de múltiplos de 256 KiB):
      // 1. Memoria acotada: solo retiene en memoria RAM el bloque actual (8 a 16 MiB en lugar de gigabytes).
      // 2. Progreso verídico: cada bloque solo se notifica cuando Google Drive responde con HTTP 308 (confirmación real).
      // 3. Reanudación robusta: ante cortes de red o microdesconexiones en archivos grandes (ISOs, vídeos),
      //    consulta a Google Drive el rango con 'bytes */total' y continúa exactamente donde se quedó.
      // 4. Archivos pequeños (<= 8 MiB): se envían en un único bloque directo (1 sola petición HTTP, latencia óptima).
      if (totalBytes == 0) {
        onProgress?.call(0, 0);
        final resp = await _http.put(
          uploadSessionUri,
          headers: {
            'Content-Type': mime,
            'Content-Length': '0',
            'Content-Range': 'bytes */0',
          },
        ).timeout(const Duration(seconds: 35));

        if (resp.statusCode != 200 && resp.statusCode != 201) {
          throw Exception(
              'Error subiendo archivo vacío $relativePath (${resp.statusCode}): ${resp.body}');
        }
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        onProgress?.call(0, 0);
        return RemoteDriveItem(
          id: data['id'].toString(),
          name: data['name']?.toString() ?? fileName,
          relativePath: relativePath,
          isFolder: false,
          size: 0,
          modifiedAt: DateTime.tryParse(data['modifiedTime']?.toString() ?? '') ?? stat.modified,
          md5Checksum: data['md5Checksum']?.toString().toLowerCase(),
          parentId: parentId,
          thumbnailLink: data['thumbnailLink']?.toString(),
        );
      }

      // Tamaño de bloque adaptativo alineado con múltiplos de 256 KiB:
      // - Si <= 8 MiB: se envía en 1 único bloque final (sin fragmentar).
      // - Si < 128 MiB: bloques de 8 MiB (32 * 256 KiB).
      // - Si >= 128 MiB: bloques de 16 MiB (64 * 256 KiB).
      final int chunkSize;
      if (totalBytes <= 8 * 1024 * 1024) {
        chunkSize = totalBytes;
      } else if (totalBytes < 128 * 1024 * 1024) {
        chunkSize = 8 * 1024 * 1024;
      } else {
        chunkSize = 16 * 1024 * 1024;
      }

      onProgress?.call(resumeStart, totalBytes);
      final raf = await localFile.open(mode: FileMode.read);
      http.Response? finalResponse;

      try {
        var currentStart = resumeStart;
        var consecutiveRetries = 0;
        const maxRetries = 5;

        while (currentStart < totalBytes) {
          var end = currentStart + chunkSize - 1;
          if (end >= totalBytes - 1) {
            end = totalBytes - 1;
          }
          final length = end - currentStart + 1;
          final isLastChunk = (end == totalBytes - 1);

          await raf.setPosition(currentStart);
          final chunkBytes = await raf.read(length);
          if (chunkBytes.length != length) {
            clearUploadSession(relativePath);
            throw Exception(
              'El archivo local $relativePath cambió de tamaño durante la subida (leídos ${chunkBytes.length} de $length bytes).',
            );
          }

          try {
            // El último bloque puede tardar varios minutos en archivos grandes mientras
            // Google Drive calcula el hash MD5 en sus servidores y consolida los metadatos.
            final timeout = Duration(minutes: isLastChunk ? 15 : 5);
            final resp = await _http.put(
              uploadSessionUri,
              headers: {
                'Content-Type': mime,
                'Content-Length': '$length',
                'Content-Range': 'bytes $currentStart-$end/$totalBytes',
              },
              body: chunkBytes,
            ).timeout(timeout);

            consecutiveRetries = 0;

            if (resp.statusCode == 200 || resp.statusCode == 201) {
              finalResponse = resp;
              currentStart = totalBytes;
              onProgress?.call(totalBytes, totalBytes);
              break;
            } else if (resp.statusCode == 308) {
              final rangeHeader = resp.headers['range'];
              var confirmedEnd = end;
              if (rangeHeader != null) {
                final match = RegExp(r'bytes=0-(\d+)').firstMatch(rangeHeader);
                if (match != null) {
                  confirmedEnd = int.parse(match.group(1)!);
                }
              }
              currentStart = confirmedEnd + 1;
              onProgress?.call(currentStart, totalBytes);
              if (currentStart >= totalBytes && isLastChunk) {
                break;
              }
            } else if (resp.statusCode == 404 || resp.statusCode == 410) {
              // Sesión resumable caducada/cancelada por Google: descartar de inmediato para reiniciar limpia
              clearUploadSession(relativePath);
              throw Exception(
                'Sesión resumable expirada para $relativePath (${resp.statusCode}); reiniciando subida.',
              );
            } else {
              throw _DriveHttpException(
                resp.statusCode,
                resp.body,
                retryAfter: _parseRetryAfter(resp.headers),
              );
            }
          } catch (e) {
            // Si la sesión expiró (404/410), salir del bucle de chunks de inmediato para crear nueva sesión
            if (e.toString().contains('Sesión resumable expirada')) {
              rethrow;
            }
            consecutiveRetries++;
            if (consecutiveRetries > maxRetries) {
              throw Exception('Error subiendo bloque de $relativePath ($currentStart-$end): $e');
            }
            final retryDelay = (e is _DriveHttpException && e.retryAfter != null)
                ? e.retryAfter!
                : Duration(seconds: 1 << (consecutiveRetries - 1));
            await Future.delayed(retryDelay);

            // Consultar a Google Drive qué rango real tiene almacenado para reanudar sin retransmitir
            try {
              final statusResp = await _http.put(
                uploadSessionUri,
                headers: {
                  'Content-Range': 'bytes */$totalBytes',
                  'Content-Length': '0',
                },
              ).timeout(const Duration(seconds: 25));

              if (statusResp.statusCode == 200 || statusResp.statusCode == 201) {
                finalResponse = statusResp;
                currentStart = totalBytes;
                onProgress?.call(totalBytes, totalBytes);
                break;
              } else if (statusResp.statusCode == 308) {
                final rangeHeader = statusResp.headers['range'];
                if (rangeHeader != null) {
                  final match = RegExp(r'bytes=0-(\d+)').firstMatch(rangeHeader);
                  if (match != null) {
                    final confirmedEnd = int.parse(match.group(1)!);
                    currentStart = confirmedEnd + 1;
                    onProgress?.call(currentStart, totalBytes);
                  }
                }
              } else if (statusResp.statusCode == 404 || statusResp.statusCode == 410) {
                clearUploadSession(relativePath);
                throw Exception(
                  'Sesión resumable expirada para $relativePath (${statusResp.statusCode}); reiniciando subida.',
                );
              }
            } catch (statusErr) {
              if (statusErr.toString().contains('Sesión resumable expirada')) {
                rethrow;
              }
            }
          }
        }
      } finally {
        await raf.close();
      }

      if (finalResponse == null) {
        // En caso de que se hayan subido todos los bloques pero Google Drive aún no haya retornado el JSON final:
        final statusResp = await _http.put(
          uploadSessionUri,
          headers: {
            'Content-Range': 'bytes */$totalBytes',
            'Content-Length': '0',
          },
        ).timeout(const Duration(minutes: 5));

        if (statusResp.statusCode == 200 || statusResp.statusCode == 201) {
          finalResponse = statusResp;
        } else {
          throw Exception(
              'Subida de $relativePath finalizada pero no se recibió confirmación de Google Drive (${statusResp.statusCode}): ${statusResp.body}');
        }
      }

      final bodyStr = finalResponse.body;
      if (finalResponse.statusCode != 200 && finalResponse.statusCode != 201) {
        throw Exception(
            'Error subiendo contenido de $relativePath (${finalResponse.statusCode}): $bodyStr');
      }
      final data = jsonDecode(bodyStr) as Map<String, dynamic>;

      // Limpiar la sesión persistida ya que el archivo fue subido con éxito
      final sMap = _loadSessions();
      if (sMap.containsKey(relativePath)) {
        sMap.remove(relativePath);
        _saveSessions(sMap);
      }
      return RemoteDriveItem(
        id: data['id'].toString(),
        name: data['name']?.toString() ?? fileName,
        relativePath: relativePath,
        isFolder: false,
        size: int.tryParse(data['size']?.toString() ?? '$totalBytes') ?? totalBytes,
        modifiedAt: DateTime.tryParse(data['modifiedTime']?.toString() ?? '') ?? stat.modified,
        md5Checksum: data['md5Checksum']?.toString().toLowerCase(),
        parentId: parentId,
        thumbnailLink: data['thumbnailLink']?.toString(),
      );
    });
  }

  @override
  Future<void> downloadFile({
    required String driveFileId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    await _withRetry(() async {
      final uri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId', {
        'alt': 'media',
      });
      var headers = await _authHeaders();
      var req = http.Request('GET', uri)..headers.addAll(headers);
      var streamedResp = await _http.send(req).timeout(const Duration(seconds: 35));
      if (streamedResp.statusCode == 401 && tokens.refreshToken.isNotEmpty) {
        unawaited(streamedResp.stream.drain<void>().catchError((_) {}));
        headers = await _authHeaders(forceRefresh: true);
        req = http.Request('GET', uri)..headers.addAll(headers);
        streamedResp = await _http.send(req).timeout(const Duration(seconds: 35));
      }
      if (streamedResp.statusCode == 404 || streamedResp.statusCode == 410) {
        unawaited(streamedResp.stream.drain<void>().catchError((_) {}));
        throw DriveItemNotFoundException(driveFileId);
      }
      if (streamedResp.statusCode != 200) {
        final errBody = await streamedResp.stream
            .bytesToString()
            .timeout(const Duration(seconds: 10), onTimeout: () => '');
        throw _DriveHttpException(
          streamedResp.statusCode,
          'Error descargando archivo $driveFileId (${streamedResp.statusCode}): $errBody',
          retryAfter: _parseRetryAfter(streamedResp.headers),
        );
      }

      final totalBytes = streamedResp.contentLength ?? expectedSize ?? 0;
      await targetFile.parent.create(recursive: true);
      final tmp = File('${targetFile.path}.cucutmp');
      final sink = tmp.openWrite();

      var received = 0;
      var lastReportMs = 0;
      onProgress?.call(0, totalBytes);

      try {
        await for (final chunk in streamedResp.stream.timeout(
          const Duration(seconds: 90),
          onTimeout: (sinkCtrl) => sinkCtrl.addError(
            TimeoutException('Timeout de inactividad descargando $driveFileId'),
          ),
        )) {
          sink.add(chunk);
          received += chunk.length;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastReportMs >= 180 || (totalBytes > 0 && received == totalBytes)) {
            lastReportMs = nowMs;
            onProgress?.call(received, totalBytes > 0 ? totalBytes : received);
          }
        }
        await sink.flush();
      } catch (_) {
        try {
          await sink.close();
        } catch (_) {}
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
        rethrow;
      }
      await sink.close();

      // Control de integridad: verificar tamaño descargado antes de reemplazar el archivo final
      final expected = streamedResp.contentLength ?? expectedSize;
      if (expected != null && expected > 0 && received != expected) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
        throw Exception(
          'Error de integridad al descargar $driveFileId: se recibieron $received bytes de $expected esperados.',
        );
      }

      await tmp.rename(targetFile.path);
    });
  }

  @override
  Future<List<DriveFileRevision>> listFileRevisions(String driveFileId) async {
    final revisions = <DriveFileRevision>[];
    String? pageToken;

    do {
      final query = <String, String>{
        'fields':
            'nextPageToken,revisions(id,modifiedTime,size,keepForever,md5Checksum,originalFilename,mimeType,lastModifyingUser(displayName,emailAddress))',
        'pageSize': '100',
        if (pageToken != null && pageToken.isNotEmpty) 'pageToken': pageToken,
      };
      final uri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId/revisions', query);
      final body = await _withRetry(() async {
        final resp = await _authedRequest(
          (h) => _http.get(uri, headers: h),
          timeout: const Duration(seconds: 30),
        );
        if (resp.statusCode == 404 || resp.statusCode == 410) {
          throw DriveItemNotFoundException(driveFileId);
        }
        if (resp.statusCode == 403 || resp.statusCode == 400) {
          throw Exception(
            'Google Drive no permite consultar el historial de versiones de este archivo (HTTP ${resp.statusCode}).',
          );
        }
        if (resp.statusCode != 200) {
          throw _DriveHttpException(
            resp.statusCode,
            'Error consultando revisiones de $driveFileId (${resp.statusCode}): ${resp.body}',
            retryAfter: _parseRetryAfter(resp.headers),
          );
        }
        return jsonDecode(resp.body) as Map<String, dynamic>;
      });

      final items = (body['revisions'] as List<dynamic>? ?? const []);
      for (final raw in items) {
        if (raw is! Map<String, dynamic>) continue;
        final id = raw['id'] as String?;
        if (id == null || id.isEmpty) continue;
        final modRaw = raw['modifiedTime'] as String?;
        final modAt = DateTime.tryParse(modRaw ?? '') ?? DateTime.now().toUtc();
        final sizeRaw = raw['size'];
        final size = sizeRaw is int
            ? sizeRaw
            : (sizeRaw is String ? int.tryParse(sizeRaw) ?? 0 : 0);
        final user = raw['lastModifyingUser'] is Map<String, dynamic>
            ? raw['lastModifyingUser'] as Map<String, dynamic>
            : null;
        revisions.add(
          DriveFileRevision(
            id: id,
            modifiedAt: modAt.toUtc(),
            size: size,
            md5Checksum: raw['md5Checksum'] as String?,
            keepForever: raw['keepForever'] == true,
            lastModifyingUserName: user?['displayName'] as String?,
            lastModifyingUserEmail: user?['emailAddress'] as String?,
            originalFilename: raw['originalFilename'] as String?,
            mimeType: raw['mimeType'] as String?,
          ),
        );
      }
      pageToken = body['nextPageToken'] as String?;
    } while (pageToken != null && pageToken.isNotEmpty);

    revisions.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return revisions;
  }

  @override
  Future<void> downloadFileRevision({
    required String driveFileId,
    required String revisionId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    await _withRetry(() async {
      final uri = Uri.https(
        'www.googleapis.com',
        '/drive/v3/files/$driveFileId/revisions/$revisionId',
        {'alt': 'media'},
      );
      var headers = await _authHeaders();
      var req = http.Request('GET', uri)..headers.addAll(headers);
      var streamedResp = await _http.send(req).timeout(const Duration(seconds: 35));
      if (streamedResp.statusCode == 401 && tokens.refreshToken.isNotEmpty) {
        unawaited(streamedResp.stream.drain<void>().catchError((_) {}));
        headers = await _authHeaders(forceRefresh: true);
        req = http.Request('GET', uri)..headers.addAll(headers);
        streamedResp = await _http.send(req).timeout(const Duration(seconds: 35));
      }
      if (streamedResp.statusCode == 404 || streamedResp.statusCode == 410) {
        unawaited(streamedResp.stream.drain<void>().catchError((_) {}));
        throw DriveItemNotFoundException('$driveFileId/$revisionId');
      }
      if (streamedResp.statusCode == 403 || streamedResp.statusCode == 400) {
        unawaited(streamedResp.stream.drain<void>().catchError((_) {}));
        throw Exception(
          'No se puede descargar directamente esta revisión desde Google Drive (HTTP ${streamedResp.statusCode}).',
        );
      }
      if (streamedResp.statusCode != 200) {
        final errBody = await streamedResp.stream
            .bytesToString()
            .timeout(const Duration(seconds: 10), onTimeout: () => '');
        throw _DriveHttpException(
          streamedResp.statusCode,
          'Error descargando revisión $revisionId de $driveFileId (${streamedResp.statusCode}): $errBody',
          retryAfter: _parseRetryAfter(streamedResp.headers),
        );
      }

      final totalBytes = streamedResp.contentLength ?? expectedSize ?? 0;
      await targetFile.parent.create(recursive: true);
      final tmp = File('${targetFile.path}.cucutmp');
      final sink = tmp.openWrite();

      var received = 0;
      var lastReportMs = 0;
      onProgress?.call(0, totalBytes);

      try {
        await for (final chunk in streamedResp.stream.timeout(
          const Duration(seconds: 90),
          onTimeout: (sinkCtrl) => sinkCtrl.addError(
            TimeoutException('Timeout de inactividad descargando revisión $revisionId'),
          ),
        )) {
          sink.add(chunk);
          received += chunk.length;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastReportMs >= 180 || (totalBytes > 0 && received == totalBytes)) {
            lastReportMs = nowMs;
            onProgress?.call(received, totalBytes > 0 ? totalBytes : received);
          }
        }
        await sink.flush();
      } catch (_) {
        try {
          await sink.close();
        } catch (_) {}
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
        rethrow;
      }
      await sink.close();

      final expected = streamedResp.contentLength ?? expectedSize;
      if (expected != null && expected > 0 && received != expected) {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
        throw Exception(
          'Error de integridad al descargar revisión $revisionId: se recibieron $received bytes de $expected esperados.',
        );
      }

      await tmp.rename(targetFile.path);
    });
  }

  @override
  Future<({String url, bool publicShared})> createOrGetShareLink(
    String driveFileId, {
    bool isFolder = false,
    bool allowEdit = false,
  }) async {
    var publicShared = false;
    final desiredRole = allowEdit ? 'writer' : 'reader';
    try {
      final permUri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId/permissions');
      await _withRetry(() async {
        final resp = await _authedRequest(
          (h) => _http.post(
            permUri,
            headers: {...h, 'Content-Type': 'application/json; charset=UTF-8'},
            body: jsonEncode({'role': desiredRole, 'type': 'anyone'}),
          ),
          timeout: const Duration(seconds: 25),
        );
        if (resp.statusCode == 200 || resp.statusCode == 201) {
          publicShared = true;
          return;
        }
        if (resp.statusCode == 404 || resp.statusCode == 410) {
          throw DriveItemNotFoundException(driveFileId);
        }
        // En dominios Workspace que bloquean "cualquiera con el enlace" (403/400),
        // devolvemos igualmente el webViewLink sin marcar publicShared.
        if (resp.statusCode == 403 || resp.statusCode == 400) {
          return;
        }
        throw _DriveHttpException(
          resp.statusCode,
          'Error creando permiso compartido (${resp.statusCode}): ${resp.body}',
          retryAfter: _parseRetryAfter(resp.headers),
        );
      });
    } on DriveItemNotFoundException {
      rethrow;
    } catch (_) {
      // Continuar e intentar recuperar webViewLink
    }

    String? webViewLink;
    try {
      final metaUri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId', {
        'fields': 'webViewLink',
      });
      webViewLink = await _withRetry(() async {
        final resp = await _authedRequest(
          (h) => _http.get(metaUri, headers: h),
          timeout: const Duration(seconds: 20),
        );
        if (resp.statusCode == 404 || resp.statusCode == 410) {
          throw DriveItemNotFoundException(driveFileId);
        }
        if (resp.statusCode == 200) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          return data['webViewLink'] as String?;
        }
        if (resp.statusCode == 403 || resp.statusCode == 400) {
          return null;
        }
        throw _DriveHttpException(
          resp.statusCode,
          'Error consultando enlace web (${resp.statusCode}): ${resp.body}',
          retryAfter: _parseRetryAfter(resp.headers),
        );
      });
    } on DriveItemNotFoundException {
      rethrow;
    } catch (_) {}

    final fallback = isFolder
        ? 'https://drive.google.com/drive/folders/$driveFileId?usp=sharing'
        : 'https://drive.google.com/file/d/$driveFileId/view?usp=sharing';
    final finalUrl =
        (webViewLink != null && webViewLink.trim().isNotEmpty) ? webViewLink.trim() : fallback;
    return (url: finalUrl, publicShared: publicShared);
  }

  @override
  Future<List<DrivePermissionItem>> listFilePermissions(String driveFileId) async {
    final uri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId/permissions', {
      'fields': 'permissions(id,type,role,emailAddress,displayName,domain)',
      'pageSize': '100',
    });
    final body = await _withRetry(() async {
      final resp = await _authedRequest(
        (h) => _http.get(uri, headers: h),
        timeout: const Duration(seconds: 25),
      );
      if (resp.statusCode == 404 || resp.statusCode == 410) {
        throw DriveItemNotFoundException(driveFileId);
      }
      if (resp.statusCode == 403 || resp.statusCode == 400) {
        throw Exception(
          'Google Drive no permite consultar los permisos de este elemento (HTTP ${resp.statusCode}).',
        );
      }
      if (resp.statusCode != 200) {
        throw _DriveHttpException(
          resp.statusCode,
          'Error listando permisos de $driveFileId (${resp.statusCode}): ${resp.body}',
          retryAfter: _parseRetryAfter(resp.headers),
        );
      }
      return jsonDecode(resp.body) as Map<String, dynamic>;
    });

    final out = <DrivePermissionItem>[];
    for (final raw in (body['permissions'] as List<dynamic>? ?? const [])) {
      if (raw is! Map<String, dynamic>) continue;
      final id = raw['id'] as String?;
      if (id == null || id.isEmpty) continue;
      out.add(
        DrivePermissionItem(
          id: id,
          type: raw['type'] as String? ?? 'user',
          role: raw['role'] as String? ?? 'reader',
          emailAddress: raw['emailAddress'] as String?,
          displayName: raw['displayName'] as String?,
          domain: raw['domain'] as String?,
        ),
      );
    }
    // Mostrar primero enlaces "anyone", luego usuarios/dominios y al final propietario
    out.sort((a, b) {
      int rank(DrivePermissionItem p) {
        if (p.isAnyoneLink) return 0;
        if (!p.isOwner) return 1;
        return 2;
      }
      return rank(a).compareTo(rank(b));
    });
    return out;
  }

  @override
  Future<void> deleteFilePermission({
    required String driveFileId,
    required String permissionId,
  }) async {
    final uri = Uri.https(
      'www.googleapis.com',
      '/drive/v3/files/$driveFileId/permissions/$permissionId',
    );
    await _withRetry(() async {
      final resp = await _authedRequest(
        (h) => _http.delete(uri, headers: h),
        timeout: const Duration(seconds: 25),
      );
      if (resp.statusCode == 200 ||
          resp.statusCode == 204 ||
          resp.statusCode == 404 ||
          resp.statusCode == 410) {
        return;
      }
      if (resp.statusCode == 403 || resp.statusCode == 400) {
        throw Exception('No se pudo revocar este permiso en Google Drive (HTTP ${resp.statusCode}).');
      }
      throw _DriveHttpException(
        resp.statusCode,
        'Error revocando permiso $permissionId (${resp.statusCode}): ${resp.body}',
        retryAfter: _parseRetryAfter(resp.headers),
      );
    });
  }

  @override
  Future<void> trashRemoteItem(String driveFileId) async {
    await _withRetry(() async {
      final uri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId');
      final resp = await _authedRequest(
        (h) => _http.patch(
          uri,
          headers: {...h, 'Content-Type': 'application/json; charset=UTF-8'},
          body: jsonEncode({'trashed': true}),
        ),
        timeout: const Duration(seconds: 30),
      );
      if (resp.statusCode == 200 ||
          resp.statusCode == 204 ||
          resp.statusCode == 404 ||
          resp.statusCode == 410) {
        _folderIdByRelPath.removeWhere((_, id) => id == driveFileId);
        return;
      }
      throw _DriveHttpException(
        resp.statusCode,
        'Error enviando $driveFileId a la papelera de Drive (${resp.statusCode}): ${resp.body}',
        retryAfter: _parseRetryAfter(resp.headers),
      );
    });
  }

  @override
  Future<void> moveRemoteItem({
    required String driveFileId,
    required String newRelativePath,
    required String remoteRootFolderName,
  }) async {
    await _withRetry(() async {
      final cleanRel = newRelativePath.replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
      final newName = p.posix.basename(cleanRel);
      final newParentRel = p.posix.dirname(cleanRel);
      final targetParentId = (newParentRel == '.' || newParentRel.isEmpty)
          ? await getRootFolderId(remoteRootFolderName)
          : (await ensureRemoteFolder(newParentRel, remoteRootFolderName: remoteRootFolderName)).id;

      // Consultar padres actuales
      final metaUri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId', {
        'fields': 'id,parents',
      });
      final metaResp = await _authedRequest(
        (h) => _http.get(metaUri, headers: h),
        timeout: const Duration(seconds: 30),
      );
      if (metaResp.statusCode == 404 || metaResp.statusCode == 410) {
        throw DriveItemNotFoundException(driveFileId);
      }
      if (metaResp.statusCode != 200) {
        throw _DriveHttpException(
          metaResp.statusCode,
          'Error consultando metadatos para mover $driveFileId (${metaResp.statusCode})',
          retryAfter: _parseRetryAfter(metaResp.headers),
        );
      }
      final meta = jsonDecode(metaResp.body) as Map<String, dynamic>;
      final currentParents = (meta['parents'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList();

      final query = <String, String>{};
      if (!currentParents.contains(targetParentId)) {
        query['addParents'] = targetParentId;
        if (currentParents.isNotEmpty) {
          query['removeParents'] = currentParents.join(',');
        }
      }

      final patchUri = Uri.https('www.googleapis.com', '/drive/v3/files/$driveFileId', query);
      final patchResp = await _authedRequest(
        (h) => _http.patch(
          patchUri,
          headers: {...h, 'Content-Type': 'application/json; charset=UTF-8'},
          body: jsonEncode({'name': newName}),
        ),
        timeout: const Duration(seconds: 30),
      );
      if (patchResp.statusCode != 200 && patchResp.statusCode != 204) {
        throw _DriveHttpException(
          patchResp.statusCode,
          'Error moviendo/renombrando $driveFileId (${patchResp.statusCode}): ${patchResp.body}',
          retryAfter: _parseRetryAfter(patchResp.headers),
        );
      }
      _folderIdByRelPath.clear();
    });
  }
}

/// Nube simulada local: almacena el "Google Drive remoto" en una carpeta interna
/// de soporte para permitir probar la deduplicación MD5, subidas y bajadas al instante
/// incluso antes de introducir las credenciales OAuth de Google Cloud.
class SimulatedDriveBackend implements DriveBackend {
  SimulatedDriveBackend({required this.cloudStorageDir});

  final Directory cloudStorageDir;
  final Md5Cache _md5Cache = Md5Cache();
  int _changeCounter = 1;
  int _revisionSeq = 0;
  final Map<String, List<({DriveFileRevision rev, File blobFile})>> _revisionsById = {};
  final Map<String, List<DrivePermissionItem>> _permissionsById = {};

  Directory get _revisionsRootDir =>
      Directory(p.join(cloudStorageDir.parent.path, 'nube_simulada_revisiones'));

  void bumpChangeCounter() => _changeCounter++;

  bool _isBackupRoot(String remoteRootFolderName) =>
      remoteRootFolderName.trim().startsWith('CucuDrive Backups');

  bool _isVaultRoot(String remoteRootFolderName) =>
      remoteRootFolderName.trim().startsWith(GoogleDriveApiClient.internalVaultRootFolder);

  bool _isInternalRoot(String remoteRootFolderName) =>
      _isBackupRoot(remoteRootFolderName) || _isVaultRoot(remoteRootFolderName);

  Directory _rootDirFor(String remoteRootFolderName) {
    if (_isBackupRoot(remoteRootFolderName)) {
      return Directory(p.join(cloudStorageDir.parent.path, 'nube_simulada_backups'));
    }
    if (_isVaultRoot(remoteRootFolderName)) {
      return Directory(p.join(cloudStorageDir.parent.path, 'nube_simulada_boveda'));
    }
    return cloudStorageDir;
  }

  String _idPrefixFor(String remoteRootFolderName, {required bool isFolder}) {
    if (_isBackupRoot(remoteRootFolderName)) {
      return isFolder ? 'sim-backup-dir:' : 'sim-backup-file:';
    }
    if (_isVaultRoot(remoteRootFolderName)) {
      return isFolder ? 'sim-vault-dir:' : 'sim-vault-file:';
    }
    return isFolder ? 'sim-dir:' : 'sim-file:';
  }

  (Directory baseDir, String rel) _resolveId(String driveFileId) {
    if (driveFileId.startsWith('sim-backup-file:') || driveFileId.startsWith('sim-backup-dir:')) {
      final rel = driveFileId.replaceFirst(RegExp(r'^sim-backup-(?:file|dir):'), '');
      return (Directory(p.join(cloudStorageDir.parent.path, 'nube_simulada_backups')), rel);
    }
    if (driveFileId.startsWith('sim-vault-file:') || driveFileId.startsWith('sim-vault-dir:')) {
      final rel = driveFileId.replaceFirst(RegExp(r'^sim-vault-(?:file|dir):'), '');
      return (Directory(p.join(cloudStorageDir.parent.path, 'nube_simulada_boveda')), rel);
    }
    final rel = driveFileId.replaceFirst(RegExp(r'^sim-(?:file|dir):'), '');
    return (cloudStorageDir, rel);
  }

  int _simulatedTrashBytes = 0;

  @override
  Future<({String email, String displayName, int usedBytes, int totalBytes, int trashBytes})>
      getAccountAbout() async {
    var used = 0;
    if (await cloudStorageDir.exists()) {
      await for (final entity in cloudStorageDir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          used += (await entity.stat()).size;
        }
      }
    }
    return (
      email: 'modo-prueba@cucudrive.local',
      displayName: 'Nube de Prueba CucuDrive',
      usedBytes: used + _simulatedTrashBytes,
      totalBytes: 15 * 1024 * 1024 * 1024,
      trashBytes: _simulatedTrashBytes,
    );
  }

  @override
  Future<void> emptyDriveTrash() async {
    _simulatedTrashBytes = 0;
  }

  @override
  Future<String> getStartPageToken() async => '$_changeCounter';

  @override
  Future<String> getRootFolderId(String remoteRootFolderName) async => 'root';

  @override
  String? get cachedRootFolderId => 'simulated_root';

  @override
  Future<({bool hasChanges, String newPageToken, List<DriveChangeItem> changes})> checkChangesSince(String pageToken) async {
    final tokenInt = int.tryParse(pageToken) ?? 0;
    return (
      hasChanges: _changeCounter > tokenInt,
      newPageToken: '$_changeCounter',
      changes: const <DriveChangeItem>[],
    );
  }

  @override
  Future<Map<String, RemoteDriveItem>> listRemoteTree({
    required String remoteRootFolderName,
    List<String>? omittedFolders,
    List<String>? excludePatterns,
  }) async {
    final baseDir = _rootDirFor(remoteRootFolderName);
    await baseDir.create(recursive: true);
    final result = <String, RemoteDriveItem>{};

    final entities = await baseDir.list(recursive: true, followLinks: false).toList();
    entities.sort((a, b) => a.path.compareTo(b.path));

    for (final entity in entities) {
      final rel = p.posix.joinAll(p.split(p.relative(entity.path, from: baseDir.path)));
      if (GoogleDriveApiClient.isIgnoredRelPath(rel)) continue;
      if (GoogleDriveApiClient.isAutoProtectedBackupPath(rel, remoteRootFolderName) ||
          GoogleDriveApiClient.isPathOmittedByList(rel, omittedFolders) ||
          GoogleDriveApiClient.isPathExcludedByPatterns(rel, excludePatterns)) {
        continue;
      }
      final name = p.basename(entity.path);
      if (GoogleDriveApiClient.isIgnoredSyncName(name)) continue;

      final stat = await entity.stat();
      if (entity is Directory) {
        result[rel] = RemoteDriveItem(
          id: '${_idPrefixFor(remoteRootFolderName, isFolder: true)}$rel',
          name: name,
          relativePath: rel,
          isFolder: true,
          size: 0,
          modifiedAt: stat.modified,
        );
      } else if (entity is File) {
        final hash = await _md5Cache.hashFile(entity);
        result[rel] = RemoteDriveItem(
          id: '${_idPrefixFor(remoteRootFolderName, isFolder: false)}$rel',
          name: name,
          relativePath: rel,
          isFolder: false,
          size: stat.size,
          modifiedAt: stat.modified,
          md5Checksum: hash,
        );
      }
    }
    return result;
  }

  @override
  Future<List<RemoteDriveItem>> listFolderChildren(
    String folderRelativePath, {
    required String remoteRootFolderName,
  }) async {
    final baseDir = _rootDirFor(remoteRootFolderName);
    baseDir.createSync(recursive: true);
    final cleanRel = folderRelativePath.replaceAll(RegExp(r'^/+|/+$'), '');
    final targetDir = cleanRel.isEmpty
        ? baseDir
        : Directory(p.joinAll([baseDir.path, ...cleanRel.split('/')]));
    if (!targetDir.existsSync()) return const [];

    final result = <RemoteDriveItem>[];
    final entities = targetDir.listSync(followLinks: false);
    entities.sort((a, b) => a.path.compareTo(b.path));

    for (final entity in entities) {
      final name = p.basename(entity.path);
      if (GoogleDriveApiClient.isIgnoredSyncName(name)) continue;
      final rel = cleanRel.isEmpty ? name : '$cleanRel/$name';
      final stat = entity.statSync();
      if (entity is Directory) {
        result.add(
          RemoteDriveItem(
            id: '${_idPrefixFor(remoteRootFolderName, isFolder: true)}$rel',
            name: name,
            relativePath: rel,
            isFolder: true,
            size: 0,
            modifiedAt: stat.modified,
          ),
        );
      } else if (entity is File) {
        final hash = await _md5Cache.hashFile(entity);
        result.add(
          RemoteDriveItem(
            id: '${_idPrefixFor(remoteRootFolderName, isFolder: false)}$rel',
            name: name,
            relativePath: rel,
            isFolder: false,
            size: stat.size,
            modifiedAt: stat.modified,
            md5Checksum: hash,
          ),
        );
      }
    }
    return result;
  }

  @override
  Future<RemoteDriveItem> ensureRemoteFolder(
    String relativePath, {
    required String remoteRootFolderName,
  }) async {
    final baseDir = _rootDirFor(remoteRootFolderName);
    final target = Directory(p.joinAll([baseDir.path, ...relativePath.split('/')]));
    await target.create(recursive: true);
    final stat = await target.stat();
    return RemoteDriveItem(
      id: '${_idPrefixFor(remoteRootFolderName, isFolder: true)}$relativePath',
      name: p.basename(relativePath),
      relativePath: relativePath,
      isFolder: true,
      size: 0,
      modifiedAt: stat.modified,
    );
  }

  @override
  Future<RemoteDriveItem> uploadFile({
    required File localFile,
    required String relativePath,
    String? existingDriveId,
    required String remoteRootFolderName,
    bool skipRemoteExistenceCheck = false,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    final baseDir = _rootDirFor(remoteRootFolderName);
    final remoteFile = File(p.joinAll([baseDir.path, ...relativePath.split('/')]));
    await remoteFile.parent.create(recursive: true);
    await localFile.copy(remoteFile.path);
    final stat = await remoteFile.stat();
    onProgress?.call(stat.size, stat.size);
    final hash = await _md5Cache.hashFile(remoteFile);
    final fileId = '${_idPrefixFor(remoteRootFolderName, isFolder: false)}$relativePath';
    if (!_isInternalRoot(remoteRootFolderName)) {
      _changeCounter++;
      await _recordSimulatedRevision(
        driveFileId: fileId,
        remoteFile: remoteFile,
        size: stat.size,
        md5Checksum: hash,
      );
    }
    return RemoteDriveItem(
      id: fileId,
      name: p.basename(relativePath),
      relativePath: relativePath,
      isFolder: false,
      size: stat.size,
      modifiedAt: stat.modified,
      md5Checksum: hash,
    );
  }

  Future<void> _recordSimulatedRevision({
    required String driveFileId,
    required File remoteFile,
    required int size,
    required String md5Checksum,
  }) async {
    try {
      await _revisionsRootDir.create(recursive: true);
      final seq = ++_revisionSeq;
      final revId = 'rev_$seq';
      final blobFile = File(p.join(_revisionsRootDir.path, '${seq}_${p.basename(remoteFile.path)}'));
      await remoteFile.copy(blobFile.path);
      final rev = DriveFileRevision(
        id: revId,
        modifiedAt: DateTime.now().toUtc(),
        size: size,
        md5Checksum: md5Checksum,
        lastModifyingUserName: 'Nube de Prueba CucuDrive',
        lastModifyingUserEmail: 'modo-prueba@cucudrive.local',
        originalFilename: p.basename(remoteFile.path),
      );
      _revisionsById.putIfAbsent(driveFileId, () => []).add((rev: rev, blobFile: blobFile));
    } catch (_) {}
  }

  @override
  Future<void> downloadFile({
    required String driveFileId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    final (baseDir, rel) = _resolveId(driveFileId);
    final remoteFile = File(p.joinAll([baseDir.path, ...rel.split('/')]));
    if (!await remoteFile.exists()) {
      throw DriveItemNotFoundException(driveFileId);
    }
    await targetFile.parent.create(recursive: true);
    await remoteFile.copy(targetFile.path);
    final sz = (await targetFile.stat()).size;
    onProgress?.call(sz, sz);
  }

  @override
  Future<List<DriveFileRevision>> listFileRevisions(String driveFileId) async {
    final (baseDir, rel) = _resolveId(driveFileId);
    final remoteFile = File(p.joinAll([baseDir.path, ...rel.split('/')]));
    if (!await remoteFile.exists()) {
      throw DriveItemNotFoundException(driveFileId);
    }
    final stored = _revisionsById[driveFileId];
    if (stored != null && stored.isNotEmpty) {
      return stored.reversed.map((e) => e.rev).toList();
    }
    final stat = await remoteFile.stat();
    final hash = await _md5Cache.hashFile(remoteFile);
    return [
      DriveFileRevision(
        id: 'rev_current',
        modifiedAt: stat.modified.toUtc(),
        size: stat.size,
        md5Checksum: hash,
        lastModifyingUserName: 'Nube de Prueba CucuDrive',
        lastModifyingUserEmail: 'modo-prueba@cucudrive.local',
        originalFilename: p.basename(remoteFile.path),
      ),
    ];
  }

  @override
  Future<void> downloadFileRevision({
    required String driveFileId,
    required String revisionId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    if (revisionId == 'rev_current') {
      await downloadFile(
        driveFileId: driveFileId,
        targetFile: targetFile,
        expectedSize: expectedSize,
        onProgress: onProgress,
      );
      return;
    }
    final stored = _revisionsById[driveFileId];
    if (stored != null) {
      for (final item in stored) {
        if (item.rev.id == revisionId && await item.blobFile.exists()) {
          await targetFile.parent.create(recursive: true);
          await item.blobFile.copy(targetFile.path);
          final sz = (await targetFile.stat()).size;
          onProgress?.call(sz, sz);
          return;
        }
      }
    }
    throw DriveItemNotFoundException('$driveFileId/$revisionId');
  }

  @override
  Future<({String url, bool publicShared})> createOrGetShareLink(
    String driveFileId, {
    bool isFolder = false,
    bool allowEdit = false,
  }) async {
    final (baseDir, rel) = _resolveId(driveFileId);
    final targetPath = p.joinAll([baseDir.path, ...rel.split('/')]);
    final type = await FileSystemEntity.type(targetPath);
    if (type == FileSystemEntityType.notFound) {
      throw DriveItemNotFoundException(driveFileId);
    }
    final isDir = isFolder || type == FileSystemEntityType.directory;
    final list = _permissionsById.putIfAbsent(driveFileId, () => []);
    list.removeWhere((p) => p.isAnyoneLink);
    list.insert(
      0,
      DrivePermissionItem(
        id: 'anyoneWithLink',
        type: 'anyone',
        role: allowEdit ? 'writer' : 'reader',
      ),
    );
    final url = isDir
        ? 'https://drive.google.com/drive/folders/$driveFileId?usp=sharing'
        : 'https://drive.google.com/file/d/$driveFileId/view?usp=sharing';
    return (url: url, publicShared: true);
  }

  @override
  Future<List<DrivePermissionItem>> listFilePermissions(String driveFileId) async {
    final (baseDir, rel) = _resolveId(driveFileId);
    final targetPath = p.joinAll([baseDir.path, ...rel.split('/')]);
    final type = await FileSystemEntity.type(targetPath);
    if (type == FileSystemEntityType.notFound) {
      throw DriveItemNotFoundException(driveFileId);
    }
    final extra = _permissionsById[driveFileId] ?? const <DrivePermissionItem>[];
    return [
      ...extra,
      const DrivePermissionItem(
        id: 'owner_sim',
        type: 'user',
        role: 'owner',
        displayName: 'Nube de Prueba CucuDrive',
        emailAddress: 'modo-prueba@cucudrive.local',
      ),
    ];
  }

  @override
  Future<void> deleteFilePermission({
    required String driveFileId,
    required String permissionId,
  }) async {
    _permissionsById[driveFileId]?.removeWhere((p) => p.id == permissionId);
  }

  @override
  Future<void> trashRemoteItem(String driveFileId) async {
    final (baseDir, rel) = _resolveId(driveFileId);
    final remotePath = p.joinAll([baseDir.path, ...rel.split('/')]);
    final type = await FileSystemEntity.type(remotePath);
    if (type == FileSystemEntityType.file) {
      final f = File(remotePath);
      try {
        _simulatedTrashBytes += (await f.stat()).size;
      } catch (_) {}
      await f.delete();
      if (!driveFileId.startsWith('sim-backup-')) _changeCounter++;
    } else if (type == FileSystemEntityType.directory) {
      final d = Directory(remotePath);
      try {
        await for (final e in d.list(recursive: true, followLinks: false)) {
          if (e is File) _simulatedTrashBytes += (await e.stat()).size;
        }
      } catch (_) {}
      await d.delete(recursive: true);
      if (!driveFileId.startsWith('sim-backup-')) _changeCounter++;
    }
  }

  @override
  Future<void> moveRemoteItem({
    required String driveFileId,
    required String newRelativePath,
    required String remoteRootFolderName,
  }) async {
    final (baseDir, oldRel) = _resolveId(driveFileId);
    final oldPath = p.joinAll([baseDir.path, ...oldRel.split('/')]);
    final newBase = _rootDirFor(remoteRootFolderName);
    final cleanNew = newRelativePath.replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
    final newPath = p.joinAll([newBase.path, ...cleanNew.split('/')]);
    final type = await FileSystemEntity.type(oldPath);
    if (type == FileSystemEntityType.notFound) {
      throw DriveItemNotFoundException(driveFileId);
    }
    await Directory(p.dirname(newPath)).create(recursive: true);
    if (type == FileSystemEntityType.file) {
      await File(oldPath).rename(newPath);
      final newId = '${_idPrefixFor(remoteRootFolderName, isFolder: false)}$cleanNew';
      final prevRevs = _revisionsById.remove(driveFileId);
      if (prevRevs != null) {
        _revisionsById[newId] = prevRevs;
      }
    } else if (type == FileSystemEntityType.directory) {
      await Directory(oldPath).rename(newPath);
    }
    if (!_isInternalRoot(remoteRootFolderName)) {
      _changeCounter++;
    }
  }
}
