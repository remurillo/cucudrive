import 'dart:convert';

import '../i18n.dart';

/// Frecuencia de ejecución automática de un plan de backup.
enum BackupSchedule {
  manual('schedule.manual', 'Manual', null),
  hourly('schedule.every_6h', 'Cada hora', Duration(hours: 1)),
  every6Hours('schedule.every_6h', 'Cada 6 horas', Duration(hours: 6)),
  daily('schedule.daily', 'Diario (cada 24 h)', Duration(hours: 24)),
  weekly('schedule.weekly', 'Semanal (cada 7 días)', Duration(days: 7));

  const BackupSchedule(this._i18nKey, this._defaultLabel, this.interval);
  final String _i18nKey;
  final String _defaultLabel;
  final Duration? interval;

  String get label {
    if (this == BackupSchedule.hourly) {
      return CucuI18n.instance.isSpanish ? 'Cada hora' : 'Hourly';
    }
    return tr(_i18nKey, null, _defaultLabel);
  }

  static BackupSchedule fromName(String? name) {
    return BackupSchedule.values.firstWhere(
      (s) => s.name == name,
      orElse: () => BackupSchedule.daily,
    );
  }
}

/// Política de retención por ciclo de vida Activo / Inactivo de cada archivo:
/// - **Activo** (existe en el PC): nunca caduca mientras siga en el equipo.
/// - **Inactivo por modificación** (versión anterior sustituida): aplican
///   [maxVersionsExists] y [retainExtraDays] contando desde su inactivación.
/// - **Inactivo por eliminación** (el archivo ya no existe en el PC): aplican
///   [maxVersionsDeleted] y [retainOnlyDays] contando desde que se detectó su borrado.
class RetentionPolicy {
  const RetentionPolicy({
    required this.id,
    required this.name,
    required this.description,
    this.maxVersionsExists,
    this.retainExtraDays,
    this.maxVersionsDeleted,
    this.retainOnlyDays,
    this.isBuiltIn = false,
  });

  final String id;
  final String name;
  final String description;

  /// Máximo de versiones a conservar mientras el archivo existe en el PC (incluyendo la activa).
  /// `null` = versiones ilimitadas.
  final int? maxVersionsExists;

  /// Días que se conserva cada versión inactiva (anterior) contando desde el momento en que
  /// fue sustituida por una versión más nueva. `null` = ilimitado.
  final int? retainExtraDays;

  /// Máximo de versiones a conservar cuando el archivo ya fue borrado del PC.
  /// `null` = ilimitadas.
  final int? maxVersionsDeleted;

  /// Días que se conserva la última copia de un archivo eliminado contando desde la fecha
  /// en que dejó de existir en el PC. `null` = ilimitado.
  final int? retainOnlyDays;

  final bool isBuiltIn;

  bool get isUnlimited =>
      maxVersionsExists == null &&
      retainExtraDays == null &&
      maxVersionsDeleted == null &&
      retainOnlyDays == null;

  String get summary {
    if (isUnlimited) {
      return 'Activos siempre protegidos · Versiones inactivas y archivos borrados ilimitados.';
    }
    final activePart = maxVersionsExists == null
        ? 'Versiones ilimitadas'
        : 'Máx. $maxVersionsExists ${maxVersionsExists == 1 ? 'versión' : 'versiones'}';
    final extraPart = retainExtraDays == null
        ? 'inactivas ilimitadas'
        : 'inactivas $retainExtraDays d';
    final delPart = retainOnlyDays == null
        ? 'borrados ilimitados'
        : 'borrados $retainOnlyDays d${maxVersionsDeleted != null ? ' (máx. $maxVersionsDeleted)' : ''}';
    return '$activePart · $extraPart · $delPart';
  }

  static const String preset7DaysId = 'preset_7d';
  static const String preset30DaysId = 'preset_30d';
  static const String preset90DaysId = 'preset_90d';
  static const String presetUnlimitedId = 'preset_unlimited';

  static const List<RetentionPolicy> builtInPolicies = [
    RetentionPolicy(
      id: preset7DaysId,
      name: '7 días',
      description: 'Conserva versiones inactivas y archivos borrados durante 7 días desde su inactivación.',
      maxVersionsExists: 5,
      retainExtraDays: 7,
      maxVersionsDeleted: 1,
      retainOnlyDays: 7,
      isBuiltIn: true,
    ),
    RetentionPolicy(
      id: preset30DaysId,
      name: '30 días (Recomendada)',
      description: 'Hasta 10 versiones por archivo; inactivas y borrados protegidos 30 días desde su cambio.',
      maxVersionsExists: 10,
      retainExtraDays: 30,
      maxVersionsDeleted: 2,
      retainOnlyDays: 30,
      isBuiltIn: true,
    ),
    RetentionPolicy(
      id: preset90DaysId,
      name: '90 días',
      description: 'Retención trimestral para versiones anteriores y recuperación tras borrado.',
      maxVersionsExists: 20,
      retainExtraDays: 90,
      maxVersionsDeleted: 3,
      retainOnlyDays: 90,
      isBuiltIn: true,
    ),
    RetentionPolicy(
      id: presetUnlimitedId,
      name: 'Ilimitada',
      description: 'Conserva indefinidamente todas las versiones históricas y archivos eliminados.',
      maxVersionsExists: null,
      retainExtraDays: null,
      maxVersionsDeleted: null,
      retainOnlyDays: null,
      isBuiltIn: true,
    ),
  ];

  RetentionPolicy copyWith({
    String? name,
    String? description,
    int? maxVersionsExists,
    bool clearMaxVersionsExists = false,
    int? retainExtraDays,
    bool clearRetainExtraDays = false,
    int? maxVersionsDeleted,
    bool clearMaxVersionsDeleted = false,
    int? retainOnlyDays,
    bool clearRetainOnlyDays = false,
  }) {
    return RetentionPolicy(
      id: id,
      name: name ?? this.name,
      description: description ?? this.description,
      maxVersionsExists:
          clearMaxVersionsExists ? null : (maxVersionsExists ?? this.maxVersionsExists),
      retainExtraDays: clearRetainExtraDays ? null : (retainExtraDays ?? this.retainExtraDays),
      maxVersionsDeleted:
          clearMaxVersionsDeleted ? null : (maxVersionsDeleted ?? this.maxVersionsDeleted),
      retainOnlyDays: clearRetainOnlyDays ? null : (retainOnlyDays ?? this.retainOnlyDays),
      isBuiltIn: isBuiltIn,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'description': description,
        'maxVersionsExists': maxVersionsExists,
        'retainExtraDays': retainExtraDays,
        'maxVersionsDeleted': maxVersionsDeleted,
        'retainOnlyDays': retainOnlyDays,
        'isBuiltIn': isBuiltIn,
      };

  factory RetentionPolicy.fromJson(Map<String, dynamic> json) {
    // Compatibilidad retroactiva con políticas guardadas en v1.1.0 (`retainDays`/`deletedRetainDays`)
    final legacyDays = json['retainDays'] as int?;
    final legacyDelDays = json['deletedRetainDays'] as int?;
    final legacyMinVer = json['minVersions'] as int?;

    final hasNewFields = json.containsKey('retainExtraDays') ||
        json.containsKey('retainOnlyDays') ||
        json.containsKey('maxVersionsExists') ||
        json.containsKey('maxVersionsDeleted');

    return RetentionPolicy(
      id: json['id'] as String,
      name: json['name'] as String? ?? 'Política personalizada',
      description: json['description'] as String? ?? '',
      maxVersionsExists: hasNewFields
          ? (json['maxVersionsExists'] as int?)
          : (legacyMinVer != null && legacyDays != null ? legacyMinVer.clamp(1, 10000) : null),
      retainExtraDays: hasNewFields ? (json['retainExtraDays'] as int?) : legacyDays,
      maxVersionsDeleted: hasNewFields
          ? (json['maxVersionsDeleted'] as int?)
          : (legacyDays != null ? 2 : null),
      retainOnlyDays:
          hasNewFields ? (json['retainOnlyDays'] as int?) : (legacyDelDays ?? legacyDays),
      isBuiltIn: json['isBuiltIn'] as bool? ?? false,
    );
  }
}

/// Método de autenticación para un origen o destino remoto SFTP.
enum SftpAuthType {
  /// Autenticación con clave privada SSH (p. ej. `~/.ssh/id_rsa` o `~/.ssh/id_ed25519`).
  sshKey,

  /// Autenticación clásica con usuario y contraseña (guardada en el llavero cifrado).
  password;

  String get label => switch (this) {
        SftpAuthType.sshKey => 'Clave SSH (id_rsa / id_ed25519)',
        SftpAuthType.password => 'Usuario y contraseña',
      };

  static SftpAuthType fromName(String? name) {
    return SftpAuthType.values.firstWhere(
      (v) => v.name == name,
      orElse: () => SftpAuthType.sshKey,
    );
  }
}

/// Configuración de conexión SFTP para respaldar carpetas remotas (ej. `sftp://root@host/var/www`)
/// o restaurar archivos directamente sobre un servidor SFTP.
///
/// Las contraseñas y *passphrases* **nunca** se guardan aquí ni en JSON; se gestionan
/// únicamente en memoria o en el llavero cifrado del sistema ([BackupKeyStore]).
class SftpSourceConfig {
  const SftpSourceConfig({
    required this.host,
    this.port = 22,
    required this.username,
    this.authType = SftpAuthType.sshKey,
    this.privateKeyPath,
    this.hostKeyFingerprint,
  });

  final String host;
  final int port;
  final String username;
  final SftpAuthType authType;

  /// Ruta local a la clave privada SSH (p. ej. `/home/usuario/.ssh/id_rsa`).
  final String? privateKeyPath;

  /// Huella SHA-256 verificada del servidor (`ssh-ed25519 SHA256:...`) para evitar ataques MITM.
  final String? hostKeyFingerprint;

  /// Ruta estimada de la clave pública asociada (`.pub`), útil para sugerir `ssh-copy-id`.
  String get suggestedPublicKeyPath {
    final priv = privateKeyPath?.trim();
    if (priv == null || priv.isEmpty) return '~/.ssh/id_rsa.pub';
    return priv.endsWith('.pub') ? priv : '$priv.pub';
  }

  /// Comando listo para copiar/ejecutar en Ubuntu y autorizar la clave pública en el servidor.
  String get sshCopyIdCommand {
    final portFlag = port != 22 ? '-p $port ' : '';
    final user = username.trim().isEmpty ? 'root' : username.trim();
    final targetHost = host.trim().isEmpty ? 'dominio-o-IP' : host.trim();
    return 'ssh-copy-id $portFlag-i $suggestedPublicKeyPath $user@$targetHost';
  }

  /// Etiqueta compacta del servidor (`root@dominio` o `root@dominio:2222`).
  String get endpointLabel {
    final portSuffix = port != 22 ? ':$port' : '';
    return '$username@$host$portSuffix';
  }

  /// Construye la URI visual `sftp://usuario@host[:puerto]/ruta`.
  String displayUriForPath(String remotePath) {
    final cleanPath = normalizeRemotePath(remotePath);
    final portSuffix = port != 22 ? ':$port' : '';
    return 'sftp://$username@$host$portSuffix$cleanPath';
  }

  /// Normaliza una ruta remota POSIX asegurando que empieza por `/` y sin `/` sobrantes al final.
  static String normalizeRemotePath(String rawPath) {
    var s = rawPath.trim().replaceAll(r'\', '/');
    if (s.isEmpty) return '/';
    if (!s.startsWith('/')) s = '/$s';
    s = s.replaceAll(RegExp(r'/+'), '/');
    if (s.length > 1 && s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  /// Parsea una URI tipo `sftp://root@dominio-o-IP:2222/var/www` o `root@dominio:/var/www`.
  /// Devuelve `null` si el texto no tiene formato reconocible.
  static ({String? username, String host, int port, String? remotePath})? tryParseSftpUri(
    String raw,
  ) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    // Formato SCP / rsync: usuario@host:/var/www
    if (!trimmed.contains('://') && trimmed.contains('@') && trimmed.contains(':')) {
      final atIdx = trimmed.indexOf('@');
      final colonIdx = trimmed.indexOf(':', atIdx + 1);
      if (atIdx > 0 && colonIdx > atIdx + 1) {
        final user = trimmed.substring(0, atIdx).trim();
        final host = trimmed.substring(atIdx + 1, colonIdx).trim();
        final pathPart = trimmed.substring(colonIdx + 1).trim();
        if (host.isNotEmpty) {
          return (
            username: user.isEmpty ? null : user,
            host: host,
            port: 22,
            remotePath: pathPart.isEmpty ? null : normalizeRemotePath(pathPart),
          );
        }
      }
    }

    final normalizedInput = trimmed.contains('://') ? trimmed : 'sftp://$trimmed';
    final uri = Uri.tryParse(normalizedInput);
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'sftp' && uri.scheme != 'ssh') return null;

    String? user;
    if (uri.userInfo.isNotEmpty) {
      // Si alguien pega user:pass@host, ignoramos la contraseña por seguridad y nos quedamos con user
      final colon = uri.userInfo.indexOf(':');
      user = Uri.decodeComponent(colon >= 0 ? uri.userInfo.substring(0, colon) : uri.userInfo);
    }
    final port = uri.hasPort && uri.port > 0 ? uri.port : 22;
    final decodedPath = Uri.decodeComponent(uri.path);
    final remotePath = decodedPath.trim().isEmpty ? null : normalizeRemotePath(decodedPath);
    return (
      username: (user == null || user.isEmpty) ? null : user,
      host: uri.host,
      port: port,
      remotePath: remotePath,
    );
  }

  SftpSourceConfig copyWith({
    String? host,
    int? port,
    String? username,
    SftpAuthType? authType,
    String? privateKeyPath,
    bool clearPrivateKeyPath = false,
    String? hostKeyFingerprint,
    bool clearHostKeyFingerprint = false,
  }) {
    return SftpSourceConfig(
      host: host ?? this.host,
      port: port ?? this.port,
      username: username ?? this.username,
      authType: authType ?? this.authType,
      privateKeyPath: clearPrivateKeyPath ? null : (privateKeyPath ?? this.privateKeyPath),
      hostKeyFingerprint:
          clearHostKeyFingerprint ? null : (hostKeyFingerprint ?? this.hostKeyFingerprint),
    );
  }

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'username': username,
        'authType': authType.name,
        if (privateKeyPath != null && privateKeyPath!.trim().isNotEmpty)
          'privateKeyPath': privateKeyPath,
        if (hostKeyFingerprint != null && hostKeyFingerprint!.trim().isNotEmpty)
          'hostKeyFingerprint': hostKeyFingerprint,
      };

  factory SftpSourceConfig.fromJson(Map<String, dynamic> json) {
    return SftpSourceConfig(
      host: (json['host'] as String? ?? '').trim(),
      port: (json['port'] as int?) ?? 22,
      username: (json['username'] as String? ?? 'root').trim(),
      authType: SftpAuthType.fromName(json['authType'] as String?),
      privateKeyPath: json['privateKeyPath'] as String?,
      hostKeyFingerprint: json['hostKeyFingerprint'] as String?,
    );
  }
}

/// Destino remoto SFTP para restaurar archivos directamente en un servidor SSH/SFTP.
class SftpRestoreTarget {
  const SftpRestoreTarget({
    required this.config,
    this.password,
    this.passphrase,
  });

  final SftpSourceConfig config;
  final String? password;
  final String? passphrase;
}

/// Resultado de probar una conexión SFTP desde el editor de planes o restauración.
class SftpConnectionTestResult {
  const SftpConnectionTestResult({
    required this.ok,
    required this.message,
    this.hostKeyFingerprint,
    this.verifiedPaths = const [],
    this.missingPaths = const [],
  });

  final bool ok;
  final String message;
  final String? hostKeyFingerprint;
  final List<String> verifiedPaths;
  final List<String> missingPaths;
}

/// Plan de backup independiente configurado por el usuario en el cliente de escritorio.
class BackupPlan {
  const BackupPlan({
    required this.id,
    required this.name,
    required this.sourcePaths,
    this.sftpSource,
    this.excludePatterns = defaultExcludePatterns,
    this.retentionPolicyId = RetentionPolicy.preset30DaysId,
    this.schedule = BackupSchedule.daily,
    this.enableCompression = true,
    this.enableDeduplication = true,
    this.enableEncryption = false,
    this.encryptionSaltBase64,
    this.encryptionVerifierBase64,
    this.autoReclamation = true,
    this.autoVerifyAfterBackup = true,
    this.enableJournal = false,
    this.journalPersistAcrossRestarts = false,
    this.preservePermissions = true,
    this.preserveAcl = true,
    this.preserveXattrs = true,
    this.preserveLinks = true,
    this.ignoreVanishedFiles = false,
    this.preBackupCommand,
    this.postBackupCommand,
    this.runHooksLocallyOnSftp = false,
    this.deviceName,
    this.remoteHostOverride,
    this.planManifestDriveFileId,
    this.enabled = true,
    this.paused = false,
    this.pausedUntil,
    this.retiredAt,
    this.lastRetentionCheckAt,
    required this.createdAt,
    this.lastRunAt,
    this.lastSnapshotId,
    this.lastStatus,
    this.lastError,
    this.lastVerifiedAt,
    this.lastVerifyOk,
    this.lastVerifySummary,
  });

  static const List<String> defaultExcludePatterns = [
    '.git',
    'node_modules',
    'build',
    '.dart_tool',
    '__pycache__',
    '.cache',
    '*.tmp',
    '*.swp',
    '*.cucutmp',
  ];

  final String id;
  final String name;
  final List<String> sourcePaths;

  /// Si no es `null`, el plan respalda rutas remotas desde este servidor SFTP en lugar de disco local.
  final SftpSourceConfig? sftpSource;

  bool get isSftpPlan => sftpSource != null;
  final List<String> excludePatterns;
  final String retentionPolicyId;
  final BackupSchedule schedule;
  final bool enableCompression;
  final bool enableDeduplication;
  final bool enableEncryption;
  final String? encryptionSaltBase64;
  final String? encryptionVerifierBase64;

  /// Compacta contenedores fragmentados automáticamente (umbral >= 50 %, máx. 4 packs/ciclo).
  final bool autoReclamation;

  /// Ejecuta una verificación rápida de integridad en Drive al terminar cada backup (~1-2 s, sin descargas).
  final bool autoVerifyAfterBackup;

  /// Acelera copias incrementales mediante un diario de cambios en tiempo real (`inotify`)
  /// con *fallback* automático al escaneo completo tras reinicios o desbordamientos.
  final bool enableJournal;

  /// Si es `true` (y [enableJournal] está activo), persiste el estado del diario en disco
  /// para mantenerlo activo tras reiniciar el ordenador y omite el reescaneo periódico automático.
  final bool journalPersistAcrossRestarts;

  /// Preserva permisos POSIX (`chmod`, bits especiales y uid/gid best-effort) al respaldar y restaurar.
  final bool preservePermissions;

  /// Preserva listas de control de acceso POSIX (ACL de acceso y por defecto en Linux).
  final bool preserveAcl;

  /// Preserva atributos extendidos (`xattrs`, ej. `user.*`) al respaldar y restaurar.
  final bool preserveXattrs;

  /// Preserva enlaces simbólicos (`symlinks`) y enlaces duros (`hard links`) sin duplicar datos.
  final bool preserveLinks;

  /// Si es `true`, ignora sin generar aviso (warning) los archivos que desaparezcan
  /// o no existan durante el backup.
  final bool ignoreVanishedFiles;

  /// Comando o ruta a script `.sh` que se ejecuta antes de iniciar el backup.
  final String? preBackupCommand;

  /// Comando o ruta a script `.sh` que se ejecuta al finalizar el backup.
  final String? postBackupCommand;

  /// En planes SFTP, si es `false` (por defecto) los comandos pre/post se ejecutan
  /// en el servidor remoto por SSH; si es `true`, se ejecutan localmente en este PC.
  final bool runHooksLocallyOnSftp;

  bool get hasPreBackupCommand => (preBackupCommand?.trim().isNotEmpty ?? false);
  bool get hasPostBackupCommand => (postBackupCommand?.trim().isNotEmpty ?? false);
  bool get hasBackupHooks => hasPreBackupCommand || hasPostBackupCommand;

  /// Nombre amigable y editable del equipo/máquina al que pertenece este plan (ej. "PC Casa").
  final String? deviceName;

  /// Si este plan se importó desde otro PC o tras un formateo, apunta a la carpeta original en Drive.
  final String? remoteHostOverride;

  /// ID en Google Drive del manifiesto autocontenido `plan.json`.
  final String? planManifestDriveFileId;

  final bool enabled;

  /// Si el plan está pausado (temporalmente hasta `pausedUntil` o indefinidamente si `pausedUntil == null`).
  final bool paused;
  final DateTime? pausedUntil;

  /// Si no es `null`, el plan fue retirado al **Histórico** (solo lectura/restauración):
  /// no ejecuta copias nuevas, sus versiones activas fueron marcadas como inactivas y
  /// se auto-elimina cuando expira su política de retención.
  final DateTime? retiredAt;

  /// Última vez que el planificador evaluó la retención automática sobre este plan.
  final DateTime? lastRetentionCheckAt;

  bool get isRetired => retiredAt != null;

  /// Fecha estimada en la que caducarán todas las versiones del plan retirado según [policy].
  /// Devuelve `null` si el plan no está retirado o si la política conserva copias indefinidamente.
  DateTime? estimatedRetirementExpiry(RetentionPolicy policy) {
    final retired = retiredAt?.toUtc();
    if (retired == null || policy.isUnlimited) return null;
    if (policy.maxVersionsDeleted == 0) return retired;
    final onlyDays = policy.retainOnlyDays;
    if (onlyDays == null) return null;
    final extraDays = policy.retainExtraDays;
    final keepsExtraIndefinitely = extraDays == null &&
        (policy.maxVersionsDeleted == null || policy.maxVersionsDeleted! > 1);
    if (keepsExtraIndefinitely) return null;
    final maxDays = (extraDays != null && extraDays > onlyDays) ? extraDays : onlyDays;
    return retired.add(Duration(days: maxDays));
  }

  final DateTime createdAt;
  final DateTime? lastRunAt;
  final String? lastSnapshotId;
  final String? lastStatus;
  final String? lastError;
  final DateTime? lastVerifiedAt;
  final bool? lastVerifyOk;
  final String? lastVerifySummary;

  /// Indica si el plan está pausado en el instante [at] (por defecto ahora).
  bool isPausedAt([DateTime? at]) {
    if (!paused) return false;
    final until = pausedUntil;
    if (until == null) return true;
    final nowUtc = (at ?? DateTime.now()).toUtc();
    return nowUtc.isBefore(until.toUtc());
  }

  bool get isCurrentlyPaused => isPausedAt();

  BackupPlan copyWith({
    String? name,
    List<String>? sourcePaths,
    SftpSourceConfig? sftpSource,
    bool clearSftpSource = false,
    List<String>? excludePatterns,
    String? retentionPolicyId,
    BackupSchedule? schedule,
    bool? enableCompression,
    bool? enableDeduplication,
    bool? enableEncryption,
    String? encryptionSaltBase64,
    String? encryptionVerifierBase64,
    bool clearEncryption = false,
    bool? autoReclamation,
    bool? autoVerifyAfterBackup,
    bool? enableJournal,
    bool? journalPersistAcrossRestarts,
    bool? preservePermissions,
    bool? preserveAcl,
    bool? preserveXattrs,
    bool? preserveLinks,
    bool? ignoreVanishedFiles,
    String? preBackupCommand,
    bool clearPreBackupCommand = false,
    String? postBackupCommand,
    bool clearPostBackupCommand = false,
    bool? runHooksLocallyOnSftp,
    String? deviceName,
    String? remoteHostOverride,
    String? planManifestDriveFileId,
    bool? enabled,
    bool? paused,
    DateTime? pausedUntil,
    bool clearPausedUntil = false,
    DateTime? retiredAt,
    bool clearRetiredAt = false,
    DateTime? lastRetentionCheckAt,
    bool clearLastRetentionCheckAt = false,
    DateTime? lastRunAt,
    String? lastSnapshotId,
    String? lastStatus,
    String? lastError,
    bool clearLastError = false,
    DateTime? lastVerifiedAt,
    bool? lastVerifyOk,
    String? lastVerifySummary,
  }) {
    return BackupPlan(
      id: id,
      name: name ?? this.name,
      sourcePaths: sourcePaths ?? this.sourcePaths,
      sftpSource: clearSftpSource ? null : (sftpSource ?? this.sftpSource),
      excludePatterns: excludePatterns ?? this.excludePatterns,
      retentionPolicyId: retentionPolicyId ?? this.retentionPolicyId,
      schedule: schedule ?? this.schedule,
      enableCompression: enableCompression ?? this.enableCompression,
      enableDeduplication: enableDeduplication ?? this.enableDeduplication,
      enableEncryption: clearEncryption ? false : (enableEncryption ?? this.enableEncryption),
      encryptionSaltBase64:
          clearEncryption ? null : (encryptionSaltBase64 ?? this.encryptionSaltBase64),
      encryptionVerifierBase64:
          clearEncryption ? null : (encryptionVerifierBase64 ?? this.encryptionVerifierBase64),
      autoReclamation: autoReclamation ?? this.autoReclamation,
      autoVerifyAfterBackup: autoVerifyAfterBackup ?? this.autoVerifyAfterBackup,
      enableJournal: enableJournal ?? this.enableJournal,
      journalPersistAcrossRestarts:
          journalPersistAcrossRestarts ?? this.journalPersistAcrossRestarts,
      preservePermissions: preservePermissions ?? this.preservePermissions,
      preserveAcl: preserveAcl ?? this.preserveAcl,
      preserveXattrs: preserveXattrs ?? this.preserveXattrs,
      preserveLinks: preserveLinks ?? this.preserveLinks,
      ignoreVanishedFiles: ignoreVanishedFiles ?? this.ignoreVanishedFiles,
      preBackupCommand:
          clearPreBackupCommand ? null : (preBackupCommand ?? this.preBackupCommand),
      postBackupCommand:
          clearPostBackupCommand ? null : (postBackupCommand ?? this.postBackupCommand),
      runHooksLocallyOnSftp: runHooksLocallyOnSftp ?? this.runHooksLocallyOnSftp,
      deviceName: deviceName ?? this.deviceName,
      remoteHostOverride: remoteHostOverride ?? this.remoteHostOverride,
      planManifestDriveFileId: planManifestDriveFileId ?? this.planManifestDriveFileId,
      enabled: enabled ?? this.enabled,
      paused: paused ?? this.paused,
      pausedUntil: clearPausedUntil ? null : (pausedUntil ?? this.pausedUntil),
      retiredAt: clearRetiredAt ? null : (retiredAt ?? this.retiredAt),
      lastRetentionCheckAt: clearLastRetentionCheckAt
          ? null
          : (lastRetentionCheckAt ?? this.lastRetentionCheckAt),
      createdAt: createdAt,
      lastRunAt: lastRunAt ?? this.lastRunAt,
      lastSnapshotId: lastSnapshotId ?? this.lastSnapshotId,
      lastStatus: lastStatus ?? this.lastStatus,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      lastVerifiedAt: lastVerifiedAt ?? this.lastVerifiedAt,
      lastVerifyOk: lastVerifyOk ?? this.lastVerifyOk,
      lastVerifySummary: lastVerifySummary ?? this.lastVerifySummary,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'sourcePaths': sourcePaths,
        if (sftpSource != null) 'sftpSource': sftpSource!.toJson(),
        'excludePatterns': excludePatterns,
        'retentionPolicyId': retentionPolicyId,
        'schedule': schedule.name,
        'enableCompression': enableCompression,
        'enableDeduplication': enableDeduplication,
        'enableEncryption': enableEncryption,
        'encryptionSaltBase64': encryptionSaltBase64,
        'encryptionVerifierBase64': encryptionVerifierBase64,
        'autoReclamation': autoReclamation,
        'autoVerifyAfterBackup': autoVerifyAfterBackup,
        'enableJournal': enableJournal,
        'journalPersistAcrossRestarts': journalPersistAcrossRestarts,
        'preservePermissions': preservePermissions,
        'preserveAcl': preserveAcl,
        'preserveXattrs': preserveXattrs,
        'preserveLinks': preserveLinks,
        if (ignoreVanishedFiles) 'ignoreVanishedFiles': true,
        if (hasPreBackupCommand) 'preBackupCommand': preBackupCommand!.trim(),
        if (hasPostBackupCommand) 'postBackupCommand': postBackupCommand!.trim(),
        if (runHooksLocallyOnSftp) 'runHooksLocallyOnSftp': true,
        'deviceName': deviceName,
        'remoteHostOverride': remoteHostOverride,
        'planManifestDriveFileId': planManifestDriveFileId,
        'enabled': enabled,
        'paused': paused,
        'pausedUntil': pausedUntil?.toUtc().toIso8601String(),
        if (retiredAt != null) 'retiredAt': retiredAt!.toUtc().toIso8601String(),
        if (lastRetentionCheckAt != null)
          'lastRetentionCheckAt': lastRetentionCheckAt!.toUtc().toIso8601String(),
        'createdAt': createdAt.toIso8601String(),
        'lastRunAt': lastRunAt?.toIso8601String(),
        'lastSnapshotId': lastSnapshotId,
        'lastStatus': lastStatus,
        'lastError': lastError,
        if (lastVerifiedAt != null) 'lastVerifiedAt': lastVerifiedAt!.toIso8601String(),
        if (lastVerifyOk != null) 'lastVerifyOk': lastVerifyOk,
        if (lastVerifySummary != null) 'lastVerifySummary': lastVerifySummary,
      };

  factory BackupPlan.fromJson(Map<String, dynamic> json) {
    return BackupPlan(
      id: json['id'] as String,
      name: json['name'] as String? ?? 'Plan de backup',
      sourcePaths: (json['sourcePaths'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList(),
      sftpSource: json['sftpSource'] is Map<String, dynamic>
          ? SftpSourceConfig.fromJson(json['sftpSource'] as Map<String, dynamic>)
          : null,
      excludePatterns: (json['excludePatterns'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          defaultExcludePatterns,
      retentionPolicyId: json['retentionPolicyId'] as String? ?? RetentionPolicy.preset30DaysId,
      schedule: BackupSchedule.fromName(json['schedule'] as String?),
      enableCompression: json['enableCompression'] as bool? ?? true,
      enableDeduplication: json['enableDeduplication'] as bool? ?? true,
      enableEncryption: json['enableEncryption'] as bool? ?? false,
      encryptionSaltBase64: json['encryptionSaltBase64'] as String?,
      encryptionVerifierBase64: json['encryptionVerifierBase64'] as String?,
      autoReclamation: json['autoReclamation'] as bool? ?? true,
      autoVerifyAfterBackup: json['autoVerifyAfterBackup'] as bool? ?? true,
      enableJournal: json['enableJournal'] as bool? ?? false,
      journalPersistAcrossRestarts: json['journalPersistAcrossRestarts'] as bool? ?? false,
      preservePermissions: json['preservePermissions'] as bool? ?? true,
      preserveAcl: json['preserveAcl'] as bool? ?? true,
      preserveXattrs: json['preserveXattrs'] as bool? ?? true,
      preserveLinks: json['preserveLinks'] as bool? ?? true,
      ignoreVanishedFiles: json['ignoreVanishedFiles'] as bool? ?? false,
      preBackupCommand: (json['preBackupCommand'] as String?)?.trim().isNotEmpty == true
          ? (json['preBackupCommand'] as String).trim()
          : null,
      postBackupCommand: (json['postBackupCommand'] as String?)?.trim().isNotEmpty == true
          ? (json['postBackupCommand'] as String).trim()
          : null,
      runHooksLocallyOnSftp: json['runHooksLocallyOnSftp'] as bool? ?? false,
      deviceName: json['deviceName'] as String?,
      remoteHostOverride: json['remoteHostOverride'] as String?,
      planManifestDriveFileId: json['planManifestDriveFileId'] as String?,
      enabled: json['enabled'] as bool? ?? true,
      paused: json['paused'] as bool? ?? false,
      pausedUntil: DateTime.tryParse(json['pausedUntil'] as String? ?? ''),
      retiredAt: DateTime.tryParse(json['retiredAt'] as String? ?? ''),
      lastRetentionCheckAt: DateTime.tryParse(json['lastRetentionCheckAt'] as String? ?? ''),
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
      lastRunAt: DateTime.tryParse(json['lastRunAt'] as String? ?? ''),
      lastSnapshotId: json['lastSnapshotId'] as String?,
      lastStatus: json['lastStatus'] as String?,
      lastError: json['lastError'] as String?,
      lastVerifiedAt: DateTime.tryParse(json['lastVerifiedAt'] as String? ?? ''),
      lastVerifyOk: json['lastVerifyOk'] as bool?,
      lastVerifySummary: json['lastVerifySummary'] as String?,
    );
  }
}

/// Referencia ordenada a una extensión (bloque deduplicado por SHA-256) dentro de un archivo.
class ChunkRef {
  const ChunkRef({
    required this.sha256,
    required this.rawSize,
  });

  final String sha256;
  final int rawSize;

  Map<String, dynamic> toJson() => {
        'h': sha256,
        's': rawSize,
      };

  factory ChunkRef.fromJson(Map<String, dynamic> json) => ChunkRef(
        sha256: json['h'] as String,
        rawSize: json['s'] as int? ?? 0,
      );
}

/// Ubicación física de un bloque deduplicado dentro de un contenedor `.cucupack`.
class PackChunkLocation {
  const PackChunkLocation({
    required this.packId,
    required this.offset,
    required this.storedSize,
    required this.rawSize,
    required this.compressed,
    required this.encrypted,
  });

  final String packId;
  final int offset;
  final int storedSize;
  final int rawSize;
  final bool compressed;
  final bool encrypted;

  Map<String, dynamic> toJson() => {
        'p': packId,
        'o': offset,
        'z': storedSize,
        'r': rawSize,
        'c': compressed ? 1 : 0,
        'e': encrypted ? 1 : 0,
      };

  factory PackChunkLocation.fromJson(Map<String, dynamic> json) => PackChunkLocation(
        packId: json['p'] as String,
        offset: json['o'] as int? ?? 0,
        storedSize: json['z'] as int? ?? 0,
        rawSize: json['r'] as int? ?? 0,
        compressed: (json['c'] as int? ?? 0) == 1,
        encrypted: (json['e'] as int? ?? 0) == 1,
      );
}

/// Metadatos de un contenedor `.cucupack` almacenado en Google Drive.
class PackInfo {
  const PackInfo({
    required this.packId,
    required this.driveFileId,
    required this.sizeBytes,
    required this.chunkCount,
    required this.createdAt,
  });

  final String packId;
  final String driveFileId;
  final int sizeBytes;
  final int chunkCount;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
        'packId': packId,
        'driveFileId': driveFileId,
        'sizeBytes': sizeBytes,
        'chunkCount': chunkCount,
        'createdAt': createdAt.toIso8601String(),
      };

  factory PackInfo.fromJson(Map<String, dynamic> json) => PackInfo(
        packId: json['packId'] as String,
        driveFileId: json['driveFileId'] as String,
        sizeBytes: json['sizeBytes'] as int? ?? 0,
        chunkCount: json['chunkCount'] as int? ?? 0,
        createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
      );
}

/// Tipo de entrada POSIX dentro de un snapshot.
enum SnapshotEntryType {
  file,
  dir,
  symlink,
  hardlink;

  static SnapshotEntryType fromJsonValue(String? raw, {required bool isFolder}) {
    if (raw == 'symlink') return SnapshotEntryType.symlink;
    if (raw == 'hardlink') return SnapshotEntryType.hardlink;
    if (raw == 'dir' || isFolder) return SnapshotEntryType.dir;
    return SnapshotEntryType.file;
  }
}

/// Entrada de archivo, carpeta, enlace simbólico o enlace duro dentro de un punto temporal (snapshot).
class SnapshotFileEntry {
  const SnapshotFileEntry({
    required this.relativePath,
    required this.sourceRoot,
    required this.isFolder,
    required this.size,
    required this.modifiedAt,
    this.mode = 0,
    this.chunks = const [],
    this.fileSha256,
    this.entryType,
    this.symlinkTarget,
    this.hardlinkTarget,
    this.uid,
    this.gid,
    this.aclAccessBase64,
    this.aclDefaultBase64,
    this.xattrs = const {},
  });

  final String relativePath;
  final String sourceRoot;
  final bool isFolder;
  final int size;
  final DateTime modifiedAt;
  final int mode;
  final List<ChunkRef> chunks;
  final String? fileSha256;
  final SnapshotEntryType? entryType;
  final String? symlinkTarget;
  final String? hardlinkTarget;
  final int? uid;
  final int? gid;
  final String? aclAccessBase64;
  final String? aclDefaultBase64;
  final Map<String, String> xattrs;

  SnapshotEntryType get effectiveType =>
      entryType ??
      (isFolder
          ? SnapshotEntryType.dir
          : (symlinkTarget != null
              ? SnapshotEntryType.symlink
              : (hardlinkTarget != null ? SnapshotEntryType.hardlink : SnapshotEntryType.file)));

  bool get isSymlink => effectiveType == SnapshotEntryType.symlink;
  bool get isHardlink => effectiveType == SnapshotEntryType.hardlink;

  Map<String, dynamic> toJson() {
    final type = effectiveType;
    return {
      'p': relativePath,
      'r': sourceRoot,
      'd': isFolder ? 1 : 0,
      's': size,
      'm': modifiedAt.millisecondsSinceEpoch,
      if (mode != 0) 'x': mode,
      if (chunks.isNotEmpty) 'c': chunks.map((e) => e.toJson()).toList(),
      if (fileSha256 != null) 'h': fileSha256,
      if (type == SnapshotEntryType.symlink || type == SnapshotEntryType.hardlink) 'et': type.name,
      if (symlinkTarget != null) 'sl': symlinkTarget,
      if (hardlinkTarget != null) 'hl': hardlinkTarget,
      if (uid != null) 'u': uid,
      if (gid != null) 'g': gid,
      if (aclAccessBase64 != null) 'aa': aclAccessBase64,
      if (aclDefaultBase64 != null) 'ad': aclDefaultBase64,
      if (xattrs.isNotEmpty) 'xa': xattrs,
    };
  }

  factory SnapshotFileEntry.fromJson(Map<String, dynamic> json) {
    final isFolder = (json['d'] as int? ?? 0) == 1;
    final rawXattrs = json['xa'] as Map<String, dynamic>?;
    return SnapshotFileEntry(
      relativePath: json['p'] as String,
      sourceRoot: json['r'] as String? ?? '',
      isFolder: isFolder,
      size: json['s'] as int? ?? 0,
      modifiedAt: DateTime.fromMillisecondsSinceEpoch(json['m'] as int? ?? 0),
      mode: json['x'] as int? ?? 0,
      chunks: (json['c'] as List<dynamic>? ?? const [])
          .map((e) => ChunkRef.fromJson(e as Map<String, dynamic>))
          .toList(),
      fileSha256: json['h'] as String?,
      entryType: SnapshotEntryType.fromJsonValue(json['et'] as String?, isFolder: isFolder),
      symlinkTarget: json['sl'] as String?,
      hardlinkTarget: json['hl'] as String?,
      uid: json['u'] as int?,
      gid: json['g'] as int?,
      aclAccessBase64: json['aa'] as String?,
      aclDefaultBase64: json['ad'] as String?,
      xattrs: rawXattrs == null
          ? const {}
          : rawXattrs.map((k, v) => MapEntry(k, v.toString())),
    );
  }
}

/// Registro individual de versión de un archivo con estado Activo / Inactivo.
/// Permite aplicar retención por archivo contando los días exactamente desde [deactivatedAt]
/// y reconstruir cualquier punto temporal.
class FileVersionRecord {
  const FileVersionRecord({
    required this.versionId,
    required this.relativePath,
    required this.sourceRoot,
    required this.snapshotId,
    required this.backedUpAt,
    this.deactivatedAt,
    this.deletedInSource = false,
    required this.size,
    required this.modifiedAt,
    this.mode = 0,
    this.chunks = const [],
    this.entryType = SnapshotEntryType.file,
    this.symlinkTarget,
    this.hardlinkTarget,
    this.uid,
    this.gid,
    this.aclAccessBase64,
    this.aclDefaultBase64,
    this.xattrs = const {},
  });

  final String versionId;
  final String relativePath;
  final String sourceRoot;
  final String snapshotId;
  final DateTime backedUpAt;

  /// `null` mientras el archivo exista con esta versión en el PC (**ACTIVO**).
  /// Cuando se modifica o se borra del PC, pasa a **INACTIVO** con la fecha exacta del cambio.
  final DateTime? deactivatedAt;

  /// `true` si pasó a inactivo porque el archivo fue eliminado del PC;
  /// `false` si pasó a inactivo porque fue reemplazado por una versión más reciente.
  final bool deletedInSource;

  final int size;
  final DateTime modifiedAt;
  final int mode;
  final List<ChunkRef> chunks;
  final SnapshotEntryType entryType;
  final String? symlinkTarget;
  final String? hardlinkTarget;
  final int? uid;
  final int? gid;
  final String? aclAccessBase64;
  final String? aclDefaultBase64;
  final Map<String, String> xattrs;

  bool get isActive => deactivatedAt == null;
  bool get isSymlink => entryType == SnapshotEntryType.symlink;
  bool get isHardlink => entryType == SnapshotEntryType.hardlink;

  bool existedAt(DateTime pointInTime) {
    final t = pointInTime.toUtc();
    return !backedUpAt.toUtc().isAfter(t) &&
        (deactivatedAt == null || deactivatedAt!.toUtc().isAfter(t));
  }

  FileVersionRecord copyWith({
    DateTime? deactivatedAt,
    bool? deletedInSource,
  }) {
    return FileVersionRecord(
      versionId: versionId,
      relativePath: relativePath,
      sourceRoot: sourceRoot,
      snapshotId: snapshotId,
      backedUpAt: backedUpAt,
      deactivatedAt: deactivatedAt ?? this.deactivatedAt,
      deletedInSource: deletedInSource ?? this.deletedInSource,
      size: size,
      modifiedAt: modifiedAt,
      mode: mode,
      chunks: chunks,
      entryType: entryType,
      symlinkTarget: symlinkTarget,
      hardlinkTarget: hardlinkTarget,
      uid: uid,
      gid: gid,
      aclAccessBase64: aclAccessBase64,
      aclDefaultBase64: aclDefaultBase64,
      xattrs: xattrs,
    );
  }

  SnapshotFileEntry toSnapshotEntry() => SnapshotFileEntry(
        relativePath: relativePath,
        sourceRoot: sourceRoot,
        isFolder: false,
        size: size,
        modifiedAt: modifiedAt,
        mode: mode,
        chunks: chunks,
        entryType: entryType,
        symlinkTarget: symlinkTarget,
        hardlinkTarget: hardlinkTarget,
        uid: uid,
        gid: gid,
        aclAccessBase64: aclAccessBase64,
        aclDefaultBase64: aclDefaultBase64,
        xattrs: xattrs,
      );

  Map<String, dynamic> toJson() => {
        'v': versionId,
        'p': relativePath,
        'r': sourceRoot,
        'sn': snapshotId,
        'b': backedUpAt.millisecondsSinceEpoch,
        if (deactivatedAt != null) 'da': deactivatedAt!.millisecondsSinceEpoch,
        if (deletedInSource) 'del': 1,
        's': size,
        'm': modifiedAt.millisecondsSinceEpoch,
        if (mode != 0) 'x': mode,
        if (chunks.isNotEmpty) 'c': chunks.map((e) => e.toJson()).toList(),
        if (entryType != SnapshotEntryType.file) 'et': entryType.name,
        if (symlinkTarget != null) 'sl': symlinkTarget,
        if (hardlinkTarget != null) 'hl': hardlinkTarget,
        if (uid != null) 'u': uid,
        if (gid != null) 'g': gid,
        if (aclAccessBase64 != null) 'aa': aclAccessBase64,
        if (aclDefaultBase64 != null) 'ad': aclDefaultBase64,
        if (xattrs.isNotEmpty) 'xa': xattrs,
      };

  factory FileVersionRecord.fromJson(Map<String, dynamic> json) {
    final daMs = json['da'] as int?;
    final rawXattrs = json['xa'] as Map<String, dynamic>?;
    return FileVersionRecord(
      versionId: json['v'] as String,
      relativePath: json['p'] as String,
      sourceRoot: json['r'] as String? ?? '',
      snapshotId: json['sn'] as String? ?? '',
      backedUpAt: DateTime.fromMillisecondsSinceEpoch(json['b'] as int? ?? 0, isUtc: true),
      deactivatedAt:
          daMs != null ? DateTime.fromMillisecondsSinceEpoch(daMs, isUtc: true) : null,
      deletedInSource: (json['del'] as int? ?? 0) == 1,
      size: json['s'] as int? ?? 0,
      modifiedAt: DateTime.fromMillisecondsSinceEpoch(json['m'] as int? ?? 0, isUtc: true),
      mode: json['x'] as int? ?? 0,
      chunks: (json['c'] as List<dynamic>? ?? const [])
          .map((e) => ChunkRef.fromJson(e as Map<String, dynamic>))
          .toList(),
      entryType: SnapshotEntryType.fromJsonValue(json['et'] as String?, isFolder: false),
      symlinkTarget: json['sl'] as String?,
      hardlinkTarget: json['hl'] as String?,
      uid: json['u'] as int?,
      gid: json['g'] as int?,
      aclAccessBase64: json['aa'] as String?,
      aclDefaultBase64: json['ad'] as String?,
      xattrs: rawXattrs == null
          ? const {}
          : rawXattrs.map((k, v) => MapEntry(k, v.toString())),
    );
  }
}

/// Índice completo de versiones Activas / Inactivas por ruta de archivo (`versions.idx`).
/// Se cifra con AES-256-GCM en los planes cifrados para que ni siquiera las rutas queden en claro.
class BackupVersionIndex {
  BackupVersionIndex({
    Map<String, List<FileVersionRecord>>? versionsByPath,
  }) : versionsByPath = versionsByPath ?? <String, List<FileVersionRecord>>{};

  final Map<String, List<FileVersionRecord>> versionsByPath;

  int get totalVersions =>
      versionsByPath.values.fold<int>(0, (sum, list) => sum + list.length);

  int get activeFileCount =>
      versionsByPath.values.where((list) => list.any((v) => v.isActive)).length;

  int get inactiveVersionsCount => versionsByPath.values
      .fold<int>(0, (sum, list) => sum + list.where((v) => !v.isActive).length);

  Map<String, dynamic> toJson() => {
        'version': 1,
        'files': versionsByPath.map(
          (path, list) => MapEntry(path, list.map((v) => v.toJson()).toList()),
        ),
      };

  factory BackupVersionIndex.fromJson(Map<String, dynamic> json) {
    final rawFiles = json['files'] as Map<String, dynamic>? ?? const {};
    final map = <String, List<FileVersionRecord>>{};
    for (final kv in rawFiles.entries) {
      map[kv.key] = (kv.value as List<dynamic>? ?? const [])
          .map((e) => FileVersionRecord.fromJson(e as Map<String, dynamic>))
          .toList();
    }
    return BackupVersionIndex(versionsByPath: map);
  }
}

/// Resumen ligero de un punto temporal almacenado dentro del catálogo global del plan.
class BackupSnapshotSummary {
  const BackupSnapshotSummary({
    required this.id,
    required this.planId,
    required this.createdAt,
    required this.isFull,
    required this.totalFiles,
    required this.totalFolders,
    required this.changedFiles,
    required this.deletedFilesSincePrev,
    required this.logicalBytes,
    required this.newRawBytes,
    required this.newStoredBytes,
    required this.deduplicatedBytes,
    required this.compressedSavedBytes,
    required this.encrypted,
    required this.driveFileId,
  });

  final String id;
  final String planId;
  final DateTime createdAt;
  final bool isFull;
  final int totalFiles;
  final int totalFolders;
  final int changedFiles;
  final int deletedFilesSincePrev;
  final int logicalBytes;
  final int newRawBytes;
  final int newStoredBytes;
  final int deduplicatedBytes;
  final int compressedSavedBytes;
  final bool encrypted;
  final String driveFileId;

  Map<String, dynamic> toJson() => {
        'id': id,
        'planId': planId,
        'createdAt': createdAt.toIso8601String(),
        'isFull': isFull,
        'totalFiles': totalFiles,
        'totalFolders': totalFolders,
        'changedFiles': changedFiles,
        'deletedFilesSincePrev': deletedFilesSincePrev,
        'logicalBytes': logicalBytes,
        'newRawBytes': newRawBytes,
        'newStoredBytes': newStoredBytes,
        'deduplicatedBytes': deduplicatedBytes,
        'compressedSavedBytes': compressedSavedBytes,
        'encrypted': encrypted,
        'driveFileId': driveFileId,
      };

  factory BackupSnapshotSummary.fromJson(Map<String, dynamic> json) {
    return BackupSnapshotSummary(
      id: json['id'] as String,
      planId: json['planId'] as String? ?? '',
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
      isFull: json['isFull'] as bool? ?? false,
      totalFiles: json['totalFiles'] as int? ?? 0,
      totalFolders: json['totalFolders'] as int? ?? 0,
      changedFiles: json['changedFiles'] as int? ?? 0,
      deletedFilesSincePrev: json['deletedFilesSincePrev'] as int? ?? 0,
      logicalBytes: json['logicalBytes'] as int? ?? 0,
      newRawBytes: json['newRawBytes'] as int? ?? 0,
      newStoredBytes: json['newStoredBytes'] as int? ?? 0,
      deduplicatedBytes: json['deduplicatedBytes'] as int? ?? 0,
      compressedSavedBytes: json['compressedSavedBytes'] as int? ?? 0,
      encrypted: json['encrypted'] as bool? ?? false,
      driveFileId: json['driveFileId'] as String? ?? '',
    );
  }
}

/// Snapshot completo (árbol de archivos + extensiones) de un punto temporal concreto.
class BackupSnapshot {
  const BackupSnapshot({
    required this.summary,
    required this.entries,
  });

  final BackupSnapshotSummary summary;
  final List<SnapshotFileEntry> entries;

  Map<String, dynamic> toJson() => {
        'summary': summary.toJson(),
        'entries': entries.map((e) => e.toJson()).toList(),
      };

  factory BackupSnapshot.fromJson(Map<String, dynamic> json) {
    return BackupSnapshot(
      summary: BackupSnapshotSummary.fromJson(json['summary'] as Map<String, dynamic>),
      entries: (json['entries'] as List<dynamic>? ?? const [])
          .map((e) => SnapshotFileEntry.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

/// Catálogo maestro de un plan de backup (`catalog.json.gz`).
class BackupCatalog {
  BackupCatalog({
    required this.planId,
    this.version = 2,
    required this.updatedAt,
    this.driveFileId,
    this.versionIndexDriveFileId,
    this.activeFilesCount = 0,
    this.inactiveVersionsCount = 0,
    Map<String, PackInfo>? packs,
    Map<String, PackChunkLocation>? chunkIndex,
    List<BackupSnapshotSummary>? snapshots,
  })  : packs = packs ?? <String, PackInfo>{},
        chunkIndex = chunkIndex ?? <String, PackChunkLocation>{},
        snapshots = snapshots ?? <BackupSnapshotSummary>[];

  final String planId;
  final int version;
  DateTime updatedAt;
  String? driveFileId;
  String? versionIndexDriveFileId;
  int activeFilesCount;
  int inactiveVersionsCount;
  final Map<String, PackInfo> packs;
  final Map<String, PackChunkLocation> chunkIndex;
  final List<BackupSnapshotSummary> snapshots;

  int get totalStoredBytes => packs.values.fold<int>(0, (sum, p) => sum + p.sizeBytes);

  int get latestLogicalBytes => snapshots.isEmpty ? 0 : snapshots.last.logicalBytes;

  int get totalLogicalAcrossSnapshots =>
      snapshots.fold<int>(0, (sum, s) => sum + s.logicalBytes);

  double get savingsRatio {
    final logical = totalLogicalAcrossSnapshots;
    if (logical <= 0) return 0;
    final stored = totalStoredBytes;
    return ((logical - stored) / logical).clamp(0.0, 0.999);
  }

  Map<String, dynamic> toJson() => {
        'planId': planId,
        'version': version,
        'updatedAt': updatedAt.toIso8601String(),
        'driveFileId': driveFileId,
        'versionIndexDriveFileId': versionIndexDriveFileId,
        'activeFilesCount': activeFilesCount,
        'inactiveVersionsCount': inactiveVersionsCount,
        'packs': packs.map((k, v) => MapEntry(k, v.toJson())),
        'chunkIndex': chunkIndex.map((k, v) => MapEntry(k, v.toJson())),
        'snapshots': snapshots.map((s) => s.toJson()).toList(),
      };

  factory BackupCatalog.fromJson(Map<String, dynamic> json) {
    final packsRaw = json['packs'] as Map<String, dynamic>? ?? const {};
    final chunksRaw = json['chunkIndex'] as Map<String, dynamic>? ?? const {};
    final snapsRaw = json['snapshots'] as List<dynamic>? ?? const [];
    return BackupCatalog(
      planId: json['planId'] as String? ?? '',
      version: json['version'] as int? ?? 1,
      updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? '') ?? DateTime.now(),
      driveFileId: json['driveFileId'] as String?,
      versionIndexDriveFileId: json['versionIndexDriveFileId'] as String?,
      activeFilesCount: json['activeFilesCount'] as int? ?? 0,
      inactiveVersionsCount: json['inactiveVersionsCount'] as int? ?? 0,
      packs: packsRaw.map((k, v) => MapEntry(k, PackInfo.fromJson(v as Map<String, dynamic>))),
      chunkIndex: chunksRaw.map(
        (k, v) => MapEntry(k, PackChunkLocation.fromJson(v as Map<String, dynamic>)),
      ),
      snapshots: snapsRaw
          .map((e) => BackupSnapshotSummary.fromJson(e as Map<String, dynamic>))
          .toList()
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
    );
  }

  String encodeJson() => jsonEncode(toJson());
}

/// Backup remoto descubierto en Google Drive (`CucuDrive Backups/<equipo>/<planId>/plan.json`)
/// para recuperación tras formateo o cambio de equipo.
class DiscoveredRemoteBackup {
  const DiscoveredRemoteBackup({
    required this.remoteHost,
    required this.deviceName,
    required this.plan,
    required this.policy,
    required this.alreadyImported,
    this.snapshotCount = 0,
    this.storedBytes = 0,
    this.lastBackupAt,
  });

  final String remoteHost;
  final String deviceName;
  final BackupPlan plan;
  final RetentionPolicy policy;
  final bool alreadyImported;
  final int snapshotCount;
  final int storedBytes;
  final DateTime? lastBackupAt;
}

/// Versión concreta de un archivo para mostrar en el historial y restaurador.
class FileVersionItem {
  const FileVersionItem({
    required this.version,
    required this.snapshot,
    required this.entry,
    required this.deletedInLatest,
  });

  final FileVersionRecord version;
  final BackupSnapshotSummary? snapshot;
  final SnapshotFileEntry entry;
  final bool deletedInLatest;

  bool get isActive => version.isActive;
  DateTime get backedUpAt => version.backedUpAt;
  DateTime? get deactivatedAt => version.deactivatedAt;
}

/// Excepción cooperativa lanzada cuando el usuario cancela manualmente un backup en curso.
class BackupCancelledException implements Exception {
  const BackupCancelledException([this.message = 'Operación de backup cancelada por el usuario.']);

  final String message;

  @override
  String toString() => message;
}

/// Resultado de ejecutar un comando o script `.sh` previo o posterior a un backup.
class BackupCommandResult {
  const BackupCommandResult({
    required this.command,
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.durationMs,
    required this.isRemoteSsh,
  });

  final String command;
  final int exitCode;
  final String stdout;
  final String stderr;
  final int durationMs;
  final bool isRemoteSsh;

  bool get ok => exitCode == 0;

  String get combinedOutputSnippet {
    final parts = <String>[
      if (stderr.trim().isNotEmpty) stderr.trim(),
      if (stdout.trim().isNotEmpty) stdout.trim(),
    ];
    if (parts.isEmpty) return '';
    final joined = parts.join(' | ').replaceAll(RegExp(r'\s+'), ' ');
    return joined.length > 260 ? '${joined.substring(0, 257)}…' : joined;
  }
}

/// Estado de un plan individual dentro de una ejecución secuencial de todos los backups.
enum BatchPlanRunStatus {
  pending('Pendiente'),
  running('En ejecución'),
  completed('Completado'),
  warning('Con avisos'),
  failed('Con errores'),
  skipped('Omitido'),
  cancelled('Cancelado');

  const BatchPlanRunStatus(this.label);
  final String label;
}

/// Resultado/estado en vivo de un plan concreto dentro de la cola secuencial.
class BatchPlanRunItem {
  const BatchPlanRunItem({
    required this.planId,
    required this.planName,
    required this.status,
    this.detail,
  });

  final String planId;
  final String planName;
  final BatchPlanRunStatus status;
  final String? detail;

  BatchPlanRunItem copyWith({
    BatchPlanRunStatus? status,
    String? detail,
  }) =>
      BatchPlanRunItem(
        planId: planId,
        planName: planName,
        status: status ?? this.status,
        detail: detail ?? this.detail,
      );
}

/// Estado global de una ejecución secuencial de múltiples planes de backup.
class BackupBatchState {
  const BackupBatchState({
    required this.active,
    required this.items,
    required this.startedAt,
    this.finishedAt,
    this.cancelled = false,
  });

  final bool active;
  final List<BatchPlanRunItem> items;
  final DateTime startedAt;
  final DateTime? finishedAt;
  final bool cancelled;

  int get totalCount => items.length;
  int get pendingCount => items.where((i) => i.status == BatchPlanRunStatus.pending).length;
  int get runningCount => items.where((i) => i.status == BatchPlanRunStatus.running).length;
  int get completedCount => items.where((i) => i.status == BatchPlanRunStatus.completed).length;
  int get warningCount => items.where((i) => i.status == BatchPlanRunStatus.warning).length;
  int get failedCount => items.where((i) => i.status == BatchPlanRunStatus.failed).length;
  int get skippedCount => items.where((i) => i.status == BatchPlanRunStatus.skipped).length;
  int get cancelledCount => items.where((i) => i.status == BatchPlanRunStatus.cancelled).length;
  int get finishedCount => items
      .where(
        (i) => i.status != BatchPlanRunStatus.pending && i.status != BatchPlanRunStatus.running,
      )
      .length;

  BatchPlanRunItem? itemForPlan(String planId) {
    for (final item in items) {
      if (item.planId == planId) return item;
    }
    return null;
  }
}

/// Progreso en vivo de una operación de backup, restauración o compactación.
class BackupProgress {
  const BackupProgress({
    required this.planId,
    required this.phase,
    this.currentFile,
    this.processedFiles = 0,
    this.totalFiles = 0,
    this.processedBytes = 0,
    this.totalBytes = 0,
    this.deduplicatedBytes = 0,
    this.storedBytes = 0,
    this.isPaused = false,
    this.canPause = true,
    this.canCancel = false,
    this.unitLabel = 'archivos',
  });

  final String planId;
  final String phase;
  final String? currentFile;
  final int processedFiles;
  final int totalFiles;
  final int processedBytes;
  final int totalBytes;
  final int deduplicatedBytes;
  final int storedBytes;
  final bool isPaused;
  final bool canPause;
  final bool canCancel;
  final String unitLabel;

  BackupProgress copyWith({
    String? phase,
    bool? isPaused,
    bool? canPause,
    bool? canCancel,
    String? unitLabel,
  }) =>
      BackupProgress(
        planId: planId,
        phase: phase ?? this.phase,
        currentFile: currentFile,
        processedFiles: processedFiles,
        totalFiles: totalFiles,
        processedBytes: processedBytes,
        totalBytes: totalBytes,
        deduplicatedBytes: deduplicatedBytes,
        storedBytes: storedBytes,
        isPaused: isPaused ?? this.isPaused,
        canPause: canPause ?? this.canPause,
        canCancel: canCancel ?? this.canCancel,
        unitLabel: unitLabel ?? this.unitLabel,
      );

  double get fraction {
    if (totalBytes > 0) return (processedBytes / totalBytes).clamp(0.0, 1.0);
    if (totalFiles > 0) return (processedFiles / totalFiles).clamp(0.0, 1.0);
    return 0.0;
  }
}

/// Excepción lanzada cuando falla la lectura de un archivo concreto durante el backup
/// por un error no omitible (p. ej. corte de conexión SFTP o error de E/S), preservando la ruta.
class BackupFileReadException implements Exception {
  const BackupFileReadException({
    required this.path,
    required this.cause,
  });

  final String path;
  final Object cause;

  @override
  String toString() => 'Error al leer «$path»: $cause';
}

/// Excepción lanzada cuando el usuario cancela manualmente una operación en curso (p. ej. verificación profunda).
class BackupOperationCancelledException implements Exception {
  const BackupOperationCancelledException([this.message = 'Operación cancelada por el usuario.']);
  final String message;

  @override
  String toString() => message;
}

/// Aviso lanzado por [BackupManager.runBackup] cuando faltan muchos archivos activos
/// en el PC (por ejemplo tras formatear y restaurar solo una parte, o por carpeta/disco vacío),
/// para que el usuario decida conscientemente cómo proceder.
class BackupMissingFilesWarning implements Exception {
  const BackupMissingFilesWarning({
    required this.planId,
    required this.planName,
    required this.missingCount,
    required this.totalActiveCount,
    required this.allSourcesEmpty,
    required this.policyName,
    required this.retainOnlyDays,
  });

  final String planId;
  final String planName;
  final int missingCount;
  final int totalActiveCount;
  final bool allSourcesEmpty;
  final String policyName;
  final int? retainOnlyDays;

  Map<String, dynamic> toJson() => {
        'planId': planId,
        'planName': planName,
        'missingCount': missingCount,
        'totalActiveCount': totalActiveCount,
        'allSourcesEmpty': allSourcesEmpty,
        'policyName': policyName,
        'retainOnlyDays': retainOnlyDays,
      };

  factory BackupMissingFilesWarning.fromJson(Map<String, dynamic> json) =>
      BackupMissingFilesWarning(
        planId: json['planId'] as String? ?? '',
        planName: json['planName'] as String? ?? '',
        missingCount: json['missingCount'] as int? ?? 0,
        totalActiveCount: json['totalActiveCount'] as int? ?? 0,
        allSourcesEmpty: json['allSourcesEmpty'] as bool? ?? false,
        policyName: json['policyName'] as String? ?? '',
        retainOnlyDays: json['retainOnlyDays'] as int?,
      );

  @override
  String toString() =>
      'Faltan $missingCount de $totalActiveCount archivos activos en «$planName». Se requiere confirmación del usuario.';
}

/// Comportamiento frente a archivos activos del catálogo que no están presentes en el PC.
enum MissingFilesBehavior {
  /// Comprobación normal: pide confirmación si faltan muchos archivos activos o la carpeta está vacía.
  askIfMassive,

  /// Marca los archivos ausentes como INACTIVOS (iniciando el contador de retención).
  deactivateMissing,

  /// Sube solo archivos nuevos/modificados y mantiene los ausentes como ACTIVOS (nunca caducan).
  keepMissingActive,
}

/// Resultado de ejecutar expiración de versiones inactivas y compactación controlada (Reclamation).
class RetentionRunResult {
  const RetentionRunResult({
    required this.expiredVersionsCount,
    required this.keptVersionsCount,
    required this.expiredSnapshotIds,
    required this.keptSnapshotIds,
    required this.removedPackIds,
    required this.compactedPackIds,
    required this.reclaimedBytes,
    this.deferredCompactionPacks = 0,
  });

  final int expiredVersionsCount;
  final int keptVersionsCount;
  final List<String> expiredSnapshotIds;
  final List<String> keptSnapshotIds;
  final List<String> removedPackIds;
  final List<String> compactedPackIds;
  final int reclaimedBytes;
  final int deferredCompactionPacks;
}

/// Política de resolución cuando ya existe un archivo en el destino al restaurar.
enum RestoreConflictPolicy {
  /// Sobrescribe cualquier archivo existente en el destino.
  overwrite,

  /// Solo restaura los archivos que no existan todavía en destino (omite los existentes).
  skipExisting,
}

/// Estimación previa a una restauración: espacio requerido, espacio libre en disco
/// y tiempo estimado según el rendimiento histórico.
class RestoreEstimate {
  const RestoreEstimate({
    required this.totalFiles,
    required this.filesToRestore,
    required this.skippedExistingFiles,
    required this.requiredBytes,
    this.availableDiskBytes,
    required this.estimatedSpeedBytesPerSec,
    required this.speedSource,
    required this.estimatedDuration,
  });

  final int totalFiles;
  final int filesToRestore;
  final int skippedExistingFiles;
  final int requiredBytes;
  final int? availableDiskBytes;
  final double estimatedSpeedBytesPerSec;
  final String speedSource;
  final Duration estimatedDuration;

  bool get hasEnoughSpace =>
      availableDiskBytes == null || availableDiskBytes! >= requiredBytes;

  String get formattedEstimatedTime {
    if (filesToRestore == 0) return '0 s (nada nuevo que restaurar)';
    final secs = estimatedDuration.inSeconds;
    if (secs < 1) return '< 1 s';
    if (secs < 60) return '~$secs s';
    final min = secs ~/ 60;
    final remSec = secs % 60;
    if (min < 60) return remSec > 0 ? '~$min min $remSec s' : '~$min min';
    final hours = min ~/ 60;
    final remMin = min % 60;
    return '~$hours h $remMin min';
  }
}

/// Resultado de una verificación de integridad de un plan de backup.
class BackupIntegrityReport {
  const BackupIntegrityReport({
    required this.planId,
    required this.planName,
    required this.checkedAt,
    required this.deepVerify,
    required this.totalSnapshots,
    required this.snapshotsPresent,
    required this.totalPacksExpected,
    required this.packsPresent,
    required this.missingPackIds,
    required this.totalChunksReferenced,
    required this.missingChunksCount,
    required this.verifiedChunksCount,
    required this.corruptedChunksCount,
    required this.verifiedBytes,
    required this.durationMs,
    required this.issues,
  });

  final String planId;
  final String planName;
  final DateTime checkedAt;
  final bool deepVerify;
  final int totalSnapshots;
  final int snapshotsPresent;
  final int totalPacksExpected;
  final int packsPresent;
  final List<String> missingPackIds;
  final int totalChunksReferenced;
  final int missingChunksCount;
  final int verifiedChunksCount;
  final int corruptedChunksCount;
  final int verifiedBytes;
  final int durationMs;
  final List<String> issues;

  bool get isHealthy =>
      missingPackIds.isEmpty &&
      missingChunksCount == 0 &&
      corruptedChunksCount == 0 &&
      issues.isEmpty &&
      snapshotsPresent == totalSnapshots;

  String get summaryText {
    if (isHealthy) {
      return deepVerify
          ? 'Integridad SHA-256 verificada: $packsPresent/$totalPacksExpected packs · $verifiedChunksCount bloques íntegros.'
          : 'Verificación rápida correcta: $snapshotsPresent/$totalSnapshots puntos · $packsPresent/$totalPacksExpected packs presentes.';
    }
    final parts = <String>[];
    if (missingPackIds.isNotEmpty) parts.add('${missingPackIds.length} packs ausentes');
    if (snapshotsPresent < totalSnapshots) {
      parts.add('${totalSnapshots - snapshotsPresent} snapshots ausentes');
    }
    if (missingChunksCount > 0) parts.add('$missingChunksCount bloques sin referencia');
    if (corruptedChunksCount > 0) parts.add('$corruptedChunksCount bloques corruptos');
    if (parts.isEmpty && issues.isNotEmpty) parts.add('${issues.length} incidencias');
    return 'Incidencias detectadas: ${parts.join(' · ')}.';
  }
}

/// Nivel de salud de un plan o del sistema global de backups.
enum BackupHealthLevel {
  healthy,
  warning,
  critical,
}

/// Diagnóstico de salud de un plan individual.
class PlanHealthStatus {
  const PlanHealthStatus({
    required this.plan,
    required this.level,
    required this.headline,
    required this.issues,
    required this.recommendations,
    required this.snapshotsCount,
    required this.storedBytes,
    this.isOverdue = false,
    this.isLocked = false,
    this.isPaused = false,
    this.neverRun = false,
    this.missingSources = const [],
  });

  final BackupPlan plan;
  final BackupHealthLevel level;
  final String headline;
  final List<String> issues;
  final List<String> recommendations;
  final int snapshotsCount;
  final int storedBytes;
  final bool isOverdue;
  final bool isLocked;
  final bool isPaused;
  final bool neverRun;
  final List<String> missingSources;
}

/// Diagnóstico global del Panel de Salud del Backup.
class BackupGlobalHealth {
  const BackupGlobalHealth({
    required this.overallLevel,
    required this.protectedPlansCount,
    required this.warningPlansCount,
    required this.criticalPlansCount,
    required this.planStatuses,
    required this.headline,
    required this.summary,
  });

  final BackupHealthLevel overallLevel;
  final int protectedPlansCount;
  final int warningPlansCount;
  final int criticalPlansCount;
  final List<PlanHealthStatus> planStatuses;
  final String headline;
  final String summary;
}

/// Tipo de operación registrada en el historial de eventos de Backups.
enum BackupEventKind {
  backupFull('event.kind.backup_full', 'Backup FULL'),
  backupIncremental('event.kind.backup_inc', 'Backup incremental'),
  restore('event.kind.restore', 'Restauración'),
  verify('event.kind.verify', 'Verificación de integridad'),
  retention('event.kind.retention', 'Retención y Reclamation'),
  deactivate('event.kind.deactivate', 'Desactivación por fecha'),
  purge('event.kind.purge', 'Purga manual'),
  importPlan('event.kind.restore', 'Importación desde Drive'),
  retirePlan('event.kind.deactivate', 'Plan retirado a histórico');

  const BackupEventKind(this._i18nKey, this._defaultLabel);
  final String _i18nKey;
  final String _defaultLabel;

  String get label {
    if (this == BackupEventKind.importPlan) {
      return CucuI18n.instance.isSpanish ? 'Importación desde Drive' : 'Import from Drive';
    }
    if (this == BackupEventKind.verify) {
      return CucuI18n.instance.isSpanish ? 'Verificación de integridad' : 'Integrity verification';
    }
    if (this == BackupEventKind.retirePlan) {
      return CucuI18n.instance.isSpanish ? 'Plan retirado a histórico' : 'Plan retired to history';
    }
    return tr(_i18nKey, null, _defaultLabel);
  }

  static BackupEventKind fromName(String? name) {
    return BackupEventKind.values.firstWhere(
      (k) => k.name == name,
      orElse: () => BackupEventKind.backupIncremental,
    );
  }
}

/// Estado final de una ejecución de backup o mantenimiento.
enum BackupEventStatus {
  success('event.status.success', 'Completado'),
  warning('event.status.warning', 'Aviso'),
  failed('event.status.failed', 'Error');

  const BackupEventStatus(this._i18nKey, this._defaultLabel);
  final String _i18nKey;
  final String _defaultLabel;

  String get label => tr(_i18nKey, null, _defaultLabel);

  static BackupEventStatus fromName(String? name) {
    return BackupEventStatus.values.firstWhere(
      (s) => s.name == name,
      orElse: () => BackupEventStatus.success,
    );
  }
}

/// Elemento huérfano en Google Drive encolado para eliminación silenciosa en segundo plano
/// (contenedores `.cucupack` vacíos o compactados y snapshots ya expirados del catálogo).
class PendingRemoteDeleteItem {
  const PendingRemoteDeleteItem({
    required this.driveFileId,
    required this.planId,
    required this.planName,
    required this.label,
    this.sizeBytes = 0,
  });

  final String driveFileId;
  final String planId;
  final String planName;
  final String label;
  final int sizeBytes;

  Map<String, dynamic> toJson() => {
        'id': driveFileId,
        'planId': planId,
        'planName': planName,
        'label': label,
        'sizeBytes': sizeBytes,
      };

  factory PendingRemoteDeleteItem.fromJson(Map<String, dynamic> json) {
    return PendingRemoteDeleteItem(
      driveFileId: json['id'] as String? ?? '',
      planId: json['planId'] as String? ?? '',
      planName: json['planName'] as String? ?? 'Plan',
      label: json['label'] as String? ?? '',
      sizeBytes: json['sizeBytes'] as int? ?? 0,
    );
  }
}

/// Estado en vivo de la limpieza silenciosa de contenedores en segundo plano (no bloqueante).
class BackgroundCleanupStatus {
  const BackgroundCleanupStatus({
    required this.active,
    required this.paused,
    required this.completedCount,
    required this.totalCount,
    required this.pendingCount,
    required this.reclaimedBytes,
    this.currentLabel,
  });

  final bool active;
  final bool paused;
  final int completedCount;
  final int totalCount;
  final int pendingCount;
  final int reclaimedBytes;
  final String? currentLabel;

  bool get hasWork => active || pendingCount > 0;

  double get fraction =>
      totalCount > 0 ? (completedCount / totalCount).clamp(0.0, 1.0) : 0.0;
}

/// Registro persistente de una ejecución de plan (hora de inicio, duración, estado y resumen).
class BackupExecutionEvent {
  const BackupExecutionEvent({
    required this.id,
    required this.planId,
    required this.planName,
    required this.kind,
    required this.status,
    required this.startedAt,
    required this.finishedAt,
    required this.durationMs,
    required this.summary,
    this.errorDetail,
    this.filesCount = 0,
    this.transferredBytes = 0,
    this.savedBytes = 0,
    this.hasAuditLog = false,
    this.auditEntriesCount = 0,
    this.reviewed = false,
  });

  final String id;
  final String planId;
  final String planName;
  final BackupEventKind kind;
  final BackupEventStatus status;
  final DateTime startedAt;
  final DateTime finishedAt;
  final int durationMs;
  final String summary;
  final String? errorDetail;
  final int filesCount;
  final int transferredBytes;
  final int savedBytes;
  final bool hasAuditLog;
  final int auditEntriesCount;
  final bool reviewed;

  bool get isAlert =>
      status == BackupEventStatus.failed || status == BackupEventStatus.warning;

  bool get isUnreviewedAlert => isAlert && !reviewed;

  bool get isUnreviewedError => status == BackupEventStatus.failed && !reviewed;

  bool get isUnreviewedWarning => status == BackupEventStatus.warning && !reviewed;

  BackupExecutionEvent copyWith({bool? reviewed}) {
    return BackupExecutionEvent(
      id: id,
      planId: planId,
      planName: planName,
      kind: kind,
      status: status,
      startedAt: startedAt,
      finishedAt: finishedAt,
      durationMs: durationMs,
      summary: summary,
      errorDetail: errorDetail,
      filesCount: filesCount,
      transferredBytes: transferredBytes,
      savedBytes: savedBytes,
      hasAuditLog: hasAuditLog,
      auditEntriesCount: auditEntriesCount,
      reviewed: reviewed ?? this.reviewed,
    );
  }

  String get formattedDuration {
    if (durationMs < 1000) return '$durationMs ms';
    final totalSec = durationMs / 1000.0;
    if (totalSec < 60) return '${totalSec.toStringAsFixed(1)} s';
    final sec = (durationMs ~/ 1000) % 60;
    final min = (durationMs ~/ 60000) % 60;
    final hours = durationMs ~/ 3600000;
    if (hours > 0) return '$hours h $min min $sec s';
    return '$min min $sec s';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'planId': planId,
        'planName': planName,
        'kind': kind.name,
        'status': status.name,
        'startedAt': startedAt.toIso8601String(),
        'finishedAt': finishedAt.toIso8601String(),
        'durationMs': durationMs,
        'summary': summary,
        if (errorDetail != null) 'errorDetail': errorDetail,
        'filesCount': filesCount,
        'transferredBytes': transferredBytes,
        'savedBytes': savedBytes,
        if (hasAuditLog) 'hasAuditLog': hasAuditLog,
        if (auditEntriesCount > 0) 'auditEntriesCount': auditEntriesCount,
        if (reviewed) 'reviewed': true,
      };

  factory BackupExecutionEvent.fromJson(Map<String, dynamic> json) {
    final started = DateTime.tryParse(json['startedAt'] as String? ?? '') ?? DateTime.now();
    final finished = DateTime.tryParse(json['finishedAt'] as String? ?? '') ?? started;
    return BackupExecutionEvent(
      id: json['id'] as String? ?? '',
      planId: json['planId'] as String? ?? '',
      planName: json['planName'] as String? ?? 'Plan',
      kind: BackupEventKind.fromName(json['kind'] as String?),
      status: BackupEventStatus.fromName(json['status'] as String?),
      startedAt: started,
      finishedAt: finished,
      durationMs: json['durationMs'] as int? ?? finished.difference(started).inMilliseconds.abs(),
      summary: json['summary'] as String? ?? '',
      errorDetail: json['errorDetail'] as String?,
      filesCount: json['filesCount'] as int? ?? 0,
      transferredBytes: json['transferredBytes'] as int? ?? 0,
      savedBytes: json['savedBytes'] as int? ?? 0,
      hasAuditLog: json['hasAuditLog'] as bool? ?? false,
      auditEntriesCount: json['auditEntriesCount'] as int? ?? 0,
      reviewed: json['reviewed'] as bool? ?? false,
    );
  }
}

/// Paquete portable de configuración de planes de backup y políticas personalizadas
/// para migración o reinstalación de equipo (nunca incluye contraseñas ni claves privadas).
class BackupConfigBundle {
  const BackupConfigBundle({
    required this.schemaVersion,
    required this.exportedAt,
    required this.sourceDeviceName,
    required this.customPolicies,
    required this.plans,
  });

  static const String formatId = 'cucudrive-backup-config';
  static const int currentSchemaVersion = 1;

  final int schemaVersion;
  final DateTime exportedAt;
  final String sourceDeviceName;
  final List<RetentionPolicy> customPolicies;
  final List<BackupPlan> plans;

  RetentionPolicy? policyById(String policyId) {
    for (final p in customPolicies) {
      if (p.id == policyId) return p;
    }
    for (final p in RetentionPolicy.builtInPolicies) {
      if (p.id == policyId) return p;
    }
    return null;
  }
}

/// Resultado de importar un archivo de configuración de planes de backup.
class BackupConfigImportResult {
  const BackupConfigImportResult({
    required this.importedCount,
    required this.updatedCount,
    required this.skippedCount,
    required this.importedPoliciesCount,
    required this.importedPlanNames,
  });

  final int importedCount;
  final int updatedCount;
  final int skippedCount;
  final int importedPoliciesCount;
  final List<String> importedPlanNames;

  int get totalApplied => importedCount + updatedCount;
}
