import 'dart:convert';

/// Carpetas técnicas del ecosistema Cucu excluidas automáticamente en Android TV.
const List<String> kDefaultTvExcludedFolders = [
  'CucuDrive Backups',
  'CucuDrive Bóveda',
  'CucuMail Backups',
  'CucuMail',
  'CucuChat Backups',
];

/// Comprueba si un nombre de carpeta corresponde a una carpeta excluida (fábrica o usuario).
bool isTvFolderExcluded(String folderName, Iterable<String> customExcluded) {
  final clean = folderName.trim().toLowerCase();
  if (clean.isEmpty) return true;
  for (final def in kDefaultTvExcludedFolders) {
    if (clean == def.toLowerCase()) return true;
  }
  // Excluir cualquier carpeta técnica de backups o bóvedas del ecosistema Cucu
  if (clean.startsWith('cucu') &&
      (clean.endsWith(' backups') || clean.endsWith(' bóveda') || clean.endsWith(' boveda'))) {
    return true;
  }
  for (final custom in customExcluded) {
    if (clean == custom.trim().toLowerCase()) return true;
  }
  return false;
}

class TvOAuthConfig {
  const TvOAuthConfig({
    required this.clientId,
    required this.clientSecret,
    this.projectId,
  });

  final String clientId;
  final String clientSecret;
  final String? projectId;

  bool get isValid => clientId.trim().isNotEmpty && clientSecret.trim().isNotEmpty;

  Map<String, dynamic> toJson() => {
        'clientId': clientId,
        'clientSecret': clientSecret,
        if (projectId != null) 'projectId': projectId,
      };

  factory TvOAuthConfig.fromJson(Map<String, dynamic> json) {
    return TvOAuthConfig(
      clientId: (json['clientId'] ?? json['client_id'] ?? '') as String,
      clientSecret: (json['clientSecret'] ?? json['client_secret'] ?? '') as String,
      projectId: (json['projectId'] ?? json['project_id']) as String?,
    );
  }
}

class TvOAuthTokens {
  const TvOAuthTokens({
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

  TvOAuthTokens copyWith({
    String? accessToken,
    String? refreshToken,
    DateTime? expiresAt,
  }) =>
      TvOAuthTokens(
        accessToken: accessToken ?? this.accessToken,
        refreshToken: refreshToken ?? this.refreshToken,
        expiresAt: expiresAt ?? this.expiresAt,
      );

  Map<String, dynamic> toJson() => {
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'expiresAt': expiresAt.toIso8601String(),
      };

  factory TvOAuthTokens.fromJson(Map<String, dynamic> json) {
    return TvOAuthTokens(
      accessToken: (json['accessToken'] ?? json['access_token'] ?? '') as String,
      refreshToken: (json['refreshToken'] ?? json['refresh_token'] ?? '') as String,
      expiresAt: DateTime.tryParse((json['expiresAt'] ?? '') as String) ??
          DateTime.fromMillisecondsSinceEpoch(0),
    );
  }
}

class TvSessionBundle {
  const TvSessionBundle({
    required this.email,
    required this.folderName,
    required this.config,
    required this.tokens,
  });

  final String email;
  final String folderName;
  final TvOAuthConfig config;
  final TvOAuthTokens tokens;

  /// Decodifica una clave `CUCU1:...` o JSON exportado por CucuDrive (PC o móvil).
  static TvSessionBundle parse(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('La clave de sesión está vacía.');
    }
    final Map<String, dynamic> data;
    try {
      if (trimmed.startsWith('CUCU1:')) {
        final b64 = trimmed.substring('CUCU1:'.length).trim();
        final decoded = utf8.decode(base64Url.decode(base64Url.normalize(b64)));
        data = jsonDecode(decoded) as Map<String, dynamic>;
      } else if (trimmed.startsWith('{')) {
        data = jsonDecode(trimmed) as Map<String, dynamic>;
      } else {
        final decoded = utf8.decode(base64Url.decode(base64Url.normalize(trimmed)));
        data = jsonDecode(decoded) as Map<String, dynamic>;
      }
    } catch (_) {
      throw const FormatException('El formato de la clave CUCU1 no es válido.');
    }

    final rawCfg = data['cfg'] ?? data['oauthConfig'];
    final rawTok = data['tok'] ?? data['oauthTokens'];
    if (rawCfg is! Map<String, dynamic> || rawTok is! Map<String, dynamic>) {
      throw const FormatException('La clave de sesión no contiene credenciales OAuth válidas.');
    }
    final cfg = TvOAuthConfig.fromJson(rawCfg);
    final tok = TvOAuthTokens.fromJson(rawTok);
    if (!cfg.isValid || tok.refreshToken.trim().isEmpty) {
      throw const FormatException('Faltan datos de autorización en la clave de sesión.');
    }

    final email = ((data['email'] ?? data['accountEmail'] ?? 'Cuenta Google Drive') as String).trim();
    final folder = ((data['folder'] ?? data['remoteRootFolderName'] ?? 'CucuDrive') as String).trim();
    return TvSessionBundle(
      email: email.isEmpty ? 'Cuenta Google Drive' : email,
      folderName: folder.isEmpty ? 'CucuDrive' : folder,
      config: cfg,
      tokens: tok,
    );
  }
}

enum TvMediaKind { folder, photo, video }

class TvMediaItem {
  const TvMediaItem({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.kind,
    this.size = 0,
    this.modifiedAt,
    this.thumbnailLink,
    this.width,
    this.height,
    this.durationMs,
    this.parentId,
    this.folderPathLabel,
  });

  final String id;
  final String name;
  final String mimeType;
  final TvMediaKind kind;
  final int size;
  final DateTime? modifiedAt;
  final String? thumbnailLink;
  final int? width;
  final int? height;
  final int? durationMs;
  final String? parentId;
  final String? folderPathLabel;

  bool get isFolder => kind == TvMediaKind.folder;
  bool get isPhoto => kind == TvMediaKind.photo;
  bool get isVideo => kind == TvMediaKind.video;

  /// Devuelve una versión nítida de la miniatura de Drive (640 px) apta para pantallas TV.
  String? get highResThumbnailUrl {
    final raw = thumbnailLink;
    if (raw == null || raw.isEmpty) return null;
    if (RegExp(r'=s\d+$').hasMatch(raw)) {
      return raw.replaceFirst(RegExp(r'=s\d+$'), '=s640');
    }
    return raw;
  }

  String get formattedDuration {
    final ms = durationMs;
    if (ms == null || ms <= 0) return '';
    final totalSec = ms ~/ 1000;
    final hours = totalSec ~/ 3600;
    final min = (totalSec % 3600) ~/ 60;
    final sec = totalSec % 60;
    if (hours > 0) {
      return '$hours:${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
    }
    return '$min:${sec.toString().padLeft(2, '0')}';
  }
}

class TvFavoriteFolder {
  const TvFavoriteFolder({
    required this.id,
    required this.name,
    required this.pathLabel,
  });

  final String id;
  final String name;
  final String pathLabel;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'pathLabel': pathLabel,
      };

  factory TvFavoriteFolder.fromJson(Map<String, dynamic> json) => TvFavoriteFolder(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? 'Carpeta',
        pathLabel: json['pathLabel'] as String? ?? '',
      );
}

enum TvSlideshowOrder {
  newestFirst('Más recientes primero'),
  oldestFirst('Más antiguas primero'),
  alphabetical('Por nombre (A-Z)'),
  shuffle('Aleatorio');

  const TvSlideshowOrder(this.label);
  final String label;

  static TvSlideshowOrder fromName(String? name) => TvSlideshowOrder.values.firstWhere(
        (e) => e.name == name,
        orElse: () => TvSlideshowOrder.newestFirst,
      );
}
