import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'tv_models.dart';

/// Contrato de solo lectura para acceder a fotos, vídeos y carpetas de Google Drive en Android TV.
/// No incluye operaciones de escritura, borrado ni modificación por diseño.
abstract class TvDriveService {
  /// Lista las subcarpetas no excluidas y los archivos de foto/vídeo dentro de [folderId].
  Future<List<TvMediaItem>> listFolder(
    String folderId, {
    required Set<String> customExcludedFolders,
    String folderPathLabel = '',
  });

  /// Recopila todas las fotos y vídeos dentro de [folderId] (opcionalmente recorriendo subcarpetas).
  Future<List<TvMediaItem>> collectMediaForSlideshow(
    String folderId, {
    required Set<String> customExcludedFolders,
    bool includeSubfolders = true,
    bool includeVideos = true,
    String rootLabel = '',
    int maxItems = 2500,
    void Function(int foundCount, String currentFolder)? onProgress,
    bool Function()? isCancelled,
  });

  /// Busca una carpeta de primer nivel por nombre en `Mi unidad` (ej. `CucuDrive`).
  Future<TvMediaItem?> findRootFolderByName(String name);

  /// Devuelve cabeceras de autorización vigentes para cargar imágenes y reproducir vídeos en streaming.
  Future<Map<String, String>> getAuthHeaders();

  /// URL de descarga/streaming directo del archivo en Google Drive.
  Uri mediaContentUri(String fileId);

  void dispose();
}

/// Cliente Google Drive API v3 estrictamente de solo lectura para Android TV.
class GoogleDriveTvClient implements TvDriveService {
  GoogleDriveTvClient({
    required this.config,
    required this._tokens,
    this.onTokensRefreshed,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final TvOAuthConfig config;
  TvOAuthTokens _tokens;
  final Future<void> Function(TvOAuthTokens updated)? onTokensRefreshed;
  final http.Client _http;
  Completer<String>? _refreshInFlight;

  TvOAuthTokens get currentTokens => _tokens;

  Future<String> ensureValidAccessToken() async {
    if (!_tokens.isExpired) return _tokens.accessToken;
    if (_refreshInFlight != null) return _refreshInFlight!.future;

    final completer = Completer<String>();
    _refreshInFlight = completer;
    try {
      final resp = await _http
          .post(
            Uri.https('oauth2.googleapis.com', '/token'),
            headers: {'Content-Type': 'application/x-www-form-urlencoded'},
            body: {
              'client_id': config.clientId,
              'client_secret': config.clientSecret,
              'refresh_token': _tokens.refreshToken,
              'grant_type': 'refresh_token',
            },
          )
          .timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) {
        throw Exception('Error renovando sesión de Google Drive (HTTP ${resp.statusCode}).');
      }
      final map = jsonDecode(resp.body) as Map<String, dynamic>;
      final accessToken = map['access_token'] as String? ?? '';
      final expiresIn = (map['expires_in'] as num?)?.toInt() ?? 3600;
      if (accessToken.isEmpty) {
        throw Exception('Respuesta OAuth sin token de acceso.');
      }
      _tokens = _tokens.copyWith(
        accessToken: accessToken,
        expiresAt: DateTime.now().add(Duration(seconds: expiresIn)),
      );
      await onTokensRefreshed?.call(_tokens);
      completer.complete(accessToken);
      return accessToken;
    } catch (e, st) {
      completer.completeError(e, st);
      rethrow;
    } finally {
      _refreshInFlight = null;
    }
  }

  @override
  Future<Map<String, String>> getAuthHeaders() async {
    final token = await ensureValidAccessToken();
    return {'Authorization': 'Bearer $token'};
  }

  @override
  Uri mediaContentUri(String fileId) {
    return Uri.https('www.googleapis.com', '/drive/v3/files/$fileId', {'alt': 'media'});
  }

  static String _escapeQueryString(String input) =>
      input.replaceAll(r'\', r'\\').replaceAll("'", r"\'");

  Future<List<Map<String, dynamic>>> _queryFiles({
    required String query,
    required String fields,
    String orderBy = 'folder,name_natural',
    int pageSize = 200,
  }) async {
    final all = <Map<String, dynamic>>[];
    String? pageToken;
    do {
      final headers = await getAuthHeaders();
      final uri = Uri.https('www.googleapis.com', '/drive/v3/files', {
        'q': query,
        'fields': 'nextPageToken,files($fields)',
        'orderBy': orderBy,
        'pageSize': '$pageSize',
        'spaces': 'drive',
        'pageToken': ?pageToken,
      });
      final resp = await _http.get(uri, headers: headers).timeout(const Duration(seconds: 25));
      if (resp.statusCode == 401) {
        // Forzar refresco de token y reintentar una vez
        _tokens = _tokens.copyWith(expiresAt: DateTime.fromMillisecondsSinceEpoch(0));
        final retryHeaders = await getAuthHeaders();
        final retryResp =
            await _http.get(uri, headers: retryHeaders).timeout(const Duration(seconds: 25));
        if (retryResp.statusCode != 200) {
          throw Exception('Error consultando Google Drive (HTTP ${retryResp.statusCode}).');
        }
        final map = jsonDecode(retryResp.body) as Map<String, dynamic>;
        final files = (map['files'] as List<dynamic>? ?? const []).cast<Map<String, dynamic>>();
        all.addAll(files);
        pageToken = map['nextPageToken'] as String?;
        continue;
      }
      if (resp.statusCode != 200) {
        throw Exception('Error consultando Google Drive (HTTP ${resp.statusCode}).');
      }
      final map = jsonDecode(resp.body) as Map<String, dynamic>;
      final files = (map['files'] as List<dynamic>? ?? const []).cast<Map<String, dynamic>>();
      all.addAll(files);
      pageToken = map['nextPageToken'] as String?;
    } while (pageToken != null && pageToken.isNotEmpty);
    return all;
  }

  static TvMediaItem? _parseDriveFile(
    Map<String, dynamic> raw, {
    required String parentId,
    required String folderPathLabel,
  }) {
    final id = raw['id'] as String? ?? '';
    final name = raw['name'] as String? ?? '';
    final mime = raw['mimeType'] as String? ?? '';
    if (id.isEmpty || name.isEmpty) return null;

    final TvMediaKind kind;
    if (mime == 'application/vnd.google-apps.folder') {
      kind = TvMediaKind.folder;
    } else if (mime.startsWith('image/')) {
      kind = TvMediaKind.photo;
    } else if (mime.startsWith('video/')) {
      kind = TvMediaKind.video;
    } else {
      return null;
    }

    final imgMeta = raw['imageMediaMetadata'] as Map<String, dynamic>?;
    final vidMeta = raw['videoMediaMetadata'] as Map<String, dynamic>?;
    final width = (imgMeta?['width'] ?? vidMeta?['width']) as num?;
    final height = (imgMeta?['height'] ?? vidMeta?['height']) as num?;
    final durRaw = vidMeta?['durationMillis'];
    final durationMs = durRaw is num ? durRaw.toInt() : int.tryParse('$durRaw');
    final sizeRaw = raw['size'];
    final size = sizeRaw is num ? sizeRaw.toInt() : (int.tryParse('$sizeRaw') ?? 0);

    return TvMediaItem(
      id: id,
      name: name,
      mimeType: mime,
      kind: kind,
      size: size,
      modifiedAt: DateTime.tryParse(raw['modifiedTime'] as String? ?? ''),
      thumbnailLink: raw['thumbnailLink'] as String?,
      width: width?.toInt(),
      height: height?.toInt(),
      durationMs: durationMs,
      parentId: parentId,
      folderPathLabel: folderPathLabel,
    );
  }

  @override
  Future<List<TvMediaItem>> listFolder(
    String folderId, {
    required Set<String> customExcludedFolders,
    String folderPathLabel = '',
  }) async {
    final escapedParent = _escapeQueryString(folderId);
    final query =
        "'$escapedParent' in parents and trashed = false and ("
        "mimeType = 'application/vnd.google-apps.folder' or "
        "mimeType contains 'image/' or "
        "mimeType contains 'video/')";
    const fields =
        'id,name,mimeType,size,modifiedTime,thumbnailLink,'
        'imageMediaMetadata(width,height),videoMediaMetadata(width,height,durationMillis)';

    final rawList = await _queryFiles(query: query, fields: fields);
    final items = <TvMediaItem>[];
    for (final raw in rawList) {
      final parsed = _parseDriveFile(
        raw,
        parentId: folderId,
        folderPathLabel: folderPathLabel,
      );
      if (parsed == null) continue;
      if (parsed.isFolder && isTvFolderExcluded(parsed.name, customExcludedFolders)) {
        continue;
      }
      items.add(parsed);
    }

    // Ordenar: carpetas primero (alfabético), luego fotos/vídeos más recientes primero
    items.sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      if (a.isFolder) return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      final ta = a.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final tb = b.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final cmp = tb.compareTo(ta);
      return cmp != 0 ? cmp : a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return items;
  }

  @override
  Future<List<TvMediaItem>> collectMediaForSlideshow(
    String folderId, {
    required Set<String> customExcludedFolders,
    bool includeSubfolders = true,
    bool includeVideos = true,
    String rootLabel = '',
    int maxItems = 2500,
    void Function(int foundCount, String currentFolder)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final collected = <TvMediaItem>[];
    final visited = <String>{folderId};
    final queue = <({String id, String label})>[(id: folderId, label: rootLabel)];

    while (queue.isNotEmpty && collected.length < maxItems) {
      if (isCancelled?.call() == true) return const [];
      final cur = queue.removeAt(0);
      onProgress?.call(collected.length, cur.label);
      final children = await listFolder(
        cur.id,
        customExcludedFolders: customExcludedFolders,
        folderPathLabel: cur.label,
      );
      if (isCancelled?.call() == true) return const [];
      for (final item in children) {
        if (item.isFolder) {
          if (includeSubfolders && visited.add(item.id)) {
            final nextLabel = cur.label.isEmpty ? item.name : '${cur.label} / ${item.name}';
            queue.add((id: item.id, label: nextLabel));
          }
        } else if (item.isPhoto || (includeVideos && item.isVideo)) {
          collected.add(item);
          if (collected.length >= maxItems) break;
        }
      }
    }
    if (isCancelled?.call() == true) return const [];
    onProgress?.call(collected.length, rootLabel);
    return collected;
  }

  @override
  Future<TvMediaItem?> findRootFolderByName(String name) async {
    final clean = _escapeQueryString(name.trim());
    if (clean.isEmpty) return null;
    final query =
        "'root' in parents and trashed = false and "
        "mimeType = 'application/vnd.google-apps.folder' and name = '$clean'";
    final rawList = await _queryFiles(
      query: query,
      fields: 'id,name,mimeType,modifiedTime',
      pageSize: 5,
    );
    if (rawList.isEmpty) return null;
    return _parseDriveFile(rawList.first, parentId: 'root', folderPathLabel: '');
  }

  @override
  void dispose() {
    _http.close();
  }
}
