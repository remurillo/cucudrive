import 'package:material_ui/material_ui.dart';

/// Versión actual de la aplicación CucuDrive (inyectable mediante --dart-define=APP_VERSION=x.y.z).
const String appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '1.7.0');

/// CucuDrive se distribuye en una única edición sin credenciales OAuth incrustadas:
/// cada usuario importa su propio `credentials.json` gratuito de Google Cloud
/// o empareja su dispositivo por código QR / clave de sesión.
const bool isPublicEdition = true;

/// Estado de sincronización de un elemento local/remoto.
enum SyncItemStatus {
  synced(
    'Sincronizado',
    'El archivo coincide en el PC y en Google Drive',
    Icons.check_rounded,
    Color(0xFF22C55E),
  ),
  skippedSameHash(
    'Ahorrado (MD5 igual)',
    'Ya existía en la nube con el mismo hash MD5; vinculado sin volver a subir',
    Icons.bolt_rounded,
    Color(0xFFF2A033),
  ),
  uploading(
    'Subiendo',
    'Subiendo cambios locales a Google Drive',
    Icons.arrow_upward_rounded,
    Color(0xFF4A9BEA),
  ),
  downloading(
    'Descargando',
    'Descargando cambios desde Google Drive al PC',
    Icons.arrow_downward_rounded,
    Color(0xFF4A9BEA),
  ),
  pendingLocal(
    'Cambio en PC',
    'Detectado cambio local pendiente de subir',
    Icons.schedule_rounded,
    Color(0xFF8FA9D1),
  ),
  pendingRemote(
    'Cambio en nube',
    'Detectado cambio en Google Drive pendiente de bajar',
    Icons.cloud_download_outlined,
    Color(0xFF8FA9D1),
  ),
  conflict(
    'Conflicto resuelto',
    'Modificado en PC y nube a la vez; se conservaron las copias',
    Icons.warning_amber_rounded,
    Color(0xFFF59E0B),
  ),
  error(
    'Error',
    'No se pudo sincronizar en el último intento',
    Icons.error_outline_rounded,
    Color(0xFFEF4444),
  );

  const SyncItemStatus(this.label, this.tooltip, this.icon, this.color);
  final String label;
  final String tooltip;
  final IconData icon;
  final Color color;

  static SyncItemStatus parse(String? name) =>
      SyncItemStatus.values.firstWhere((e) => e.name == name, orElse: () => SyncItemStatus.synced);
}

/// Política ante edición simultánea en el PC y en Google Drive.
enum ConflictPolicy {
  keepBoth(
    'Conservar ambos archivos',
    'Renombra la copia local con "(conflicto PC)" y descarga la de la nube sin perder nada',
  ),
  newestWins(
    'Gana el más reciente',
    'Compara la fecha de modificación y conserva la versión editada más tarde',
  );

  const ConflictPolicy(this.label, this.description);
  final String label;
  final String description;

  static ConflictPolicy parse(String? name) =>
      ConflictPolicy.values.firstWhere((e) => e.name == name, orElse: () => ConflictPolicy.keepBoth);
}

/// Política independiente de subida automática en Android para fotos o vídeos de la cámara.
enum AndroidMediaUploadPolicy {
  /// Subir tanto los archivos que ya existen en el teléfono como los nuevos.
  all,

  /// Omitir archivos anteriores a la fecha de activación y subir solo los nuevos a partir de ahora.
  onlyNew,

  /// No subir automáticamente este tipo de archivo.
  disabled;

  static AndroidMediaUploadPolicy parse(String? name) => AndroidMediaUploadPolicy.values.firstWhere(
        (e) => e.name == name,
        orElse: () => AndroidMediaUploadPolicy.all,
      );
}

const Set<String> _kVideoExtensions = {
  '.mp4',
  '.mov',
  '.mkv',
  '.webm',
  '.3gp',
  '.3g2',
  '.m4v',
  '.avi',
  '.mpeg',
  '.mpg',
  '.ts',
  '.mts',
  '.m2ts',
  '.wmv',
  '.flv',
  '.hevc',
};

const Set<String> _kPhotoExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.heic',
  '.heif',
  '.webp',
  '.gif',
  '.bmp',
  '.dng',
  '.raw',
  '.arw',
  '.cr2',
  '.cr3',
  '.nef',
  '.orf',
  '.raf',
  '.avif',
  '.jxl',
  '.jfif',
  '.mpo',
  '.rw2',
  '.srw',
  '.pef',
  '.tif',
  '.tiff',
};

String _lowerFileExtension(String filePath) {
  final dot = filePath.lastIndexOf('.');
  final slash = filePath.lastIndexOf('/');
  if (dot < 0 || dot < slash || dot == filePath.length - 1) return '';
  return filePath.substring(dot).toLowerCase();
}

/// Indica si [filePath] corresponde a un archivo de vídeo por su extensión.
bool isVideoFilePath(String filePath) => _kVideoExtensions.contains(_lowerFileExtension(filePath));

/// Indica si [filePath] corresponde a un archivo de foto/imagen por su extensión.
bool isPhotoFilePath(String filePath) => _kPhotoExtensions.contains(_lowerFileExtension(filePath));

/// Modo de conexión del motor.
enum ConnectionMode {
  googleDrive('Conectado a Google Drive', 'Sincronización real con Google Drive API v3 (OAuth 2.0)'),
  simulatedCloud('Nube de prueba local', 'Entorno local que simula Google Drive para probar MD5 e inotify sin cuenta'),
  unconfigured('Sin conectar', 'Configura OAuth 2.0 de Google Cloud o activa la nube de prueba');

  const ConnectionMode(this.label, this.tooltip);
  final String label;
  final String tooltip;
}

/// Elemento del índice de sincronización (archivo o carpeta dentro de ~/CucuDrive).
class SyncEntry {
  SyncEntry({
    required this.relativePath,
    required this.name,
    required this.isFolder,
    required this.size,
    required this.modifiedAt,
    this.localModifiedAt,
    required this.status,
    this.driveFileId,
    this.localMd5,
    this.remoteMd5,
    this.syncedMd5,
    this.savedByHashDeduplication = false,
    this.lastActionSummary,
    this.errorMessage,
    this.thumbnailLink,
  });

  final String relativePath;
  final String name;
  final bool isFolder;
  final int size;
  final DateTime modifiedAt;
  final DateTime? localModifiedAt;
  final SyncItemStatus status;
  final String? driveFileId;
  final String? localMd5;
  final String? remoteMd5;
  final String? syncedMd5;
  final bool savedByHashDeduplication;
  final String? lastActionSummary;
  final String? errorMessage;
  final String? thumbnailLink;

  bool get isImage {
    if (isFolder) return false;
    final lower = name.toLowerCase();
    return lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.heic') ||
        lower.endsWith('.bmp');
  }

  String get parentFolder {
    final idx = relativePath.lastIndexOf('/');
    return idx <= 0 ? '/' : relativePath.substring(0, idx);
  }

  SyncEntry copyWith({
    int? size,
    DateTime? modifiedAt,
    DateTime? localModifiedAt,
    SyncItemStatus? status,
    String? driveFileId,
    String? localMd5,
    String? remoteMd5,
    String? syncedMd5,
    bool? savedByHashDeduplication,
    String? lastActionSummary,
    String? errorMessage,
    String? thumbnailLink,
  }) {
    return SyncEntry(
      relativePath: relativePath,
      name: name,
      isFolder: isFolder,
      size: size ?? this.size,
      modifiedAt: modifiedAt ?? this.modifiedAt,
      localModifiedAt: localModifiedAt ?? this.localModifiedAt,
      status: status ?? this.status,
      driveFileId: driveFileId ?? this.driveFileId,
      localMd5: localMd5 ?? this.localMd5,
      remoteMd5: remoteMd5 ?? this.remoteMd5,
      syncedMd5: syncedMd5 ?? this.syncedMd5,
      savedByHashDeduplication: savedByHashDeduplication ?? this.savedByHashDeduplication,
      lastActionSummary: lastActionSummary ?? this.lastActionSummary,
      errorMessage: errorMessage,
      thumbnailLink: thumbnailLink ?? this.thumbnailLink,
    );
  }

  Map<String, dynamic> toJson() => {
    'relativePath': relativePath,
    'name': name,
    'isFolder': isFolder,
    'size': size,
    'modifiedAt': modifiedAt.toIso8601String(),
    'localModifiedAt': localModifiedAt?.toIso8601String(),
    'status': status.name,
    'driveFileId': driveFileId,
    'localMd5': localMd5,
    'remoteMd5': remoteMd5,
    'syncedMd5': syncedMd5,
    'savedByHashDeduplication': savedByHashDeduplication,
    'lastActionSummary': lastActionSummary,
    'errorMessage': errorMessage,
    'thumbnailLink': thumbnailLink,
  };

  factory SyncEntry.fromJson(Map<String, dynamic> json) {
    return SyncEntry(
      relativePath: json['relativePath'] as String? ?? '',
      name: json['name'] as String? ?? '',
      isFolder: json['isFolder'] as bool? ?? false,
      size: (json['size'] as num?)?.toInt() ?? 0,
      modifiedAt: DateTime.tryParse(json['modifiedAt'] as String? ?? '') ?? DateTime.now(),
      localModifiedAt: json['localModifiedAt'] != null
          ? DateTime.tryParse(json['localModifiedAt'] as String)
          : null,
      status: SyncItemStatus.parse(json['status'] as String?),
      driveFileId: json['driveFileId'] as String?,
      localMd5: json['localMd5'] as String?,
      remoteMd5: json['remoteMd5'] as String?,
      syncedMd5: json['syncedMd5'] as String?,
      savedByHashDeduplication: json['savedByHashDeduplication'] as bool? ?? false,
      lastActionSummary: json['lastActionSummary'] as String?,
      errorMessage: json['errorMessage'] as String?,
      thumbnailLink: json['thumbnailLink']?.toString(),
    );
  }
}

/// Tipo de acción registrada en la bitácora de sincronización.
enum ActivityKind {
  skippedSameHash(
    'Omitido (MD5 idéntico)',
    Icons.bolt_rounded,
    Color(0xFFF2A033),
  ),
  uploaded(
    'Subido a la nube',
    Icons.cloud_upload_outlined,
    Color(0xFF4A9BEA),
  ),
  downloaded(
    'Descargado al PC',
    Icons.cloud_download_outlined,
    Color(0xFF22C55E),
  ),
  deletedRemote(
    'Movido a papelera en nube',
    Icons.delete_outline_rounded,
    Color(0xFF94A3B8),
  ),
  deletedLocal(
    'Movido a papelera local',
    Icons.folder_delete_outlined,
    Color(0xFF94A3B8),
  ),
  conflictResolved(
    'Conflicto resuelto',
    Icons.call_split_rounded,
    Color(0xFFF59E0B),
  ),
  folderCreated(
    'Carpeta vinculada',
    Icons.create_new_folder_outlined,
    Color(0xFF8FA9D1),
  ),
  moved(
    'Movido / renombrado',
    Icons.drive_file_move_outlined,
    Color(0xFF4A9BEA),
  ),
  error(
    'Error de sincronización',
    Icons.error_outline_rounded,
    Color(0xFFEF4444),
  );

  const ActivityKind(this.label, this.icon, this.color);
  final String label;
  final IconData icon;
  final Color color;

  static ActivityKind parse(String? s) =>
      ActivityKind.values.firstWhere((e) => e.name == s, orElse: () => ActivityKind.uploaded);
}

/// Evento en el historial de actividad.
class SyncActivityEvent {
  SyncActivityEvent({
    required this.timestamp,
    required this.kind,
    required this.relativePath,
    required this.detail,
    this.bytes = 0,
    this.md5,
    this.reviewed = false,
  });

  final DateTime timestamp;
  final ActivityKind kind;
  final String relativePath;
  final String detail;
  final int bytes;
  final String? md5;
  final bool reviewed;

  bool get isAlert => kind == ActivityKind.error;
  bool get isUnreviewedAlert => isAlert && !reviewed;

  SyncActivityEvent copyWith({bool? reviewed}) {
    return SyncActivityEvent(
      timestamp: timestamp,
      kind: kind,
      relativePath: relativePath,
      detail: detail,
      bytes: bytes,
      md5: md5,
      reviewed: reviewed ?? this.reviewed,
    );
  }

  Map<String, dynamic> toJson() => {
    'timestamp': timestamp.toIso8601String(),
    'kind': kind.name,
    'relativePath': relativePath,
    'detail': detail,
    'bytes': bytes,
    'md5': md5,
    if (reviewed) 'reviewed': true,
  };

  factory SyncActivityEvent.fromJson(Map<String, dynamic> json) {
    return SyncActivityEvent(
      timestamp: DateTime.tryParse(json['timestamp'] as String? ?? '') ?? DateTime.now(),
      kind: ActivityKind.parse(json['kind'] as String?),
      relativePath: json['relativePath'] as String? ?? '',
      detail: json['detail'] as String? ?? '',
      bytes: (json['bytes'] as num?)?.toInt() ?? 0,
      md5: json['md5'] as String?,
      reviewed: json['reviewed'] as bool? ?? false,
    );
  }
}

/// Metadatos de un archivo o carpeta remota en Google Drive (o nube simulada).
class RemoteDriveItem {
  const RemoteDriveItem({
    required this.id,
    required this.name,
    required this.relativePath,
    required this.isFolder,
    required this.size,
    required this.modifiedAt,
    this.md5Checksum,
    this.parentId,
    this.trashed = false,
    this.isGoogleNativeDoc = false,
    this.thumbnailLink,
  });

  final String id;
  final String name;
  final String relativePath;
  final bool isFolder;
  final int size;
  final DateTime modifiedAt;
  final String? md5Checksum;
  final String? parentId;
  final bool trashed;
  final bool isGoogleNativeDoc;
  final String? thumbnailLink;
}

/// Revisión histórica de un archivo sincronizado conservada por Google Drive
/// (normalmente hasta 30 días o indefinidamente si `keepForever` está activo).
class DriveFileRevision {
  const DriveFileRevision({
    required this.id,
    required this.modifiedAt,
    required this.size,
    this.md5Checksum,
    this.keepForever = false,
    this.lastModifyingUserName,
    this.lastModifyingUserEmail,
    this.originalFilename,
    this.mimeType,
  });

  final String id;
  final DateTime modifiedAt;
  final int size;
  final String? md5Checksum;
  final bool keepForever;
  final String? lastModifyingUserName;
  final String? lastModifyingUserEmail;
  final String? originalFilename;
  final String? mimeType;
}

/// Permiso o enlace compartido activo en Google Drive para un archivo o carpeta.
class DrivePermissionItem {
  const DrivePermissionItem({
    required this.id,
    required this.type,
    required this.role,
    this.emailAddress,
    this.displayName,
    this.domain,
  });

  final String id;

  /// `anyone`, `user`, `group` o `domain`.
  final String type;

  /// `owner`, `writer`, `commenter` o `reader`.
  final String role;

  final String? emailAddress;
  final String? displayName;
  final String? domain;

  bool get isOwner => role == 'owner';
  bool get isAnyoneLink => type == 'anyone';
  bool get canEdit =>
      role == 'writer' || role == 'organizer' || role == 'fileOrganizer' || role == 'owner';

  String get roleLabel => switch (role) {
        'owner' => 'Propietario',
        'writer' || 'organizer' || 'fileOrganizer' => 'Edición',
        'commenter' => 'Comentarios',
        _ => 'Solo lectura',
      };

  String get targetLabel {
    if (isAnyoneLink) return 'Cualquiera con el enlace';
    if (type == 'domain') return 'Dominio ${domain ?? ''}'.trim();
    if (displayName != null && displayName!.trim().isNotEmpty) {
      return emailAddress != null && emailAddress!.isNotEmpty
          ? '${displayName!.trim()} ($emailAddress)'
          : displayName!.trim();
    }
    return emailAddress ?? type;
  }
}

/// Modo de insignias visuales de sincronización en el explorador de archivos Linux (Nautilus / GIO).
enum FolderBadgeMode {
  disabled,
  rootOnly,
  all;

  static FolderBadgeMode parse(String? raw) {
    return FolderBadgeMode.values.firstWhere(
      (e) => e.name == raw,
      orElse: () => FolderBadgeMode.all,
    );
  }
}
