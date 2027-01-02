import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'drive_client.dart';
import 'i18n.dart';
import 'linux_folder_badges.dart';
import 'md5_util.dart';
import 'models.dart';
import 'theme.dart';
import 'window_bar.dart';

/// Función top-level para codificar y escribir `sync_index.json` atómicamente en un Isolate
/// sin bloquear el hilo principal de interfaz en árboles con decenas de miles de archivos.
void _writeIndexJsonAtomicInIsolate(String indexPath, Map<String, dynamic> data) {
  final file = File(indexPath);
  if (!file.parent.existsSync()) {
    file.parent.createSync(recursive: true);
  }
  final tmp = File('$indexPath.tmp');
  tmp.writeAsStringSync(jsonEncode(data), flush: true);
  tmp.renameSync(indexPath);
}

/// Wrapper top-level para que `Isolate.run` nunca capture `this` (`AppState`) en su closure.
Future<void> _runWriteIndexJsonInIsolate(String indexPath, Map<String, dynamic> data) =>
    Isolate.run(() => _writeIndexJsonAtomicInIsolate(indexPath, data));

class AppState extends ChangeNotifier {
  AppState({
    required this.supportDir,
    required this.defaultSyncDir,
  });

  final Directory supportDir;
  final Directory defaultSyncDir;

  // Apariencia (Cucu theme system)
  ThemeChoice _theme = ThemeChoice.cucumail;
  Accent _accent = accents.first;

  ThemeChoice get theme => _theme;
  Accent get accent => _accent;

  // Configuración de sincronización
  late String _localSyncPath = defaultSyncDir.path;
  String _remoteRootFolderName = 'CucuDrive';
  static const String androidAutoUploadFolder = 'Subidas automáticas';
  bool _watchLocalInotify = true;
  bool _uploadOnlyMode = Platform.isAndroid;
  bool _wifiOnlyOnAndroid = true;
  String _androidDeviceFolderName = '';
  bool _androidDeviceFolderConfigured = false;
  String _detectedAndroidDeviceName = '';
  AndroidMediaUploadPolicy _androidPhotoUploadPolicy = AndroidMediaUploadPolicy.all;
  DateTime? _androidPhotoUploadSince;
  bool _androidPhotoBaselinePending = false;
  AndroidMediaUploadPolicy _androidVideoUploadPolicy = AndroidMediaUploadPolicy.all;
  DateTime? _androidVideoUploadSince;
  bool _androidVideoBaselinePending = false;
  bool _androidBaselineHadAllFiles = false;
  bool _androidForegroundNotification = Platform.isAndroid;
  bool _closeToBackgroundOnLinux = true;
  FolderBadgeMode _folderBadgeMode = FolderBadgeMode.all;
  bool _useCustomFolderIcon = false;
  LinuxFolderBadges? _folderBadges;
  int _pollIntervalSeconds = 15;
  ConflictPolicy _conflictPolicy = ConflictPolicy.keepBoth;
  bool _androidStorageGranted = !Platform.isAndroid;
  bool _androidAllFilesGranted = !Platform.isAndroid;
  bool _androidPhotoPermissionGranted = !Platform.isAndroid;
  bool _androidVideoPermissionGranted = !Platform.isAndroid;
  bool _androidPartialStorageOnly = false;
  bool _androidBatteryExempt = !Platform.isAndroid;
  bool _androidServiceRunning = false;
  bool _androidNotificationsGranted = !Platform.isAndroid;
  bool _androidAutoStartAcked = false;
  String _androidManufacturer = '';
  bool _enableBackgroundWatchers = true;
  List<String> _omittedFolders = [];
  List<String> _syncExcludePatterns = [];

  String get localSyncPath => _localSyncPath;
  String get remoteRootFolderName => _remoteRootFolderName;
  String? get remoteRootFolderId => _activeBackend?.cachedRootFolderId;
  DriveBackend? get activeDriveBackend => _activeBackend;
  List<String> get omittedFolders => List.unmodifiable(_omittedFolders);
  List<String> get syncExcludePatterns => List.unmodifiable(_syncExcludePatterns);

  bool isPathOmitted(String relPath) {
    return GoogleDriveApiClient.isAutoProtectedBackupPath(relPath, _remoteRootFolderName) ||
        GoogleDriveApiClient.isPathOmittedByList(relPath, _omittedFolders) ||
        GoogleDriveApiClient.isPathExcludedByPatterns(relPath, _syncExcludePatterns);
  }
  bool get watchLocalInotify => _watchLocalInotify;
  bool get uploadOnlyMode => _uploadOnlyMode;
  bool get wifiOnlyOnAndroid => _wifiOnlyOnAndroid;
  String get androidDeviceFolderName => _androidDeviceFolderName;
  String get detectedAndroidDeviceName => _detectedAndroidDeviceName;

  /// Limpia el nombre de subcarpeta del dispositivo para que sea válido en Drive, Linux y Windows.
  static String sanitizeAndroidDeviceFolderName(String raw) {
    final cleaned = raw
        .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1F]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'^\.+|\.+$'), '')
        .trim();
    if (cleaned.length <= 60) return cleaned;
    return cleaned.substring(0, 60).trim();
  }

  /// Carpeta destino en Google Drive para las subidas automáticas de este móvil:
  /// `Subidas automáticas/<Nombre del móvil>` (una única subcarpeta por dispositivo, sin agrupar por fechas),
  /// o `Subidas automáticas` si el usuario dejó el nombre del dispositivo vacío.
  String get androidAutoUploadTargetFolder {
    final sub = sanitizeAndroidDeviceFolderName(_androidDeviceFolderName);
    if (sub.isEmpty) return androidAutoUploadFolder;
    return '$androidAutoUploadFolder/$sub';
  }

  /// Subcarpetas ya existentes en Google Drive dentro de `Subidas automáticas/`
  /// (permite elegir una carpeta ya creada si el usuario reinstala la app en el mismo móvil).
  List<String> get existingAndroidDeviceFolders {
    final prefix = '$androidAutoUploadFolder/';
    final names = <String>[];
    for (final entry in _entries.values) {
      if (!entry.isFolder) continue;
      if (!entry.relativePath.startsWith(prefix)) continue;
      final rest = entry.relativePath.substring(prefix.length);
      if (rest.isNotEmpty && !rest.contains('/')) {
        names.add(rest);
      }
    }
    names.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return names;
  }

  /// Si [relPath] pertenece a las subidas automáticas de ESTE dispositivo
  /// (o a archivos antiguos en la raíz plana de `Subidas automáticas/`), devuelve la ruta
  /// relativa dentro de la cámara local (`DCIM/Camera`). Si pertenece a la subcarpeta de otro
  /// móvil (p. ej. `Subidas automáticas/Móvil de Ana/IMG.jpg`), devuelve `null`.
  String? extractLocalCameraRelPath(String relPath) {
    final targetPrefix = '$androidAutoUploadTargetFolder/';
    if (relPath.startsWith(targetPrefix)) {
      final sub = relPath.substring(targetPrefix.length);
      return sub.isEmpty ? null : sub;
    }
    final rootPrefix = '$androidAutoUploadFolder/';
    if (androidAutoUploadTargetFolder != androidAutoUploadFolder &&
        relPath.startsWith(rootPrefix)) {
      final rest = relPath.substring(rootPrefix.length);
      if (rest.isNotEmpty && !rest.contains('/')) {
        return rest;
      }
    }
    return null;
  }

  void setAndroidDeviceFolderName(String rawName) {
    final clean = sanitizeAndroidDeviceFolderName(rawName);
    _androidDeviceFolderName = clean;
    _androidDeviceFolderConfigured = true;
    _saveSettings();
    notifyListeners();
  }

  Future<void> resetAndroidDeviceFolderName() async {
    var detected = _detectedAndroidDeviceName;
    if (detected.isEmpty && Platform.isAndroid && !_useSimulatedCloud) {
      try {
        detected = sanitizeAndroidDeviceFolderName(
          await const MethodChannel('cucu/android').invokeMethod<String>('getDeviceName') ?? '',
        );
        _detectedAndroidDeviceName = detected;
      } catch (_) {}
    }
    setAndroidDeviceFolderName(detected.isEmpty ? 'Móvil' : detected);
  }

  AndroidMediaUploadPolicy get androidPhotoUploadPolicy => _androidPhotoUploadPolicy;
  DateTime? get androidPhotoUploadSince => _androidPhotoUploadSince;
  AndroidMediaUploadPolicy get androidVideoUploadPolicy => _androidVideoUploadPolicy;
  DateTime? get androidVideoUploadSince => _androidVideoUploadSince;
  bool get androidForegroundNotification => _androidForegroundNotification;
  bool get closeToBackgroundOnLinux => _closeToBackgroundOnLinux;
  FolderBadgeMode get folderBadgeMode => _folderBadgeMode;
  bool get useCustomFolderIcon => _useCustomFolderIcon;
  int get pollIntervalSeconds => _pollIntervalSeconds;
  ConflictPolicy get conflictPolicy => _conflictPolicy;
  bool get androidStorageGranted => _androidStorageGranted;
  bool get androidAllFilesGranted => _androidAllFilesGranted;
  bool get androidPhotoPermissionGranted => _androidPhotoPermissionGranted;
  bool get androidVideoPermissionGranted => _androidVideoPermissionGranted;
  bool get androidPartialStorageOnly => _androidPartialStorageOnly;
  bool get androidBatteryExempt => _androidBatteryExempt;
  bool get androidServiceRunning => _androidServiceRunning;
  bool get androidNotificationsGranted => _androidNotificationsGranted;
  bool get androidAutoStartAcked => _androidAutoStartAcked;
  String get androidManufacturer => _androidManufacturer;
  bool get isHonorOrHuaweiDevice {
    final m = _androidManufacturer.toLowerCase();
    return m.contains('honor') || m.contains('huawei');
  }

  /// Número de requisitos pendientes para que las subidas automáticas funcionen
  /// con fiabilidad en segundo plano en Android (acceso total a archivos, batería
  /// sin restricciones, notificaciones y gestión manual en Honor/Huawei).
  int get androidBackgroundIssuesCount {
    var count = 0;
    if (!_androidAllFilesGranted) count++;
    if (!_androidBatteryExempt) count++;
    if (!_androidNotificationsGranted) count++;
    if (isHonorOrHuaweiDevice && !_androidAutoStartAcked) count++;
    return count;
  }

  bool get hasAndroidBackgroundIssues => androidBackgroundIssuesCount > 0;
  bool get _androidCanScanAnyMedia =>
      !Platform.isAndroid ||
      _androidAllFilesGranted ||
      _androidStorageGranted ||
      _androidPhotoPermissionGranted ||
      _androidVideoPermissionGranted ||
      _androidPartialStorageOnly;

  // Cuenta y OAuth
  String _languageCode = CucuI18n.defaultCode;
  bool _termsAccepted = false;
  DateTime? _termsAcceptedAt;
  OAuthClientConfig _oauthConfig = OAuthClientConfig.defaultBuiltIn;
  OAuthTokens? _oauthTokens;
  bool _useSimulatedCloud = false;
  String _accountEmail = 'Cuenta no vinculada';
  String _accountName = 'Google Drive';
  int _storageUsedBytes = 0;
  int _storageTotalBytes = 15 * 1024 * 1024 * 1024;
  int _storageTrashBytes = 0;
  bool _isEmptyingDriveTrash = false;
  DateTime? _trashEmptiedAt;
  int _trashEmptiedPreviousBytes = 0;
  int _localTrashBytes = 0;
  int _localTrashFileCount = 0;
  int _localTrashRetentionDays = 30;
  bool _notifyDesktopEnabled = true;
  bool _notifyMassDeleteShield = true;
  bool _notifyBackupFailures = true;
  bool _notifyConflicts = true;
  bool _notifyQuotaHigh = true;
  bool _excludeFromGnomeIndexer = false;
  DateTime? _lastQuotaHighNotifiedAt;

  /// Inyectable en tests para verificar envíos de notificaciones nativas de escritorio.
  Future<void> Function(String title, String body, {String urgency})? desktopNotificationSender;
  bool _isEmptyingLocalTrash = false;
  bool _isScanningLocalTrash = false;
  bool _isPurgingLocalTrash = false;
  DateTime? _lastLocalTrashCleanupAt;

  String get languageCode => _languageCode;
  bool get termsAccepted => _termsAccepted;
  DateTime? get termsAcceptedAt => _termsAcceptedAt;

  void setTermsAccepted(bool accepted) {
    if (_termsAccepted == accepted) return;
    _termsAccepted = accepted;
    _termsAcceptedAt = accepted ? DateTime.now().toUtc() : null;
    _saveSettings();
    notifyListeners();
  }

  OAuthClientConfig get oauthConfig => _oauthConfig;
  bool get hasOAuthTokens =>
      _oauthTokens != null &&
      (_oauthTokens!.accessToken.isNotEmpty || _oauthTokens!.refreshToken.isNotEmpty);
  bool get useSimulatedCloud => _useSimulatedCloud;
  String get accountEmail => _accountEmail;
  String get accountName => _accountName;
  int get storageUsedBytes => _storageUsedBytes;
  int get storageTotalBytes => _storageTotalBytes;
  int get storageTrashBytes => _storageTrashBytes;
  bool get isEmptyingDriveTrash => _isEmptyingDriveTrash;
  int get localTrashBytes => _localTrashBytes;
  int get localTrashFileCount => _localTrashFileCount;
  int get localTrashRetentionDays => _localTrashRetentionDays;
  bool get notifyDesktopEnabled => _notifyDesktopEnabled;
  bool get notifyMassDeleteShield => _notifyMassDeleteShield;
  bool get notifyBackupFailures => _notifyBackupFailures;
  bool get notifyConflicts => _notifyConflicts;
  bool get notifyQuotaHigh => _notifyQuotaHigh;
  bool get excludeFromGnomeIndexer => _excludeFromGnomeIndexer;

  /// Crea o elimina `.trackerignore` en la carpeta sincronizada para que `localsearch-3` (GNOME)
  /// no indexe `~/CucuDrive` ni dispare picos de CPU al sincronizar o limpiar archivos.
  Future<void> _syncGnomeTrackerIgnoreFile({String? syncPathOverride}) async {
    if (!Platform.isLinux || _uploadOnlyMode) return;
    final dirPath = syncPathOverride ?? _localSyncPath;
    if (dirPath.trim().isEmpty) return;
    final marker = File(p.join(dirPath, '.trackerignore'));
    try {
      if (_excludeFromGnomeIndexer) {
        final dir = Directory(dirPath);
        if (await dir.exists() && !await marker.exists()) {
          await marker.create();
        }
      } else {
        if (await marker.exists()) {
          await marker.delete();
        }
      }
    } catch (_) {}
  }

  Future<void> setExcludeFromGnomeIndexer(bool exclude) async {
    if (_excludeFromGnomeIndexer == exclude) {
      await _syncGnomeTrackerIgnoreFile();
      return;
    }
    _excludeFromGnomeIndexer = exclude;
    _saveSettings();
    await _syncGnomeTrackerIgnoreFile();
    notifyListeners();
  }

  void setDesktopNotifications({
    bool? enabled,
    bool? massDeleteShield,
    bool? backupFailures,
    bool? conflicts,
    bool? quotaHigh,
  }) {
    var changed = false;
    if (enabled != null && _notifyDesktopEnabled != enabled) {
      _notifyDesktopEnabled = enabled;
      changed = true;
    }
    if (massDeleteShield != null && _notifyMassDeleteShield != massDeleteShield) {
      _notifyMassDeleteShield = massDeleteShield;
      changed = true;
    }
    if (backupFailures != null && _notifyBackupFailures != backupFailures) {
      _notifyBackupFailures = backupFailures;
      changed = true;
    }
    if (conflicts != null && _notifyConflicts != conflicts) {
      _notifyConflicts = conflicts;
      changed = true;
    }
    if (quotaHigh != null && _notifyQuotaHigh != quotaHigh) {
      _notifyQuotaHigh = quotaHigh;
      changed = true;
    }
    if (!changed) return;
    _saveSettings();
    notifyListeners();
  }

  Future<void> _emitDesktopNotification({
    required String title,
    required String body,
    String urgency = 'normal',
    bool force = false,
  }) async {
    if (!force && !_notifyDesktopEnabled) return;
    final sender = desktopNotificationSender;
    if (sender != null) {
      await sender(title, body, urgency: urgency);
      return;
    }
    await sendDesktopNotification(title, body, urgency: urgency);
  }

  /// Envía notificación nativa del escritorio cuando falla un backup programado (local o SFTP).
  Future<void> notifyBackupFailure(String planName, String errorDetail) async {
    if (!_notifyDesktopEnabled || !_notifyBackupFailures) return;
    final shortErr = errorDetail.length > 140 ? '${errorDetail.substring(0, 137)}…' : errorDetail;
    await _emitDesktopNotification(
      title: 'CucuDrive · Error en backup «$planName»',
      body: shortErr,
      urgency: 'critical',
    );
  }

  /// Envía notificación nativa del escritorio cuando un backup programado se detiene
  /// por el escudo de seguridad (muchos archivos activos ausentes).
  Future<void> notifyBackupShieldWarning(
    String planName, {
    required int missingCount,
    required int totalActiveCount,
  }) async {
    if (!_notifyDesktopEnabled || (!_notifyBackupFailures && !_notifyMassDeleteShield)) {
      return;
    }
    await _emitDesktopNotification(
      title: 'CucuDrive · Escudo de seguridad en «$planName»',
      body:
          'Faltan $missingCount de $totalActiveCount archivos activos. Copias automáticas en pausa hasta revisar carpetas o confirmar.',
      urgency: 'critical',
    );
  }

  /// Envía una notificación de prueba inmediata desde Ajustes.
  Future<void> sendTestDesktopNotification() async {
    await _emitDesktopNotification(
      title: 'CucuDrive · Notificaciones activas',
      body: 'Recibirás avisos importantes de sincronización, backups y cuota en tu escritorio.',
      urgency: 'normal',
      force: true,
    );
  }
  bool get isEmptyingLocalTrash => _isEmptyingLocalTrash;
  Directory get localTrashDir => _localTrashDir;

  /// `true` durante unos segundos tras enviar el vaciado de papelera mientras Google Drive
  /// termina de recalcular asíncronamente `usageInDriveTrash` en sus servidores.
  bool get isDriveTrashReclaiming =>
      _trashEmptiedAt != null &&
      DateTime.now().difference(_trashEmptiedAt!) < const Duration(minutes: 2);

  ConnectionMode get connectionMode {
    if (!_useSimulatedCloud && hasOAuthTokens && _oauthConfig.isValid) {
      return ConnectionMode.googleDrive;
    }
    if (_useSimulatedCloud) {
      return ConnectionMode.simulatedCloud;
    }
    return ConnectionMode.unconfigured;
  }

  // Estado del motor en vivo
  final Map<String, SyncEntry> _entries = {};
  List<SyncEntry>? _cachedSortedEntries;
  Map<String, int>? _cachedFolderCounts;
  int _lastIndexSaveMs = 0;
  final List<SyncActivityEvent> _activities = [];
  final Md5Cache _md5Cache = Md5Cache();
  final Map<String, Map<String, dynamic>> _uploadedCameraHistory = {};
  final Map<String, ({String driveFileId, DateTime uploadedAt})> _recentlyUploadedCameraIds = {};
  final Set<String> _pendingLocalEvents = {};

  bool _syncInProgress = false;
  bool _isSyncing = false;
  bool _isApplyingRemoteChanges = false;
  bool _syncEnabled = true;
  bool _virtualDriveEnabled = false;
  int _virtualDriveCacheLimitMb = 1024;
  bool _isPaused = false;
  bool _isSessionExpired = false;
  String _statusMessage = 'Iniciando CucuDrive…';
  DateTime? _lastSyncAt;
  String _lastPageToken = '1';
  String? _lastError;
  VoidCallback? onRemoteMutationBySync;

  // Contadores de ahorro y transferencia
  int _filesSkippedByHash = 0;
  int _bytesSavedByHash = 0;
  int _filesUploaded = 0;
  int _filesDownloaded = 0;

  // Progreso en tiempo real (%, bytes, velocidad y tiempo estimado restante)
  double _syncProgress = 0.0;
  int _batchTransferredBytes = 0;
  int _batchTotalBytes = 0;
  int _batchCompletedFiles = 0;
  int _batchTotalFiles = 0;
  double _currentSpeedBytesPerSec = 0.0;
  Duration? _estimatedRemaining;
  String? _currentTransferFile;
  final Set<String> _inFlightTransferPaths = {};
  DateTime? _transferPhaseStartedAt;
  bool _pendingSyncAfterCurrent = false;
  bool _pendingFullSyncAfterCurrent = false;

  bool get isSyncing => _isSyncing;
  bool get syncEnabled => _syncEnabled;
  bool get virtualDriveEnabled => _virtualDriveEnabled;
  int get virtualDriveCacheLimitMb => _virtualDriveCacheLimitMb;
  bool get isPaused => _isPaused;
  bool get isSessionExpired => _isSessionExpired;
  String get statusMessage => _statusMessage;
  DateTime? get lastSyncAt => _lastSyncAt;
  String? get lastError => _lastError;
  int get filesSkippedByHash => _filesSkippedByHash;
  int get bytesSavedByHash => _bytesSavedByHash;
  int get filesUploaded => _filesUploaded;
  int get filesDownloaded => _filesDownloaded;

  double get syncProgress => _syncProgress;
  int get batchTransferredBytes => _batchTransferredBytes;
  int get batchTotalBytes => _batchTotalBytes;
  int get batchCompletedFiles => _batchCompletedFiles;
  int get batchTotalFiles => _batchTotalFiles;
  double get currentSpeedBytesPerSec => _currentSpeedBytesPerSec;
  Duration? get estimatedRemaining => _estimatedRemaining;
  String? get currentTransferFile => _currentTransferFile;

  static String formatEta(Duration? d) {
    if (d == null) return 'Calculando tiempo…';
    final secs = d.inSeconds;
    if (secs <= 0) return 'Finalizando en la nube…';
    if (secs < 60) return '~$secs s';
    final mins = d.inMinutes;
    if (mins < 60) {
      final remS = secs % 60;
      return remS > 0 ? '~$mins min $remS s' : '~$mins min';
    }
    final hours = d.inHours;
    final remM = mins % 60;
    if (hours < 24) {
      return remM > 0 ? '~$hours h $remM min' : '~$hours h';
    }
    final days = d.inDays;
    final remH = hours % 24;
    return '~$days d $remH h';
  }

  void _invalidateEntriesCache() {
    _cachedSortedEntries = null;
    _cachedFolderCounts = null;
  }

  int get entriesCount => _entries.length;

  final Set<String> _loadingFolders = {};
  bool isFolderLoading(String folderRelPath) {
    final clean = folderRelPath.replaceAll(RegExp(r'^/+|/+$'), '');
    return _loadingFolders.contains(clean);
  }

  SyncEntry? entryByPath(String relPath) => _entries[relPath];

  int countItemsInFolder(String folderRelPath) {
    var counts = _cachedFolderCounts;
    if (counts == null) {
      counts = <String, int>{};
      for (final rel in _entries.keys) {
        var slash = rel.indexOf('/');
        while (slash != -1) {
          final folder = rel.substring(0, slash);
          counts[folder] = (counts[folder] ?? 0) + 1;
          slash = rel.indexOf('/', slash + 1);
        }
      }
      _cachedFolderCounts = counts;
    }
    return counts[folderRelPath] ?? 0;
  }

  List<SyncEntry> get entries {
    final cached = _cachedSortedEntries;
    if (cached != null) return cached;
    final list = _entries.values.toList();
    list.sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      return a.relativePath.toLowerCase().compareTo(b.relativePath.toLowerCase());
    });
    _cachedSortedEntries = list;
    return list;
  }

  List<SyncActivityEvent> get activities => List.unmodifiable(_activities);

  // Subscripciones de vigilancia (inotify recursivo y polling de nube)
  _RecursiveDirectoryWatcher? _localWatcher;
  Timer? _debounceTimer;
  Timer? _cloudPollTimer;
  DateTime _ignoreInotifyUntil = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, DateTime> _suppressedInotifyPaths = {};
  int _quietPollsSinceLocalScan = 0;

  void _suppressInotifyForPath(String relPath, {Duration duration = const Duration(seconds: 3)}) {
    if (relPath.isEmpty) return;
    _suppressedInotifyPaths[relPath] = DateTime.now().add(duration);
  }

  bool _isPathSuppressedInInotify(String relPath) {
    final now = DateTime.now();
    if (now.isBefore(_ignoreInotifyUntil)) return true;
    _suppressedInotifyPaths.removeWhere((_, until) => !now.isBefore(until));
    final until = _suppressedInotifyPaths[relPath];
    return until != null && now.isBefore(until);
  }

  // Registro de rutas eliminadas recientemente (tombstones de 10 min) para evitar
  // que Google Drive (por latencia de propagación) o eventos residuales locales vuelvan a crearlas.
  final Map<String, DateTime> _recentlyDeletedPaths = {};

  void _recordRecentlyDeleted(String relPath) {
    if (relPath.isEmpty) return;
    if (relPath == androidAutoUploadFolder || relPath.startsWith('$androidAutoUploadFolder/')) return;
    if (isPathOmitted(relPath)) return;
    _recentlyDeletedPaths[relPath] = DateTime.now();
  }

  bool _isRecentlyDeleted(String relPath) {
    if (relPath.isEmpty) return false;
    final now = DateTime.now();
    _recentlyDeletedPaths.removeWhere((_, time) => now.difference(time).inMinutes >= 10);
    for (final entry in _recentlyDeletedPaths.entries) {
      if (entry.key == relPath || relPath.startsWith('${entry.key}/')) {
        return true;
      }
    }
    return false;
  }

  // Rutas bloqueadas por el Escudo de Seguridad (pendientes de confirmación por el usuario)
  final Set<String> _shieldBlockedRemoteFolderPaths = {};
  final Set<String> _shieldBlockedRemoteFilePaths = {};
  int _lastReportedShieldCount = 0;

  // Progreso en vivo de una acción del Escudo de Seguridad (borrado o restauración masiva)
  bool _shieldActionInProgress = false;
  bool _shieldActionCancelRequested = false;
  String _shieldActionLabel = '';
  int _shieldActionCompleted = 0;
  int _shieldActionTotal = 0;
  int _shieldActionFailed = 0;

  bool get hasShieldBlockedDeletions =>
      _shieldActionInProgress ||
      _shieldBlockedRemoteFolderPaths.isNotEmpty ||
      _shieldBlockedRemoteFilePaths.isNotEmpty;
  int get shieldBlockedFolderCount => _shieldBlockedRemoteFolderPaths.length;
  int get shieldBlockedFileCount => _shieldBlockedRemoteFilePaths.length;
  int get totalShieldBlockedCount =>
      _shieldBlockedRemoteFolderPaths.length + _shieldBlockedRemoteFilePaths.length;

  bool get shieldActionInProgress => _shieldActionInProgress;
  String get shieldActionLabel => _shieldActionLabel;
  int get shieldActionCompleted => _shieldActionCompleted;
  int get shieldActionTotal => _shieldActionTotal;
  int get shieldActionFailed => _shieldActionFailed;
  double get shieldActionProgress =>
      _shieldActionTotal > 0 ? (_shieldActionCompleted / _shieldActionTotal).clamp(0.0, 1.0) : 0.0;

  /// Solicita detener una acción masiva del Escudo de Seguridad en curso entre lotes.
  void cancelShieldAction() {
    if (!_shieldActionInProgress) return;
    _shieldActionCancelRequested = true;
    _shieldActionLabel = 'Cancelando operación del escudo…';
    notifyListeners();
  }

  /// Devuelve la lista detallada de elementos protegidos por el escudo con su tipo y tamaño.
  List<({String relativePath, bool isFolder, int size})> get shieldBlockedItems {
    final items = <({String relativePath, bool isFolder, int size})>[];
    for (final rel in _shieldBlockedRemoteFolderPaths) {
      items.add((relativePath: rel, isFolder: true, size: 0));
    }
    for (final rel in _shieldBlockedRemoteFilePaths) {
      final sz = _entries[rel]?.size ?? 0;
      items.add((relativePath: rel, isFolder: false, size: sz));
    }
    items.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return items;
  }

  /// Agrupa las rutas bloqueadas por sus carpetas principales para mostrar un resumen visual claro.
  Map<String, int> shieldBlockedTopDirectories({int maxCount = 5}) {
    final dirCounts = <String, int>{};
    for (final rel in [..._shieldBlockedRemoteFolderPaths, ..._shieldBlockedRemoteFilePaths]) {
      final parts = rel.split('/');
      final cluster = parts.length > 4
          ? parts.sublist(0, 5).join('/')
          : (parts.length > 1 ? parts.sublist(0, parts.length - 1).join('/') : rel);
      dirCounts[cluster] = (dirCounts[cluster] ?? 0) + 1;
    }
    final sorted = dirCounts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return Map.fromEntries(sorted.take(maxCount));
  }

  final StreamController<String> _notices = StreamController<String>.broadcast();
  Stream<String> get notices => _notices.stream;

  File get _settingsFile => File(p.join(supportDir.path, 'ajustes.json'));
  File get _indexFile => File(p.join(supportDir.path, 'sync_index.json'));
  File get _logFile => File(p.join(supportDir.path, 'cucudrive.log'));
  File get logFile => _logFile;
  Directory get _simulatedCloudDir => Directory(p.join(supportDir.path, 'nube_simulada'));
  Directory get _localTrashDir => Directory(p.join(supportDir.path, 'papelera_local'));

  final List<String> _logBuffer = [];
  Timer? _logFlushTimer;
  bool _logFlushing = false;

  /// Registra un mensaje externo (Bóveda, Backups, Unidad virtual o errores globales)
  /// en `cucudrive.log` con marca de tiempo ISO.
  void logExternal(String message) => _log(message);

  /// Fuerza el volcado inmediato de las líneas pendientes en memoria hacia `cucudrive.log`.
  Future<void> flushLogs() async {
    _logFlushTimer?.cancel();
    _logFlushTimer = null;
    await _flushLogsAsync();
  }

  /// Elimina tokens OAuth, códigos de sesión `CUCU1:`, cabeceras Bearer y secretos JSON
  /// antes de exportar o mostrar un registro de diagnóstico.
  static String sanitizeDiagnosticText(String raw) {
    var out = raw;
    out = out.replaceAll(RegExp(r'CUCU1:[A-Za-z0-9_+/=-]+'), 'CUCU1:[REDACTED]');
    out = out.replaceAll(RegExp(r'ya29\.[A-Za-z0-9._\-]+'), '[REDACTED_ACCESS_TOKEN]');
    out = out.replaceAll(RegExp(r'1//[A-Za-z0-9._\-]+'), '[REDACTED_REFRESH_TOKEN]');
    out = out.replaceAll(RegExp(r'GOCSPX-[A-Za-z0-9_\-]+'), '[REDACTED_CLIENT_SECRET]');
    out = out.replaceAll(
      RegExp(r'(Authorization\s*[:=]\s*Bearer\s+|Bearer\s+)[A-Za-z0-9._\-+/=]+', caseSensitive: false),
      'Bearer [REDACTED]',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'("(?:access_token|refresh_token|accessToken|refreshToken|client_secret|clientSecret|password|passphrase|masterKey|recoveryKey|token)"\s*:\s*")([^"]*)(")',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}[REDACTED]${m.group(3)}',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'((?:access_token|refresh_token|client_secret|password|passphrase)=)([^\s&;,]+)',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}[REDACTED]',
    );
    return out;
  }

  static String maskEmailForDiagnostic(String email) {
    final trimmed = email.trim();
    final at = trimmed.indexOf('@');
    if (at <= 0) return trimmed.isEmpty ? '(sin cuenta)' : trimmed;
    final local = trimmed.substring(0, at);
    final domain = trimmed.substring(at);
    if (local.length <= 2) return '${local[0]}***$domain';
    return '${local.substring(0, 2)}***$domain';
  }

  static String _anonymizeHomePath(String rawPath) {
    final home = Platform.environment['HOME'];
    if (home != null && home.isNotEmpty && rawPath.startsWith(home)) {
      return '~${rawPath.substring(home.length)}';
    }
    return rawPath;
  }

  static Future<String> _readFileTailUtf8(File file, int maxBytes) async {
    if (!await file.exists()) return '';
    final len = await file.length();
    if (len <= 0) return '';
    final raf = await file.open();
    try {
      final start = len > maxBytes ? len - maxBytes : 0;
      if (start > 0) await raf.setPosition(start);
      final bytes = await raf.read(len - start);
      var text = utf8.decode(bytes, allowMalformed: true);
      if (start > 0) {
        final firstNl = text.indexOf('\n');
        if (firstNl >= 0 && firstNl + 1 < text.length) {
          text = '… [registro truncado; mostrando últimos ${(maxBytes / 1024).round()} KB] …\n'
              '${text.substring(firstNl + 1)}';
        }
      }
      return text;
    } finally {
      await raf.close();
    }
  }

  /// Genera un informe completo de diagnóstico saneado (sin secretos ni tokens)
  /// combinando cabecera de entorno, estado del motor y los últimos registros de `cucudrive.log`.
  Future<String> buildDiagnosticReport({int maxLogBytes = 512 * 1024}) async {
    await flushLogs();
    String osDetail = '${Platform.operatingSystem} (${Platform.operatingSystemVersion})';
    if (Platform.isLinux) {
      try {
        final osRelease = File('/etc/os-release');
        if (await osRelease.exists()) {
          final lines = await osRelease.readAsLines();
          for (final l in lines) {
            if (l.startsWith('PRETTY_NAME=')) {
              final pretty = l.substring('PRETTY_NAME='.length).replaceAll('"', '').trim();
              if (pretty.isNotEmpty) {
                osDetail = '$pretty · $osDetail';
              }
              break;
            }
          }
        }
      } catch (_) {}
    }

    final buf = StringBuffer()
      ..writeln('============================================================')
      ..writeln('CucuDrive · Informe de diagnóstico')
      ..writeln('============================================================')
      ..writeln('Generado (UTC): ${DateTime.now().toUtc().toIso8601String()}')
      ..writeln('Versión: v$appVersion')
      ..writeln('Sistema: $osDetail')
      ..writeln('Conexión: ${connectionMode.name} | Cuenta: ${maskEmailForDiagnostic(_accountEmail)}')
      ..writeln('Carpeta raíz en Drive: $_remoteRootFolderName')
      ..writeln(
        'Estado: syncEnabled=$_syncEnabled | uploadOnly=$_uploadOnlyMode | '
        'paused=$_isPaused | sessionExpired=$_isSessionExpired | syncing=$_isSyncing',
      )
      ..writeln(
        'Índice: ${_entries.length} elementos | Subidos=$_filesUploaded | '
        'Descargados=$_filesDownloaded | AhorradosMD5=$_filesSkippedByHash',
      )
      ..writeln('Última sync: ${_lastSyncAt?.toUtc().toIso8601String() ?? "(ninguna)"}')
      ..writeln('Estado UI: $_statusMessage')
      ..writeln('Último error: ${_lastError ?? "(ninguno)"}');

    if (Platform.isAndroid) {
      buf
        ..writeln('--- Entorno Android ---')
        ..writeln('Fabricante: ${_androidManufacturer.isEmpty ? "(desconocido)" : _androidManufacturer}')
        ..writeln('Carpeta vigilada: $_localSyncPath')
        ..writeln('Carpeta destino móvil: $androidAutoUploadTargetFolder')
        ..writeln(
          'Política fotos: ${_androidPhotoUploadPolicy.name} '
          '(desde: ${_androidPhotoUploadSince?.toUtc().toIso8601String() ?? "-"})',
        )
        ..writeln(
          'Política vídeos: ${_androidVideoUploadPolicy.name} '
          '(desde: ${_androidVideoUploadSince?.toUtc().toIso8601String() ?? "-"})',
        )
        ..writeln(
          'Solo Wi-Fi: $_wifiOnlyOnAndroid | Servicio persistente: $_androidForegroundNotification '
          '(activo ahora: $_androidServiceRunning)',
        )
        ..writeln(
          'Permisos -> Galería: $_androidStorageGranted (parcial: $_androidPartialStorageOnly) | '
          'Acceso total: $_androidAllFilesGranted | Batería sin restricciones: $_androidBatteryExempt | '
          'Notificaciones: $_androidNotificationsGranted | AutoStartAck: $_androidAutoStartAcked',
        );
    } else {
      buf
        ..writeln('--- Entorno Escritorio ---')
        ..writeln('Carpeta local: ${_anonymizeHomePath(_localSyncPath)}')
        ..writeln(
          'Inotify: $_watchLocalInotify | Sondeo: ${_pollIntervalSeconds}s | '
          'Conflictos: ${_conflictPolicy.name}',
        )
        ..writeln(
          'Unidad virtual: $_virtualDriveEnabled (caché: ${_virtualDriveCacheLimitMb}MB) | '
          'Insignias Nautilus: ${_folderBadgeMode.name}',
        )
        ..writeln(
          'Carpetas omitidas: ${_omittedFolders.length} | '
          'Patrones excluidos: ${_syncExcludePatterns.length}',
        )
        ..writeln(
          'Escudo seguridad: carpetasBloqueadas=${_shieldBlockedRemoteFolderPaths.length}, '
          'archivosBloqueados=${_shieldBlockedRemoteFilePaths.length}',
        );
    }

    buf
      ..writeln('============================================================')
      ..writeln('ÚLTIMOS REGISTROS (cucudrive.log)')
      ..writeln('============================================================');

    final rawLog = await _readFileTailUtf8(_logFile, maxLogBytes);
    if (rawLog.trim().isNotEmpty) {
      buf.writeln(rawLog.trimRight());
    } else {
      buf.writeln('(cucudrive.log aún no tiene entradas registradas)');
    }

    if (_activities.isNotEmpty) {
      buf
        ..writeln('')
        ..writeln('============================================================')
        ..writeln('ACTIVIDAD RECIENTE (últimos ${_activities.length > 30 ? 30 : _activities.length} eventos)')
        ..writeln('============================================================');
      for (final ev in _activities.take(30)) {
        buf.writeln(
          '[${ev.timestamp.toUtc().toIso8601String()}] [${ev.kind.name}] '
          '${ev.relativePath} · ${ev.detail}',
        );
      }
    }

    return sanitizeDiagnosticText(buf.toString());
  }

  /// Escribe el informe de diagnóstico saneado en un archivo `.log` listo para compartir o guardar.
  Future<File> writeDiagnosticReportFile({Directory? targetDir}) async {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
    final fileName = 'cucudrive-diagnostico-$stamp.log';
    final dir = targetDir ?? supportDir;
    await dir.create(recursive: true);
    final outFile = File(p.join(dir.path, fileName));
    final report = await buildDiagnosticReport();
    await outFile.writeAsString(report, flush: true);
    return outFile;
  }

  void _log(String message) {
    final now = DateTime.now().toIso8601String();
    _logBuffer.add('[$now] $message\n');
    if (_logBuffer.length >= 100) {
      unawaited(_flushLogsAsync());
      return;
    }
    _logFlushTimer ??= Timer(const Duration(milliseconds: 500), () {
      _logFlushTimer = null;
      unawaited(_flushLogsAsync());
    });
  }

  Future<void> _flushLogsAsync() async {
    if (_logFlushing || _logBuffer.isEmpty) return;
    _logFlushing = true;
    try {
      while (_logBuffer.isNotEmpty) {
        final chunk = _logBuffer.join();
        _logBuffer.clear();
        try {
          if (await _logFile.exists() && await _logFile.length() > 10 * 1024 * 1024) {
            final oldFile = File(p.join(supportDir.path, 'cucudrive.old.log'));
            if (await oldFile.exists()) await oldFile.delete();
            await _logFile.rename(oldFile.path);
          }
          await _logFile.writeAsString(chunk, mode: FileMode.append, flush: false);
        } catch (_) {}
      }
    } finally {
      _logFlushing = false;
    }
  }

  void _flushLogsSync() {
    _logFlushTimer?.cancel();
    _logFlushTimer = null;
    if (_logBuffer.isEmpty) return;
    final chunk = _logBuffer.join();
    _logBuffer.clear();
    try {
      if (_logFile.existsSync() && _logFile.lengthSync() > 10 * 1024 * 1024) {
        final oldFile = File(p.join(supportDir.path, 'cucudrive.old.log'));
        if (oldFile.existsSync()) oldFile.deleteSync();
        _logFile.renameSync(oldFile.path);
      }
      _logFile.writeAsStringSync(chunk, mode: FileMode.append, flush: false);
    } catch (_) {}
  }

  late SimulatedDriveBackend _simulatedBackend;
  GoogleDriveApiClient? _googleBackend;

  DriveBackend? get _activeBackend {
    if (connectionMode == ConnectionMode.googleDrive) {
      _googleBackend ??= GoogleDriveApiClient(
        clientConfig: _oauthConfig,
        tokens: _oauthTokens!,
        uploadSessionsFile: File(p.join(supportDir.path, 'subidas_activas.json')),
        onLog: (msg) => _log(msg),
        onTokensUpdated: (newTokens) {
          _oauthTokens = newTokens;
          _saveSettings();
        },
      );
      return _googleBackend;
    }
    if (connectionMode == ConnectionMode.simulatedCloud) {
      return _simulatedBackend;
    }
    return null;
  }

  Future<void> init({
    bool enableBackgroundWatchers = true,
    bool useSimulatedForTests = false,
  }) async {
    _enableBackgroundWatchers = enableBackgroundWatchers;
    await supportDir.create(recursive: true);
    _simulatedBackend = SimulatedDriveBackend(cloudStorageDir: _simulatedCloudDir);
    _loadSettings();
    await CucuI18n.instance.init(supportDir: supportDir, savedCode: _languageCode);
    _loadIndex();
    if (_excludeFromGnomeIndexer) {
      unawaited(_syncGnomeTrackerIgnoreFile());
    }
    _log(
      '[INICIO] CucuDrive v$appVersion (${Platform.operatingSystem}) · '
      'modo=${connectionMode.name}, syncEnabled=$_syncEnabled, uploadOnly=$_uploadOnlyMode',
    );

    if (useSimulatedForTests) {
      _useSimulatedCloud = true;
    }

    if (Platform.isAndroid) {
      await refreshAndroidPermissions();
      if (!_useSimulatedCloud) {
        try {
          final detected = sanitizeAndroidDeviceFolderName(
            await const MethodChannel('cucu/android').invokeMethod<String>('getDeviceName') ?? '',
          );
          if (detected.isNotEmpty) {
            _detectedAndroidDeviceName = detected;
          }
        } catch (_) {}
        if (!_androidDeviceFolderConfigured) {
          _androidDeviceFolderName =
              _detectedAndroidDeviceName.isNotEmpty ? _detectedAndroidDeviceName : 'Móvil';
          _androidDeviceFolderConfigured = true;
          _saveSettings();
        }
      }
      await _syncAndroidBackgroundServiceState();

      // Escuchador nativo para triggers y cambios de permisos desde Android
      const MethodChannel('cucu/android').setMethodCallHandler((call) async {
        if (call.method == 'triggerSync' || call.method == 'onMediaChanged') {
          final reason = (call.arguments is Map ? (call.arguments as Map)['reason'] : null) as String? ??
              'Nueva foto o vídeo en la cámara';
          if (!_syncEnabled || _isPaused || connectionMode == ConnectionMode.unconfigured) {
            unawaited(_notifyAndroidSyncFinished());
          } else if (!_syncInProgress) {
            unawaited(synchronizeNow(reason: reason));
          } else {
            _pendingFullSyncAfterCurrent = true;
          }
        } else if (call.method == 'permissionsChanged') {
          final wasGranted = _androidStorageGranted;
          final wasAllFiles = _androidAllFilesGranted;
          final hadAny = _androidCanScanAnyMedia;
          await refreshAndroidPermissions();
          if (_androidAllFilesGranted && !wasAllFiles && _uploadOnlyMode) {
            final photoOnlyNew = _androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew;
            final videoOnlyNew = _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew;
            if ((photoOnlyNew || videoOnlyNew) && !_androidBaselineHadAllFiles) {
              // Al conceder «Acceso total a archivos» aparecen archivos/subcarpetas antes ocultos:
              // los incorporamos primero a la línea base para que jamás se suban como nuevos.
              await _captureAndroidOnlyNewBaseline(
                photos: photoOnlyNew,
                videos: videoOnlyNew,
              );
            }
          }
          if ((_androidStorageGranted && !wasGranted) || (_androidCanScanAnyMedia && !hadAny)) {
            if (_syncEnabled &&
                connectionMode != ConnectionMode.unconfigured &&
                !_syncInProgress &&
                !_isPaused) {
              unawaited(synchronizeNow(reason: 'Permiso de fotos y vídeos concedido'));
            }
          }
        }
      });
    }

    if (Platform.isLinux) {
      final isFlutterTest = Platform.environment.containsKey('FLUTTER_TEST');
      _folderBadges = LinuxFolderBadges(
        supportDir: supportDir,
        enableSystemGio: !useSimulatedForTests && enableBackgroundWatchers && !isFlutterTest,
      );
      if (!isFlutterTest) {
        unawaited(_deployTrayAssetsLocally());
        unawaited(_folderBadges!.deployAssets());
      }
      registerTraySyncHandler(
        () {
          if (!_syncInProgress && _syncEnabled && !_isPaused) {
            unawaited(synchronizeNow(reason: 'Sincronización desde bandeja del sistema'));
          }
        },
        onQuitRequested: prepareForShutdown,
      );
      _updateTray();
    }

    final syncDir = Directory(_localSyncPath);
    try {
      if (!Platform.isAndroid && !await syncDir.exists()) {
        await syncDir.create(recursive: true);
      }
    } catch (_) {}

    if (useSimulatedForTests && _entries.isEmpty && _activities.isEmpty) {
      await _seedInitialDemoData(syncDir);
    }

    if (useSimulatedForTests) {
      await _runLocalTrashMaintenanceOnStart();
    } else {
      unawaited(_runLocalTrashMaintenanceOnStart());
    }

    if (enableBackgroundWatchers) {
      if (_syncEnabled) {
        _restartLocalWatcher();
      }
      _restartCloudPoller();
    }
    if (connectionMode != ConnectionMode.unconfigured) {
      if (!_syncEnabled) {
        _statusMessage = 'Sincronización local desactivada';
        notifyListeners();
      } else {
        if (_statusMessage == 'Iniciando CucuDrive…' || _statusMessage.contains('Conecta tu cuenta')) {
          _statusMessage = _entries.isNotEmpty
              ? 'Al día · ${_entries.length} elementos'
              : 'Conectado a Google Drive';
        }
        if (useSimulatedForTests) {
          await synchronizeNow(reason: 'Análisis inicial al arrancar');
        } else if (_entries.isEmpty) {
          unawaited(synchronizeNow(reason: 'Indexación inicial en primer arranque'));
        } else {
          unawaited(performFastCheck(reason: 'Inicio de la aplicación'));
        }
      }
    } else {
      _statusMessage = 'Conecta tu cuenta de Google Drive para empezar a sincronizar';
      notifyListeners();
    }

    // Confirmamos a Android que Dart ya tiene listo el canal y el estado cargado,
    // para despachar cualquier triggerSync encolado durante un arranque en frío.
    if (Platform.isAndroid && !_useSimulatedCloud) {
      unawaited(
        const MethodChannel('cucu/android').invokeMethod('dartReady').catchError((_) {}),
      );
    }
  }

  void _resetGoogleBackend() {
    _googleBackend?.dispose();
    _googleBackend = null;
  }

  @override
  void dispose() {
    _trashEmptiedAt = null;
    _folderBadges?.dispose();
    _localWatcher?.cancel();
    _debounceTimer?.cancel();
    _cloudPollTimer?.cancel();
    _flushLogsSync();
    _resetGoogleBackend();
    _notices.close();
    super.dispose();
  }

  @override
  void notifyListeners() {
    _updateTray();
    super.notifyListeners();
  }

  void _updateTray() {
    if (!Platform.isLinux) return;
    final TrayStatus status;
    final String tooltip;

    final hasError = _lastError != null &&
        !_isSyncing &&
        (_statusMessage.toLowerCase().contains('error') ||
            _statusMessage.toLowerCase().contains('falló') ||
            _statusMessage.toLowerCase().contains('atención'));

    if (_isSyncing) {
      status = TrayStatus.syncing;
      final pct = _syncProgress > 0 ? ' (${(_syncProgress * 100).toStringAsFixed(0)}%)' : '';
      tooltip = 'CucuDrive · Sincronizando$pct';
    } else if (hasError) {
      status = TrayStatus.error;
      tooltip = 'CucuDrive · Atención (${_lastError ?? _statusMessage})';
    } else if (!_syncEnabled) {
      status = TrayStatus.paused;
      tooltip = 'CucuDrive · Sincronización local desactivada';
    } else if (_isPaused) {
      status = TrayStatus.paused;
      tooltip = 'CucuDrive · En pausa';
    } else {
      status = TrayStatus.ok;
      tooltip = _entries.isNotEmpty
          ? 'CucuDrive · Al día (${_entries.length} elementos)'
          : 'CucuDrive · Al día';
    }

    updateSystemTray(status: status, tooltip: tooltip);
    _updateFolderBadges(
      stateKind: switch (status) {
        TrayStatus.syncing => 'syncing',
        TrayStatus.error => 'error',
        TrayStatus.paused => 'paused',
        TrayStatus.ok => 'ok',
      },
    );
  }

  void _updateFolderBadges({String? stateKind}) {
    if (!Platform.isLinux) return;
    final badges = _folderBadges;
    if (badges == null) return;
    final resolvedState = stateKind ??
        (_isSyncing
            ? 'syncing'
            : ((!_syncEnabled || _isPaused)
                ? 'paused'
                : (_lastError != null ? 'error' : 'ok')));
    final errorPaths = _entries.values
        .where((e) => e.status == SyncItemStatus.error)
        .map((e) => e.relativePath);
    final effectiveOmittedFolders = GoogleDriveApiClient.isWholeDriveRoot(_remoteRootFolderName)
        ? <String>[..._omittedFolders, GoogleDriveApiClient.internalBackupsRootFolder]
        : _omittedFolders;
    unawaited(
      badges.update(
        syncFolderPath: _localSyncPath,
        mode: _folderBadgeMode,
        useCustomFolderIcon: _useCustomFolderIcon,
        globalState: resolvedState,
        omittedFolders: effectiveOmittedFolders,
        excludePatterns: _syncExcludePatterns,
        inFlightPaths: _inFlightTransferPaths,
        errorPaths: errorPaths,
      ),
    );
  }

  Future<void> _deployTrayAssetsLocally() async {
    if (!Platform.isLinux) return;
    try {
      final trayDir = Directory(p.join(supportDir.path, 'tray'));
      if (!await trayDir.exists()) {
        await trayDir.create(recursive: true);
      }
      for (final kind in ['ok', 'syncing', 'error', 'paused']) {
        for (final suffix in ['', '-24']) {
          final filename = 'cucu-tray-$kind$suffix.png';
          final target = File(p.join(trayDir.path, filename));
          if (!await target.exists()) {
            try {
              final bytes = await rootBundle.load('assets/tray/$filename');
              await target.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  void _loadSettings() {
    if (!_settingsFile.existsSync()) return;
    try {
      final raw = jsonDecode(_settingsFile.readAsStringSync()) as Map<String, dynamic>;
      _theme = ThemeChoice.parse(raw['theme'] as String?);
      _accent = accentById(raw['accent'] as String?);
      _localSyncPath = (raw['localSyncPath'] as String?)?.trim().isNotEmpty == true
          ? raw['localSyncPath'] as String
          : defaultSyncDir.path;
      final savedRemote = (raw['remoteRootFolderName'] as String?)?.trim() ?? 'CucuDrive';
      _remoteRootFolderName = (Platform.isAndroid && savedRemote == androidAutoUploadFolder)
          ? 'CucuDrive'
          : (savedRemote.isEmpty ? 'CucuDrive' : savedRemote);
      _watchLocalInotify = raw['watchLocalInotify'] as bool? ?? true;
      _languageCode = (raw['languageCode'] as String?)?.trim().toLowerCase() ?? CucuI18n.defaultCode;
      _termsAccepted = raw['termsAccepted'] as bool? ?? false;
      if (raw['termsAcceptedAt'] != null) {
        _termsAcceptedAt = DateTime.tryParse(raw['termsAcceptedAt'].toString());
      }
      _syncEnabled = raw['syncEnabled'] as bool? ?? true;
      _virtualDriveEnabled = raw['virtualDriveEnabled'] as bool? ?? false;
      _virtualDriveCacheLimitMb =
          ((raw['virtualDriveCacheLimitMb'] as num?)?.toInt() ?? 1024).clamp(64, 51200);
      _uploadOnlyMode = raw['uploadOnlyMode'] as bool? ?? Platform.isAndroid;
      _wifiOnlyOnAndroid = raw['wifiOnlyOnAndroid'] as bool? ?? true;
      if (raw.containsKey('androidDeviceFolderName') && raw['androidDeviceFolderName'] is String) {
        _androidDeviceFolderName =
            sanitizeAndroidDeviceFolderName(raw['androidDeviceFolderName'] as String);
        _androidDeviceFolderConfigured = true;
      }
      _androidPhotoUploadPolicy =
          AndroidMediaUploadPolicy.parse(raw['androidPhotoUploadPolicy'] as String?);
      _androidPhotoUploadSince = raw['androidPhotoUploadSince'] != null
          ? DateTime.tryParse(raw['androidPhotoUploadSince'].toString())?.toUtc()
          : null;
      _androidPhotoBaselinePending = raw['androidPhotoBaselinePending'] as bool? ?? false;
      if (_androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew &&
          _androidPhotoUploadSince == null) {
        _androidPhotoUploadSince = DateTime.now().toUtc();
      }
      _androidVideoUploadPolicy =
          AndroidMediaUploadPolicy.parse(raw['androidVideoUploadPolicy'] as String?);
      _androidVideoUploadSince = raw['androidVideoUploadSince'] != null
          ? DateTime.tryParse(raw['androidVideoUploadSince'].toString())?.toUtc()
          : null;
      _androidVideoBaselinePending = raw['androidVideoBaselinePending'] as bool? ?? false;
      _androidBaselineHadAllFiles = raw['androidBaselineHadAllFiles'] as bool? ?? false;
      if (_androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew &&
          _androidVideoUploadSince == null) {
        _androidVideoUploadSince = DateTime.now().toUtc();
      }
      _androidAutoStartAcked = raw['androidAutoStartAcked'] as bool? ?? false;
      if (Platform.isAndroid) {
        final bgVersion = (raw['androidBgVersion'] as num?)?.toInt() ?? 0;
        if (bgVersion < 4) {
          // Reactiva el servicio persistente en segundo plano (specialUse) para Honor/Huawei/Xiaomi.
          _androidForegroundNotification = true;
        } else {
          _androidForegroundNotification =
              raw['androidForegroundNotification'] as bool? ?? true;
        }
      } else {
        _androidForegroundNotification = false;
      }
      _closeToBackgroundOnLinux = raw['closeToBackgroundOnLinux'] as bool? ?? true;
      setCloseToBackground(_closeToBackgroundOnLinux);
      _folderBadgeMode = FolderBadgeMode.parse(raw['folderBadgeMode'] as String?);
      _useCustomFolderIcon = raw['useCustomFolderIcon'] as bool? ?? false;
      final loadedPoll = (raw['pollIntervalSeconds'] as num?)?.toInt() ?? 15;
      _pollIntervalSeconds = loadedPoll == 45 ? 15 : loadedPoll.clamp(10, 3600);
      _conflictPolicy = ConflictPolicy.parse(raw['conflictPolicy'] as String?);
      _useSimulatedCloud = false;

      if (raw['omittedFolders'] is List<dynamic>) {
        _omittedFolders = (raw['omittedFolders'] as List<dynamic>)
            .map((e) => e.toString().trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), ''))
            .where((e) => e.isNotEmpty)
            .toSet()
            .toList()
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      }
      if (raw['syncExcludePatterns'] is List<dynamic>) {
        _syncExcludePatterns = (raw['syncExcludePatterns'] as List<dynamic>)
            .map((e) => e.toString().trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), ''))
            .where((e) => e.isNotEmpty)
            .toSet()
            .toList()
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      }

      if (raw['accountEmail'] is String) {
        _accountEmail = raw['accountEmail'] as String;
      }
      if (raw['accountName'] is String) {
        _accountName = raw['accountName'] as String;
      }
      if (raw['storageUsedBytes'] is num) {
        _storageUsedBytes = (raw['storageUsedBytes'] as num).toInt();
      }
      if (raw['storageTotalBytes'] is num) {
        _storageTotalBytes = (raw['storageTotalBytes'] as num).toInt();
      }
      if (raw['storageTrashBytes'] is num) {
        _storageTrashBytes = (raw['storageTrashBytes'] as num).toInt();
      }
      if (raw['localTrashRetentionDays'] is num) {
        final loadedTrashDays = (raw['localTrashRetentionDays'] as num).toInt();
        _localTrashRetentionDays = loadedTrashDays <= 0 ? 0 : loadedTrashDays.clamp(1, 3650);
      }
      if (raw['notifyDesktopEnabled'] is bool) {
        _notifyDesktopEnabled = raw['notifyDesktopEnabled'] as bool;
      }
      if (raw['notifyMassDeleteShield'] is bool) {
        _notifyMassDeleteShield = raw['notifyMassDeleteShield'] as bool;
      }
      if (raw['notifyBackupFailures'] is bool) {
        _notifyBackupFailures = raw['notifyBackupFailures'] as bool;
      }
      if (raw['notifyConflicts'] is bool) {
        _notifyConflicts = raw['notifyConflicts'] as bool;
      }
      if (raw['notifyQuotaHigh'] is bool) {
        _notifyQuotaHigh = raw['notifyQuotaHigh'] as bool;
      }
      if (raw['excludeFromGnomeIndexer'] is bool) {
        _excludeFromGnomeIndexer = raw['excludeFromGnomeIndexer'] as bool;
      }
      if (raw['oauthConfig'] is Map<String, dynamic>) {
        final loaded = OAuthClientConfig.fromJson(raw['oauthConfig'] as Map<String, dynamic>);
        if (loaded.isValid) {
          _oauthConfig = loaded;
        }
      }
      if (raw['oauthTokens'] is Map<String, dynamic>) {
        _oauthTokens = OAuthTokens.fromJson(raw['oauthTokens'] as Map<String, dynamic>);
      }
    } catch (_) {}
  }

  void _saveSettings() {
    try {
      _settingsFile.parent.createSync(recursive: true);
      final data = {
        'theme': _theme.name,
        'accent': _accent.id,
        'localSyncPath': _localSyncPath,
        'remoteRootFolderName': _remoteRootFolderName,
        'omittedFolders': _omittedFolders,
        'syncExcludePatterns': _syncExcludePatterns,
        'watchLocalInotify': _watchLocalInotify,
        'languageCode': _languageCode,
        'termsAccepted': _termsAccepted,
        'termsAcceptedAt': _termsAcceptedAt?.toIso8601String(),
        'syncEnabled': _syncEnabled,
        'virtualDriveEnabled': _virtualDriveEnabled,
        'virtualDriveCacheLimitMb': _virtualDriveCacheLimitMb,
        'uploadOnlyMode': _uploadOnlyMode,
        'wifiOnlyOnAndroid': _wifiOnlyOnAndroid,
        if (_androidDeviceFolderConfigured) 'androidDeviceFolderName': _androidDeviceFolderName,
        'androidPhotoUploadPolicy': _androidPhotoUploadPolicy.name,
        'androidPhotoUploadSince': _androidPhotoUploadSince?.toUtc().toIso8601String(),
        'androidPhotoBaselinePending': _androidPhotoBaselinePending,
        'androidVideoUploadPolicy': _androidVideoUploadPolicy.name,
        'androidVideoUploadSince': _androidVideoUploadSince?.toUtc().toIso8601String(),
        'androidVideoBaselinePending': _androidVideoBaselinePending,
        'androidBaselineHadAllFiles': _androidBaselineHadAllFiles,
        'androidForegroundNotification': _androidForegroundNotification,
        'androidAutoStartAcked': _androidAutoStartAcked,
        'androidBgVersion': 4,
        'closeToBackgroundOnLinux': _closeToBackgroundOnLinux,
        'folderBadgeMode': _folderBadgeMode.name,
        'useCustomFolderIcon': _useCustomFolderIcon,
        'pollIntervalSeconds': _pollIntervalSeconds,
        'conflictPolicy': _conflictPolicy.name,
        'useSimulatedCloud': _useSimulatedCloud,
        'accountEmail': _accountEmail,
        'accountName': _accountName,
        'storageUsedBytes': _storageUsedBytes,
        'storageTotalBytes': _storageTotalBytes,
        'storageTrashBytes': _storageTrashBytes,
        'localTrashRetentionDays': _localTrashRetentionDays,
        'notifyDesktopEnabled': _notifyDesktopEnabled,
        'notifyMassDeleteShield': _notifyMassDeleteShield,
        'notifyBackupFailures': _notifyBackupFailures,
        'notifyConflicts': _notifyConflicts,
        'notifyQuotaHigh': _notifyQuotaHigh,
        'excludeFromGnomeIndexer': _excludeFromGnomeIndexer,
        'oauthConfig': _oauthConfig.toJson(),
        'oauthTokens': _oauthTokens?.toJson(),
      };
      final tmp = File('${_settingsFile.path}.tmp');
      tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data), flush: true);
      tmp.renameSync(_settingsFile.path);
      if (Platform.isLinux) {
        try {
          if ((_settingsFile.statSync().mode & 0x1FF) != 0x180) {
            Process.runSync('chmod', ['600', _settingsFile.path]);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  void _loadIndex() {
    if (!_indexFile.existsSync()) return;
    try {
      final raw = jsonDecode(_indexFile.readAsStringSync()) as Map<String, dynamic>;
      _filesSkippedByHash = (raw['filesSkippedByHash'] as num?)?.toInt() ?? 0;
      _bytesSavedByHash = (raw['bytesSavedByHash'] as num?)?.toInt() ?? 0;
      _filesUploaded = (raw['filesUploaded'] as num?)?.toInt() ?? 0;
      _filesDownloaded = (raw['filesDownloaded'] as num?)?.toInt() ?? 0;
      _lastPageToken = raw['lastPageToken']?.toString() ?? '1';
      if (raw['lastSyncAt'] != null) {
        _lastSyncAt = DateTime.tryParse(raw['lastSyncAt'].toString());
      }

      final entriesList = raw['entries'] as List<dynamic>? ?? const [];
      _entries.clear();
      for (final item in entriesList) {
        final e = SyncEntry.fromJson(item as Map<String, dynamic>);
        _entries[e.relativePath] = e;
      }
      if (_omittedFolders.isNotEmpty || _syncExcludePatterns.isNotEmpty) {
        _entries.removeWhere((k, _) => isPathOmitted(k));
      }
      _invalidateEntriesCache();

      final actList = raw['activities'] as List<dynamic>? ?? const [];
      _activities.clear();
      for (final item in actList) {
        _activities.add(SyncActivityEvent.fromJson(item as Map<String, dynamic>));
      }
      final rawHistory = raw['uploadedCameraHistory'] as Map<String, dynamic>?;
      _uploadedCameraHistory.clear();
      if (rawHistory != null) {
        for (final entry in rawHistory.entries) {
          if (entry.value is Map) {
            _uploadedCameraHistory[entry.key] = Map<String, dynamic>.from(entry.value as Map);
          }
        }
      }

      // Sembrar el historial con cualquier foto ya sincronizada de este dispositivo que esté en _entries
      for (final entry in _entries.values) {
        if (!entry.isFolder && entry.status == SyncItemStatus.synced) {
          final rawRel = extractLocalCameraRelPath(entry.relativePath);
          if (rawRel != null && !_uploadedCameraHistory.containsKey(rawRel)) {
            _uploadedCameraHistory[rawRel] = {
              'size': entry.size,
              'mtime': entry.modifiedAt.millisecondsSinceEpoch,
              'uploadedAt': entry.modifiedAt.toIso8601String(),
            };
          }
        }
      }

      final rawBlockedFolders = raw['shieldBlockedRemoteFolderPaths'] as List<dynamic>? ?? const [];
      _shieldBlockedRemoteFolderPaths
        ..clear()
        ..addAll(rawBlockedFolders.map((e) => e.toString()));
      final rawBlockedFiles = raw['shieldBlockedRemoteFilePaths'] as List<dynamic>? ?? const [];
      _shieldBlockedRemoteFilePaths
        ..clear()
        ..addAll(rawBlockedFiles.map((e) => e.toString()));

      if (_entries.isNotEmpty) {
        _statusMessage = 'Al día · ${_entries.length} elementos';
      }
    } catch (_) {}
  }

  bool _indexSaveInFlight = false;
  bool _indexSavePending = false;

  Map<String, dynamic> _buildIndexSnapshot() => {
        'filesSkippedByHash': _filesSkippedByHash,
        'bytesSavedByHash': _bytesSavedByHash,
        'filesUploaded': _filesUploaded,
        'filesDownloaded': _filesDownloaded,
        'lastPageToken': _lastPageToken,
        'lastSyncAt': _lastSyncAt?.toIso8601String(),
        'entries': _entries.values.map((e) => e.toJson()).toList(),
        'activities': _activities.take(150).map((a) => a.toJson()).toList(),
        'uploadedCameraHistory': {
          for (final entry in _uploadedCameraHistory.entries)
            entry.key: Map<String, dynamic>.from(entry.value),
        },
        'shieldBlockedRemoteFolderPaths': _shieldBlockedRemoteFolderPaths.toList(),
        'shieldBlockedRemoteFilePaths': _shieldBlockedRemoteFilePaths.toList(),
      };

  void _saveIndex({bool immediate = true, bool synchronous = false}) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!immediate && !synchronous && !_useSimulatedCloud && (nowMs - _lastIndexSaveMs) < 3500) {
      return;
    }
    _lastIndexSaveMs = nowMs;

    // En tests (nube simulada) o durante el cierre de la app, escribir síncronamente
    if (synchronous || _useSimulatedCloud) {
      try {
        _writeIndexJsonAtomicInIsolate(_indexFile.path, _buildIndexSnapshot());
      } catch (_) {}
      return;
    }

    // En ejecución real con miles de archivos, codificar y escribir en un Isolate secundario
    // con coalescing para no congelar nunca el hilo principal de la UI.
    if (_indexSaveInFlight) {
      _indexSavePending = true;
      return;
    }
    _indexSaveInFlight = true;
    final path = _indexFile.path;
    final snapshot = _buildIndexSnapshot();
    unawaited(
      _runWriteIndexJsonInIsolate(path, snapshot).catchError((Object e) {
        _log('[INDEX SAVE] Fallo en Isolate, guardando síncronamente: $e');
        try {
          _writeIndexJsonAtomicInIsolate(path, snapshot);
        } catch (_) {}
      }).whenComplete(() {
        _indexSaveInFlight = false;
        if (_indexSavePending) {
          _indexSavePending = false;
          _saveIndex(immediate: true);
        }
      }),
    );
  }

  /// Crea archivos de demostración en el primer arranque para ilustrar:
  /// 1. Una carpeta que ya existía tanto en el PC como en la nube con el mismo MD5
  ///    (para que el motor la detecte y NO la suba, ahorrando tiempo).
  /// 2. Un archivo creado en el PC que se sube a la nube.
  /// 3. Un archivo que estaba en la nube y se descarga a ~/CucuDrive.
  Future<void> _seedInitialDemoData(Directory localRoot) async {
    await _simulatedCloudDir.create(recursive: true);
    await localRoot.create(recursive: true);

    // 1. Carpeta compartida que YA está en la nube y también en ~/CucuDrive con el mismo contenido
    const docIdentico1 =
        '# Manual de Arquitectura CucuDrive\n\n'
        'Este documento ya existía tanto en Google Drive como en ~/CucuDrive.\n'
        'Al tener exactamente el mismo hash MD5, CucuDrive lo vincula al instante\n'
        'sin volver a subirlo por la red.\n';
    const docIdentico2 =
        'ID,Proyecto,Estado,Responsable\n'
        '01,CucuMail,Producción,Equipo Cucu\n'
        '02,CucuChat,Producción,Equipo Cucu\n'
        '03,CucuDrive,Activo en Ubuntu,Equipo Cucu\n';

    final localSame1 = File(p.join(localRoot.path, 'Documentos Equipos', 'Arquitectura-CucuDrive.md'));
    final cloudSame1 = File(p.join(_simulatedCloudDir.path, 'Documentos Equipos', 'Arquitectura-CucuDrive.md'));
    await localSame1.parent.create(recursive: true);
    await cloudSame1.parent.create(recursive: true);
    await localSame1.writeAsString(docIdentico1);
    await cloudSame1.writeAsString(docIdentico1);

    final localSame2 = File(p.join(localRoot.path, 'Documentos Equipos', 'inventario-proyectos.csv'));
    final cloudSame2 = File(p.join(_simulatedCloudDir.path, 'Documentos Equipos', 'inventario-proyectos.csv'));
    await localSame2.writeAsString(docIdentico2);
    await cloudSame2.writeAsString(docIdentico2);

    // 2. Archivo nuevo solo en el PC (se subirá en el primer escaneo)
    final localOnly = File(p.join(localRoot.path, 'Notas Locales Ubuntu.txt'));
    await localOnly.writeAsString(
      'Bienvenido a ~/CucuDrive en Ubuntu.\n'
      'Cualquier archivo o carpeta que copies aquí será vigilado por inotify.\n'
      'Si añades una carpeta que ya existe en tu Google Drive, se comparará su hash MD5\n'
      'para no volver a subir los archivos que sean iguales.\n',
    );

    // 3. Archivo nuevo solo en la nube (se descargará al PC en el primer escaneo)
    final cloudOnly = File(p.join(_simulatedCloudDir.path, 'Informes Nube', 'Resumen-Trimestral-Drive.md'));
    await cloudOnly.parent.create(recursive: true);
    await cloudOnly.writeAsString(
      '# Resumen Trimestral en la Nube\n\n'
      'Este archivo estaba en Google Drive y CucuDrive lo ha descargado automáticamente\n'
      'a tu carpeta ~/CucuDrive en Ubuntu.\n',
    );
  }

  // --- Ajustes de Apariencia y Configuración ---

  void setTheme(ThemeChoice t) {
    _theme = t;
    _saveSettings();
    notifyListeners();
  }

  void setAccent(Accent a) {
    _accent = a;
    _saveSettings();
    notifyListeners();
  }

  final List<FutureOr<void> Function()> _shutdownHooks = [];

  void addShutdownHook(FutureOr<void> Function() hook) {
    if (!_shutdownHooks.contains(hook)) {
      _shutdownHooks.add(hook);
    }
  }

  void removeShutdownHook(FutureOr<void> Function() hook) {
    _shutdownHooks.remove(hook);
  }

  /// Guarda de forma inmediata el índice y ajustes pendientes antes de cerrar la app.
  void prepareForShutdown() {
    for (final hook in List<FutureOr<void> Function()>.from(_shutdownHooks)) {
      try {
        hook();
      } catch (_) {}
    }
    _debounceTimer?.cancel();
    _cloudPollTimer?.cancel();
    _localWatcher?.cancel();
    _saveIndex(immediate: true, synchronous: true);
    _saveSettings();
    _flushLogsSync();
    _resetGoogleBackend();
  }

  Future<void> setLocalSyncPath(String newPath) async {
    final trimmed = newPath.trim();
    if (trimmed.isEmpty || trimmed == _localSyncPath) return;
    final dir = Directory(trimmed);
    try {
      if (!Platform.isAndroid || _androidAllFilesGranted) {
        await dir.create(recursive: true);
      }
    } catch (_) {}
    _localSyncPath = trimmed;
    if (!Platform.isAndroid || !_uploadOnlyMode) {
      _entries.clear();
      _invalidateEntriesCache();
      _md5Cache.clear();
      _shieldBlockedRemoteFolderPaths.clear();
      _shieldBlockedRemoteFilePaths.clear();
      _recentlyDeletedPaths.clear();
      _pendingLocalEvents.clear();
      _suppressedInotifyPaths.clear();
      _lastPageToken = '1';
      _saveIndex(immediate: true);
    }
    _saveSettings();
    if (Platform.isAndroid) {
      if (_uploadOnlyMode &&
          (_androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew ||
              _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew)) {
        await _captureAndroidOnlyNewBaseline(
          photos: _androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew,
          videos: _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew,
        );
      }
      unawaited(_syncAndroidBackgroundServiceState());
    }
    _restartLocalWatcher();
    _updateFolderBadges();
    unawaited(_syncGnomeTrackerIgnoreFile());
    notifyListeners();
    if (_syncEnabled && connectionMode != ConnectionMode.unconfigured) {
      await synchronizeNow(reason: 'Cambio de carpeta local a $trimmed');
    }
  }

  void setRemoteRootFolderName(String name) {
    final trimmed = name.trim().isEmpty ? 'CucuDrive' : name.trim();
    if (trimmed == _remoteRootFolderName) return;
    _remoteRootFolderName = trimmed;
    _resetGoogleBackend();
    // Limpiar el índice previo para evitar que archivos locales que no existen en la nueva
    // carpeta remota se interpreten como "borrados en la nube" y se eliminen del disco local.
    _entries.clear();
    _invalidateEntriesCache();
    _md5Cache.clear();
    _shieldBlockedRemoteFolderPaths.clear();
    _shieldBlockedRemoteFilePaths.clear();
    _recentlyDeletedPaths.clear();
    _pendingLocalEvents.clear();
    _lastPageToken = '1';
    _saveSettings();
    _saveIndex(immediate: true);
    _updateFolderBadges();
    notifyListeners();
    if (connectionMode != ConnectionMode.unconfigured && !_syncInProgress && !_isPaused) {
      unawaited(synchronizeNow(reason: 'Cambio de carpeta remota a $trimmed'));
    }
  }

  /// Establece la lista de carpetas omitidas y limpia inmediatamente cualquier elemento previo de ellas,
  /// eliminando los archivos locales que ya se hubieran sincronizado para liberar espacio en este equipo
  /// sin alterar en absoluto la nube de Google Drive.
  Future<void> setOmittedFolders(List<String> folders) async {
    final normalized = folders
        .map((f) => f.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), ''))
        .where((f) => f.isNotEmpty)
        .toSet()
        .toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    _omittedFolders = normalized;
    _saveSettings();

    // 1. Limpiar entradas del índice para estas carpetas y sus subelementos
    _entries.removeWhere((k, _) => isPathOmitted(k));
    _invalidateEntriesCache();
    _saveIndex(immediate: true);

    // 2. Limpiar protecciones del escudo de borrado si correspondían a estas carpetas
    _shieldBlockedRemoteFolderPaths.removeWhere((p) => isPathOmitted(p));
    _shieldBlockedRemoteFilePaths.removeWhere((p) => isPathOmitted(p));

    // 3. Eliminar físicamente del disco local el contenido de las carpetas omitidas para
    // liberar espacio en este equipo, suprimiendo inotify para no enviar eliminaciones a Google Drive.
    for (final folder in normalized) {
      if (folder.toLowerCase() == androidAutoUploadFolder.toLowerCase()) continue; // Subidas automáticas nunca se borra
      try {
        final localDir = Directory(p.joinAll([_localSyncPath, ...folder.split('/')]));
        if (localDir.existsSync()) {
          _suppressInotifyBriefly();
          localDir.deleteSync(recursive: true);
          _recordActivity(
            SyncActivityEvent(
              timestamp: DateTime.now(),
              kind: ActivityKind.deletedLocal,
              relativePath: folder,
              detail: 'Carpeta omitida: eliminada del disco local para liberar espacio (conservada intacta en Google Drive)',
            ),
          );
        }
      } catch (e) {
        _log('Error al limpiar localmente carpeta omitida $folder: $e');
      }
    }

    // 4. Limpiar transferencias activas si correspondían a una carpeta que se acaba de omitir
    if (_currentTransferFile != null && isPathOmitted(_currentTransferFile!)) {
      _currentTransferFile = null;
    }

    _restartLocalWatcher();
    _updateFolderBadges();
    unawaited(_syncGnomeTrackerIgnoreFile());
    notifyListeners();
  }

  /// Añade una carpeta a la lista de omitidas de este equipo.
  Future<void> addOmittedFolder(String folder) async {
    final clean = folder.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
    if (clean.isEmpty) return;
    if (!_omittedFolders.any((f) => f.toLowerCase() == clean.toLowerCase())) {
      final updated = [..._omittedFolders, clean];
      await setOmittedFolders(updated);
    }
  }

  /// Establece la lista de patrones de exclusión de sincronización (archivos, extensiones o rutas).
  /// A diferencia de `setOmittedFolders`, **nunca elimina archivos del disco local ni de Google Drive**:
  /// simplemente deja de sincronizarlos y los retira del índice local.
  Future<void> setSyncExcludePatterns(List<String> patterns) async {
    final normalized = patterns
        .map((f) => f.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), ''))
        .where((f) => f.isNotEmpty)
        .toSet()
        .toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    _syncExcludePatterns = normalized;
    _saveSettings();

    _entries.removeWhere((k, _) => isPathOmitted(k));
    _invalidateEntriesCache();
    _saveIndex(immediate: true);

    _shieldBlockedRemoteFolderPaths.removeWhere((p) => isPathOmitted(p));
    _shieldBlockedRemoteFilePaths.removeWhere((p) => isPathOmitted(p));

    if (_currentTransferFile != null && isPathOmitted(_currentTransferFile!)) {
      _currentTransferFile = null;
    }

    _restartLocalWatcher();
    _updateFolderBadges();
    unawaited(_syncGnomeTrackerIgnoreFile());
    notifyListeners();
  }

  /// Añade un patrón o archivo excluido de la sincronización (sin borrarlo del disco ni de Drive).
  Future<void> addSyncExcludePattern(String pattern) async {
    final clean = pattern.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
    if (clean.isEmpty) return;
    if (!_syncExcludePatterns.any((f) => f.toLowerCase() == clean.toLowerCase())) {
      await setSyncExcludePatterns([..._syncExcludePatterns, clean]);
    }
  }

  /// Elimina un patrón de exclusión para volver a sincronizar los archivos que coincidían con él.
  Future<void> removeSyncExcludePattern(String pattern) async {
    final clean = pattern.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '').toLowerCase();
    final updated = _syncExcludePatterns.where((f) => f.toLowerCase() != clean).toList();
    if (updated.length != _syncExcludePatterns.length) {
      _syncExcludePatterns = updated;
      _saveSettings();
      _restartLocalWatcher();
      _updateFolderBadges();
      notifyListeners();
      if (!_syncInProgress && connectionMode != ConnectionMode.unconfigured && !_isPaused) {
        if (_useSimulatedCloud) {
          await synchronizeNow(reason: 'Exclusión eliminada');
        } else {
          unawaited(synchronizeNow(reason: 'Exclusión eliminada'));
        }
      } else if (_syncInProgress) {
        _pendingFullSyncAfterCurrent = true;
      }
    }
  }

  /// Elimina una carpeta de la lista de omitidas para volver a sincronizarla en este equipo.
  Future<void> removeOmittedFolder(String folder) async {
    final clean = folder.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '').toLowerCase();
    final updated = _omittedFolders.where((f) => f.toLowerCase() != clean).toList();
    if (updated.length != _omittedFolders.length) {
      _omittedFolders = updated;
      _saveSettings();
      _restartLocalWatcher();
      _updateFolderBadges();
      notifyListeners();
      if (!_syncInProgress) {
        if (_useSimulatedCloud) {
          await synchronizeNow(reason: 'Carpeta reactivada');
        } else {
          unawaited(synchronizeNow(reason: 'Carpeta reactivada'));
        }
      } else {
        _pendingFullSyncAfterCurrent = true;
      }
    }
  }

  /// Descubre las carpetas principales existentes (locales, en Google Drive o en el índice)
  /// para facilitar al usuario la selección con 1 clic en la pantalla de Ajustes.
  Future<List<String>> getAvailableRootFolders() async {
    final folders = <String>{};
    // 1. Carpetas locales en ~/CucuDrive
    try {
      final dir = Directory(_localSyncPath);
      if (dir.existsSync()) {
        for (final entity in dir.listSync(followLinks: false)) {
          if (entity is Directory) {
            final base = p.basename(entity.path);
            if (!base.startsWith('.') && !base.endsWith('.cucutmp')) {
              folders.add(base);
            }
          }
        }
      }
    } catch (_) {}

    // 2. Carpetas remotas en Google Drive
    final backend = _activeBackend;
    if (backend != null) {
      try {
        final items = await backend.listFolderChildren('', remoteRootFolderName: _remoteRootFolderName);
        for (final item in items) {
          if (item.isFolder && item.name.isNotEmpty && !item.name.startsWith('.')) {
            folders.add(item.name);
          }
        }
      } catch (_) {}
    }

    // 3. Carpetas conocidas en el índice local
    for (final entry in _entries.values) {
      if (entry.isFolder && !entry.relativePath.contains('/')) {
        folders.add(entry.name);
      }
    }

    folders.removeWhere(
      (f) => GoogleDriveApiClient.isAutoProtectedBackupPath(f, _remoteRootFolderName),
    );
    final sorted = folders.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return sorted;
  }

  void setUploadOnlyMode(bool enabled) {
    _uploadOnlyMode = enabled;
    _saveSettings();
    if (Platform.isAndroid) {
      unawaited(_syncAndroidBackgroundServiceState());
    }
    notifyListeners();
  }

  static DateTime _utcWholeSecond(DateTime dt) {
    final u = dt.toUtc();
    return DateTime.utc(u.year, u.month, u.day, u.hour, u.minute, u.second);
  }

  bool _matchesBaselineFilter(String rawRel, {required bool photos, required bool videos}) {
    if (isVideoFilePath(rawRel)) return videos;
    if (isPhotoFilePath(rawRel)) return photos;
    return false;
  }

  void _clearAndroidBaselineEntries({required bool photos, required bool videos}) {
    if (!photos && !videos) return;
    final before = _uploadedCameraHistory.length;
    _uploadedCameraHistory.removeWhere((rawRel, info) {
      if (info['baseline'] != true) return false;
      return _matchesBaselineFilter(rawRel, photos: photos, videos: videos);
    });
    if (_uploadedCameraHistory.length != before) {
      _saveIndex(immediate: true);
    }
  }

  static String _normalizeAndroidPath(String rawPath) {
    var path = rawPath.trim();
    if (path.startsWith('/sdcard/')) {
      path = '/storage/emulated/0/${path.substring('/sdcard/'.length)}';
    }
    return path;
  }

  static String _androidRelativeCameraPath(String entityPath, String basePath) {
    final normEntity = _normalizeAndroidPath(entityPath);
    final normBase = _normalizeAndroidPath(basePath).replaceAll(RegExp(r'/+$'), '');
    final prefix = '$normBase/';
    if (normEntity.length > prefix.length &&
        normEntity.substring(0, prefix.length).toLowerCase() == prefix.toLowerCase()) {
      return normEntity.substring(prefix.length).replaceAll(r'\', '/');
    }
    return p.posix.joinAll(p.split(p.relative(normEntity, from: normBase)));
  }

  static DateTime? _extractFilenameCalendarDateUtc(String rawRelPath) {
    final name = p.posix.basename(rawRelPath);
    final m = RegExp(r'(?:^|[^0-9])(20[0-3][0-9])[-_]?([01][0-9])[-_]?([0-3][0-9])(?:[^0-9]|$)').firstMatch(name);
    if (m == null) return null;
    final y = int.tryParse(m.group(1)!);
    final mo = int.tryParse(m.group(2)!);
    final d = int.tryParse(m.group(3)!);
    if (y == null || mo == null || d == null || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    try {
      // Final del día UTC (+1 día) para dar margen total a cualquier huso horario sin falsos positivos
      return DateTime.utc(y, mo, d, 23, 59, 59);
    } catch (_) {
      return null;
    }
  }

  Future<({Map<String, File> files, Map<String, DateTime> dateTakenByRel})>
      _collectAndroidCameraCandidateFiles(Directory localDir) async {
    final candidateFiles = <String, File>{};
    final dateTakenByRel = <String, DateTime>{};
    final normalizedBase = _normalizeAndroidPath(localDir.path);

    // Recorrido iterativo carpeta por carpeta: un subdirectorio restringido nunca aborta el resto.
    try {
      if (await localDir.exists()) {
        final dirsToVisit = <Directory>[localDir];
        while (dirsToVisit.isNotEmpty) {
          final currentDir = dirsToVisit.removeLast();
          try {
            await for (final entity in currentDir.list(followLinks: false)) {
              final name = p.basename(entity.path);
              if (name.startsWith('.') || name.endsWith('.cucutmp')) continue;
              if (entity is Directory) {
                dirsToVisit.add(entity);
              } else if (entity is File) {
                final key = Platform.isAndroid
                    ? _normalizeAndroidPath(entity.path).toLowerCase()
                    : entity.path;
                candidateFiles[key] = entity;
              }
            }
          } catch (_) {}
        }
      }
    } catch (_) {}

    if (Platform.isAndroid && !_useSimulatedCloud) {
      var loadedMeta = false;
      try {
        final metaList = await const MethodChannel('cucu/android')
            .invokeListMethod<dynamic>('getRecentMediaMetadata', {'folderPath': localDir.path});
        if (metaList != null) {
          loadedMeta = true;
          for (final item in metaList) {
            if (item is! Map) continue;
            final mediaPath = item['path'] as String?;
            if (mediaPath == null || mediaPath.isEmpty) continue;
            final f = File(mediaPath);
            final key = _normalizeAndroidPath(mediaPath).toLowerCase();
            candidateFiles.putIfAbsent(key, () => f);
            final takenMs = (item['dateTakenMs'] as num?)?.toInt() ?? 0;
            final addedMs = (item['dateAddedMs'] as num?)?.toInt() ?? 0;
            final bestMs = takenMs > 0 ? takenMs : addedMs;
            if (bestMs > 0) {
              final rawRel = _androidRelativeCameraPath(mediaPath, normalizedBase);
              if (rawRel.isNotEmpty && !rawRel.startsWith('.')) {
                dateTakenByRel[rawRel.toLowerCase()] =
                    DateTime.fromMillisecondsSinceEpoch(bestMs, isUtc: true);
              }
            }
          }
        }
      } catch (_) {}
      if (!loadedMeta) {
        try {
          final recent = await const MethodChannel('cucu/android')
              .invokeListMethod<String>('getRecentMediaFiles', {'folderPath': localDir.path});
          if (recent != null) {
            for (final mediaPath in recent) {
              final f = File(mediaPath);
              final key = _normalizeAndroidPath(mediaPath).toLowerCase();
              candidateFiles.putIfAbsent(key, () => f);
            }
          }
        } catch (_) {}
      }
    }
    return (files: candidateFiles, dateTakenByRel: dateTakenByRel);
  }

  /// Toma una instantánea de todos los archivos que YA existen en la carpeta vigilada
  /// y los registra como `baseline: true` en `_uploadedCameraHistory` para que en modo
  /// «Solo nuevos desde ahora» nunca se suba ningún archivo previo (aunque su mtime tenga
  /// desfase de zona horaria o haya sido tocado por la galería del fabricante).
  Future<void> _captureAndroidOnlyNewBaseline({
    required bool photos,
    required bool videos,
    Map<String, File>? preloadedCandidates,
  }) async {
    if (!photos && !videos) return;
    if (!_uploadOnlyMode) return;
    if (Platform.isAndroid && !_androidCanScanAnyMedia) {
      if (photos) _androidPhotoBaselinePending = true;
      if (videos) _androidVideoBaselinePending = true;
      _saveSettings();
      return;
    }

    final localDir = Directory(_localSyncPath);
    final candidates =
        preloadedCandidates ?? (await _collectAndroidCameraCandidateFiles(localDir)).files;
    final normalizedBase = _normalizeAndroidPath(localDir.path);

    final nowIso = DateTime.now().toUtc().toIso8601String();
    var updated = false;
    for (final entity in candidates.values) {
      final rawRel = _androidRelativeCameraPath(entity.path, normalizedBase);
      if (rawRel.isEmpty || rawRel.startsWith('.')) continue;
      if (rawRel.split('/').any((seg) => seg.startsWith('.') || seg.endsWith('.cucutmp'))) {
        continue;
      }
      if (!_matchesBaselineFilter(rawRel, photos: photos, videos: videos)) continue;

      final existingHist = _uploadedCameraHistory[rawRel];
      // Si ya fue subido realmente antes, conservamos su registro real sin sobreescribirlo con baseline.
      if (existingHist != null && existingHist['baseline'] != true) continue;

      int size = 0;
      int mtimeMs = 0;
      try {
        final stat = await entity.stat();
        if (stat.type != FileSystemEntityType.notFound) {
          size = stat.size;
          mtimeMs = stat.modified.millisecondsSinceEpoch;
        }
      } catch (_) {}
      _uploadedCameraHistory[rawRel] = {
        'size': size,
        'mtime': mtimeMs,
        'baseline': true,
        'recordedAt': nowIso,
      };
      updated = true;
    }

    if (photos) _androidPhotoBaselinePending = false;
    if (videos) _androidVideoBaselinePending = false;
    _androidBaselineHadAllFiles = _androidAllFilesGranted;
    _saveSettings();
    if (updated) {
      _saveIndex(immediate: true);
    }
  }

  /// Configura por separado qué fotos sube automáticamente la app en Android:
  /// - [AndroidMediaUploadPolicy.all]: todas (existentes y nuevas)
  /// - [AndroidMediaUploadPolicy.onlyNew]: solo nuevas a partir de [sinceOverride] (o ahora)
  /// - [AndroidMediaUploadPolicy.disabled]: no subir fotos
  void setAndroidPhotoUploadPolicy(
    AndroidMediaUploadPolicy policy, {
    DateTime? sinceOverride,
  }) {
    final prev = _androidPhotoUploadPolicy;
    _androidPhotoUploadPolicy = policy;
    if (policy == AndroidMediaUploadPolicy.onlyNew) {
      if (sinceOverride != null) {
        _androidPhotoUploadSince = _utcWholeSecond(sinceOverride);
        _androidPhotoBaselinePending = true;
      } else if (prev != AndroidMediaUploadPolicy.onlyNew || _androidPhotoUploadSince == null) {
        _androidPhotoUploadSince = _utcWholeSecond(DateTime.now());
        _androidPhotoBaselinePending = true;
      }
    } else {
      _androidPhotoUploadSince = null;
      _androidPhotoBaselinePending = false;
      if (policy == AndroidMediaUploadPolicy.all) {
        _clearAndroidBaselineEntries(photos: true, videos: false);
      }
    }
    _saveSettings();
    notifyListeners();
    if (policy == AndroidMediaUploadPolicy.onlyNew && _androidPhotoBaselinePending) {
      unawaited(_captureAndroidOnlyNewBaseline(photos: true, videos: false));
    }
    if (Platform.isAndroid &&
        _uploadOnlyMode &&
        policy == AndroidMediaUploadPolicy.all &&
        prev != AndroidMediaUploadPolicy.all &&
        _syncEnabled &&
        connectionMode != ConnectionMode.unconfigured) {
      unawaited(performFastCheck(reason: 'Cambio en política de subida de fotos'));
    }
  }

  /// Configura por separado qué vídeos sube automáticamente la app en Android:
  /// - [AndroidMediaUploadPolicy.all]: todos (existentes y nuevos)
  /// - [AndroidMediaUploadPolicy.onlyNew]: solo nuevos a partir de [sinceOverride] (o ahora)
  /// - [AndroidMediaUploadPolicy.disabled]: no subir vídeos
  void setAndroidVideoUploadPolicy(
    AndroidMediaUploadPolicy policy, {
    DateTime? sinceOverride,
  }) {
    final prev = _androidVideoUploadPolicy;
    _androidVideoUploadPolicy = policy;
    if (policy == AndroidMediaUploadPolicy.onlyNew) {
      if (sinceOverride != null) {
        _androidVideoUploadSince = _utcWholeSecond(sinceOverride);
        _androidVideoBaselinePending = true;
      } else if (prev != AndroidMediaUploadPolicy.onlyNew || _androidVideoUploadSince == null) {
        _androidVideoUploadSince = _utcWholeSecond(DateTime.now());
        _androidVideoBaselinePending = true;
      }
    } else {
      _androidVideoUploadSince = null;
      _androidVideoBaselinePending = false;
      if (policy == AndroidMediaUploadPolicy.all) {
        _clearAndroidBaselineEntries(photos: false, videos: true);
      }
    }
    _saveSettings();
    notifyListeners();
    if (policy == AndroidMediaUploadPolicy.onlyNew && _androidVideoBaselinePending) {
      unawaited(_captureAndroidOnlyNewBaseline(photos: false, videos: true));
    }
    if (Platform.isAndroid &&
        _uploadOnlyMode &&
        policy == AndroidMediaUploadPolicy.all &&
        prev != AndroidMediaUploadPolicy.all &&
        _syncEnabled &&
        connectionMode != ConnectionMode.unconfigured) {
      unawaited(performFastCheck(reason: 'Cambio en política de subida de vídeos'));
    }
  }

  /// Determina si un archivo de la carpeta de cámara en Android debe omitirse
  /// según las políticas independientes de fotos y vídeos (p. ej. "solo nuevos a partir de ahora"
  /// o "no subir"), la fecha real de captura (`mediaDateTaken`), la fecha del nombre de archivo
  /// o porque ya existía en el móvil al activar «Solo nuevos» (`baseline`).
  bool shouldSkipAndroidCameraFile(
    String rawRelPath,
    DateTime modifiedAt, {
    DateTime? mediaDateTaken,
  }) {
    final hist = _uploadedCameraHistory[rawRelPath];
    if (hist != null && hist['baseline'] == true) {
      final isVid = isVideoFilePath(rawRelPath);
      final isImg = isPhotoFilePath(rawRelPath);
      if ((isVid && _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew) ||
          (isImg && _androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew)) {
        return true;
      }
    }
    final modUtc = modifiedAt.toUtc();
    var effectiveUtc = modUtc;
    if (mediaDateTaken != null) {
      final takenUtc = mediaDateTaken.toUtc();
      if (takenUtc.isBefore(effectiveUtc)) {
        effectiveUtc = takenUtc;
      }
    }
    final filenameEndOfDayUtc = _extractFilenameCalendarDateUtc(rawRelPath);

    bool isBeforeCutoff(DateTime? cutoff) {
      if (cutoff == null) return false;
      if (effectiveUtc.isBefore(cutoff)) return true;
      // Si el nombre incluye fecha de calendario (ej. IMG_20250814_...) claramente anterior
      // al día del corte (≥ 2 días antes), es una foto antigua aunque su mtime se haya tocado hoy.
      if (filenameEndOfDayUtc != null &&
          filenameEndOfDayUtc.isBefore(cutoff.subtract(const Duration(days: 1)))) {
        return true;
      }
      return false;
    }

    if (isVideoFilePath(rawRelPath)) {
      switch (_androidVideoUploadPolicy) {
        case AndroidMediaUploadPolicy.all:
          return false;
        case AndroidMediaUploadPolicy.disabled:
          return true;
        case AndroidMediaUploadPolicy.onlyNew:
          return isBeforeCutoff(_androidVideoUploadSince);
      }
    }
    if (isPhotoFilePath(rawRelPath)) {
      switch (_androidPhotoUploadPolicy) {
        case AndroidMediaUploadPolicy.all:
          return false;
        case AndroidMediaUploadPolicy.disabled:
          return true;
        case AndroidMediaUploadPolicy.onlyNew:
          return isBeforeCutoff(_androidPhotoUploadSince);
      }
    }
    return false;
  }

  void setWifiOnlyOnAndroid(bool enabled) {
    _wifiOnlyOnAndroid = enabled;
    _saveSettings();
    notifyListeners();
  }

  void setAndroidForegroundNotification(bool enabled) {
    _androidForegroundNotification = enabled;
    _saveSettings();
    if (Platform.isAndroid) {
      unawaited(_syncAndroidBackgroundServiceState());
    }
    notifyListeners();
  }

  Future<void> _syncAndroidBackgroundServiceState() async {
    if (!Platform.isAndroid || _useSimulatedCloud) return;
    final autoUploadActive =
        _syncEnabled && _uploadOnlyMode && connectionMode != ConnectionMode.unconfigured;
    try {
      await const MethodChannel('cucu/android')
          .invokeMethod('setWatchedFolder', _localSyncPath);
    } catch (_) {}
    try {
      await const MethodChannel('cucu/android')
          .invokeMethod('setBackgroundEnabled', _androidForegroundNotification);
    } catch (_) {}
    try {
      await const MethodChannel('cucu/android')
          .invokeMethod('setAutoUploadEnabled', autoUploadActive);
    } catch (_) {}
    if (autoUploadActive) {
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        unawaited(refreshAndroidPermissions());
      });
    }
  }

  Future<void> requestAndroidNotificationPermission() async {
    if (!Platform.isAndroid) return;
    try {
      await const MethodChannel('cucu/android').invokeMethod('requestNotificationPermission');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await refreshAndroidPermissions();
    } catch (_) {}
  }

  void setAndroidAutoStartAcked(bool acked) {
    if (_androidAutoStartAcked == acked) return;
    _androidAutoStartAcked = acked;
    _saveSettings();
    notifyListeners();
  }

  Future<void> requestAndroidBatteryExempt() async {
    if (!Platform.isAndroid) return;
    try {
      await const MethodChannel('cucu/android').invokeMethod('requestBatteryExempt');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await refreshAndroidPermissions();
    } catch (_) {}
  }

  Future<void> openAndroidBatterySettings() async {
    if (!Platform.isAndroid) return;
    try {
      await const MethodChannel('cucu/android').invokeMethod('openBatterySettings');
    } catch (_) {}
  }

  Future<void> openAndroidAutoStartSettings() async {
    if (!Platform.isAndroid) return;
    setAndroidAutoStartAcked(true);
    try {
      await const MethodChannel('cucu/android').invokeMethod('openAutoStartSettings');
    } catch (_) {}
  }

  Future<void> _setAndroidTransferNotification({required bool active, String? text}) async {
    if (!Platform.isAndroid || _useSimulatedCloud) return;
    try {
      await const MethodChannel('cucu/android').invokeMethod('setTransferNotification', {
        'active': active,
        'text': text,
      });
    } catch (_) {}
  }

  Future<void> _notifyAndroidSyncFinished({
    bool pendingWifi = false,
    bool pendingRetry = false,
  }) async {
    if (!Platform.isAndroid || _useSimulatedCloud) return;
    try {
      await const MethodChannel('cucu/android').invokeMethod('notifySyncFinished', {
        'pendingWifi': pendingWifi,
        'pendingRetry': pendingRetry,
        'wifiOnly': _wifiOnlyOnAndroid,
      });
    } catch (_) {}
  }

  void setCloseToBackgroundOnLinux(bool enabled) {
    _closeToBackgroundOnLinux = enabled;
    setCloseToBackground(enabled);
    _saveSettings();
    notifyListeners();
  }

  void setFolderBadgeMode(FolderBadgeMode mode) {
    if (_folderBadgeMode == mode) return;
    _folderBadgeMode = mode;
    _saveSettings();
    _updateFolderBadges();
    notifyListeners();
  }

  void setUseCustomFolderIcon(bool enabled) {
    if (_useCustomFolderIcon == enabled) return;
    _useCustomFolderIcon = enabled;
    _saveSettings();
    _updateFolderBadges();
    notifyListeners();
  }

  Future<bool> _isAndroidOnWifi() async {
    if (!Platform.isAndroid) return true;
    try {
      return await const MethodChannel('cucu/android')
              .invokeMethod<bool>('isWifiConnected') ??
          true;
    } catch (_) {
      return true;
    }
  }

  Future<void> refreshAndroidPermissions() async {
    if (!Platform.isAndroid) return;
    try {
      final detail = await const MethodChannel('cucu/android')
          .invokeMapMethod<String, dynamic>('getStoragePermissionDetail');
      if (detail != null) {
        _androidStorageGranted = detail['granted'] as bool? ?? false;
        _androidAllFilesGranted = detail['allFiles'] as bool? ?? false;
        _androidPhotoPermissionGranted = detail['images'] as bool? ?? _androidStorageGranted;
        _androidVideoPermissionGranted = detail['videos'] as bool? ?? _androidStorageGranted;
        _androidPartialStorageOnly = detail['partial'] as bool? ?? false;
        _androidBatteryExempt = detail['batteryExempt'] as bool? ?? _androidBatteryExempt;
        _androidServiceRunning = detail['serviceRunning'] as bool? ?? _androidServiceRunning;
        _androidNotificationsGranted =
            detail['notifications'] as bool? ?? _androidNotificationsGranted;
        final mfg = detail['manufacturer'] as String?;
        if (mfg != null && mfg.trim().isNotEmpty) {
          _androidManufacturer = mfg.trim();
        }
        notifyListeners();
        return;
      }
    } catch (_) {}
    try {
      final granted = await const MethodChannel('cucu/android')
              .invokeMethod<bool>('hasStoragePermission') ??
          false;
      final battery = await const MethodChannel('cucu/android')
              .invokeMethod<bool>('batteryExempt') ??
          false;
      _androidStorageGranted = granted;
      _androidAllFilesGranted = granted;
      _androidPhotoPermissionGranted = granted;
      _androidVideoPermissionGranted = granted;
      _androidPartialStorageOnly = false;
      _androidBatteryExempt = battery;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> requestAndroidStoragePermission() async {
    if (!Platform.isAndroid) return;
    try {
      await const MethodChannel('cucu/android').invokeMethod('requestStoragePermission');
      await Future<void>.delayed(const Duration(seconds: 1));
      await refreshAndroidPermissions();
    } catch (_) {}
  }

  void setWatchLocalInotify(bool enabled) {
    _watchLocalInotify = enabled;
    _saveSettings();
    _restartLocalWatcher();
    _updateFolderBadges();
    unawaited(_syncGnomeTrackerIgnoreFile());
    notifyListeners();
  }

  void setPollIntervalSeconds(int seconds) {
    _pollIntervalSeconds = seconds.clamp(10, 3600);
    _saveSettings();
    _restartCloudPoller();
    notifyListeners();
  }

  void setConflictPolicy(ConflictPolicy policy) {
    _conflictPolicy = policy;
    _saveSettings();
    notifyListeners();
  }

  void _applyQuotaFromAbout(
    ({String email, String displayName, int usedBytes, int totalBytes, int trashBytes}) about,
  ) {
    _accountEmail = about.email;
    _accountName = about.displayName;
    _storageTotalBytes = about.totalBytes;

    // Google Drive procesa DELETE /files/trash de forma asíncrona en sus servidores:
    // durante unos segundos/minutos `about.trashBytes` puede seguir devolviendo el valor antiguo.
    if (isDriveTrashReclaiming) {
      if (about.trashBytes == 0 ||
          (_trashEmptiedPreviousBytes > 0 && about.trashBytes < _trashEmptiedPreviousBytes)) {
        _storageUsedBytes = about.usedBytes;
        _storageTrashBytes = about.trashBytes;
        if (about.trashBytes == 0) {
          _trashEmptiedAt = null;
          _trashEmptiedPreviousBytes = 0;
        }
      }
      return;
    }

    _trashEmptiedAt = null;
    _trashEmptiedPreviousBytes = 0;
    _storageUsedBytes = about.usedBytes;
    _storageTrashBytes = about.trashBytes;

    // Aviso nativo cuando la cuota de Google Drive supera el 90 % (máx. 1 vez cada 24 h)
    if (_notifyDesktopEnabled &&
        _notifyQuotaHigh &&
        _storageTotalBytes > 0 &&
        (_storageUsedBytes / _storageTotalBytes) >= 0.90) {
      final now = DateTime.now();
      if (_lastQuotaHighNotifiedAt == null ||
          now.difference(_lastQuotaHighNotifiedAt!) >= const Duration(hours: 24)) {
        _lastQuotaHighNotifiedAt = now;
        final pct = ((_storageUsedBytes / _storageTotalBytes) * 100).round();
        unawaited(
          _emitDesktopNotification(
            title: 'CucuDrive · Cuota de Google Drive al $pct %',
            body:
                'Tu almacenamiento de Google Drive supera el 90 %. Revisa el analizador de espacio o la papelera.',
            urgency: 'critical',
          ),
        );
      }
    }
  }

  /// Consulta la cuota actual de Google Drive (incluyendo el espacio ocupado en la Papelera).
  Future<void> refreshDriveQuota() async {
    final backend = _activeBackend;
    if (backend == null) return;
    try {
      final about = await backend.getAccountAbout();
      _applyQuotaFromAbout(about);
      _saveSettings();
      notifyListeners();
    } catch (_) {}
  }

  /// Vacía permanentemente la Papelera de Google Drive y actualiza la cuota.
  /// Devuelve los bytes aproximados liberados.
  Future<int> emptyDriveTrash() async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('Google Drive no está conectado.');
    }
    if (_isEmptyingDriveTrash) {
      return 0;
    }
    final beforeTrash = _storageTrashBytes;
    _isEmptyingDriveTrash = true;
    notifyListeners();
    try {
      await backend.emptyDriveTrash();
      _log('Papelera de Google Drive vaciada permanentemente ($beforeTrash B previos).');

      // Aplicar estado optimista inmediato (Google Drive recalcula la cuota de forma asíncrona).
      _trashEmptiedAt = DateTime.now();
      _trashEmptiedPreviousBytes = beforeTrash;
      _storageTrashBytes = 0;
      if (beforeTrash > 0 && _storageUsedBytes >= beforeTrash) {
        _storageUsedBytes -= beforeTrash;
      }

      try {
        final about = await backend.getAccountAbout();
        _applyQuotaFromAbout(about);
      } catch (_) {}

      _saveSettings();

      // Si Google todavía está recalculando en sus servidores, refrescar progresivamente en 2º plano.
      if (isDriveTrashReclaiming) {
        for (final delaySec in const [5, 15, 45, 90]) {
          unawaited(
            Future<void>.delayed(Duration(seconds: delaySec), () async {
              if (!isDriveTrashReclaiming) return;
              await refreshDriveQuota();
            }),
          );
        }
      }

      return beforeTrash;
    } finally {
      _isEmptyingDriveTrash = false;
      notifyListeners();
    }
  }

  /// Configura los días de retención antes del autoborrado de `papelera_local/`.
  /// Un valor de `0` desactiva el autoborrado (solo vaciado manual).
  /// Si se activa un límite en días, purga inmediatamente los archivos caducados.
  Future<({int deletedFiles, int freedBytes})> setLocalTrashRetentionDays(int days) async {
    final clean = days <= 0 ? 0 : days.clamp(1, 3650);
    final changed = _localTrashRetentionDays != clean;
    if (changed) {
      _localTrashRetentionDays = clean;
      _saveSettings();
      notifyListeners();
    }
    if (_localTrashRetentionDays > 0) {
      return purgeExpiredLocalTrash(force: true);
    }
    if (changed) {
      await refreshLocalTrashStats();
    }
    return (deletedFiles: 0, freedBytes: 0);
  }

  Future<void> _runLocalTrashMaintenanceOnStart() async {
    if (_localTrashRetentionDays > 0) {
      await purgeExpiredLocalTrash(force: true);
    } else {
      await refreshLocalTrashStats();
    }
  }

  /// Mueve de forma segura un archivo local a `papelera_local/`, actualizando su fecha de modificación
  /// al momento actual para que el contador de autoborrado cuente desde su entrada en la papelera.
  Future<void> _moveFileToLocalTrash(
    File localFile,
    String relativePath, {
    bool refreshStats = true,
  }) async {
    final trashTarget = File(p.joinAll([_localTrashDir.path, ...relativePath.split('/')]));
    await trashTarget.parent.create(recursive: true);
    var moved = false;
    try {
      if (await trashTarget.exists()) await trashTarget.delete();
      await localFile.rename(trashTarget.path);
      moved = true;
    } catch (_) {
      try {
        await localFile.copy(trashTarget.path);
        await localFile.delete();
        moved = true;
      } catch (_) {}
    }
    if (moved) {
      try {
        await trashTarget.setLastModified(DateTime.now());
      } catch (_) {}
      if (refreshStats) {
        await refreshLocalTrashStats(notify: false);
      }
    }
  }

  /// Recalcula el tamaño ocupado y número de archivos en `papelera_local/`.
  Future<int> refreshLocalTrashStats({bool notify = true}) async {
    if (_isScanningLocalTrash) return _localTrashBytes;
    _isScanningLocalTrash = true;
    try {
      var totalBytes = 0;
      var totalFiles = 0;
      if (await _localTrashDir.exists()) {
        await for (final entity in _localTrashDir.list(recursive: true, followLinks: false)) {
          if (entity is File) {
            try {
              final stat = await entity.stat();
              if (stat.type == FileSystemEntityType.file) {
                totalBytes += stat.size;
                totalFiles++;
              }
            } catch (_) {}
          }
        }
      }
      final changed = totalBytes != _localTrashBytes || totalFiles != _localTrashFileCount;
      _localTrashBytes = totalBytes;
      _localTrashFileCount = totalFiles;
      if (notify && changed) {
        notifyListeners();
      }
      return _localTrashBytes;
    } catch (_) {
      return _localTrashBytes;
    } finally {
      _isScanningLocalTrash = false;
    }
  }

  /// Elimina automáticamente los archivos de `papelera_local/` cuya antigüedad supere
  /// `_localTrashRetentionDays` días y limpia subcarpetas vacías.
  Future<({int deletedFiles, int freedBytes})> purgeExpiredLocalTrash({
    bool force = false,
    DateTime? now,
  }) async {
    if (_localTrashRetentionDays <= 0) {
      if (force) await refreshLocalTrashStats();
      return (deletedFiles: 0, freedBytes: 0);
    }
    if (_isEmptyingLocalTrash || _isPurgingLocalTrash) {
      return (deletedFiles: 0, freedBytes: 0);
    }
    final currentNow = now ?? DateTime.now();
    if (!force &&
        _lastLocalTrashCleanupAt != null &&
        currentNow.difference(_lastLocalTrashCleanupAt!) < const Duration(hours: 6)) {
      return (deletedFiles: 0, freedBytes: 0);
    }
    _isPurgingLocalTrash = true;
    try {
      _lastLocalTrashCleanupAt = currentNow;
      if (!await _localTrashDir.exists()) {
        final changed = _localTrashBytes != 0 || _localTrashFileCount != 0;
        _localTrashBytes = 0;
        _localTrashFileCount = 0;
        if (changed) notifyListeners();
        return (deletedFiles: 0, freedBytes: 0);
      }

      final cutoff = currentNow.subtract(Duration(days: _localTrashRetentionDays));
      var deletedFiles = 0;
      var freedBytes = 0;
      var remainingFiles = 0;
      var remainingBytes = 0;
      final subDirs = <Directory>[];

      await for (final entity in _localTrashDir.list(recursive: true, followLinks: false)) {
        if (entity is Directory) {
          subDirs.add(entity);
        } else if (entity is File) {
          try {
            final stat = await entity.stat();
            if (stat.type != FileSystemEntityType.file) continue;
            if (stat.modified.isBefore(cutoff)) {
              try {
                await entity.delete();
                deletedFiles++;
                freedBytes += stat.size;
              } catch (_) {
                remainingFiles++;
                remainingBytes += stat.size;
              }
            } else {
              remainingFiles++;
              remainingBytes += stat.size;
            }
          } catch (_) {}
        }
      }

      // Eliminar subcarpetas vacías de hojas hacia raíz
      subDirs.sort((a, b) => b.path.length.compareTo(a.path.length));
      for (final dir in subDirs) {
        try {
          if (await dir.exists() && await dir.list(followLinks: false).isEmpty) {
            await dir.delete();
          }
        } catch (_) {}
      }

      final changed = remainingBytes != _localTrashBytes || remainingFiles != _localTrashFileCount;
      _localTrashBytes = remainingBytes;
      _localTrashFileCount = remainingFiles;
      if (deletedFiles > 0) {
        _log(
          '[PAPELERA LOCAL] Autoborrado (> $_localTrashRetentionDays días): '
          '$deletedFiles archivos eliminados ($freedBytes B liberados).',
        );
      }
      if (deletedFiles > 0 || changed) {
        notifyListeners();
      }
      return (deletedFiles: deletedFiles, freedBytes: freedBytes);
    } catch (_) {
      return (deletedFiles: 0, freedBytes: 0);
    } finally {
      _isPurgingLocalTrash = false;
    }
  }

  /// Vacía permanentemente todo el contenido de `papelera_local/` y devuelve los bytes liberados.
  Future<int> emptyLocalTrash() async {
    if (_isEmptyingLocalTrash) return 0;
    _isEmptyingLocalTrash = true;
    notifyListeners();
    try {
      var beforeBytes = 0;
      var beforeFiles = 0;
      if (await _localTrashDir.exists()) {
        await for (final entity in _localTrashDir.list(recursive: true, followLinks: false)) {
          if (entity is File) {
            try {
              final stat = await entity.stat();
              if (stat.type == FileSystemEntityType.file) {
                beforeBytes += stat.size;
                beforeFiles++;
              }
            } catch (_) {}
          }
        }
        await for (final child in _localTrashDir.list(followLinks: false)) {
          try {
            await child.delete(recursive: true);
          } catch (_) {}
        }
      }
      await refreshLocalTrashStats(notify: false);
      final freed = beforeBytes > _localTrashBytes ? beforeBytes - _localTrashBytes : 0;
      final deletedCount = beforeFiles > _localTrashFileCount ? beforeFiles - _localTrashFileCount : 0;
      _log(
        '[PAPELERA LOCAL] Vaciada manualmente: $deletedCount archivos eliminados ($freed B liberados).',
      );
      return freed;
    } finally {
      _isEmptyingLocalTrash = false;
      notifyListeners();
    }
  }

  void togglePause() {
    if (!_syncEnabled) {
      unawaited(setSyncEnabled(true));
      return;
    }
    _isPaused = !_isPaused;
    _statusMessage = _isPaused
        ? 'Sincronización en pausa'
        : 'Al día · Vigilando ${_shortHomePath(_localSyncPath)}';
    notifyListeners();
    if (!_isPaused) {
      synchronizeNow(reason: 'Sincronización reanudada');
    }
  }

  /// Activa o desactiva de forma persistente la sincronización local de `~/CucuDrive`.
  /// Útil para instalar CucuDrive en un PC sin descargar archivos hasta que el usuario lo decida,
  /// o para usar únicamente Backups y/o la unidad virtual `CucuDriveCloud`.
  Future<void> setSyncEnabled(bool enabled, {bool triggerSync = true}) async {
    final wasEnabled = _syncEnabled;
    _syncEnabled = enabled;
    if (enabled) {
      _isPaused = false;
      if (_uploadOnlyMode) {
        final photoOnlyNew = _androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew;
        final videoOnlyNew = _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew;
        if (photoOnlyNew && (!wasEnabled || _androidPhotoUploadSince == null || _androidPhotoBaselinePending)) {
          _androidPhotoUploadSince = _utcWholeSecond(DateTime.now());
        }
        if (videoOnlyNew && (!wasEnabled || _androidVideoUploadSince == null || _androidVideoBaselinePending)) {
          _androidVideoUploadSince = _utcWholeSecond(DateTime.now());
        }
        if ((photoOnlyNew || videoOnlyNew) &&
            (!wasEnabled || _androidPhotoBaselinePending || _androidVideoBaselinePending)) {
          await _captureAndroidOnlyNewBaseline(
            photos: photoOnlyNew,
            videos: videoOnlyNew,
          );
        }
      }
      _statusMessage = connectionMode == ConnectionMode.unconfigured
          ? 'Conecta tu cuenta de Google Drive para empezar a sincronizar'
          : (Platform.isAndroid
              ? 'Activando subidas automáticas…'
              : 'Activando sincronización local…');
      _saveSettings();
      if (Platform.isAndroid) {
        unawaited(_syncAndroidBackgroundServiceState());
      }
      if (_enableBackgroundWatchers) {
        _restartLocalWatcher();
        _restartCloudPoller();
      }
      notifyListeners();
      if (triggerSync && connectionMode != ConnectionMode.unconfigured) {
        if (_useSimulatedCloud) {
          await synchronizeNow(reason: 'Sincronización local activada');
        } else {
          unawaited(synchronizeNow(reason: 'Sincronización local activada'));
        }
      }
    } else {
      _localWatcher?.cancel();
      _localWatcher = null;
      _debounceTimer?.cancel();
      _pendingLocalEvents.clear();
      _statusMessage = Platform.isAndroid
          ? 'Subidas automáticas desactivadas'
          : 'Sincronización local desactivada';
      _saveSettings();
      if (Platform.isAndroid) {
        unawaited(_syncAndroidBackgroundServiceState());
      }
      notifyListeners();
    }
  }

  void setVirtualDriveEnabled(bool enabled) {
    _virtualDriveEnabled = enabled;
    _saveSettings();
    notifyListeners();
  }

  void setVirtualDriveCacheLimitMb(int mb) {
    _virtualDriveCacheLimitMb = mb.clamp(64, 51200);
    _saveSettings();
    notifyListeners();
  }

  /// Cambia el idioma activo de la interfaz (`es`, `en`, `auto` o cualquier `<codigo>.conf`).
  void setLanguageCode(String code) {
    final clean = code.trim().toLowerCase();
    _languageCode = clean.isEmpty ? CucuI18n.defaultCode : clean;
    CucuI18n.instance.setLanguage(_languageCode);
    _saveSettings();
    notifyListeners();
  }

  /// Notifica que se modificó/creó/borró algo desde la unidad virtual `CucuDriveCloud`
  /// para que, si la sincronización local está activa, actualice `~/CucuDrive` en segundos.
  void notifyVirtualDriveWrite(String relativePath) {
    if (!_syncEnabled || _isPaused || _isSessionExpired) return;
    if (connectionMode == ConnectionMode.unconfigured) return;
    unawaited(performFastCheck(reason: 'Cambio en unidad virtual ($relativePath)'));
  }

  // --- OAuth 2.0 y Modo de Conexión ---

  void updateOAuthClientConfig(OAuthClientConfig config) {
    _oauthConfig = config;
    _resetGoogleBackend();
    _saveSettings();
    notifyListeners();
  }

  Future<void> importCredentialsJsonFile(File file) async {
    final content = await file.readAsString();
    final json = jsonDecode(content) as Map<String, dynamic>;
    final cfg = OAuthClientConfig.fromJson(json);
    if (!cfg.isValid) {
      throw Exception(
        'El archivo JSON no contiene client_id y client_secret válidos de Google Cloud.',
      );
    }
    updateOAuthClientConfig(cfg);
    _notices.add('Credenciales OAuth importadas correctamente');
  }

  Future<void> connectGoogleDriveInteractive({bool startSyncImmediately = true}) async {
    if (!_oauthConfig.isValid) {
      throw Exception('Primero introduce o importa tu Client ID y Client Secret de Google Cloud.');
    }
    _statusMessage = 'Esperando autorización en el navegador…';
    _lastError = null;
    notifyListeners();

    try {
      final tokens = await GoogleDriveApiClient.authorizeInteractive(_oauthConfig);
      await _applyConnectedTokens(
        tokens,
        reason: 'Cuenta de Google Drive vinculada',
        startSyncImmediately: startSyncImmediately,
      );
    } catch (e) {
      _lastError = '$e';
      _statusMessage = 'Error al conectar con Google Drive';
      notifyListeners();
      rethrow;
    }
  }

  Future<void> _applyConnectedTokens(
    OAuthTokens tokens, {
    required String reason,
    OAuthClientConfig? customClientConfig,
    String? customRemoteFolder,
    bool startSyncImmediately = true,
  }) async {
    await _cleanupDemoFilesIfPresent();
    if (customClientConfig != null && customClientConfig.isValid) {
      _oauthConfig = customClientConfig;
    }
    if (customRemoteFolder != null && customRemoteFolder.trim().isNotEmpty) {
      _remoteRootFolderName = customRemoteFolder.trim();
    }
    _oauthTokens = tokens;
    _isSessionExpired = false;
    _useSimulatedCloud = false;
    _resetGoogleBackend();
    _entries.clear();
    _invalidateEntriesCache();
    _activities.clear();
    _filesSkippedByHash = 0;
    _bytesSavedByHash = 0;
    _filesUploaded = 0;
    _filesDownloaded = 0;

    _syncEnabled = startSyncImmediately;
    _isPaused = false;

    final backend = _activeBackend;
    if (backend != null) {
      try {
        final about = await backend.getAccountAbout();
        _accountEmail = about.email;
        _accountName = about.displayName;
        _storageUsedBytes = about.usedBytes;
        _storageTotalBytes = about.totalBytes;
        _storageTrashBytes = about.trashBytes;
      } catch (_) {}

      try {
        if (Platform.isAndroid && _uploadOnlyMode) {
          // En Android cargamos la raíz y Subidas automáticas existentes en <1s
          // sin crear ninguna carpeta nueva hasta que el usuario active las subidas.
          await _refreshAndroidRemoteTree(backend);
        }
      } catch (_) {}
    }

    if (!startSyncImmediately) {
      _syncEnabled = false;
      _isPaused = false;
      _localWatcher?.cancel();
      _localWatcher = null;
      _saveSettings();
      _saveIndex(immediate: true);
      if (Platform.isAndroid) {
        unawaited(_syncAndroidBackgroundServiceState());
      }
      _statusMessage = Platform.isAndroid
          ? 'Cuenta conectada · Elige qué quieres subir'
          : 'Cuenta conectada · Sincronización local desactivada';
      _notices.add(
        Platform.isAndroid
            ? '¡Cuenta conectada! Elige qué carpeta y si subir todo o solo lo nuevo antes de activar las subidas.'
            : '¡Conectado a Google Drive! La sincronización local queda en espera hasta que la actives.',
      );
      notifyListeners();
      return;
    }

    _syncEnabled = true;
    _isPaused = false;
    if (_enableBackgroundWatchers) {
      _restartLocalWatcher();
      _restartCloudPoller();
    }
    _saveSettings();
    _saveIndex(immediate: true);
    if (Platform.isAndroid) {
      unawaited(_syncAndroidBackgroundServiceState());
    }
    _statusMessage = _entries.isNotEmpty
        ? 'Al día · ${_entries.length} elementos'
        : 'Conectado a Google Drive';
    _notices.add('¡Conectado a Google Drive con éxito!');
    notifyListeners();
    if (_useSimulatedCloud) {
      await synchronizeNow(reason: reason);
    } else {
      unawaited(synchronizeNow(reason: reason));
    }
  }

  /// Genera el JSON de la sesión vinculada actual para exportarlo a otro dispositivo
  /// (por ejemplo, un móvil Android donde no esté iniciada la cuenta de Gmail).
  String exportSessionBundleJson() {
    if (!hasOAuthTokens || _oauthTokens == null) {
      throw Exception('Primero debes conectar tu cuenta de Google Drive antes de exportar la sesión.');
    }
    if (_isSessionExpired) {
      throw Exception('La autorización de Google ha caducado en este equipo. Vuelve a iniciar sesión antes de exportar la sesión.');
    }
    final payload = {
      'type': 'cucudrive_session_v1',
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'accountEmail': _accountEmail,
      'accountName': _accountName,
      'remoteRootFolderName': _remoteRootFolderName,
      'oauthConfig': _oauthConfig.toJson(),
      'oauthTokens': _oauthTokens!.toJson(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// Genera una clave compacta (`CUCU1:...`) lista para copiar y pegar por WhatsApp/Telegram/etc.
  String exportSessionBundleCode() {
    if (!hasOAuthTokens || _oauthTokens == null) {
      throw Exception('Primero debes conectar tu cuenta de Google Drive antes de exportar la clave.');
    }
    if (_isSessionExpired) {
      throw Exception('La autorización de Google ha caducado en este equipo. Vuelve a iniciar sesión antes de exportar la clave.');
    }
    final compactPayload = {
      'v': 1,
      'email': _accountEmail,
      'folder': _remoteRootFolderName,
      'cfg': _oauthConfig.toJson(),
      'tok': _oauthTokens!.toJson(),
    };
    final encoded = base64Url.encode(utf8.encode(jsonEncode(compactPayload)));
    return 'CUCU1:$encoded';
  }

  /// Importa una sesión desde una clave `CUCU1:...`, un bloque JSON o el contenido de `ajustes.json`.
  Future<void> importSessionBundle(
    String rawInput, {
    bool startSyncImmediately = true,
  }) async {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      throw Exception('Pega primero la clave de vinculación o el contenido del archivo de sesión.');
    }

    Map<String, dynamic> data;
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
      throw Exception('El formato de la clave o archivo de sesión no es válido.');
    }

    OAuthClientConfig? importedCfg;
    final rawCfg = data['oauthConfig'] ?? data['cfg'];
    if (rawCfg is Map<String, dynamic>) {
      final parsedCfg = OAuthClientConfig.fromJson(rawCfg);
      if (parsedCfg.isValid) importedCfg = parsedCfg;
    }

    OAuthTokens? importedTokens;
    final rawTok = data['oauthTokens'] ?? data['tok'];
    if (rawTok is Map<String, dynamic>) {
      importedTokens = OAuthTokens.fromJson(rawTok);
    } else if (data.containsKey('refreshToken') || data.containsKey('accessToken')) {
      importedTokens = OAuthTokens.fromJson(data);
    }

    if (importedTokens == null ||
        (importedTokens.refreshToken.isEmpty && importedTokens.accessToken.isEmpty)) {
      throw Exception('La clave o archivo no contiene tokens de sesión OAuth válidos.');
    }

    final folder = (data['remoteRootFolderName'] ?? data['folder'])?.toString();
    final importedEmail = (data['accountEmail'] ?? data['email'])?.toString().trim();
    final importedName = (data['accountName'] ?? data['name'])?.toString().trim();
    if (importedEmail != null && importedEmail.isNotEmpty) {
      _accountEmail = importedEmail;
    }
    if (importedName != null && importedName.isNotEmpty) {
      _accountName = importedName;
    }
    await _applyConnectedTokens(
      importedTokens,
      reason: 'Cuenta vinculada mediante clave de sesión importada',
      customClientConfig: importedCfg,
      customRemoteFolder: folder,
      startSyncImmediately: startSyncImmediately,
    );
  }

  Future<void> importSessionBundleFile(
    File file, {
    bool startSyncImmediately = true,
  }) async {
    final content = await file.readAsString();
    await importSessionBundle(content, startSyncImmediately: startSyncImmediately);
  }

  Future<void> _cleanupDemoFilesIfPresent() async {
    _suppressInotifyBriefly();
    const demoRelPaths = [
      'Documentos Equipos/Arquitectura-CucuDrive.md',
      'Documentos Equipos/inventario-proyectos.csv',
      'Informes Nube/Resumen-Trimestral-Drive.md',
      'Notas Locales Ubuntu.txt',
    ];
    for (final rel in demoRelPaths) {
      final f = File(p.joinAll([_localSyncPath, ...rel.split('/')]));
      if (await f.exists()) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
    for (final dirName in ['Documentos Equipos', 'Informes Nube']) {
      final d = Directory(p.join(_localSyncPath, dirName));
      if (await d.exists() && await d.list().isEmpty) {
        try {
          await d.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> switchToSimulatedCloud() async {
    _useSimulatedCloud = true;
    _isSessionExpired = false;
    _lastError = null;
    _saveSettings();
    notifyListeners();
    await synchronizeNow(reason: 'Cambio a nube de prueba local');
  }

  Future<void> disconnectGoogleAccount() async {
    _oauthTokens = null;
    _resetGoogleBackend();
    _useSimulatedCloud = false;
    _isSessionExpired = false;
    _accountEmail = 'Cuenta no vinculada';
    _accountName = 'Google Drive';
    _storageUsedBytes = 0;
    _storageTrashBytes = 0;
    _statusMessage = 'Sesión desconectada · Conecta tu cuenta para sincronizar';
    _saveSettings();
    if (Platform.isAndroid) {
      if (_uploadOnlyMode &&
          (_androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew ||
              _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew)) {
        await _captureAndroidOnlyNewBaseline(
          photos: _androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew,
          videos: _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew,
        );
      }
      unawaited(_syncAndroidBackgroundServiceState());
    }
    _notices.add('Sesión de Google Drive cerrada.');
    notifyListeners();
  }

  // --- Vigilancia en tiempo real (inotify en Ubuntu + Polling de cambios en Drive) ---

  void _restartLocalWatcher() {
    _localWatcher?.cancel();
    _localWatcher = null;
    if (!_watchLocalInotify || !_enableBackgroundWatchers || !_syncEnabled) return;

    final dir = Directory(_localSyncPath);
    try {
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
    } catch (_) {
      return;
    }

    _localWatcher = _RecursiveDirectoryWatcher(
      _localSyncPath,
      (event) {
        if (!_syncEnabled || _isPaused || _isSessionExpired) return;
        if (DateTime.now().isBefore(_ignoreInotifyUntil)) return;

        final pathsToProcess = <String>[event.path];
        if (event is FileSystemMoveEvent && event.destination != null) {
          pathsToProcess.add(event.destination!);
        }

        var addedAny = false;
        for (final rawPath in pathsToProcess) {
          final base = p.basename(rawPath);
          if (GoogleDriveApiClient.isIgnoredSyncName(base)) {
            continue;
          }
          final rel = p.posix.joinAll(p.split(p.relative(rawPath, from: _localSyncPath)));
          if (GoogleDriveApiClient.isIgnoredRelPath(rel)) continue;
          if (_isPathSuppressedInInotify(rel)) continue;
          if (isPathOmitted(rel)) continue;
          if (_isRecentlyDeleted(rel)) continue;
          _pendingLocalEvents.add(rel);
          addedAny = true;
        }

      if (!addedAny) return;
      _noteActiveChange();

      if (_syncInProgress) {
        _pendingSyncAfterCurrent = true;
        return;
      }

      _statusMessage = Platform.isAndroid
          ? 'Detectada nueva foto en la cámara…'
          : 'Detectado cambio en PC…';
      notifyListeners();

      _debounceTimer?.cancel();
      _debounceTimer = Timer(const Duration(milliseconds: 1000), () async {
        if (_syncInProgress || _isPaused) {
          _pendingSyncAfterCurrent = true;
          return;
        }

        final pending = Set<String>.from(_pendingLocalEvents);
        _pendingLocalEvents.clear();

        // En escritorio (Linux), si son pocos elementos (<= 50), subida directa instantánea (<1 s)
        // sin necesidad de consultar el índice completo de 27.000 archivos de Google Drive.
        if (!Platform.isAndroid && pending.isNotEmpty && pending.length <= 50) {
          final applied = await _applyIncrementalLocalChanges(pending);
          if (applied) {
            _saveIndex(immediate: true);
            notifyListeners();
            return;
          }
        }

        synchronizeNow(
          reason: Platform.isAndroid
              ? 'Nueva foto en la cámara'
              : 'Cambio detectado en PC',
          isBackground: true,
        );
      });
    }, isOmitted: isPathOmitted)..start();
  }

  /// Subida y eliminación incremental directa de cambios locales en PC (<1 s).
  /// Sube inmediatamente archivos nuevos o modificados sin esperar 68 s de listado de Drive.
  Future<bool> _applyIncrementalLocalChanges(Set<String> pendingRelPaths) async {
    final backend = _activeBackend;
    if (backend == null || _syncInProgress || _isPaused) return false;

    _syncInProgress = true;
    var activatedSyncUi = false;
    _syncProgress = 0.0;
    _batchTransferredBytes = 0;
    _batchTotalBytes = 0;
    _batchCompletedFiles = 0;
    _batchTotalFiles = 0;
    _currentSpeedBytesPerSec = 0.0;
    _estimatedRemaining = null;
    _currentTransferFile = null;

    try {
      final itemsToUpload = <({File file, String relPath, int size})>[];
      final itemsToDelete = <String>[];
      final foldersToCreate = <String>[];

      // Expandir carpetas pegadas/movidas en local: en Linux inotify solo emite un evento
      // para el directorio raíz pegado, no para los archivos que ya contenía dentro.
      final expandedRelPaths = <String>{...pendingRelPaths};
      for (final rel in pendingRelPaths) {
        if (GoogleDriveApiClient.isIgnoredRelPath(rel) || isPathOmitted(rel)) continue;
        final fullPath = p.joinAll([_localSyncPath, ...rel.split('/')]);
        if (await FileSystemEntity.type(fullPath, followLinks: false) ==
            FileSystemEntityType.directory) {
          final dirs = <Directory>[Directory(fullPath)];
          while (dirs.isNotEmpty) {
            final cur = dirs.removeLast();
            try {
              await for (final child in cur.list(followLinks: false)) {
                final childName = p.basename(child.path);
                if (GoogleDriveApiClient.isIgnoredSyncName(childName)) continue;
                final childRel = p.posix.joinAll(p.split(p.relative(child.path, from: _localSyncPath)));
                if (GoogleDriveApiClient.isIgnoredRelPath(childRel) || isPathOmitted(childRel)) {
                  continue;
                }
                if (!_entries.containsKey(childRel)) {
                  expandedRelPaths.add(childRel);
                  if (expandedRelPaths.length > 50) {
                    _log('[INCREMENTAL LOCAL] Carpeta pegada/movida con >50 elementos nuevos; delegando a sync completo.');
                    return false;
                  }
                }
                if (child is Directory) {
                  dirs.add(child);
                }
              }
            } catch (_) {}
          }
        }
      }

      for (final rel in expandedRelPaths) {
        if (GoogleDriveApiClient.isIgnoredRelPath(rel)) continue;
        if (isPathOmitted(rel)) continue;
        final fullPath = p.joinAll([_localSyncPath, ...rel.split('/')]);
        final type = await FileSystemEntity.type(fullPath, followLinks: false);

        if (type == FileSystemEntityType.file) {
          final file = File(fullPath);
          var stat = await file.stat();

          // Comprobar estabilidad si el archivo está siendo escrito en disco (ej. copia de 1 GB)
          var lastSize = stat.size;
          for (var i = 0; i < 5; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 300));
            stat = await file.stat();
            if (stat.size == lastSize) break;
            lastSize = stat.size;
          }

          final prev = _entries[rel];
          final prevDate = prev?.localModifiedAt ?? prev?.modifiedAt;
          // Si el archivo ya existía con idéntico tamaño y mtime, comprobar si requiere subida
          final isSameFileAndDate = prev != null &&
              prev.driveFileId != null &&
              prev.size == stat.size &&
              prevDate != null &&
              stat.modified.difference(prevDate).abs().inMilliseconds < 2000;
          if (isSameFileAndDate) {
            // Para archivos grandes (> 10 MB), confiar en tamaño y fecha idénticos
            if (stat.size > 10 * 1024 * 1024) {
              continue;
            }
            // Para archivos pequeños/medianos (KeePassXC, código, notas, sqlite),
            // verificar hash MD5 (<5ms) para garantizar que ningún cambio pase desapercibido
            final currentMd5 = await _md5Cache.hashFile(file);
            if (prev.syncedMd5 == currentMd5 || prev.localMd5 == currentMd5) {
              continue;
            }
          }

          itemsToUpload.add((file: file, relPath: rel, size: stat.size));
        } else if (type == FileSystemEntityType.directory) {
          foldersToCreate.add(rel);
        } else if (type == FileSystemEntityType.notFound) {
          if (_entries.containsKey(rel)) {
            itemsToDelete.add(rel);
          }
        }
      }

      // Escudo de Seguridad también en ruta incremental: si los borrados superan el umbral,
      // delegar en synchronizeNow() para activar el escudo interactivo en vez de borrar directo.
      if (itemsToDelete.isNotEmpty) {
        final delFiles = itemsToDelete.where((r) => _entries[r]?.isFolder == false).length;
        final delFolders = itemsToDelete.where((r) => _entries[r]?.isFolder == true).length;
        final indexedFilesCount = _entries.values.where((e) => !e.isFolder).length;
        final indexedFoldersCount = _entries.values.where((e) => e.isFolder).length;
        final massFileLimit = indexedFilesCount > 50
            ? (indexedFilesCount * 0.10).clamp(20, 500).toInt()
            : 20;
        final massFolderLimit = indexedFoldersCount > 50
            ? (indexedFoldersCount * 0.10).clamp(20, 500).toInt()
            : 20;
        if (delFiles > massFileLimit || delFolders > massFolderLimit) {
          _log('[INCREMENTAL LOCAL] Borrado masivo detectado ($delFiles archivos, $delFolders carpetas); delegando al Escudo de Seguridad.');
          return false;
        }
      }

      // Detección de conflicto remoto antes de sobrescribir archivos existentes en Google Drive:
      // 1 sola llamada rápida a changes.list (~150 ms) evita pisar ediciones recientes desde otro equipo.
      if (!_useSimulatedCloud && _lastPageToken.isNotEmpty && _lastPageToken != '1') {
        final updatingDriveIds = <String>{};
        for (final item in itemsToUpload) {
          final id = _entries[item.relPath]?.driveFileId;
          if (id != null && id.isNotEmpty) updatingDriveIds.add(id);
        }
        if (updatingDriveIds.isNotEmpty) {
          try {
            final remoteCheck = await backend.checkChangesSince(_lastPageToken);
            if (remoteCheck.hasChanges &&
                remoteCheck.changes.any((c) => updatingDriveIds.contains(c.fileId))) {
              _log('[INCREMENTAL LOCAL] Conflicto potencial detectado en Drive; delegando a sincronización completa.');
              return false;
            }
          } catch (_) {}
        }
      }

      final newFoldersToCreate =
          foldersToCreate.where((rel) => !_entries.containsKey(rel)).toList();

      // Si tras comprobar tamaño/mtime/MD5 no hay ningún cambio real que subir, crear o borrar,
      // salimos en silencio sin encender el icono "Sincronizando" en la bandeja ni parpadear la UI.
      if (itemsToUpload.isEmpty && itemsToDelete.isEmpty && newFoldersToCreate.isEmpty) {
        if (_statusMessage.startsWith('Detectado cambio') ||
            _statusMessage.startsWith('Detectada nueva foto')) {
          _statusMessage = _entries.isNotEmpty
              ? 'Al día · ${_entries.length} elementos'
              : 'Al día · Todo sincronizado';
          notifyListeners();
        }
        return true;
      }

      // Solo cuando existe trabajo real activamos el estado visual y el icono de sincronización.
      _isSyncing = true;
      activatedSyncUi = true;
      notifyListeners();

      // 1. Procesar eliminaciones locales
      for (final rel in itemsToDelete) {
        final entry = _entries[rel];
        if (entry != null) {
          if (entry.driveFileId != null && entry.driveFileId!.isNotEmpty) {
            await backend.trashRemoteItem(entry.driveFileId!);
          }
          if (entry.isFolder) {
            _entries.removeWhere((k, _) => k == rel || k.startsWith('$rel/'));
          } else {
            _entries.remove(rel);
          }
          _recordRecentlyDeleted(rel);
          _recordActivity(SyncActivityEvent(
            timestamp: DateTime.now(),
            kind: ActivityKind.deletedRemote,
            relativePath: rel,
            detail: entry.isFolder
                ? 'Carpeta borrada en PC; enviada a papelera de la nube'
                : 'Borrado en PC; enviado a la papelera de la nube',
            bytes: entry.size,
          ));
        }
      }

      // 2. Procesar creación de carpetas locales
      for (final rel in newFoldersToCreate) {
        final up =
            await backend.ensureRemoteFolder(rel, remoteRootFolderName: _remoteRootFolderName);
        _entries[rel] = SyncEntry(
          relativePath: rel,
          name: p.basename(rel),
          isFolder: true,
          size: 0,
          modifiedAt: DateTime.now(),
          status: SyncItemStatus.synced,
          driveFileId: up.id,
          lastActionSummary: 'Carpeta creada en la nube',
        );
      }

      // 3. Procesar subidas de archivos directamente
      if (itemsToUpload.isNotEmpty) {
        _batchTotalFiles = itemsToUpload.length;
        _batchTotalBytes = itemsToUpload.fold<int>(0, (sum, i) => sum + i.size);
        _batchCompletedFiles = 0;
        _batchTransferredBytes = 0;
        _transferPhaseStartedAt = DateTime.now();

        var completedBytesBefore = 0;

        for (final item in itemsToUpload) {
          final fileName = p.basename(item.relPath);
          _currentTransferFile = fileName;
          _inFlightTransferPaths.add(item.relPath);
          _statusMessage = 'Subiendo $fileName…';
          notifyListeners();

          final existingDriveId = _entries[item.relPath]?.driveFileId;
          var lastUiMs = 0;

          final RemoteDriveItem up;
          try {
            up = await backend.uploadFile(
              localFile: item.file,
              relativePath: item.relPath,
              existingDriveId: existingDriveId,
              remoteRootFolderName: _remoteRootFolderName,
              onProgress: (sent, total) {
                _batchTransferredBytes = completedBytesBefore + sent;
                if (_batchTotalBytes > 0) {
                  _syncProgress = (_batchTransferredBytes / _batchTotalBytes).clamp(0.0, 1.0);
                }
                final nowMs = DateTime.now().millisecondsSinceEpoch;
                final elapsedMs = nowMs - _transferPhaseStartedAt!.millisecondsSinceEpoch;
                if (elapsedMs > 250 && _batchTransferredBytes > 0) {
                  _currentSpeedBytesPerSec = (_batchTransferredBytes * 1000.0) / elapsedMs;
                  final remaining = _batchTotalBytes - _batchTransferredBytes;
                  if (_currentSpeedBytesPerSec > 0) {
                    _estimatedRemaining = Duration(
                      seconds: (remaining / _currentSpeedBytesPerSec).round(),
                    );
                  }
                }
                final isFinalizing = sent >= total && total > 0;
                final pct = (_syncProgress * 100).toStringAsFixed(1);
                final etaStr = isFinalizing
                    ? ' · Procesando en la nube…'
                    : (_estimatedRemaining != null ? ' · Quedan ${formatEta(_estimatedRemaining)}' : '');
                final action = isFinalizing ? 'Verificando en Google Drive' : 'Subiendo';
                _statusMessage = '$pct% · $action: $fileName$etaStr';

                if (nowMs - lastUiMs >= 180 || sent == total) {
                  lastUiMs = nowMs;
                  notifyListeners();
                }
              },
            );
          } finally {
            _inFlightTransferPaths.remove(item.relPath);
          }

          completedBytesBefore += item.size;
          _batchCompletedFiles++;
          _filesUploaded++;

          final stat = await item.file.stat();
          final actualSize = up.size > 0 ? up.size : stat.size;
          final md5Hex = up.md5Checksum ?? '';
          if (md5Hex.isNotEmpty) {
            _md5Cache.seed(
              item.file.path,
              size: actualSize,
              mtimeMs: stat.modified.millisecondsSinceEpoch,
              md5: md5Hex,
            );
          }
          _entries[item.relPath] = SyncEntry(
            relativePath: item.relPath,
            name: fileName,
            isFolder: false,
            size: actualSize,
            modifiedAt: stat.modified,
            localModifiedAt: stat.modified,
            status: SyncItemStatus.synced,
            driveFileId: up.id,
            localMd5: md5Hex,
            remoteMd5: md5Hex,
            syncedMd5: md5Hex,
            lastActionSummary: existingDriveId != null
                ? 'Actualizado desde el PC a la nube'
                : 'Subido desde el PC a la nube',
          );
          _recordActivity(SyncActivityEvent(
            timestamp: DateTime.now(),
            kind: ActivityKind.uploaded,
            relativePath: item.relPath,
            detail: existingDriveId != null
                ? 'Archivo actualizado en la nube'
                : 'Archivo nuevo en PC subido a la nube',
            bytes: actualSize,
            md5: md5Hex,
          ));
        }
      }

      _invalidateEntriesCache();
      // En Google Drive real NO saltamos _lastPageToken al presente tras subir/borrar localmente,
      // porque podrían haberse producido cambios remotos concurrentes durante la subida.
      // Nuestras propias subidas/borrados serán ignoradas en O(1) por MD5 idéntico o _recentlyDeletedPaths.
      if (_useSimulatedCloud || _lastPageToken == '1' || _lastPageToken.isEmpty) {
        try {
          _lastPageToken = await backend.getStartPageToken();
        } catch (_) {}
      }
      _statusMessage = itemsToUpload.isNotEmpty
          ? 'Al día · ${itemsToUpload.length} subido${itemsToUpload.length > 1 ? 's' : ''}'
          : (itemsToDelete.isNotEmpty
              ? 'Al día · ${itemsToDelete.length} eliminado${itemsToDelete.length > 1 ? 's' : ''}'
              : 'Al día · Todo sincronizado');
      return true;
    } catch (e) {
      _log(
          '[INCREMENTAL LOCAL ERROR] Falló subida incremental directa: $e. Se recurrirá a sync completo.');
      return false;
    } finally {
      _syncInProgress = false;
      final wasSyncing = _isSyncing || activatedSyncUi;
      _isSyncing = false;
      _currentTransferFile = null;
      _inFlightTransferPaths.clear();
      if (wasSyncing) {
        notifyListeners();
      }
      _schedulePendingSyncIfNeeded(reason: 'Cambios pendientes tras subida');
    }
  }

  void _schedulePendingSyncIfNeeded({required String reason}) {
    if ((!_pendingSyncAfterCurrent && !_pendingFullSyncAfterCurrent) || _isPaused) return;
    final needsFull = _pendingFullSyncAfterCurrent;
    _pendingSyncAfterCurrent = false;
    _pendingFullSyncAfterCurrent = false;
    Timer(const Duration(milliseconds: 1000), () async {
      if (_syncInProgress || _isPaused) {
        if (needsFull) {
          _pendingFullSyncAfterCurrent = true;
        } else {
          _pendingSyncAfterCurrent = true;
        }
        return;
      }
      if (needsFull) {
        _pendingLocalEvents.clear();
        synchronizeNow(reason: reason, isBackground: true);
        return;
      }
      final pending = Set<String>.from(_pendingLocalEvents);
      _pendingLocalEvents.clear();
      if (!Platform.isAndroid && pending.isNotEmpty && pending.length <= 50) {
        final applied = await _applyIncrementalLocalChanges(pending);
        if (applied) {
          _saveIndex(immediate: true);
          notifyListeners();
          return;
        }
      }
      synchronizeNow(reason: reason, isBackground: true);
    });
  }

  int _consecutiveQuietCycles = 0;

  void _noteActiveChange() {
    _consecutiveQuietCycles = 0;
  }

  void _restartCloudPoller() {
    _cloudPollTimer?.cancel();
    if (!_enableBackgroundWatchers) return;
    _scheduleNextCloudPoll();
  }

  int get effectivePollSeconds {
    // Si hubo actividad muy reciente (últimos cambios), sondeo rápido de 10 s para máxima reactividad
    if (_consecutiveQuietCycles == 0) {
      return 10;
    }
    // En reposo, respetamos el intervalo configurado por el usuario (por defecto 15 s)
    return _pollIntervalSeconds.clamp(10, 3600);
  }

  void _scheduleNextCloudPoll() {
    _cloudPollTimer?.cancel();
    if (_isSessionExpired) return;
    _cloudPollTimer = Timer(Duration(seconds: effectivePollSeconds), () async {
      await _executeCloudPoll();
      _scheduleNextCloudPoll();
    });
  }

  Future<void> _executeCloudPoll() async {
    if (_localTrashRetentionDays > 0) {
      unawaited(purgeExpiredLocalTrash());
    }
    if (!_syncEnabled || _isPaused || _isApplyingRemoteChanges || _isSessionExpired) return;
    final backend = _activeBackend;
    if (backend == null) return;
    try {
      final res = await backend.checkChangesSince(_lastPageToken);
      if (res.hasChanges) {
        _noteActiveChange();

        // Reconciliación incremental ultrarrápida si el lote es pequeño (≤ 50 elementos)
        // para descargar fotos o documentos en 1-2 segundos sin re-escanear 27.000 archivos.
        // ¡Se ejecuta concurrentemente incluso si hay una subida en curso (estilo pCloud/Dropbox)!
        if (res.changes.isNotEmpty && res.changes.length <= 50) {
          _isApplyingRemoteChanges = true;
          try {
            final applied = await _applyIncrementalRemoteChanges(res.changes);
            if (applied) {
              _lastPageToken = res.newPageToken;
              _saveIndex(immediate: true);
              notifyListeners();
              return;
            }
          } finally {
            _isApplyingRemoteChanges = false;
          }
        }

        // Si son más de 50 cambios (reorganización masiva) o falló la reconciliación delta
        // y ya hay una sincronización en marcha, NO avanzamos _lastPageToken y marcamos
        // un sync completo pendiente al terminar el actual.
        if (_syncInProgress) {
          _pendingFullSyncAfterCurrent = true;
          return;
        }

        await synchronizeNow(
          reason: 'Cambios detectados en la nube (changes.list)',
          isBackground: true,
        );
        return;
      }

      // Si en la nube no hay cambios, comprobamos en silencio si hay algún cambio local
      // solo si no hay una subida/sincronización en curso.
      // Cuando inotify está activo en escritorio, espaciamos este barrido de respaldo
      // (cada 12 ciclos tranquilos ≈ 3 min) para no recorrer decenas de miles de stat() cada 15 s.
      if (!_syncInProgress) {
        final hasActiveDesktopInotify =
            !Platform.isAndroid && _watchLocalInotify && _localWatcher != null;
        final shouldScanLocalNow = !hasActiveDesktopInotify ||
            _quietPollsSinceLocalScan == 0 ||
            _quietPollsSinceLocalScan >= 12;
        if (shouldScanLocalNow) {
          _quietPollsSinceLocalScan = 1;
          final localChanges = await _findLocalChangesSilent();
          if (localChanges.isNotEmpty) {
            _noteActiveChange();
            if (!Platform.isAndroid && localChanges.length <= 50) {
              final applied = await _applyIncrementalLocalChanges(localChanges);
              if (applied) {
                _saveIndex(immediate: true);
                notifyListeners();
                return;
              }
            }
            await synchronizeNow(
              reason: 'Cambio local detectado',
              isBackground: true,
            );
            return;
          }
        } else {
          _quietPollsSinceLocalScan++;
        }
      }

      _consecutiveQuietCycles++;
    } catch (e) {
      if (e is OAuthTokenExpiredException ||
          e.toString().contains('invalid_grant') ||
          e.toString().contains('OAuthTokenExpiredException')) {
        _isSessionExpired = true;
        _lastError =
            'Tu sesión de Google Drive ha caducado o el token ha sido revocado en Google Cloud. Vuelve a iniciar sesión desde la pestaña Cuenta.';
        _statusMessage = 'Sesión de Google Drive expirada';
        notifyListeners();
        return;
      }
    }
  }

  /// Reconciliación incremental ultrarrápida basada en `changes.list`.
  /// Procesa directamente los elementos modificados/creados/eliminados (<1 s)
  /// sin necesidad de llamar a `listRemoteTree` (que tarda más de 60 s en árboles grandes).
  Future<bool> _applyIncrementalRemoteChanges(List<DriveChangeItem> changes) async {
    final backend = _activeBackend;
    if (backend == null) return false;

    try {
      final rootFolderId = await backend.getRootFolderId(_remoteRootFolderName);
      final folderIdToPath = <String, String>{};
      if (rootFolderId.isNotEmpty) {
        folderIdToPath[rootFolderId] = '';
      }
      for (final e in _entries.values) {
        if (e.isFolder && e.driveFileId != null && e.driveFileId!.isNotEmpty) {
          folderIdToPath[e.driveFileId!] = e.relativePath;
        }
      }

      final folderChanges = changes.where((c) => c.isFolder).toList();
      final fileChanges = changes.where((c) => !c.isFolder).toList();

      final entryPathByDriveId = <String, String>{};
      for (final e in _entries.values) {
        if (e.driveFileId != null && e.driveFileId!.isNotEmpty) {
          entryPathByDriveId[e.driveFileId!] = e.relativePath;
        }
      }

      // 1. Procesar carpetas en bucle de punto fijo (permite cadenas A -> A/B -> A/B/C desordenadas)
      final remainingFolders = List<DriveChangeItem>.from(folderChanges);
      var progressed = true;
      while (remainingFolders.isNotEmpty && progressed) {
        progressed = false;
        final nextRound = <DriveChangeItem>[];
        for (final c in remainingFolders) {
          if (c.removed || c.trashed) {
            final matchedRel = entryPathByDriveId[c.fileId];
            if (matchedRel != null) {
              final rel = matchedRel;
              if (isPathOmitted(rel)) {
                progressed = true;
                continue;
              }
              if (!Platform.isAndroid || !_uploadOnlyMode) {
                final dir = Directory(p.joinAll([_localSyncPath, ...rel.split('/')]));
                if (await dir.exists()) {
                  // Nunca hacer delete(recursive: true) a ciegas: proteger archivos locales modificados/nuevos.
                  final childEntries = _entries.entries
                      .where((kv) => !kv.value.isFolder && kv.key.startsWith('$rel/'))
                      .toList();
                  var movedAnyToLocalTrash = false;
                  for (final kv in childEntries) {
                    final childFile = File(p.joinAll([_localSyncPath, ...kv.key.split('/')]));
                    if (await childFile.exists()) {
                      final syncedMd5 = (kv.value.syncedMd5 ?? '').toLowerCase();
                      final localMd5 = syncedMd5.isNotEmpty
                          ? (await _md5Cache.hashFile(childFile)).toLowerCase()
                          : '';
                      if (syncedMd5.isNotEmpty && localMd5 == syncedMd5) {
                        _suppressInotifyForPath(kv.key);
                        await _moveFileToLocalTrash(childFile, kv.key, refreshStats: false);
                        movedAnyToLocalTrash = true;
                      } else {
                        // Hay cambios locales sin subir dentro de la carpeta borrada en Drive:
                        // delegar a sincronización completa para preservar el trabajo local.
                        if (movedAnyToLocalTrash) {
                          await refreshLocalTrashStats(notify: false);
                        }
                        return false;
                      }
                    }
                  }
                  if (movedAnyToLocalTrash) {
                    await refreshLocalTrashStats(notify: false);
                  }
                  // Eliminar subcarpetas vacías de hojas a raíz y la carpeta padre solo si quedó vacía
                  try {
                    final subDirs = await dir
                        .list(recursive: true, followLinks: false)
                        .where((e) => e is Directory)
                        .cast<Directory>()
                        .toList();
                    subDirs.sort((a, b) => b.path.length.compareTo(a.path.length));
                    for (final sd in subDirs) {
                      if (await sd.list().isEmpty) {
                        _suppressInotifyForPath(
                            p.posix.joinAll(p.split(p.relative(sd.path, from: _localSyncPath))));
                        await sd.delete();
                      }
                    }
                    if (await dir.list().isEmpty) {
                      _suppressInotifyForPath(rel);
                      await dir.delete();
                    } else {
                      // Quedan archivos locales nuevos no indexados dentro: delegar a sync completo
                      return false;
                    }
                  } catch (_) {
                    return false;
                  }
                }
              }
              _entries.removeWhere((k, _) => k == rel || k.startsWith('$rel/'));
              entryPathByDriveId.removeWhere((_, v) => v == rel || v.startsWith('$rel/'));
              _recordRecentlyDeleted(rel);
              _recordActivity(SyncActivityEvent(
                timestamp: DateTime.now(),
                kind: ActivityKind.deletedRemote,
                relativePath: rel,
                detail: 'Carpeta eliminada en la nube',
              ));
            }
            progressed = true;
            continue;
          }

          final parentId = c.parents.where((pid) => folderIdToPath.containsKey(pid)).firstOrNull;
          if (parentId == null) {
            nextRound.add(c);
            continue;
          }
          final parentRel = folderIdToPath[parentId]!;
          final folderName = c.name ?? '';
          if (GoogleDriveApiClient.isIgnoredSyncName(folderName)) {
            progressed = true;
            continue;
          }
          final rel = parentRel.isEmpty ? folderName : '$parentRel/$folderName';

          // Si una carpeta existente en _entries fue renombrada o movida de padre,
          // delegar en sync completo para migrar correctamente todos sus descendientes.
          final existingRel = entryPathByDriveId[c.fileId];
          if (existingRel != null && existingRel != rel) {
            _log('[DELTA] Carpeta renombrada/movida en Drive ($existingRel -> $rel); delegando a sync completo.');
            return false;
          }

          folderIdToPath[c.fileId] = rel;
          entryPathByDriveId[c.fileId] = rel;
          progressed = true;

          if (isPathOmitted(rel)) {
            continue;
          }

          if (!Platform.isAndroid || !_uploadOnlyMode) {
            final dir = Directory(p.joinAll([_localSyncPath, ...rel.split('/')]));
            if (!await dir.exists()) {
              _suppressInotifyForPath(rel);
              await dir.create(recursive: true);
            }
          }
          _entries[rel] = SyncEntry(
            relativePath: rel,
            name: folderName,
            isFolder: true,
            size: 0,
            modifiedAt: c.modifiedTime ?? DateTime.now(),
            status: SyncItemStatus.synced,
            driveFileId: c.fileId,
            lastActionSummary: 'Carpeta sincronizada',
          );
        }
        remainingFolders
          ..clear()
          ..addAll(nextRound);
      }

      // Si quedó alguna carpeta que ya conocíamos pero cuyo padre ya no está en CucuDrive
      // (fue movida fuera de CucuDrive), delegar a sincronización completa.
      for (final c in remainingFolders) {
        if (entryPathByDriveId.containsKey(c.fileId)) {
          _log('[DELTA] Carpeta movida fuera de CucuDrive (${entryPathByDriveId[c.fileId]}); delegando a sync completo.');
          return false;
        }
      }

      // 2. Procesar archivos
      var downloadedCount = 0;
      for (final c in fileChanges) {
        // Ignorar accesos directos web nativos de Google Docs que no tienen binario ni MD5
        if (c.mimeType != null &&
            c.mimeType!.startsWith('application/vnd.google-apps.') &&
            !c.isFolder) {
          continue;
        }

        if (c.removed || c.trashed) {
          final matchedRel = entryPathByDriveId[c.fileId];
          final matchedEntry = matchedRel != null ? _entries[matchedRel] : null;
          if (matchedRel != null && matchedEntry != null) {
            final rel = matchedRel;
            if (isPathOmitted(rel)) continue;
            if (_inFlightTransferPaths.contains(rel)) continue;
            if (!Platform.isAndroid || !_uploadOnlyMode) {
              final localFile = File(p.joinAll([_localSyncPath, ...rel.split('/')]));
              if (await localFile.exists()) {
                // Comprobar que el archivo local NO tiene modificaciones pendientes antes de borrarlo
                final syncedMd5 = (matchedEntry.syncedMd5 ?? '').toLowerCase();
                if (syncedMd5.isNotEmpty) {
                  final localMd5 = (await _md5Cache.hashFile(localFile)).toLowerCase();
                  if (localMd5 != syncedMd5) {
                    _log('[DELTA] Archivo borrado en Drive pero modificado en PC ($rel); delegando a sync completo para preservarlo.');
                    return false;
                  }
                }
                _suppressInotifyForPath(rel);
                await _moveFileToLocalTrash(localFile, rel);
              }
            }
            _entries.remove(rel);
            entryPathByDriveId.remove(c.fileId);
            _recordRecentlyDeleted(rel);
            _recordActivity(SyncActivityEvent(
              timestamp: DateTime.now(),
              kind: ActivityKind.deletedRemote,
              relativePath: rel,
              detail: 'Eliminado en la nube; copia guardada en papelera local de seguridad',
              bytes: matchedEntry.size,
            ));
          }
        } else {
          final matchingParentId = c.parents.where((pid) => folderIdToPath.containsKey(pid)).firstOrNull;
          final existingRel = entryPathByDriveId[c.fileId];

          if (matchingParentId == null) {
            // Si el archivo estaba en CucuDrive pero su nuevo padre ya no pertenece a CucuDrive,
            // significa que fue movido fuera de la carpeta sincronizada.
            if (existingRel != null) {
              _log('[DELTA] Archivo movido fuera de CucuDrive ($existingRel); delegando a sync completo.');
              return false;
            }
            continue;
          }

          final parentRel = folderIdToPath[matchingParentId]!;
          final fileName = c.name ?? '';
          if (GoogleDriveApiClient.isIgnoredSyncName(fileName)) continue;
          final rel = parentRel.isEmpty ? fileName : '$parentRel/$fileName';
          if (GoogleDriveApiClient.isIgnoredRelPath(rel)) continue;
          if (isPathOmitted(rel)) continue;

          // Si este archivo exacto está siendo transferido por algún worker en este momento, no competir
          if (_inFlightTransferPaths.contains(rel) ||
              (existingRel != null && _inFlightTransferPaths.contains(existingRel))) {
            continue;
          }

          // Manejo de renombrado o movimiento dentro de CucuDrive
          if (existingRel != null && existingRel != rel) {
            if (!Platform.isAndroid || !_uploadOnlyMode) {
              final oldFile = File(p.joinAll([_localSyncPath, ...existingRel.split('/')]));
              final newFile = File(p.joinAll([_localSyncPath, ...rel.split('/')]));
              if (await oldFile.exists() && !await newFile.exists()) {
                final oldMd5 = (await _md5Cache.hashFile(oldFile)).toLowerCase();
                final remoteMd5 = (c.md5Checksum ?? '').toLowerCase();
                if (remoteMd5.isNotEmpty && oldMd5 == remoteMd5) {
                  _suppressInotifyForPath(existingRel);
                  _suppressInotifyForPath(rel);
                  await newFile.parent.create(recursive: true);
                  await oldFile.rename(newFile.path);
                  final stat = await newFile.stat();
                  _entries.remove(existingRel);
                  _entries[rel] = SyncEntry(
                    relativePath: rel,
                    name: fileName,
                    isFolder: false,
                    size: stat.size,
                    modifiedAt: c.modifiedTime ?? stat.modified,
                    localModifiedAt: stat.modified,
                    status: SyncItemStatus.synced,
                    driveFileId: c.fileId,
                    localMd5: oldMd5,
                    remoteMd5: remoteMd5,
                    syncedMd5: oldMd5,
                    lastActionSummary: 'Renombrado/movido desde Google Drive',
                  );
                  entryPathByDriveId[c.fileId] = rel;
                  continue;
                }
              }
              // Si hay diferencias de contenido o colisión de destino, delegar a sync completo
              _log('[DELTA] Archivo renombrado/movido con cambios ($existingRel -> $rel); delegando a sync completo.');
              return false;
            } else {
              _entries.remove(existingRel);
              entryPathByDriveId[c.fileId] = rel;
            }
          }

          final prev = _entries[rel];
          final localFile = File(p.joinAll([_localSyncPath, ...rel.split('/')]));
          if ((!Platform.isAndroid || !_uploadOnlyMode) && await localFile.exists()) {
            final currentLocalMd5 = (await _md5Cache.hashFile(localFile)).toLowerCase();
            final remoteMd5 = (c.md5Checksum ?? '').toLowerCase();
            // 1. Si el archivo local en disco ya tiene exactamente el mismo MD5 que la nube, omitir descarga
            if (remoteMd5.isNotEmpty && currentLocalMd5 == remoteMd5) {
              final stat = await localFile.stat();
              _entries[rel] = SyncEntry(
                relativePath: rel,
                name: fileName,
                isFolder: false,
                size: stat.size,
                modifiedAt: c.modifiedTime ?? stat.modified,
                localModifiedAt: stat.modified,
                status: SyncItemStatus.synced,
                driveFileId: c.fileId,
                localMd5: currentLocalMd5,
                remoteMd5: remoteMd5,
                syncedMd5: currentLocalMd5,
                lastActionSummary: prev?.lastActionSummary ?? 'Sincronizado',
              );
              continue;
            }
            // 2. Si el archivo local fue modificado respecto a la última sincronización (o es nuevo local),
            // hay conflicto real: delegar en synchronizeNow() para respetar ConflictPolicy sin perder datos.
            final prevSyncedMd5 = (prev?.syncedMd5 ?? '').toLowerCase();
            if (prev == null || prevSyncedMd5.isEmpty || currentLocalMd5 != prevSyncedMd5) {
              _log('[DELTA] Conflicto detectado en $rel (cambios locales y remotos); delegando a sync completo.');
              return false;
            }
          }

          if (!Platform.isAndroid || !_uploadOnlyMode) {
            _suppressInotifyForPath(rel);
            await localFile.parent.create(recursive: true);
            await backend.downloadFile(
              driveFileId: c.fileId,
              targetFile: localFile,
              expectedSize: c.size,
            );
            if (c.modifiedTime != null) {
              try {
                await localFile.setLastModified(c.modifiedTime!);
              } catch (_) {}
            }
            _md5Cache.invalidate(localFile.path);
            final newMd5 = await _md5Cache.hashFile(localFile);
            if (c.md5Checksum != null &&
                c.md5Checksum!.isNotEmpty &&
                newMd5.toLowerCase() != c.md5Checksum!.toLowerCase()) {
              try {
                await localFile.delete();
              } catch (_) {}
              return false; // Error de integridad, delegar en sync completo
            }
            final stat = await localFile.stat();
            _entries[rel] = SyncEntry(
              relativePath: rel,
              name: fileName,
              isFolder: false,
              size: stat.size,
              modifiedAt: c.modifiedTime ?? stat.modified,
              localModifiedAt: stat.modified,
              status: SyncItemStatus.synced,
              driveFileId: c.fileId,
              localMd5: newMd5,
              remoteMd5: c.md5Checksum ?? newMd5,
              syncedMd5: newMd5,
              lastActionSummary: 'Descargado desde Google Drive',
            );
            entryPathByDriveId[c.fileId] = rel;
            _filesDownloaded++;
            _recordActivity(SyncActivityEvent(
              timestamp: DateTime.now(),
              kind: ActivityKind.downloaded,
              relativePath: rel,
              detail:
                  'Descargado desde la nube a ~/CucuDrive (MD5 ${(c.md5Checksum ?? newMd5).substring(0, 8)}…)',
              bytes: c.size,
              md5: c.md5Checksum ?? newMd5,
            ));
            downloadedCount++;
          } else {
            // Android: registrar en _entries para el explorador remoto sin descargar el binario
            _entries[rel] = SyncEntry(
              relativePath: rel,
              name: fileName,
              isFolder: false,
              size: c.size,
              modifiedAt: c.modifiedTime ?? DateTime.now(),
              status: SyncItemStatus.synced,
              driveFileId: c.fileId,
              remoteMd5: c.md5Checksum,
              syncedMd5: c.md5Checksum,
              lastActionSummary: 'Disponible en la nube',
            );
            entryPathByDriveId[c.fileId] = rel;
          }
        }
      }

      _invalidateEntriesCache();
      if (!_isSyncing) {
        if (downloadedCount > 0) {
          _statusMessage = 'Al día · $downloadedCount descargado${downloadedCount > 1 ? 's' : ''}';
        } else {
          _statusMessage = 'Al día · ${_entries.length} elementos';
        }
      }
      return true;
    } catch (e) {
      _log('[DELTA ERROR] Falló reconciliación incremental: $e. Se recurrirá a sync completo.');
      return false;
    }
  }

  /// Verificación rápida e inteligente al arrancar o volver a primer plano (estilo pCloud/Dropbox):
  /// 1. Consulta silenciosamente la cuota de la cuenta en segundo plano (~100 ms).
  /// 2. Consulta con 1 sola llamada HTTP (/drive/v3/changes) si ha habido algún cambio en Google Drive (~150 ms).
  /// 3. Comprueba silenciosamente en disco (<10 ms) si hay archivos locales modificados o nuevos.
  /// 4. Si no hay cambios en ningún sitio, NO hace nada: mantiene el estado «Al día» en verde sin parpadeos.
  /// 5. Solo si se detectan cambios reales, lanza una sincronización en segundo plano (`isBackground: true`).
  Future<void> performFastCheck({String reason = 'Comprobación rápida'}) async {
    final backend = _activeBackend;
    if (backend == null || !_syncEnabled || _isPaused || _isApplyingRemoteChanges || _isSessionExpired) return;

    try {
      // 1. Actualización silenciosa de cuenta y cuota en segundo plano
      try {
        final about = await backend.getAccountAbout();
        _applyQuotaFromAbout(about);
        _saveSettings();
        notifyListeners();
      } catch (_) {}

      // 2. Consulta ultrarrápida de cambios remotos en Google Drive con 1 sola llamada HTTP (~150 ms)
      final res = await backend.checkChangesSince(_lastPageToken);
      if (res.hasChanges) {
        _noteActiveChange();

        // Si son cambios pequeños (≤ 50), descargamos de inmediato, ¡incluso con subida activa!
        if (res.changes.isNotEmpty && res.changes.length <= 50) {
          _isApplyingRemoteChanges = true;
          try {
            final applied = await _applyIncrementalRemoteChanges(res.changes);
            if (applied) {
              _lastPageToken = res.newPageToken;
              _saveIndex(immediate: true);
              notifyListeners();
              // En escritorio ya terminamos; en Android continuamos al paso 3 para no saltarnos
              // fotos o vídeos nuevos grabados localmente en la cámara.
              if (!Platform.isAndroid || !_uploadOnlyMode) {
                return;
              }
            }
          } finally {
            _isApplyingRemoteChanges = false;
          }
        }

        if (!Platform.isAndroid || !_uploadOnlyMode) {
          if (_syncInProgress) {
            _pendingFullSyncAfterCurrent = true;
            return;
          }

          await synchronizeNow(
            reason: 'Cambios detectados en la nube ($reason)',
            isBackground: true,
          );
          return;
        }
      }

      // 3. Comprobación rápida en disco local (<10 ms) solo si no hay sincronización en curso
      if (!_syncInProgress) {
        final localChanges = await _findLocalChangesSilent();
        if (localChanges.isNotEmpty) {
          _noteActiveChange();
          if (!Platform.isAndroid && localChanges.length <= 50) {
            final applied = await _applyIncrementalLocalChanges(localChanges);
            if (applied) {
              _saveIndex(immediate: true);
              notifyListeners();
              return;
            }
          }
          await synchronizeNow(
            reason: 'Cambios locales detectados ($reason)',
            isBackground: true,
          );
          return;
        }
      }

      // 4. Si no hay cambios ni locales ni remotos, todo sigue al día y no se hace nada más.
    } catch (e) {
      if (e is OAuthTokenExpiredException ||
          e.toString().contains('invalid_grant') ||
          e.toString().contains('OAuthTokenExpiredException')) {
        _isSessionExpired = true;
        _lastError =
            'Tu sesión de Google Drive ha caducado o el token ha sido revocado en Google Cloud. Vuelve a iniciar sesión desde la pestaña Cuenta.';
        _statusMessage = 'Sesión de Google Drive expirada';
        notifyListeners();
        return;
      }
      final errStr = e.toString().toLowerCase();
      if (errStr.contains('404') ||
          errStr.contains('410') ||
          errStr.contains('invalid') ||
          errStr.contains('token')) {
        await synchronizeNow(
          reason: 'Renovación de índice ($reason)',
          isBackground: true,
        );
      }
    }
  }

  /// Verificación rápida y silenciosa del árbol local: solo inspecciona stat() en disco
  /// (<10ms) sin hacer ninguna llamada de red a Google Drive ni alterar el estado visual.
  /// Devuelve el conjunto de rutas relativas con cambios locales pendientes.
  Future<Set<String>> _findLocalChangesSilent() async {
    if (Platform.isAndroid && _uploadOnlyMode && !_androidCanScanAnyMedia) {
      return const {};
    }
    final localDir = Directory(_localSyncPath);
    final dirExists = await localDir.exists();
    if (!dirExists && (!Platform.isAndroid || !_uploadOnlyMode)) {
      return const {};
    }

    final currentEntries = _entries;
    final visitedRelPaths = <String>{};
    final changedRelPaths = <String>{};

    try {
      final entitiesByPath = <String, FileSystemEntity>{};
      final dirsToVisit = dirExists ? <Directory>[localDir] : <Directory>[];

      while (dirsToVisit.isNotEmpty) {
        final currentDir = dirsToVisit.removeLast();
        try {
          await for (final entity in currentDir.list(followLinks: false)) {
            final name = p.basename(entity.path);
            if (GoogleDriveApiClient.isIgnoredSyncName(name)) {
              continue;
            }
            final rawRel = p.posix.joinAll(p.split(p.relative(entity.path, from: _localSyncPath)));
            final rel = (Platform.isAndroid && _uploadOnlyMode)
                ? '$androidAutoUploadTargetFolder/$rawRel'
                : rawRel;
            if (isPathOmitted(rel)) continue;
            if (entity is Directory) {
              dirsToVisit.add(entity);
              entitiesByPath[entity.path] = entity;
            } else if (entity is File) {
              entitiesByPath[entity.path] = entity;
            }
          }
        } catch (_) {}
      }

      // En Android, complementamos Directory.list() con MediaStore nativo (READ_MEDIA_IMAGES / READ_MEDIA_VIDEO)
      // para detectar vídeos/fotos recién guardados aunque la caché FUSE aún no los muestre.
      if (Platform.isAndroid && _uploadOnlyMode && !_useSimulatedCloud) {
        try {
          final recent = await const MethodChannel('cucu/android')
              .invokeListMethod<String>('getRecentMediaFiles', {'folderPath': localDir.path});
          if (recent != null) {
            for (final mediaPath in recent) {
              entitiesByPath.putIfAbsent(mediaPath, () => File(mediaPath));
            }
          }
        } catch (_) {}
      }

      final normalizedBase = _localSyncPath.startsWith('/sdcard/')
          ? '/storage/emulated/0/${_localSyncPath.substring('/sdcard/'.length)}'
          : _localSyncPath;

      for (final entity in entitiesByPath.values) {
        final name = p.basename(entity.path);
        if (GoogleDriveApiClient.isIgnoredSyncName(name)) {
          continue;
        }
        final entityNormPath = entity.path.startsWith('/sdcard/')
            ? '/storage/emulated/0/${entity.path.substring('/sdcard/'.length)}'
            : entity.path;
        final rawRel = p.posix.joinAll(p.split(p.relative(entityNormPath, from: normalizedBase)));
        if (rawRel.isEmpty || rawRel.startsWith('..')) continue;
        if (GoogleDriveApiClient.isIgnoredRelPath(rawRel)) continue;
        final rel = (Platform.isAndroid && _uploadOnlyMode)
            ? '$androidAutoUploadTargetFolder/$rawRel'
            : rawRel;
        if (_isRecentlyDeleted(rel)) continue;
        if (isPathOmitted(rel)) continue;

        visitedRelPaths.add(rel);

        // En Android, aplicar filtro independiente de fotos/vídeos (solo nuevos / desactivado)
        // y comprobar si ya fue subida históricamente (incluso si fue organizada en Drive).
        if (Platform.isAndroid && _uploadOnlyMode && entity is File) {
          final stat = await entity.stat();
          if (stat.type == FileSystemEntityType.notFound || stat.size <= 0) {
            continue;
          }
          if (shouldSkipAndroidCameraFile(rawRel, stat.modified)) {
            continue;
          }
          final history = _uploadedCameraHistory[rawRel];
          if (history != null) {
            final histSize = history['size'] as num?;
            final histRemoteSize = history['remoteSize'] as num?;
            if ((histSize != null && histSize.toInt() == stat.size) ||
                (histRemoteSize != null && histRemoteSize.toInt() == stat.size)) {
              continue;
            }
          }
        }

        final existing = currentEntries[rel];
        if (existing == null) {
          // Archivo o carpeta nuevo en disco que aún no está indexado
          changedRelPaths.add(rel);
          continue;
        }

        if (entity is File) {
          if (existing.isFolder) {
            changedRelPaths.add(rel);
            continue;
          }
          final stat = await entity.stat();
          if (stat.size != existing.size) {
            changedRelPaths.add(rel);
            continue;
          }
          final refDate = existing.localModifiedAt ?? existing.modifiedAt;
          if (stat.modified.difference(refDate).abs().inMilliseconds > 2000) {
            changedRelPaths.add(rel);
            continue;
          }
        } else if (entity is Directory) {
          if (!existing.isFolder) {
            changedRelPaths.add(rel);
            continue;
          }
        }
      }

      // En modo bidireccional (escritorio), comprobar si algún archivo local que estaba registrado fue eliminado
      if (!Platform.isAndroid || !_uploadOnlyMode) {
        for (final entry in currentEntries.values) {
          if (_isRecentlyDeleted(entry.relativePath)) continue;
          if (_shieldBlockedRemoteFolderPaths.contains(entry.relativePath)) continue;
          if (_shieldBlockedRemoteFilePaths.contains(entry.relativePath)) continue;
          if (isPathOmitted(entry.relativePath)) continue;
          if (!visitedRelPaths.contains(entry.relativePath)) {
            // El elemento existía en el índice pero ya no está en el árbol local
            changedRelPaths.add(entry.relativePath);
          }
        }
      }
    } catch (_) {}

    return changedRelPaths;
  }

  // --- Flujo específico de Android: solo subida de fotos de la cámara + explorador remoto completo ---

  /// Carga bajo demanda los hijos remotos directos de una carpeta de CucuDrive (sin descargar miles de archivos).
  /// Registra un archivo de `Subidas automáticas/` en el historial persistente anti-resubida
  /// para que, si el usuario lo borra o mueve en Google Drive, el móvil no vuelva a subirlo.
  bool _rememberUploadedCameraEntry(
    String relPath, {
    required int size,
    required DateTime modifiedAt,
  }) {
    final rawRel = extractLocalCameraRelPath(relPath);
    if (rawRel == null || rawRel.isEmpty) return false;
    final existing = _uploadedCameraHistory[rawRel];
    final existingSize = existing?['size'] as num?;
    if (existingSize != null && existingSize.toInt() == size) return false;
    _uploadedCameraHistory[rawRel] = {
      'size': size,
      'mtime': modifiedAt.millisecondsSinceEpoch,
      'uploadedAt': modifiedAt.toIso8601String(),
    };
    return true;
  }

  Future<void> ensureRemoteFolderChildrenLoaded(
    String folderRelPath, {
    bool force = false,
  }) async {
    final cleanRel = folderRelPath.replaceAll(RegExp(r'^/+|/+$'), '');
    if (isPathOmitted(cleanRel)) return;
    if (_loadingFolders.contains(cleanRel)) return;
    final backend = _activeBackend;
    if (backend == null) return;

    _loadingFolders.add(cleanRel);
    notifyListeners();

    try {
      final children = await backend.listFolderChildren(
        cleanRel,
        remoteRootFolderName: _remoteRootFolderName,
      );

      final currentChildPaths = children.map((c) => c.relativePath).toSet();

      // Conciliar: eliminar de _entries los elementos hijos directos que ya no existen en Drive
      final deletedSubfolders = <String>{};
      _entries.removeWhere((rel, entry) {
        if (rel == cleanRel) return false;
        final isDirectChild = cleanRel.isEmpty
            ? !rel.contains('/')
            : (rel.startsWith('$cleanRel/') && !rel.substring(cleanRel.length + 1).contains('/'));
        if (isDirectChild && !currentChildPaths.contains(rel)) {
          // Proteger subidas de cámara muy recientes (< 90 s) frente a la latencia de propagación de Drive
          final recentUp = _recentlyUploadedCameraIds[rel];
          if (recentUp != null &&
              DateTime.now().difference(recentUp.uploadedAt) < const Duration(seconds: 90)) {
            return false;
          }
          if (entry.isFolder) {
            deletedSubfolders.add(rel);
          } else {
            _rememberUploadedCameraEntry(rel, size: entry.size, modifiedAt: entry.modifiedAt);
          }
          return true;
        }
        return false;
      });
      if (deletedSubfolders.isNotEmpty) {
        _entries.removeWhere((rel, entry) {
          final isChildOfDeleted = deletedSubfolders.any((sf) => rel.startsWith('$sf/'));
          if (isChildOfDeleted && !entry.isFolder) {
            _rememberUploadedCameraEntry(rel, size: entry.size, modifiedAt: entry.modifiedAt);
          }
          return isChildOfDeleted;
        });
      }

      for (final item in children) {
        if (isPathOmitted(item.relativePath)) continue;
        final prev = _entries[item.relativePath];
        _entries[item.relativePath] = SyncEntry(
          relativePath: item.relativePath,
          name: item.name,
          isFolder: item.isFolder,
          size: item.size,
          modifiedAt: item.modifiedAt,
          status: SyncItemStatus.synced,
          driveFileId: item.id,
          localMd5: prev?.localMd5 ?? item.md5Checksum,
          remoteMd5: item.md5Checksum,
          syncedMd5: item.md5Checksum ?? prev?.syncedMd5,
          lastActionSummary: prev?.lastActionSummary ??
              (item.isFolder ? 'Carpeta en CucuDrive' : 'Archivo en la nube'),
          thumbnailLink: item.thumbnailLink ?? prev?.thumbnailLink,
        );
        if (!item.isFolder) {
          _rememberUploadedCameraEntry(
            item.relativePath,
            size: item.size,
            modifiedAt: item.modifiedAt,
          );
        }
      }
      _invalidateEntriesCache();
      _saveIndex(immediate: true);
      _lastError = null;
    } catch (e) {
      _lastError = '$e';
    } finally {
      _loadingFolders.remove(cleanRel);
      notifyListeners();
    }
  }

  /// Envía un archivo o carpeta a la papelera (en Google Drive y en disco local) y lo retira del índice.
  Future<void> trashEntry(SyncEntry entry) async {
    final backend = _activeBackend;
    if (backend == null) return;
    try {
      final relPath = entry.relativePath;
      _suppressInotifyBriefly();
      _recordRecentlyDeleted(relPath);
      _googleBackend?.clearUploadSession(relPath);

      // 1. Enviar a papelera de Google Drive si tiene id remoto
      if (entry.driveFileId != null && entry.driveFileId!.isNotEmpty) {
        try {
          await backend.trashRemoteItem(entry.driveFileId!);
        } catch (_) {
          // Si el archivo ya no existe en Drive (404/410), ignoramos el error remoto
        }
      }

      // 2. Eliminar localmente en ~/CucuDrive (en escritorio) para que no se vuelva a subir
      if (!Platform.isAndroid || !_uploadOnlyMode) {
        if (entry.isFolder) {
          final dir = Directory(p.joinAll([_localSyncPath, ...relPath.split('/')]));
          if (await dir.exists()) {
            try {
              await dir.delete(recursive: true);
            } catch (_) {}
          }
        } else {
          final file = File(p.joinAll([_localSyncPath, ...relPath.split('/')]));
          if (await file.exists()) {
            try {
              await file.delete();
            } catch (_) {}
          }
        }
      }

      // 3. Registrar archivos borrados de Subidas automáticas en el historial anti-resubida
      // y retirar del índice este elemento y todos sus descendientes si era una carpeta
      if (!entry.isFolder) {
        _rememberUploadedCameraEntry(relPath, size: entry.size, modifiedAt: entry.modifiedAt);
      }
      _entries.removeWhere((k, e) {
        final match = k == relPath || k.startsWith('$relPath/');
        if (match && !e.isFolder) {
          _rememberUploadedCameraEntry(k, size: e.size, modifiedAt: e.modifiedAt);
        }
        return match;
      });
      _invalidateEntriesCache();
      _saveIndex(immediate: true);

      _recordActivity(
        SyncActivityEvent(
          timestamp: DateTime.now(),
          kind: ActivityKind.deletedRemote,
          relativePath: relPath,
          detail: entry.isFolder ? 'Carpeta eliminada' : 'Archivo eliminado',
        ),
      );
      if (_useSimulatedCloud || _lastPageToken == '1' || _lastPageToken.isEmpty) {
        try {
          _lastPageToken = await backend.getStartPageToken();
        } catch (_) {}
      }
      notifyListeners();
    } catch (e) {
      _notices.add('No se pudo eliminar: $e');
    }
  }

  /// Devuelve las rutas relativas de todas las carpetas conocidas en el índice (empezando por `''` = raíz).
  List<String> listKnownFolderPaths() {
    final folders = <String>{''};
    for (final entry in _entries.values) {
      if (entry.isFolder) {
        folders.add(entry.relativePath);
      } else {
        final parent = p.posix.dirname(entry.relativePath);
        if (parent.isNotEmpty && parent != '.') {
          var cur = parent;
          while (cur.isNotEmpty && cur != '.') {
            folders.add(cur);
            final next = p.posix.dirname(cur);
            if (next == cur) break;
            cur = next;
          }
        }
      }
    }
    final sorted = folders.toList()
      ..sort((a, b) {
        if (a.isEmpty) return -1;
        if (b.isEmpty) return 1;
        return a.toLowerCase().compareTo(b.toLowerCase());
      });
    return sorted;
  }

  /// Devuelve la URL de Google Drive Web para un archivo o carpeta sincronizada
  /// (o para la carpeta raíz de CucuDrive si [entry] es `null`).
  Uri? driveWebUriForEntry(SyncEntry? entry) {
    if (entry == null) {
      final rootId = _activeBackend?.cachedRootFolderId;
      final cleanRoot = _remoteRootFolderName.trim();
      if (cleanRoot.isEmpty || cleanRoot == '/') {
        return Uri.parse('https://drive.google.com/drive/my-drive');
      }
      if (rootId != null && rootId.isNotEmpty && rootId != 'root' && rootId != 'simulated_root') {
        return Uri.parse('https://drive.google.com/drive/folders/$rootId');
      }
      return Uri.parse(
        'https://drive.google.com/drive/search?q=${Uri.encodeComponent(_remoteRootFolderName)}',
      );
    }
    final fileId = entry.driveFileId;
    if (fileId == null || fileId.isEmpty) return null;
    return entry.isFolder
        ? Uri.parse('https://drive.google.com/drive/folders/$fileId')
        : Uri.parse('https://drive.google.com/file/d/$fileId/view');
  }

  /// Crea o recupera el enlace compartido de Google Drive para [entry].
  Future<({String url, bool publicShared})> createOrGetShareLinkForEntry(
    SyncEntry entry, {
    bool allowEdit = false,
  }) async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('No hay conexión activa con Google Drive.');
    }
    final fileId = entry.driveFileId;
    if (fileId == null || fileId.isEmpty) {
      throw StateError('«${entry.name}» aún no tiene un ID sincronizado en Google Drive.');
    }
    final res = await backend.createOrGetShareLink(
      fileId,
      isFolder: entry.isFolder,
      allowEdit: allowEdit,
    );
    _log(
      '[COMPARTIR] Enlace obtenido para "${entry.relativePath}" '
      '(público=${res.publicShared}, editar=$allowEdit): ${res.url}',
    );
    return res;
  }

  /// Lista los permisos y enlaces compartidos activos de [entry] en Google Drive.
  Future<List<DrivePermissionItem>> listPermissionsForEntry(SyncEntry entry) async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('No hay conexión activa con Google Drive.');
    }
    final fileId = entry.driveFileId;
    if (fileId == null || fileId.isEmpty) {
      throw StateError('«${entry.name}» aún no tiene un ID sincronizado en Google Drive.');
    }
    return backend.listFilePermissions(fileId);
  }

  /// Revoca un permiso o enlace compartido concreto de [entry] en Google Drive.
  Future<void> revokePermissionForEntry({
    required SyncEntry entry,
    required String permissionId,
  }) async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('No hay conexión activa con Google Drive.');
    }
    final fileId = entry.driveFileId;
    if (fileId == null || fileId.isEmpty) {
      throw StateError('«${entry.name}» aún no tiene un ID sincronizado en Google Drive.');
    }
    await backend.deleteFilePermission(driveFileId: fileId, permissionId: permissionId);
    _log('[COMPARTIR] Permiso $permissionId revocado en "${entry.relativePath}".');
  }

  /// Lista las revisiones históricas conservadas por Google Drive (hasta 30 días o keepForever)
  /// para un archivo sincronizado.
  Future<List<DriveFileRevision>> listDriveFileRevisions(SyncEntry entry) async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('No hay conexión activa con Google Drive.');
    }
    if (entry.isFolder) {
      throw ArgumentError('Las carpetas no tienen historial de revisiones en Google Drive.');
    }
    final fileId = entry.driveFileId;
    if (fileId == null || fileId.isEmpty) {
      throw StateError('Este archivo aún no tiene un ID sincronizado en Google Drive.');
    }
    return backend.listFileRevisions(fileId);
  }

  /// Descarga una revisión histórica concreta de Google Drive en [targetFile] sin sobrescribir
  /// el archivo sincronizado actual.
  Future<File> downloadDriveFileRevision({
    required SyncEntry entry,
    required DriveFileRevision revision,
    required File targetFile,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('No hay conexión activa con Google Drive.');
    }
    final fileId = entry.driveFileId;
    if (fileId == null || fileId.isEmpty) {
      throw StateError('Este archivo aún no tiene un ID sincronizado en Google Drive.');
    }

    await backend.downloadFileRevision(
      driveFileId: fileId,
      revisionId: revision.id,
      targetFile: targetFile,
      expectedSize: revision.size > 0 ? revision.size : null,
      onProgress: onProgress,
    );

    _md5Cache.invalidate(targetFile.path);
    final downloadedMd5 = await _md5Cache.hashFile(targetFile);
    if (revision.md5Checksum != null &&
        revision.md5Checksum!.isNotEmpty &&
        downloadedMd5.toLowerCase() != revision.md5Checksum!.toLowerCase()) {
      try {
        await targetFile.delete();
      } catch (_) {}
      throw Exception(
        'Error de integridad al descargar la versión: MD5 ($downloadedMd5) ≠ Drive (${revision.md5Checksum}).',
      );
    }

    try {
      await targetFile.setLastModified(revision.modifiedAt.toLocal());
    } catch (_) {}

    final sz = (await targetFile.stat()).size;
    _recordActivity(
      SyncActivityEvent(
        timestamp: DateTime.now(),
        kind: ActivityKind.downloaded,
        relativePath: entry.relativePath,
        detail: 'Versión anterior descargada en "${p.basename(targetFile.path)}"',
        bytes: sz,
        md5: downloadedMd5,
      ),
    );
    _log(
      '[REVISIONES] Versión ${revision.id} de "${entry.relativePath}" descargada en ${targetFile.path}.',
    );
    notifyListeners();
    return targetFile;
  }

  /// Restaura una revisión histórica de Google Drive como la versión vigente del archivo
  /// (subiéndola de nuevo a Drive para conservar el historial y actualizando la copia local).
  Future<SyncEntry> restoreDriveFileRevision({
    required SyncEntry entry,
    required DriveFileRevision revision,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('No hay conexión activa con Google Drive.');
    }
    final fileId = entry.driveFileId;
    if (fileId == null || fileId.isEmpty) {
      throw StateError('Este archivo aún no tiene un ID sincronizado en Google Drive.');
    }

    final tmpDir = Directory(p.join(supportDir.path, 'tmp_revisions'));
    await tmpDir.create(recursive: true);
    final safeBase = entry.name.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    final tmpFile = File(
      p.join(tmpDir.path, 'restore_${DateTime.now().microsecondsSinceEpoch}_$safeBase'),
    );

    try {
      await backend.downloadFileRevision(
        driveFileId: fileId,
        revisionId: revision.id,
        targetFile: tmpFile,
        expectedSize: revision.size > 0 ? revision.size : null,
        onProgress: onProgress,
      );

      _md5Cache.invalidate(tmpFile.path);
      final downloadedMd5 = await _md5Cache.hashFile(tmpFile);
      if (revision.md5Checksum != null &&
          revision.md5Checksum!.isNotEmpty &&
          downloadedMd5.toLowerCase() != revision.md5Checksum!.toLowerCase()) {
        throw Exception(
          'Error de integridad al restaurar la versión: MD5 ($downloadedMd5) ≠ Drive (${revision.md5Checksum}).',
        );
      }

      // Subir la versión restaurada como nueva revisión actual en Google Drive
      final up = await backend.uploadFile(
        localFile: tmpFile,
        relativePath: entry.relativePath,
        existingDriveId: fileId,
        remoteRootFolderName: _remoteRootFolderName,
      );

      final hasLocalMirror = !Platform.isAndroid || !_uploadOnlyMode;
      if (hasLocalMirror) {
        _suppressInotifyForPath(entry.relativePath);
        final localFile = File(p.joinAll([_localSyncPath, ...entry.relativePath.split('/')]));
        await localFile.parent.create(recursive: true);
        await tmpFile.copy(localFile.path);
        try {
          await localFile.setLastModified(up.modifiedAt);
        } catch (_) {}
        _md5Cache.invalidate(localFile.path);
      }

      final restoredMd5 = up.md5Checksum ?? downloadedMd5;
      final updatedEntry = SyncEntry(
        relativePath: entry.relativePath,
        name: entry.name,
        isFolder: false,
        size: up.size,
        modifiedAt: up.modifiedAt,
        localModifiedAt: hasLocalMirror ? up.modifiedAt : entry.localModifiedAt,
        status: SyncItemStatus.synced,
        driveFileId: up.id,
        localMd5: hasLocalMirror ? restoredMd5 : entry.localMd5,
        remoteMd5: restoredMd5,
        syncedMd5: restoredMd5,
        lastActionSummary: 'Versión anterior restaurada desde Google Drive',
        thumbnailLink: entry.thumbnailLink,
      );
      _entries[entry.relativePath] = updatedEntry;
      _invalidateEntriesCache();
      _saveIndex(immediate: true);

      _recordActivity(
        SyncActivityEvent(
          timestamp: DateTime.now(),
          kind: ActivityKind.downloaded,
          relativePath: entry.relativePath,
          detail: 'Versión anterior de Google Drive restaurada (${revision.id})',
          bytes: up.size,
          md5: restoredMd5,
        ),
      );
      _log(
        '[REVISIONES] Restaurada versión ${revision.id} de "${entry.relativePath}" (${up.size} bytes).',
      );
      notifyListeners();
      return updatedEntry;
    } finally {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
    }
  }

  /// Renombra o mueve un archivo o carpeta (en Google Drive y, si aplica, en el disco local).
  Future<void> renameOrMoveEntry(SyncEntry entry, String newRelPath) async {
    final backend = _activeBackend;
    if (backend == null) {
      throw StateError('No hay conexión activa con Google Drive.');
    }
    final oldRel = entry.relativePath;
    final cleanNew = newRelPath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    if (cleanNew.isEmpty) {
      throw ArgumentError('El nombre o ruta de destino no puede estar vacío.');
    }
    final segments = cleanNew.split('/');
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..')) {
      throw ArgumentError('Ruta de destino no válida: $cleanNew');
    }
    if (cleanNew == oldRel) return;
    if (entry.isFolder && cleanNew.startsWith('$oldRel/')) {
      throw ArgumentError('No se puede mover una carpeta dentro de sí misma.');
    }
    if (_entries.containsKey(cleanNew)) {
      throw ArgumentError('Ya existe un elemento llamado "${p.posix.basename(cleanNew)}" en el destino.');
    }

    _suppressInotifyBriefly();
    _googleBackend?.clearUploadSession(oldRel);

    // 1. Mover / renombrar en Google Drive si tiene id remoto
    if (entry.driveFileId != null && entry.driveFileId!.isNotEmpty) {
      await backend.moveRemoteItem(
        driveFileId: entry.driveFileId!,
        newRelativePath: cleanNew,
        remoteRootFolderName: _remoteRootFolderName,
      );
    }

    // 2. Mover / renombrar localmente en escritorio (o modo bidireccional)
    if (!Platform.isAndroid || !_uploadOnlyMode) {
      final oldLocalPath = p.joinAll([_localSyncPath, ...oldRel.split('/')]);
      final newLocalPath = p.joinAll([_localSyncPath, ...cleanNew.split('/')]);
      final type = await FileSystemEntity.type(oldLocalPath, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        await Directory(p.dirname(newLocalPath)).create(recursive: true);
        if (type == FileSystemEntityType.directory) {
          await Directory(oldLocalPath).rename(newLocalPath);
        } else if (type == FileSystemEntityType.file) {
          await File(oldLocalPath).rename(newLocalPath);
        }
      }
    }

    // 3. Actualizar el índice en memoria (y todos los descendientes si es carpeta)
    String? remapDriveId(String? oldId, String updatedRel, bool isFolder) {
      if (oldId == null || oldId.isEmpty) return oldId;
      if (_useSimulatedCloud &&
          (oldId.startsWith('sim-file:') || oldId.startsWith('sim-dir:'))) {
        return '${isFolder ? 'sim-dir:' : 'sim-file:'}$updatedRel';
      }
      return oldId;
    }

    final oldParent = p.posix.dirname(oldRel);
    final newParent = p.posix.dirname(cleanNew);
    final isPureRename = oldParent == newParent;
    final actionText = isPureRename
        ? 'Renombrado a ${p.posix.basename(cleanNew)}'
        : 'Movido a ${newParent == '.' ? 'CucuDrive' : newParent}';

    final updatedEntries = <String, SyncEntry>{};
    final keysToRemove = <String>[];

    final movedRoot = SyncEntry(
      relativePath: cleanNew,
      name: p.posix.basename(cleanNew),
      isFolder: entry.isFolder,
      size: entry.size,
      modifiedAt: DateTime.now(),
      localModifiedAt: entry.localModifiedAt,
      status: entry.status,
      driveFileId: remapDriveId(entry.driveFileId, cleanNew, entry.isFolder),
      localMd5: entry.localMd5,
      remoteMd5: entry.remoteMd5,
      syncedMd5: entry.syncedMd5,
      savedByHashDeduplication: entry.savedByHashDeduplication,
      lastActionSummary: actionText,
      thumbnailLink: entry.thumbnailLink,
    );
    keysToRemove.add(oldRel);
    updatedEntries[cleanNew] = movedRoot;

    if (entry.isFolder) {
      final prefix = '$oldRel/';
      for (final kv in _entries.entries) {
        if (!kv.key.startsWith(prefix)) continue;
        final suffix = kv.key.substring(prefix.length);
        final childNewRel = '$cleanNew/$suffix';
        final child = kv.value;
        keysToRemove.add(kv.key);
        updatedEntries[childNewRel] = SyncEntry(
          relativePath: childNewRel,
          name: child.name,
          isFolder: child.isFolder,
          size: child.size,
          modifiedAt: child.modifiedAt,
          localModifiedAt: child.localModifiedAt,
          status: child.status,
          driveFileId: remapDriveId(child.driveFileId, childNewRel, child.isFolder),
          localMd5: child.localMd5,
          remoteMd5: child.remoteMd5,
          syncedMd5: child.syncedMd5,
          savedByHashDeduplication: child.savedByHashDeduplication,
          lastActionSummary: child.lastActionSummary,
          thumbnailLink: child.thumbnailLink,
        );
      }
    }

    for (final k in keysToRemove) {
      _entries.remove(k);
    }
    _entries.addAll(updatedEntries);
    _invalidateEntriesCache();
    _saveIndex(immediate: true);

    _recordActivity(
      SyncActivityEvent(
        timestamp: DateTime.now(),
        kind: ActivityKind.moved,
        relativePath: cleanNew,
        detail: actionText,
      ),
    );
    if (_useSimulatedCloud || _lastPageToken == '1' || _lastPageToken.isEmpty) {
      try {
        _lastPageToken = await backend.getStartPageToken();
      } catch (_) {}
    }
    notifyListeners();
  }

  /// Filtra entradas descendientes redundantes cuando su carpeta padre ya está incluida en [items].
  List<SyncEntry> _pruneRedundantDescendants(List<SyncEntry> items) {
    final folderPaths = items
        .where((e) => e.isFolder)
        .map((e) => e.relativePath)
        .toSet();
    return items.where((item) {
      for (final folder in folderPaths) {
        if (item.relativePath != folder && item.relativePath.startsWith('$folder/')) {
          return false;
        }
      }
      return true;
    }).toList();
  }

  /// Mueve varios archivos y/o carpetas a [targetFolderRelPath] (`''` = raíz).
  /// Devuelve cuántos elementos fueron movidos efectivamente.
  Future<int> moveEntries(List<SyncEntry> entries, String targetFolderRelPath) async {
    final cleanTarget = targetFolderRelPath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    final topLevel = _pruneRedundantDescendants(entries);
    var moved = 0;
    for (final entry in topLevel) {
      final current = _entries[entry.relativePath] ?? entry;
      final destRel = cleanTarget.isEmpty ? current.name : '$cleanTarget/${current.name}';
      if (destRel == current.relativePath) continue;
      if (current.isFolder && (cleanTarget == current.relativePath || cleanTarget.startsWith('${current.relativePath}/'))) {
        continue;
      }
      await renameOrMoveEntry(current, destRel);
      moved++;
    }
    return moved;
  }

  /// Envía varios archivos y/o carpetas a la papelera de forma segura.
  Future<int> trashEntries(
    List<SyncEntry> entries, {
    void Function(int processed, int total, SyncEntry current, int freedBytes)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final topLevel = _pruneRedundantDescendants(entries);
    final total = topLevel.length;
    var deleted = 0;
    var freedBytes = 0;
    for (final entry in topLevel) {
      if (isCancelled?.call() == true) break;
      final current = _entries[entry.relativePath] ?? entry;
      onProgress?.call(deleted, total, current, freedBytes);
      await trashEntry(current);
      deleted++;
      freedBytes += current.size > 0 ? current.size : 0;
      onProgress?.call(deleted, total, current, freedBytes);
    }
    return deleted;
  }

  /// Descarta manualmente un elemento con error de la lista y del índice.
  void dismissEntry(String relPath) {
    _entries.remove(relPath);
    _invalidateEntriesCache();
    _saveIndex(immediate: true);
    notifyListeners();
  }

  /// Permite inyectar o simular un error en tests unitarios.
  void recordSyncErrorForTests(Object e) {
    if (e is OAuthTokenExpiredException ||
        e.toString().contains('invalid_grant') ||
        e.toString().contains('OAuthTokenExpiredException')) {
      _isSessionExpired = true;
      _lastError =
          'Tu sesión de Google Drive ha caducado o el token ha sido revocado en Google Cloud. Vuelve a iniciar sesión desde la pestaña Cuenta.';
      _statusMessage = 'Sesión de Google Drive expirada';
    } else {
      _lastError = '$e';
      _statusMessage = 'Error de sincronización';
    }
    notifyListeners();
  }

  /// Limpia del índice todos los errores de elementos huérfanos que ya no existen en disco local.
  int clearOrphanErrors() {
    var removedCount = 0;
    _entries.removeWhere((path, entry) {
      if (entry.status != SyncItemStatus.error) return false;
      final fullPath = p.joinAll([_localSyncPath, ...path.split('/')]);
      final exists = FileSystemEntity.typeSync(fullPath, followLinks: false) !=
          FileSystemEntityType.notFound;
      if (!exists) {
        removedCount++;
        return true;
      }
      return false;
    });
    if (removedCount > 0) {
      _invalidateEntriesCache();
      _saveIndex(immediate: true);
      notifyListeners();
    }
    return removedCount;
  }

  Future<void> _refreshAndroidRemoteTree(DriveBackend backend) async {
    try {
      // 1. Cargar carpetas y archivos en la raíz de CucuDrive (<0.3s)
      await ensureRemoteFolderChildrenLoaded('', force: true);
      // 2. Cargar índice de Subidas automáticas y de la carpeta de este móvil (<0.3s)
      // Si _syncEnabled == false, solo listamos carpetas que YA existen en Drive para no crear
      // la carpeta por defecto del móvil antes de que el usuario elija su nombre.
      final hasAutoUploadRoot = _entries.containsKey(androidAutoUploadFolder);
      if (hasAutoUploadRoot || _syncEnabled) {
        await ensureRemoteFolderChildrenLoaded(androidAutoUploadFolder);
        if (androidAutoUploadTargetFolder != androidAutoUploadFolder) {
          final hasDeviceFolder = _entries.containsKey(androidAutoUploadTargetFolder);
          if (hasDeviceFolder || _syncEnabled) {
            await ensureRemoteFolderChildrenLoaded(androidAutoUploadTargetFolder);
          }
        }
      }

      _lastPageToken = await backend.getStartPageToken();
      _saveIndex(immediate: true);
      notifyListeners();
    } catch (e) {
      _lastError = '$e';
    }
  }

  Future<void> _checkAndroidCloudChangesQuickly(DriveBackend backend) async {
    try {
      if (_lastPageToken.isNotEmpty && _lastPageToken != '1' && _entries.isNotEmpty) {
        final res = await backend.checkChangesSince(_lastPageToken);
        if (!res.hasChanges) {
          return;
        }
        _lastPageToken = res.newPageToken;
      }

      await _refreshAndroidRemoteTree(backend);
    } catch (_) {}
  }

  Future<void> _syncAndroidUploadOnly({
    required DriveBackend backend,
    required String reason,
    bool isBackground = false,
  }) async {
    if (!isBackground) {
      _isSyncing = true;
      notifyListeners();
    }
    _lastError = null;

    var needFollowupSync = false;
    var pendingWifiForJob = false;
    var pendingRetryForJob = false;

    try {
      if (_entries.isNotEmpty && _statusMessage.contains('Conecta tu cuenta')) {
        _statusMessage = 'Al día · ${_entries.length} elementos';
      } else if (_entries.isEmpty && _statusMessage.contains('Conecta tu cuenta')) {
        _statusMessage = 'Conectado a Google Drive';
      }

      final onWifi = await _isAndroidOnWifi();
      final localDir = Directory(_localSyncPath);

      // 1. Asegurar que las carpetas remotas de CucuDrive estén presentes en _entries
      final hasRemoteFolders =
          _entries.values.any((e) => e.isFolder && e.relativePath != androidAutoUploadFolder);
      if (!hasRemoteFolders || _entries.isEmpty) {
        await _refreshAndroidRemoteTree(backend);
      } else {
        await _checkAndroidCloudChangesQuickly(backend);
        // Solo creamos/cargamos Subidas automáticas y la subcarpeta del móvil si ya existen
        // o si las subidas automáticas están activas.
        if (_syncEnabled || _entries.containsKey(androidAutoUploadFolder)) {
          await ensureRemoteFolderChildrenLoaded(androidAutoUploadFolder);
          if (androidAutoUploadTargetFolder != androidAutoUploadFolder &&
              (_syncEnabled || _entries.containsKey(androidAutoUploadTargetFolder))) {
            await ensureRemoteFolderChildrenLoaded(androidAutoUploadTargetFolder);
          }
        }
      }

      if (_entries.isNotEmpty && _statusMessage.contains('Conecta tu cuenta')) {
        _statusMessage = 'Al día · ${_entries.length} elementos';
        notifyListeners();
      }

      if (_accountEmail == 'Cuenta no vinculada' || _accountEmail.isEmpty) {
        try {
          final about = await backend.getAccountAbout();
          _accountEmail = about.email;
          _accountName = about.displayName;
          _storageUsedBytes = about.usedBytes;
          _storageTotalBytes = about.totalBytes;
          _storageTrashBytes = about.trashBytes;
        } catch (_) {}
      }

      // 2. Escaneo de la carpeta de cámara (/DCIM/Camera) combinando Directory y MediaStore nativo.
      // Si las subidas automáticas están desactivadas (_syncEnabled == false), no subimos nada:
      // solo dejamos el árbol remoto de Drive actualizado para explorar.
      if (!_syncEnabled) {
        _statusMessage = 'Subidas automáticas desactivadas';
        notifyListeners();
        return;
      }

      // Escaneamos siempre localmente (0 datos móviles) para detectar si quedan archivos pendientes
      // esperando Wi-Fi y programar el reintento automático cuando vuelva la red Wi-Fi.
      final isManual = reason.toLowerCase().contains('manual');
      final canScanLocal = _androidCanScanAnyMedia;
      final canUploadNow = !_wifiOnlyOnAndroid || onWifi || isManual;

      final pendingUploads = <File>[];
      if (canScanLocal) {
        final scan = await _collectAndroidCameraCandidateFiles(localDir);
        final candidateFiles = scan.files;
        final dateTakenByRel = scan.dateTakenByRel;

        // Si el usuario activó «Solo nuevos» antes de conceder permiso de archivos (o acaba
        // de conceder «Acceso total a archivos»), capturamos la línea base completa antes de subir.
        final needAllFilesUpgrade = _androidAllFilesGranted &&
            !_androidBaselineHadAllFiles &&
            (_androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew ||
                _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew);
        if (_androidPhotoBaselinePending || _androidVideoBaselinePending || needAllFilesUpgrade) {
          final needPhotos = (_androidPhotoBaselinePending || needAllFilesUpgrade) &&
              _androidPhotoUploadPolicy == AndroidMediaUploadPolicy.onlyNew;
          final needVideos = (_androidVideoBaselinePending || needAllFilesUpgrade) &&
              _androidVideoUploadPolicy == AndroidMediaUploadPolicy.onlyNew;
          if (needPhotos && _androidPhotoBaselinePending) {
            _androidPhotoUploadSince = _utcWholeSecond(DateTime.now());
          }
          if (needVideos && _androidVideoBaselinePending) {
            _androidVideoUploadSince = _utcWholeSecond(DateTime.now());
          }
          await _captureAndroidOnlyNewBaseline(
            photos: needPhotos,
            videos: needVideos,
            preloadedCandidates: candidateFiles,
          );
        }

        final normalizedBase = _normalizeAndroidPath(localDir.path);

        var historyUpdated = false;
        for (final entity in candidateFiles.values) {
          final rawRel = _androidRelativeCameraPath(entity.path, normalizedBase);
          if (rawRel.isEmpty || rawRel.startsWith('.')) continue;
          if (rawRel.split('/').any((seg) => seg.startsWith('.') || seg.endsWith('.cucutmp'))) {
            continue;
          }
          final rel = '$androidAutoUploadTargetFolder/$rawRel';
          final existing = _entries[rel] ?? _entries['$androidAutoUploadFolder/$rawRel'];
          final stat = await entity.stat();
          if (stat.type == FileSystemEntityType.notFound || stat.size <= 0) {
            continue;
          }

          // 0. Filtro independiente de fotos y vídeos (baseline + DATE_TAKEN + fecha nombre + mtime)
          final mediaDateTaken = dateTakenByRel[rawRel.toLowerCase()];
          if (shouldSkipAndroidCameraFile(
            rawRel,
            stat.modified,
            mediaDateTaken: mediaDateTaken,
          )) {
            continue;
          }

          // 1. Si ya está sincronizado actualmente en Google Drive bajo Subidas automáticas
          final isCurrentlySynced = existing != null &&
              existing.driveFileId != null &&
              existing.status == SyncItemStatus.synced &&
              existing.size == stat.size;
          if (isCurrentlySynced) {
            if (_rememberUploadedCameraEntry(rel, size: stat.size, modifiedAt: stat.modified)) {
              historyUpdated = true;
            }
            continue;
          }

          // 2. Si ya fue subido previamente según el historial persistente de la cámara
          // (incluso si el usuario borró o movió la foto en Google Drive a otra carpeta)
          // o si estaba presente al activar «Solo nuevos» (`baseline: true`).
          final history = _uploadedCameraHistory[rawRel];
          if (history != null) {
            if (history['baseline'] == true) {
              continue;
            }
            final histSize = history['size'] as num?;
            final histRemoteSize = history['remoteSize'] as num?;
            if ((histSize != null && histSize.toInt() == stat.size) ||
                (histRemoteSize != null && histRemoteSize.toInt() == stat.size)) {
              // Ya fue subida con este mismo tamaño: no volver a subir
              continue;
            }
          }

          pendingUploads.add(entity);
        }
        if (historyUpdated) {
          _saveIndex(immediate: true);
        }

        // Ordenar por fecha de modificación (las fotos y vídeos más antiguos primero)
        pendingUploads.sort((a, b) {
          try {
            return a.lastModifiedSync().compareTo(b.lastModifiedSync());
          } catch (_) {
            return a.path.compareTo(b.path);
          }
        });
      }

      // 3. Si hay archivos pendientes pero estamos sin Wi-Fi y «Solo con Wi-Fi» está activo:
      if (pendingUploads.isNotEmpty && !canUploadNow) {
        pendingWifiForJob = true;
        _statusMessage =
            '${pendingUploads.length} pendiente${pendingUploads.length > 1 ? 's' : ''} (esperando Wi-Fi)';
        _setAndroidTransferNotification(active: false);
        return;
      }

      // 3b. Si no hay fotos ni vídeos nuevos por subir:
      if (pendingUploads.isEmpty) {
        if (_wifiOnlyOnAndroid && !onWifi && !isManual) {
          _statusMessage = 'Al día (esperando Wi-Fi para fotos nuevas)';
        } else {
          _statusMessage = 'Al día · ${_entries.length} elementos';
        }
        _setAndroidTransferNotification(active: false);
        return;
      }

      // 4. Si hay fotos pendientes, activamos el progreso y las subimos
      _isSyncing = true;
      _syncProgress = 0.0;
      _batchTotalFiles = pendingUploads.length;
      _batchCompletedFiles = 0;
      var totalBytes = 0;
      for (final f in pendingUploads) {
        try {
          totalBytes += await f.length();
        } catch (_) {}
      }
      _batchTotalBytes = totalBytes;
      _batchTransferredBytes = 0;
      _transferPhaseStartedAt = DateTime.now();
      _statusMessage =
          'Subiendo ${pendingUploads.length} foto${pendingUploads.length > 1 ? 's' : ''} a CucuDrive…';
      _setAndroidTransferNotification(
        active: true,
        text: _statusMessage,
      );
      notifyListeners();

      final autoUploadFolder = await backend.ensureRemoteFolder(
        androidAutoUploadFolder,
        remoteRootFolderName: _remoteRootFolderName,
      );
      _entries[androidAutoUploadFolder] = SyncEntry(
        relativePath: androidAutoUploadFolder,
        name: androidAutoUploadFolder,
        isFolder: true,
        size: 0,
        modifiedAt: DateTime.now(),
        status: SyncItemStatus.synced,
        driveFileId: autoUploadFolder.id,
        lastActionSummary: 'Carpeta de subidas automáticas',
      );
      if (androidAutoUploadTargetFolder != androidAutoUploadFolder) {
        final deviceFolder = await backend.ensureRemoteFolder(
          androidAutoUploadTargetFolder,
          remoteRootFolderName: _remoteRootFolderName,
        );
        _entries[androidAutoUploadTargetFolder] = SyncEntry(
          relativePath: androidAutoUploadTargetFolder,
          name: p.posix.basename(androidAutoUploadTargetFolder),
          isFolder: true,
          size: 0,
          modifiedAt: DateTime.now(),
          status: SyncItemStatus.synced,
          driveFileId: deviceFolder.id,
          lastActionSummary: 'Carpeta de subidas automáticas de este móvil',
        );
      }

      final normalizedLocalBase = localDir.path.startsWith('/sdcard/')
          ? '/storage/emulated/0/${localDir.path.substring('/sdcard/'.length)}'
          : localDir.path;

      var completedBytes = 0;
      var stoppedForWifi = false;
      var failedCount = 0;
      for (final file in pendingUploads) {
        if (_isPaused) break;
        if (_wifiOnlyOnAndroid && !isManual && !await _isAndroidOnWifi()) {
          stoppedForWifi = true;
          break;
        }
        if (!await file.exists()) continue;
        final fileNormPath = file.path.startsWith('/sdcard/')
            ? '/storage/emulated/0/${file.path.substring('/sdcard/'.length)}'
            : file.path;
        final rawRel = p.posix.joinAll(p.split(p.relative(fileNormPath, from: normalizedLocalBase)));
        final relPath = '$androidAutoUploadTargetFolder/$rawRel';
        final name = p.basename(file.path);

        try {
          var stat = await file.stat();
          var sz = stat.size;

          // Esperar activamente hasta que la foto tenga contenido (> 0 bytes) y su tamaño se estabilice
          final now = DateTime.now();
          if (sz == 0 || now.difference(stat.modified).inSeconds.abs() <= 15) {
            for (var i = 0; i < 10; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 500));
              stat = await file.stat();
              final currentSz = stat.size;
              if (currentSz > 0 && currentSz == sz) {
                sz = currentSz;
                break;
              }
              sz = currentSz;
            }
            if (sz == 0) {
              needFollowupSync = true;
              continue;
            }
          }

          _currentTransferFile = name;
          _inFlightTransferPaths.add(relPath);
          _statusMessage = 'Subiendo $name…';
          _setAndroidTransferNotification(
            active: true,
            text: 'Subiendo (${_batchCompletedFiles + 1} de $_batchTotalFiles): $name',
          );
          notifyListeners();

          var lastNotifPct = -1;
          var lastNotifMs = 0;
          final RemoteDriveItem up;
          try {
            final knownDriveId = _entries[relPath]?.driveFileId ??
                _recentlyUploadedCameraIds[relPath]?.driveFileId;
            up = await backend.uploadFile(
              localFile: file,
              relativePath: relPath,
              existingDriveId: knownDriveId,
              remoteRootFolderName: _remoteRootFolderName,
              onProgress: (sent, _) {
                _batchTransferredBytes = completedBytes + sent;
                _syncProgress = _batchTotalBytes > 0
                    ? (_batchTransferredBytes / _batchTotalBytes).clamp(0.0, 1.0)
                    : 0.0;
                final pctInt = (_syncProgress * 100).round();
                final pct = pctInt.toString();
                final isFinalizing = sent >= sz;
                _statusMessage = isFinalizing
                    ? '100% · Verificando en Google Drive: $name…'
                    : '$pct% · Subiendo $name';

                final nowMs = DateTime.now().millisecondsSinceEpoch;
                if (pctInt - lastNotifPct >= 5 || nowMs - lastNotifMs >= 1000 || sent == sz) {
                  lastNotifPct = pctInt;
                  lastNotifMs = nowMs;
                  _setAndroidTransferNotification(
                    active: true,
                    text: isFinalizing
                        ? 'Verificando en Google Drive: $name'
                        : 'Subiendo ($pct% · ${_batchCompletedFiles + 1} de $_batchTotalFiles): $name',
                  );
                }
                notifyListeners();
              },
            );
          } finally {
            _inFlightTransferPaths.remove(relPath);
          }

          final actualSize = up.size > 0 ? up.size : sz;
          completedBytes += actualSize;
          _batchCompletedFiles++;
          _filesUploaded++;
          final md5Hex = up.md5Checksum ?? await _md5Cache.hashFile(file);

          final entry = SyncEntry(
            relativePath: relPath,
            name: name,
            isFolder: false,
            size: actualSize,
            modifiedAt: up.modifiedAt,
            status: SyncItemStatus.synced,
            driveFileId: up.id,
            localMd5: md5Hex,
            remoteMd5: md5Hex,
            syncedMd5: md5Hex,
            lastActionSummary: 'Subido automáticamente desde el móvil',
            thumbnailLink: up.thumbnailLink,
          );
          _entries[relPath] = entry;
          _recentlyUploadedCameraIds[relPath] = (
            driveFileId: up.id,
            uploadedAt: DateTime.now(),
          );
          _uploadedCameraHistory[rawRel] = {
            'size': sz,
            'remoteSize': actualSize,
            'mtime': stat.modified.millisecondsSinceEpoch,
            'uploadedAt': DateTime.now().toIso8601String(),
          };
          _invalidateEntriesCache();
          _recordActivity(
            SyncActivityEvent(
              timestamp: DateTime.now(),
              kind: ActivityKind.uploaded,
              relativePath: relPath,
              detail: 'Foto/vídeo subido desde la cámara',
              bytes: actualSize,
              md5: md5Hex,
            ),
          );
          _saveIndex(immediate: true);
          notifyListeners();
        } catch (fileErr) {
          if (fileErr is OAuthTokenExpiredException ||
              fileErr.toString().contains('invalid_grant') ||
              fileErr.toString().contains('OAuthTokenExpiredException')) {
            rethrow;
          }
          failedCount++;
          _log('[ANDROID UPLOAD ERROR] Falló $relPath: $fileErr (continuando con el resto de la cola)');
          _recordActivity(
            SyncActivityEvent(
              timestamp: DateTime.now(),
              kind: ActivityKind.error,
              relativePath: relPath,
              detail: 'No se pudo subir esta foto/vídeo (se reintentará): $fileErr',
            ),
          );
        }
      }
      _saveIndex(immediate: true);
      if (stoppedForWifi) {
        pendingWifiForJob = true;
        _lastError = null;
        _statusMessage = 'Pausado (esperando Wi-Fi para continuar subiendo fotos)';
      } else if (failedCount > 0 && _batchCompletedFiles == 0) {
        pendingRetryForJob = true;
        _lastError = 'No se pudieron subir $failedCount archivos de la cámara (se reintentará).';
        _statusMessage = 'Error parcial al subir fotos';
      } else {
        if (failedCount > 0) {
          pendingRetryForJob = true;
        }
        _lastError = null;
        _statusMessage =
            'Al día · $_batchCompletedFiles foto${_batchCompletedFiles > 1 ? 's' : ''} subida${_batchCompletedFiles > 1 ? 's' : ''}';
      }
    } catch (e) {
      if (e is OAuthTokenExpiredException ||
          e.toString().contains('invalid_grant') ||
          e.toString().contains('OAuthTokenExpiredException')) {
        _isSessionExpired = true;
        _lastError =
            'Tu sesión de Google Drive ha caducado o el token ha sido revocado en Google Cloud. Vuelve a iniciar sesión desde la pestaña Cuenta.';
        _statusMessage = 'Sesión de Google Drive expirada';
      } else {
        pendingRetryForJob = true;
        _lastError = '$e';
        _statusMessage = 'Error al subir fotos';
      }
    } finally {
      _syncInProgress = false;
      _isSyncing = false;
      _currentTransferFile = null;
      _inFlightTransferPaths.clear();
      final hasImmediateFollowup =
          (_pendingSyncAfterCurrent || _pendingFullSyncAfterCurrent || needFollowupSync) &&
              _syncEnabled &&
              !_isPaused;
      if (!hasImmediateFollowup) {
        _setAndroidTransferNotification(active: false);
        unawaited(
          _notifyAndroidSyncFinished(
            pendingWifi: pendingWifiForJob,
            pendingRetry: pendingRetryForJob,
          ),
        );
      }
      notifyListeners();
      if (hasImmediateFollowup) {
        _pendingSyncAfterCurrent = false;
        _pendingFullSyncAfterCurrent = false;
        Timer(const Duration(milliseconds: 2000), () {
          if (!_syncInProgress && !_isPaused) {
            synchronizeNow(reason: 'Fotos pendientes tras estabilización');
          } else {
            unawaited(
              _notifyAndroidSyncFinished(
                pendingWifi: pendingWifiForJob,
                pendingRetry: pendingRetryForJob,
              ),
            );
          }
        });
      }
    }
  }

  // --- Motor Principal: Escaneo, Comparación de MD5 y Sincronización Bidireccional (PC / Tests) ---

  Future<void> synchronizeNow({
    String reason = 'Sincronización manual',
    bool isBackground = false,
  }) async {
    if (_syncInProgress || _isPaused) {
      if (Platform.isAndroid && _isPaused) {
        unawaited(_notifyAndroidSyncFinished());
      }
      return;
    }
    _syncInProgress = true;
    try {
      if (Platform.isAndroid) {
        await refreshAndroidPermissions();
      }
      final backend = _activeBackend;
      if (backend == null) {
        _statusMessage = 'Configura tu cuenta de Google Drive para sincronizar';
        notifyListeners();
        if (Platform.isAndroid) {
          unawaited(_notifyAndroidSyncFinished());
        }
        return;
      }

      if (Platform.isAndroid && _uploadOnlyMode && !_useSimulatedCloud) {
        await _syncAndroidUploadOnly(backend: backend, reason: reason, isBackground: isBackground);
        return;
      }

      await _runFullSync(backend: backend, reason: reason, isBackground: isBackground);
    } finally {
      _syncInProgress = false;
    }
  }

  Future<void> _runFullSync({
    required DriveBackend backend,
    required String reason,
    bool isBackground = false,
  }) async {
    if (!isBackground) {
      _isSyncing = true;
      _statusMessage = 'Consultando índice de Google Drive…';
      notifyListeners();
    }

    _lastError = null;
    _syncProgress = 0.0;
    _batchTransferredBytes = 0;
    _batchTotalBytes = 0;
    _batchCompletedFiles = 0;
    _batchTotalFiles = 0;
    _currentSpeedBytesPerSec = 0.0;
    _estimatedRemaining = null;
    _currentTransferFile = null;
    _inFlightTransferPaths.clear();

    try {
      // 1. Obtener información de la cuenta y cuota
      final about = await backend.getAccountAbout();
      _accountEmail = about.email;
      _accountName = about.displayName;
      _storageUsedBytes = about.usedBytes;
      _storageTotalBytes = about.totalBytes;
      _storageTrashBytes = about.trashBytes;

      // Capturar el token ANTES de listRemoteTree para no perder cambios remotos
      // ocurridos mientras dura el listado o las subidas largas.
      String? preSyncPageToken;
      try {
        preSyncPageToken = await backend.getStartPageToken();
      } catch (_) {}

      // 2. Consultar primero el árbol remoto en Google Drive (con md5Checksum)
      //    para calcular en disco el MD5 local SOLO de los archivos que ya existen en la nube
      //    (deduplicación instantánea) y no perder 1 hora leyendo 167 GB de archivos nuevos
      //    antes de empezar a subirlos.
      if (!isBackground) {
        _statusMessage = 'Consultando índice de Google Drive…';
        notifyListeners();
      }
      final remoteTree = await backend.listRemoteTree(
        remoteRootFolderName: _remoteRootFolderName,
        omittedFolders: _omittedFolders,
        excludePatterns: _syncExcludePatterns,
      );

      // 3. Escanear árbol local (si en Android está activo "Solo con Wi-Fi" y estamos con datos,
      //    listamos CucuDrive igualmente pero posponemos la subida automática de cámara).
      final localDir = Directory(_localSyncPath);
      final onWifi = await _isAndroidOnWifi();
      final canScanLocalForAutoUpload =
          !Platform.isAndroid || (_androidStorageGranted && (!_wifiOnlyOnAndroid || onWifi));

      Map<String, _LocalScanItem> localTree = {};
      if (canScanLocalForAutoUpload) {
        try {
          if (!await localDir.exists()) {
            await localDir.create(recursive: true);
          }
          localTree = await _scanLocalTree(
            localDir,
            remoteTree: remoteTree,
            isBackground: isBackground,
          );
        } catch (e) {
          _log('[SYNC ERROR] Falló escaneo local: $e');
          _statusMessage = 'Error al escanear carpeta local ($e). Sincronización pospuesta por seguridad.';
          notifyListeners();
          return;
        }
      } else if (Platform.isAndroid && _uploadOnlyMode) {
        localTree[androidAutoUploadFolder] = _LocalScanItem(
          relativePath: androidAutoUploadFolder,
          localAbsolutePath: localDir.path,
          name: androidAutoUploadFolder,
          isFolder: true,
          size: 0,
          modifiedAt: DateTime.now(),
        );
      }

      // ESCUDO DE SEGURIDAD 1: Si el escaneo local está vacío pero el índice ya contenía archivos,
      // NUNCA debemos asumir que se ha borrado todo el disco (posible fallo de lectura o disco desconectado).
      final indexedFilesCount = _entries.values.where((e) => !e.isFolder).length;
      if (localTree.isEmpty && indexedFilesCount > 10 && !Platform.isAndroid) {
        _log('[ESCUDO DE SEGURIDAD] localTree vacío pero el índice tiene $indexedFilesCount archivos. Operación abortada por seguridad.');
        _statusMessage = 'Escaneo local vacío sospechoso ($indexedFilesCount archivos indexados). Sincronización detenida.';
        notifyListeners();
        return;
      }

      // ESCUDO DE SEGURIDAD 2: Si el árbol remoto de Google Drive devuelve 0 elementos
      // pero el índice previo tiene más de 10 elementos sincronizados, NUNCA debemos
      // asumir que se borró toda la nube (posible timeout, desvinculación o error de Google Drive).
      if (remoteTree.isEmpty && indexedFilesCount > 10) {
        _log('[ESCUDO DE SEGURIDAD] remoteTree vacío pero el índice tiene $indexedFilesCount archivos. Operación abortada por seguridad.');
        _statusMessage = 'Google Drive vacío sospechoso ($indexedFilesCount archivos indexados). Sincronización detenida.';
        notifyListeners();
        return;
      }

      // 4. Unir todas las rutas relativas conocidas (locales, remotas e índice previo)
      final allPaths = <String>{
        ...localTree.keys,
        ...remoteTree.keys,
        ..._entries.keys,
      }.toList()
        ..sort();

      // Pre-calcular el volumen total en bytes y número de archivos que realmente
      // necesitan transferencia (excluyendo los que ya tienen igual MD5).
      var plannedBytes = 0;
      var plannedFiles = 0;
      var plannedRemoteFileDeletions = 0;
      var plannedRemoteFolderDeletions = 0;
      var plannedLocalFileDeletions = 0;
      var plannedLocalFolderDeletions = 0;

      for (final relPath in allPaths) {
        if (relPath.isEmpty) continue;
        if (isPathOmitted(relPath)) continue;
        final local = localTree[relPath];
        final remote = remoteTree[relPath];
        final prev = _entries[relPath];
        if ((local != null && local.isFolder) || (remote != null && remote.isFolder)) {
          if (local == null && remote != null && !_uploadOnlyMode) {
            if (prev != null && prev.driveFileId != null) {
              plannedRemoteFolderDeletions++;
            }
          } else if (local != null && remote == null && !_uploadOnlyMode) {
            if (prev != null && prev.driveFileId != null) {
              plannedLocalFolderDeletions++;
            }
          }
          continue;
        }

        if (local != null && remote != null) {
          final localMd5 = (local.md5 ?? '').toLowerCase();
          final remoteMd5 = (remote.md5Checksum ?? '').toLowerCase();
          if (localMd5.isEmpty || localMd5 != remoteMd5) {
            final onlyRemoteChanged =
                prev != null && localMd5.isNotEmpty && prev.syncedMd5 == localMd5;
            plannedBytes += onlyRemoteChanged ? remote.size : local.size;
            plannedFiles++;
          }
        } else if (local != null && remote == null) {
          final localMd5 = (local.md5 ?? '').toLowerCase();
          final wasDeletedRemotely = !_uploadOnlyMode &&
              prev != null &&
              ((localMd5.isNotEmpty && prev.syncedMd5 == localMd5) ||
                  (prev.driveFileId != null && prev.status == SyncItemStatus.error));
          if (wasDeletedRemotely) {
            plannedLocalFileDeletions++;
          } else {
            plannedBytes += local.size;
            plannedFiles++;
          }
        } else if (local == null && remote != null && !_uploadOnlyMode) {
          final wasDeletedLocally = prev != null && prev.syncedMd5 != null;
          if (wasDeletedLocally) {
            plannedRemoteFileDeletions++;
          } else {
            plannedBytes += remote.size;
            plannedFiles++;
          }
        }
      }

      final plannedRemoteDeletions = plannedRemoteFileDeletions + plannedRemoteFolderDeletions;
      final plannedLocalDeletions = plannedLocalFileDeletions + plannedLocalFolderDeletions;

      // ESCUDO DE SEGURIDAD 3 (Circuit Breaker de borrado masivo):
      // Si más de 20 archivos o más del 10% del total indexado van a ser eliminados
      // en una única pasada, bloqueamos las eliminaciones para prevenir catástrofes accidentales.
      // Distinguimos entre archivos y carpetas para no bloquear borrados individuales legítimos
      // cuando solo se han eliminado carpetas vacías o viceversa.
      final indexedFoldersCount = _entries.values.where((e) => e.isFolder).length;
      final massFileDeletionLimit = indexedFilesCount > 50
          ? (indexedFilesCount * 0.10).clamp(20, 500).toInt()
          : 20;
      final massFolderDeletionLimit = indexedFoldersCount > 50
          ? (indexedFoldersCount * 0.10).clamp(20, 500).toInt()
          : 20;

      final isMassRemoteFileDeletion = plannedRemoteFileDeletions > massFileDeletionLimit;
      final isMassRemoteFolderDeletion = plannedRemoteFolderDeletions > massFolderDeletionLimit;
      final isMassLocalFileDeletion = plannedLocalFileDeletions > massFileDeletionLimit;
      final isMassLocalFolderDeletion = plannedLocalFolderDeletions > massFolderDeletionLimit;

      final isMassRemoteDeletion = isMassRemoteFileDeletion || isMassRemoteFolderDeletion;
      final isMassLocalDeletion = isMassLocalFileDeletion || isMassLocalFolderDeletion;

      final currentBlockedFolders = <String>{};
      final currentBlockedFiles = <String>{};

      final plannedShieldCount = (isMassRemoteFileDeletion ? plannedRemoteFileDeletions : 0) +
          (isMassRemoteFolderDeletion ? plannedRemoteFolderDeletions : 0) +
          (isMassLocalDeletion ? plannedLocalDeletions : 0);

      if (isMassRemoteDeletion || isMassLocalDeletion) {
        _log('[ESCUDO DE SEGURIDAD] Borrado masivo bloqueado: '
            'archivos remotos=$plannedRemoteFileDeletions (límite=$massFileDeletionLimit), '
            'carpetas remotas=$plannedRemoteFolderDeletions (límite=$massFolderDeletionLimit), '
            'locales=$plannedLocalDeletions. '
            'La sincronización continuará solo para subidas y descargas.');
        if (plannedShieldCount != _lastReportedShieldCount) {
          _lastReportedShieldCount = plannedShieldCount;
          _recordActivity(
            SyncActivityEvent(
              timestamp: DateTime.now(),
              kind: ActivityKind.conflictResolved,
              relativePath: '',
              detail: 'Escudo de seguridad: se bloquearon $plannedRemoteDeletions borrados en la nube y $plannedLocalDeletions en PC',
            ),
          );
        }
      } else {
        _lastReportedShieldCount = 0;
      }

      _batchTotalBytes = plannedBytes;
      _batchTotalFiles = plannedFiles;
      _batchTransferredBytes = 0;
      _batchCompletedFiles = 0;
      _transferPhaseStartedAt = DateTime.now();

      if (plannedFiles > 0) {
        _isSyncing = true;
        _statusMessage = 'Sincronizando $plannedFiles elemento${plannedFiles > 1 ? 's' : ''}…';
        notifyListeners();
      }
      var completedFilesBytes = 0;
      final concurrency = _useSimulatedCloud ? 1 : 6;
      final inFlightBytesByWorker = List<int>.filled(concurrency, 0);
      var lastUiProgressMs = 0;
      var lastAndroidNotifyMs = 0;

      void updateLiveProgress(
        int workerId,
        String fileName,
        int currentFileBytes, {
        bool forceNotify = false,
      }) {
        _currentTransferFile = fileName;
        inFlightBytesByWorker[workerId] = currentFileBytes;
        var inFlightSum = 0;
        for (var i = 0; i < concurrency; i++) {
          inFlightSum += inFlightBytesByWorker[i];
        }
        _batchTransferredBytes = completedFilesBytes + inFlightSum;
        if (_batchTotalBytes > 0) {
          _syncProgress = (_batchTransferredBytes / _batchTotalBytes).clamp(0.0, 1.0);
        } else if (_batchTotalFiles > 0) {
          _syncProgress = (_batchCompletedFiles / _batchTotalFiles).clamp(0.0, 1.0);
        }
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final elapsedMs = nowMs - _transferPhaseStartedAt!.millisecondsSinceEpoch;
        if (elapsedMs > 250 && _batchTransferredBytes > 0) {
          _currentSpeedBytesPerSec = (_batchTransferredBytes * 1000.0) / elapsedMs;
          final remainingBytes =
              (_batchTotalBytes - _batchTransferredBytes).clamp(0, _batchTotalBytes);
          if (_currentSpeedBytesPerSec > 0) {
            _estimatedRemaining = Duration(
              seconds: (remainingBytes / _currentSpeedBytesPerSec).round(),
            );
          }
        }
        if (forceNotify || nowMs - lastUiProgressMs >= 180) {
          lastUiProgressMs = nowMs;
          final pct = (_syncProgress * 100).toStringAsFixed(1);
          final isFinalizing = _batchTransferredBytes >= _batchTotalBytes && _batchTotalBytes > 0;
          final etaStr = isFinalizing
              ? ' · Procesando en la nube…'
              : (_estimatedRemaining != null ? ' · Quedan ${formatEta(_estimatedRemaining)}' : '');
          final action = isFinalizing ? 'Verificando en Google Drive' : 'Sincronizando';
          _statusMessage = '$pct% · $action: $fileName$etaStr';
          notifyListeners();

          if (forceNotify || nowMs - lastAndroidNotifyMs >= 1000) {
            lastAndroidNotifyMs = nowMs;
            _setAndroidTransferNotification(
              active: true,
              text: isFinalizing
                  ? 'Verificando en Google Drive: $fileName'
                  : 'Subiendo ($pct% · ${_batchCompletedFiles + 1} de $_batchTotalFiles): $fileName',
            );
          }
        }
      }

      final nextEntries = <String, SyncEntry>{};
      var skippedThisRun = 0;
      var bytesSavedThisRun = 0;
      var uploadedThisRun = 0;
      var downloadedThisRun = 0;
      final fileTasks = <Future<void> Function(int workerId)>[];
      final emptyFolderTasks = <Future<void> Function(int workerId)>[];
      var lastPrepReportMs = 0;

      // Pre-calcular en una sola pasada O(N) qué carpetas remotas tienen algún descendiente
      // que debe conservarse/descargarse (evita coste O(N²) con miles de archivos/carpetas).
      final foldersWithKeptRemoteDescendants = <String>{};
      for (final kv in remoteTree.entries) {
        final k = kv.key;
        final childItem = kv.value;
        final bool kept;
        if (localTree.containsKey(k)) {
          kept = true;
        } else {
          final childPrev = _entries[k];
          if (childItem.isFolder) {
            final childWasKnown = childPrev != null &&
                (childPrev.driveFileId != null || childPrev.status == SyncItemStatus.synced);
            kept = !childWasKnown || isMassRemoteFolderDeletion;
          } else {
            final childWasDeletedLocally = childPrev != null && childPrev.syncedMd5 != null;
            kept = !childWasDeletedLocally || isMassRemoteFileDeletion;
          }
        }
        if (kept) {
          var slash = k.lastIndexOf('/');
          while (slash > 0) {
            final ancestor = k.substring(0, slash);
            if (!foldersWithKeptRemoteDescendants.add(ancestor)) break;
            slash = ancestor.lastIndexOf('/');
          }
        }
      }

      for (var pathIdx = 0; pathIdx < allPaths.length; pathIdx++) {
        final relPath = allPaths[pathIdx];
        if (relPath.isEmpty) continue;
        if (isPathOmitted(relPath)) continue;

        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - lastPrepReportMs >= 200 && allPaths.length > 50) {
          lastPrepReportMs = nowMs;
          final pct = ((pathIdx / allPaths.length) * 100).toStringAsFixed(0);
          _statusMessage =
              'Preparando sincronización ($pct% · $pathIdx de ${allPaths.length})…';
          notifyListeners();
        }
        final local = localTree[relPath];
        final remote = remoteTree[relPath];
        final prev = _entries[relPath];

        // --- CASO 0: El elemento NO existe en disco local NI en Google Drive ---
        // Si estaba en el índice (por ejemplo con error de una descarga fallida porque
        // el usuario eliminó la foto en la web de Google Drive), lo retiramos definitivamente
        // de nextEntries y de _entries para que el error no se quede atascado eternamente.
        if (local == null && remote == null) {
          nextEntries.remove(relPath);
          _entries.remove(relPath);
          _invalidateEntriesCache();
          continue;
        }

        try {
          // --- CASO A: Es una carpeta (o colisión archivo <-> carpeta) ---
          if ((local != null && local.isFolder) || (remote != null && remote.isFolder)) {
            if (local != null && remote != null) {
              if (local.isFolder != remote.isFolder) {
                // Colisión de tipo (archivo en un lado, carpeta en el otro):
                // Renombramos la copia local para preservarla sin entrar en bucle infinito.
                final stamp = _formatConflictTimestamp(DateTime.now());
                final conflictRel = _uniqueLocalConflictRelPath(relPath, 'conflicto tipo PC $stamp');
                final conflictAbs = p.joinAll([_localSyncPath, ...conflictRel.split('/')]);
                _suppressInotifyForPath(relPath);
                _suppressInotifyForPath(conflictRel);
                try {
                  if (local.isFolder) {
                    await Directory(local.localAbsolutePath).rename(conflictAbs);
                  } else {
                    await File(local.localAbsolutePath).rename(conflictAbs);
                  }
                  _recordActivity(
                    SyncActivityEvent(
                      timestamp: DateTime.now(),
                      kind: ActivityKind.conflictResolved,
                      relativePath: relPath,
                      detail: 'Colisión archivo/carpeta: versión local renombrada a "$conflictRel"',
                    ),
                  );
                } catch (_) {}

                if (remote.isFolder) {
                  final dir = Directory(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                  await dir.create(recursive: true);
                  nextEntries[relPath] = SyncEntry(
                    relativePath: relPath,
                    name: remote.name,
                    isFolder: true,
                    size: 0,
                    modifiedAt: remote.modifiedAt,
                    localModifiedAt: remote.modifiedAt,
                    status: SyncItemStatus.conflict,
                    driveFileId: remote.id,
                    lastActionSummary: 'Conflicto tipo resuelto (carpeta remota restaurada)',
                  );
                } else {
                  _pendingFullSyncAfterCurrent = true;
                }
                continue;
              }
              nextEntries[relPath] = SyncEntry(
                relativePath: relPath,
                name: local.name,
                isFolder: true,
                size: 0,
                modifiedAt: local.modifiedAt,
                localModifiedAt: local.modifiedAt,
                status: SyncItemStatus.synced,
                driveFileId: remote.id,
                lastActionSummary: 'Carpeta vinculada en PC y nube',
              );
            } else if (local != null && remote == null) {
              final wasRecentlyDeleted = _isRecentlyDeleted(relPath);
              if (wasRecentlyDeleted) {
                // Fue eliminada recientemente: garantizar que no quede residuo local y no recrear en la nube
                final dir = Directory(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                if (await dir.exists()) {
                  _suppressInotifyBriefly();
                  try {
                    await dir.delete(recursive: true);
                  } catch (_) {}
                }
                nextEntries.remove(relPath);
                _entries.remove(relPath);
                _invalidateEntriesCache();
                continue;
              }

              if (prev != null && prev.driveFileId != null) {
                if (isMassLocalFolderDeletion) {
                  // Escudo de seguridad activo: proteger la carpeta local
                  nextEntries[relPath] = prev;
                  continue;
                }
                // Fue borrada en la nube -> si está vacía localmente la quitamos
                _recordRecentlyDeleted(relPath);
                final dir = Directory(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                if (await dir.exists()) {
                  final children = await dir.list().toList();
                  if (children.isEmpty) {
                    _suppressInotifyBriefly();
                    try {
                      await dir.delete(recursive: true);
                    } catch (_) {}
                  }
                }
                nextEntries.remove(relPath);
                _entries.remove(relPath);
                _invalidateEntriesCache();
              } else {
                // Carpeta nueva en el PC: si tiene archivos dentro, uploadFile ya crea la ruta
                // bajo demanda en paralelo sin bloquear el inicio de la subida.
                nextEntries[relPath] = SyncEntry(
                  relativePath: relPath,
                  name: local.name,
                  isFolder: true,
                  size: 0,
                  modifiedAt: local.modifiedAt,
                  localModifiedAt: local.modifiedAt,
                  status: SyncItemStatus.synced,
                  lastActionSummary: 'Carpeta en CucuDrive',
                );
                final hasChildren = (pathIdx + 1 < allPaths.length) &&
                    allPaths[pathIdx + 1].startsWith('$relPath/');
                if (!hasChildren) {
                  emptyFolderTasks.add((int _) async {
                    if (isPathOmitted(relPath)) return;
                    try {
                      final created = await backend.ensureRemoteFolder(
                        relPath,
                        remoteRootFolderName: _remoteRootFolderName,
                      );
                      remoteTree[relPath] = created;
                      final updated = SyncEntry(
                        relativePath: relPath,
                        name: local.name,
                        isFolder: true,
                        size: 0,
                        modifiedAt: local.modifiedAt,
                        localModifiedAt: local.modifiedAt,
                        status: SyncItemStatus.synced,
                        driveFileId: created.id,
                        lastActionSummary: 'Carpeta creada en la nube',
                      );
                      nextEntries[relPath] = updated;
                      _entries[relPath] = updated;
                      _invalidateEntriesCache();
                    } catch (_) {}
                  });
                }
              }
            } else if (local == null && remote != null) {
              final wasRecentlyDeleted = _isRecentlyDeleted(relPath);
              if (wasRecentlyDeleted) {
                // Fue eliminada recientemente: asegurar que quede en papelera en la nube y no recrear en el PC
                emptyFolderTasks.add((int _) async {
                  if (isPathOmitted(relPath)) return;
                  try {
                    await backend.trashRemoteItem(remote.id);
                  } catch (_) {}
                });
                nextEntries.remove(relPath);
                _entries.remove(relPath);
                _invalidateEntriesCache();
                continue;
              }

              if (_uploadOnlyMode) {
                // En Android mostramos también todas las carpetas que existen en CucuDrive
                nextEntries[relPath] = SyncEntry(
                  relativePath: relPath,
                  name: remote.name,
                  isFolder: true,
                  size: 0,
                  modifiedAt: remote.modifiedAt,
                  localModifiedAt: remote.modifiedAt,
                  status: SyncItemStatus.synced,
                  driveFileId: remote.id,
                  lastActionSummary: 'Carpeta en CucuDrive',
                );
              } else if (prev != null &&
                  (prev.driveFileId != null || prev.status == SyncItemStatus.synced) &&
                  relPath != androidAutoUploadFolder &&
                  !isPathOmitted(relPath)) {
                // Consulta O(1) sobre el conjunto precalculado de ancestros con descendientes
                // remotos que se conservan o descargan (archivos nuevos en Drive o protegidos por escudo).
                final hasKeptRemoteDescendant = foldersWithKeptRemoteDescendants.contains(relPath);

                if (!hasKeptRemoteDescendant) {
                  if (isMassRemoteFolderDeletion) {
                    // Escudo de seguridad activo: proteger la carpeta en la nube
                    nextEntries[relPath] = prev;
                    currentBlockedFolders.add(relPath);
                    continue;
                  }
                  // Fue borrada en el PC (junto con sus archivos si los tenía) -> enviar a papelera en Drive
                  _recordRecentlyDeleted(relPath);
                  emptyFolderTasks.add((int _) async {
                    if (isPathOmitted(relPath)) return;
                    try {
                      await backend.trashRemoteItem(remote.id);
                    } catch (_) {}
                  });
                  nextEntries.remove(relPath);
                  _entries.remove(relPath);
                  _invalidateEntriesCache();
                } else {
                  // Tiene archivos nuevos/protegidos en la nube -> recrear localmente para descargarlos
                  _suppressInotifyForPath(relPath);
                  final dir = Directory(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                  await dir.create(recursive: true);
                  nextEntries[relPath] = SyncEntry(
                    relativePath: relPath,
                    name: remote.name,
                    isFolder: true,
                    size: 0,
                    modifiedAt: remote.modifiedAt,
                    localModifiedAt: remote.modifiedAt,
                    status: SyncItemStatus.synced,
                    driveFileId: remote.id,
                    lastActionSummary: 'Carpeta en CucuDrive',
                  );
                }
              } else {
                // Carpeta nueva, omitida o del sistema -> crear localmente
                if (!isPathOmitted(relPath)) {
                  _suppressInotifyForPath(relPath);
                  final dir = Directory(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                  await dir.create(recursive: true);
                }
                nextEntries[relPath] = SyncEntry(
                  relativePath: relPath,
                  name: remote.name,
                  isFolder: true,
                  size: 0,
                  modifiedAt: remote.modifiedAt,
                  localModifiedAt: remote.modifiedAt,
                  status: SyncItemStatus.synced,
                  driveFileId: remote.id,
                  lastActionSummary: isPathOmitted(relPath) ? 'Carpeta omitida' : 'Carpeta en CucuDrive',
                );
              }
            }
            continue;
          }

          // --- CASO B: El archivo existe TANTO en el PC (~/CucuDrive) COMO en la nube ---
          if (local != null && remote != null) {
            var localMd5 = (local.md5 ?? '').toLowerCase();
            final remoteMd5 = (remote.md5Checksum ?? '').toLowerCase();

            if (localMd5.isEmpty && prev != null && prev.localMd5 != null) {
              localMd5 = prev.localMd5!.toLowerCase();
            }

            if (localMd5.isNotEmpty && localMd5 == remoteMd5) {
              // ¡Tienen exactamente el mismo hash MD5!
              final wasAlreadySyncedWithSameHash = prev != null && prev.syncedMd5 == localMd5;

              if (!wasAlreadySyncedWithSameHash) {
                // Se añadió una carpeta/archivo que YA existía en la nube con idéntico contenido:
                // NO lo subimos ni lo descargamos; ahorramos tiempo y ancho de banda.
                skippedThisRun++;
                bytesSavedThisRun += local.size;
                _filesSkippedByHash++;
                _bytesSavedByHash += local.size;

                _recordActivity(
                  SyncActivityEvent(
                    timestamp: DateTime.now(),
                    kind: ActivityKind.skippedSameHash,
                    relativePath: relPath,
                    detail:
                        'Ya existe en la nube con idéntico MD5 (${localMd5.substring(0, 8)}…). Omitida subida.',
                    bytes: local.size,
                    md5: localMd5,
                  ),
                );
              }

              nextEntries[relPath] = SyncEntry(
                relativePath: relPath,
                name: local.name,
                isFolder: false,
                size: local.size,
                modifiedAt: local.modifiedAt,
                localModifiedAt: local.modifiedAt,
                status: (!wasAlreadySyncedWithSameHash || (prev.savedByHashDeduplication))
                    ? SyncItemStatus.skippedSameHash
                    : SyncItemStatus.synced,
                driveFileId: remote.id,
                localMd5: localMd5,
                remoteMd5: remoteMd5,
                syncedMd5: localMd5,
                savedByHashDeduplication:
                    !wasAlreadySyncedWithSameHash || (prev.savedByHashDeduplication),
                lastActionSummary:
                    'MD5 idéntico en PC y nube (${localMd5.substring(0, 8)}) · Sin resubir',
              );
              continue;
            }
          }

          // --- CASO D (modo solo subida Android): archivo solo en la nube ---
          if (local == null && remote != null && _uploadOnlyMode) {
            nextEntries[relPath] = SyncEntry(
              relativePath: relPath,
              name: remote.name,
              isFolder: false,
              size: remote.size,
              modifiedAt: remote.modifiedAt,
              localModifiedAt: prev?.localModifiedAt,
              status: SyncItemStatus.synced,
              driveFileId: remote.id,
              localMd5: remote.md5Checksum,
              remoteMd5: remote.md5Checksum,
              syncedMd5: remote.md5Checksum,
              lastActionSummary: 'Disponible en CucuDrive',
            );
            continue;
          }

          // Preservar en el índice el hash MD5 local ya calculado para que, si se cierra
          // la aplicación a mitad de subir miles de archivos, el siguiente arranque sea instantáneo.
          if (local != null) {
            nextEntries[relPath] = SyncEntry(
              relativePath: relPath,
              name: local.name,
              isFolder: false,
              size: local.size,
              modifiedAt: local.modifiedAt,
              localModifiedAt: local.modifiedAt,
              status: prev?.status ?? SyncItemStatus.pendingLocal,
              driveFileId: remote?.id ?? prev?.driveFileId,
              localMd5: local.md5,
              remoteMd5: remote?.md5Checksum ?? prev?.remoteMd5,
              syncedMd5: prev?.syncedMd5,
              lastActionSummary: prev?.lastActionSummary ?? 'En cola de sincronización',
            );
          } else if (remote != null) {
            nextEntries[relPath] = SyncEntry(
              relativePath: relPath,
              name: remote.name,
              isFolder: false,
              size: remote.size,
              modifiedAt: remote.modifiedAt,
              localModifiedAt: prev?.localModifiedAt,
              status: prev?.status ?? SyncItemStatus.pendingRemote,
              driveFileId: remote.id,
              localMd5: prev?.localMd5,
              remoteMd5: remote.md5Checksum,
              syncedMd5: prev?.syncedMd5,
              lastActionSummary: prev?.lastActionSummary ?? 'Pendiente de descarga',
            );
          }

          if (local == null && remote != null && !_uploadOnlyMode) {
            final wasDeletedLocally = prev != null && prev.syncedMd5 != null;
            if (wasDeletedLocally && isMassRemoteFileDeletion) {
              nextEntries[relPath] = prev;
              currentBlockedFiles.add(relPath);
              continue;
            }
          }

          // Encolar tarea de red/disco para ejecución concurrente por el pool de workers
          fileTasks.add((int workerId) async {
            if (isPathOmitted(relPath)) return;
            _inFlightTransferPaths.add(relPath);
            try {
              if (local != null && remote != null) {
                var localMd5 = (local.md5 ?? '').toLowerCase();
                if (localMd5.isEmpty) {
                  localMd5 = await _md5Cache.hashFile(File(local.localAbsolutePath));
                }
                final remoteMd5 = (remote.md5Checksum ?? '').toLowerCase();
                final isInterruptedRemoteStub = remote.size == 0 && local.size > 0;
                final onlyLocalChanged =
                    isInterruptedRemoteStub || (prev != null && prev.syncedMd5 == remoteMd5);
                final onlyRemoteChanged =
                    !isInterruptedRemoteStub && prev != null && localMd5.isNotEmpty && prev.syncedMd5 == localMd5;

                if (onlyLocalChanged) {
                  updateLiveProgress(workerId, local.name, 0);
                  final localFile = File(local.localAbsolutePath);
                  final up = await backend.uploadFile(
                    localFile: localFile,
                    relativePath: relPath,
                    existingDriveId: remote.id,
                    remoteRootFolderName: _remoteRootFolderName,
                    skipRemoteExistenceCheck: true,
                    onProgress: (sent, _) => updateLiveProgress(workerId, local.name, sent),
                  );
                  inFlightBytesByWorker[workerId] = 0;
                  completedFilesBytes += local.size;
                  _batchCompletedFiles++;
                  uploadedThisRun++;
                  _filesUploaded++;
                  updateLiveProgress(workerId, local.name, 0, forceNotify: true);

                  _recordActivity(
                    SyncActivityEvent(
                      timestamp: DateTime.now(),
                      kind: ActivityKind.uploaded,
                      relativePath: relPath,
                      detail: 'Cambio en PC subido a la nube (MD5 ${localMd5.substring(0, 8)}…)',
                      bytes: local.size,
                      md5: localMd5,
                    ),
                  );

                  final postStat = await localFile.stat();
                  final changedDuringUpload = postStat.size != local.size ||
                      postStat.modified.difference(local.modifiedAt).abs().inMilliseconds >= 2000;
                  if (changedDuringUpload) {
                    _log('[UPLOAD] El archivo $relPath cambió en disco durante la subida; reencolando nueva versión.');
                    _pendingLocalEvents.add(relPath);
                    _pendingSyncAfterCurrent = true;
                  }
                  final uploadedSize = up.size > 0 ? up.size : local.size;
                  final entry = SyncEntry(
                    relativePath: relPath,
                    name: local.name,
                    isFolder: false,
                    size: uploadedSize,
                    modifiedAt: local.modifiedAt,
                    localModifiedAt: local.modifiedAt,
                    status: SyncItemStatus.synced,
                    driveFileId: up.id,
                    localMd5: up.md5Checksum ?? localMd5,
                    remoteMd5: up.md5Checksum ?? localMd5,
                    syncedMd5: up.md5Checksum ?? localMd5,
                    lastActionSummary: 'Actualizado desde el PC a la nube',
                  );
                  nextEntries[relPath] = entry;
                  _entries[relPath] = entry;
                  final parentRel = p.posix.dirname(relPath);
                  if (parentRel != '.' && parentRel.isNotEmpty && up.parentId != null) {
                    final parentEntry = nextEntries[parentRel];
                    if (parentEntry != null &&
                        parentEntry.isFolder &&
                        (parentEntry.driveFileId == null || parentEntry.driveFileId!.isEmpty)) {
                      final linkedParent = parentEntry.copyWith(driveFileId: up.parentId);
                      nextEntries[parentRel] = linkedParent;
                      _entries[parentRel] = linkedParent;
                    }
                  }
                  _invalidateEntriesCache();
                  _saveIndex(immediate: false);
                } else if (onlyRemoteChanged) {
                  updateLiveProgress(workerId, remote.name, 0);
                  _suppressInotifyForPath(relPath);
                  final targetFile = File(local.localAbsolutePath);
                  await backend.downloadFile(
                    driveFileId: remote.id,
                    targetFile: targetFile,
                    expectedSize: remote.size,
                    onProgress: (rec, _) => updateLiveProgress(workerId, remote.name, rec),
                  );
                  if (isPathOmitted(relPath)) {
                    try {
                      await targetFile.delete();
                    } catch (_) {}
                    return;
                  }
                  try {
                    await targetFile.setLastModified(remote.modifiedAt);
                  } catch (_) {}
                  inFlightBytesByWorker[workerId] = 0;
                  completedFilesBytes += remote.size;
                  _batchCompletedFiles++;
                  _md5Cache.invalidate(targetFile.path);
                  final newMd5 = await _md5Cache.hashFile(targetFile);
                  if (remote.md5Checksum != null &&
                      remote.md5Checksum!.isNotEmpty &&
                      newMd5.toLowerCase() != remote.md5Checksum!.toLowerCase()) {
                    try {
                      await targetFile.delete();
                    } catch (_) {}
                    throw Exception(
                      'Error de integridad: el hash MD5 descargado ($newMd5) no coincide con Google Drive (${remote.md5Checksum})',
                    );
                  }
                  downloadedThisRun++;
                  _filesDownloaded++;
                  updateLiveProgress(workerId, remote.name, 0, forceNotify: true);

                  _recordActivity(
                    SyncActivityEvent(
                      timestamp: DateTime.now(),
                      kind: ActivityKind.downloaded,
                      relativePath: relPath,
                      detail:
                          'Cambio en la nube descargado al PC (MD5 ${newMd5.substring(0, 8)}…)',
                      bytes: remote.size,
                      md5: newMd5,
                    ),
                  );

                  final entry = SyncEntry(
                    relativePath: relPath,
                    name: remote.name,
                    isFolder: false,
                    size: remote.size,
                    modifiedAt: remote.modifiedAt,
                    localModifiedAt: remote.modifiedAt,
                    status: SyncItemStatus.synced,
                    driveFileId: remote.id,
                    localMd5: newMd5,
                    remoteMd5: newMd5,
                    syncedMd5: newMd5,
                    lastActionSummary: 'Actualizado desde la nube al PC',
                  );
                  nextEntries[relPath] = entry;
                  _entries[relPath] = entry;
                  _invalidateEntriesCache();
                  _saveIndex(immediate: false);
                } else {
                  final resolved = await _resolveConflict(
                    backend: backend,
                    relPath: relPath,
                    local: local,
                    remote: remote,
                    onConflictCopyCreated: (conflictEntry) {
                      nextEntries[conflictEntry.relativePath] = conflictEntry;
                      _entries[conflictEntry.relativePath] = conflictEntry;
                    },
                  );
                  inFlightBytesByWorker[workerId] = 0;
                  completedFilesBytes += local.size;
                  _batchCompletedFiles++;
                  updateLiveProgress(workerId, local.name, 0, forceNotify: true);
                  nextEntries[relPath] = resolved;
                  _entries[relPath] = resolved;
                  _invalidateEntriesCache();
                  _saveIndex(immediate: false);
                }
                return;
              }

              // --- CASO C: El archivo existe SOLO localmente ---
              if (local != null && remote == null) {
                final wasRecentlyDeleted = _isRecentlyDeleted(relPath);
                if (wasRecentlyDeleted) {
                  final localFile = File(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                  if (await localFile.exists()) {
                    _suppressInotifyBriefly();
                    try {
                      await localFile.delete();
                    } catch (_) {}
                  }
                  nextEntries.remove(relPath);
                  _entries.remove(relPath);
                  _invalidateEntriesCache();
                  return;
                }

                final localMd5 = (local.md5 ?? '').toLowerCase();
                final wasDeletedRemotely = !_uploadOnlyMode &&
                    prev != null &&
                    ((localMd5.isNotEmpty && prev.syncedMd5 == localMd5) ||
                     (prev.driveFileId != null && prev.status == SyncItemStatus.error));

                if (wasDeletedRemotely) {
                  if (isMassLocalFileDeletion) {
                    // Escudo de seguridad activo: proteger el archivo local
                    nextEntries[relPath] = prev;
                    return;
                  }
                  _recordRecentlyDeleted(relPath);
                  _suppressInotifyBriefly();
                  final localFile = File(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                  if (await localFile.exists()) {
                    await _moveFileToLocalTrash(localFile, relPath, refreshStats: false);
                  }
                  nextEntries.remove(relPath);
                  _entries.remove(relPath);
                  _invalidateEntriesCache();
                  _recordActivity(
                    SyncActivityEvent(
                      timestamp: DateTime.now(),
                      kind: ActivityKind.deletedLocal,
                      relativePath: relPath,
                      detail: 'Borrado en la nube; copia guardada en papelera local de seguridad',
                      bytes: local.size,
                      md5: local.md5,
                    ),
                  );
                } else {
                  updateLiveProgress(workerId, local.name, 0);
                  final localFile = File(local.localAbsolutePath);
                  final up = await backend.uploadFile(
                    localFile: localFile,
                    relativePath: relPath,
                    remoteRootFolderName: _remoteRootFolderName,
                    skipRemoteExistenceCheck: true,
                    onProgress: (sent, _) => updateLiveProgress(workerId, local.name, sent),
                  );
                  inFlightBytesByWorker[workerId] = 0;
                  completedFilesBytes += local.size;
                  _batchCompletedFiles++;
                  final md5Hex = (up.md5Checksum != null && up.md5Checksum!.isNotEmpty)
                      ? up.md5Checksum!
                      : (local.md5 ?? await _md5Cache.hashFile(localFile));
                  _md5Cache.seed(
                    localFile.path,
                    size: local.size,
                    mtimeMs: local.modifiedAt.millisecondsSinceEpoch,
                    md5: md5Hex,
                  );
                  uploadedThisRun++;
                  _filesUploaded++;
                  updateLiveProgress(workerId, local.name, 0, forceNotify: true);

                  _recordActivity(
                    SyncActivityEvent(
                      timestamp: DateTime.now(),
                      kind: ActivityKind.uploaded,
                      relativePath: relPath,
                      detail:
                          'Archivo nuevo en PC subido a la nube (MD5 ${md5Hex.substring(0, 8)}…)',
                      bytes: local.size,
                      md5: md5Hex,
                    ),
                  );

                  final postStat = await localFile.stat();
                  final changedDuringUpload = postStat.size != local.size ||
                      postStat.modified.difference(local.modifiedAt).abs().inMilliseconds >= 2000;
                  if (changedDuringUpload) {
                    _log('[UPLOAD] El archivo $relPath cambió en disco durante la subida; reencolando nueva versión.');
                    _pendingLocalEvents.add(relPath);
                    _pendingSyncAfterCurrent = true;
                  }
                  final uploadedSize = up.size > 0 ? up.size : local.size;
                  final entry = SyncEntry(
                    relativePath: relPath,
                    name: local.name,
                    isFolder: false,
                    size: uploadedSize,
                    modifiedAt: local.modifiedAt,
                    localModifiedAt: local.modifiedAt,
                    status: SyncItemStatus.synced,
                    driveFileId: up.id,
                    localMd5: md5Hex,
                    remoteMd5: up.md5Checksum ?? md5Hex,
                    syncedMd5: md5Hex,
                    lastActionSummary: 'Subido a Google Drive',
                  );
                  nextEntries[relPath] = entry;
                  _entries[relPath] = entry;
                  final parentRel = p.posix.dirname(relPath);
                  if (parentRel != '.' && parentRel.isNotEmpty && up.parentId != null) {
                    final parentEntry = nextEntries[parentRel];
                    if (parentEntry != null &&
                        parentEntry.isFolder &&
                        (parentEntry.driveFileId == null || parentEntry.driveFileId!.isEmpty)) {
                      final linkedParent = parentEntry.copyWith(driveFileId: up.parentId);
                      nextEntries[parentRel] = linkedParent;
                      _entries[parentRel] = linkedParent;
                    }
                  }
                  _invalidateEntriesCache();
                  _saveIndex(immediate: false);
                }
                return;
              }

              // --- CASO D: El archivo existe SOLO en la nube ---
              if (local == null && remote != null) {
                final wasRecentlyDeleted = _isRecentlyDeleted(relPath);
                if (wasRecentlyDeleted) {
                  try {
                    await backend.trashRemoteItem(remote.id);
                  } catch (_) {}
                  nextEntries.remove(relPath);
                  _entries.remove(relPath);
                  _invalidateEntriesCache();
                  return;
                }

                final wasDeletedLocally = prev != null &&
                    prev.syncedMd5 != null &&
                    !isPathOmitted(relPath) &&
                    relPath != androidAutoUploadFolder &&
                    !relPath.startsWith('$androidAutoUploadFolder/');

                if (wasDeletedLocally) {
                  if (isMassRemoteFileDeletion) {
                    // Escudo de seguridad activo: proteger el archivo en la nube
                    nextEntries[relPath] = prev;
                    currentBlockedFiles.add(relPath);
                    return;
                  }
                  _recordRecentlyDeleted(relPath);
                  await backend.trashRemoteItem(remote.id);
                  nextEntries.remove(relPath);
                  _entries.remove(relPath);
                  _invalidateEntriesCache();
                  _recordActivity(
                    SyncActivityEvent(
                      timestamp: DateTime.now(),
                      kind: ActivityKind.deletedRemote,
                      relativePath: relPath,
                      detail: 'Borrado en ~/CucuDrive; enviado a la papelera de la nube',
                      bytes: remote.size,
                      md5: remote.md5Checksum,
                    ),
                  );
                } else {
                  updateLiveProgress(workerId, remote.name, 0);
                  _suppressInotifyForPath(relPath);
                  final targetFile = File(p.joinAll([_localSyncPath, ...relPath.split('/')]));
                  await backend.downloadFile(
                    driveFileId: remote.id,
                    targetFile: targetFile,
                    expectedSize: remote.size,
                    onProgress: (rec, _) => updateLiveProgress(workerId, remote.name, rec),
                  );
                  if (isPathOmitted(relPath)) {
                    try {
                      await targetFile.delete();
                    } catch (_) {}
                    return;
                  }
                  try {
                    await targetFile.setLastModified(remote.modifiedAt);
                  } catch (_) {}
                  inFlightBytesByWorker[workerId] = 0;
                  completedFilesBytes += remote.size;
                  _batchCompletedFiles++;
                  _md5Cache.invalidate(targetFile.path);
                  final newMd5 = await _md5Cache.hashFile(targetFile);
                  if (remote.md5Checksum != null &&
                      remote.md5Checksum!.isNotEmpty &&
                      newMd5.toLowerCase() != remote.md5Checksum!.toLowerCase()) {
                    try {
                      await targetFile.delete();
                    } catch (_) {}
                    throw Exception(
                      'Error de integridad: el hash MD5 descargado ($newMd5) no coincide con Google Drive (${remote.md5Checksum})',
                    );
                  }
                  downloadedThisRun++;
                  _filesDownloaded++;
                  updateLiveProgress(workerId, remote.name, 0, forceNotify: true);

                  _recordActivity(
                    SyncActivityEvent(
                      timestamp: DateTime.now(),
                      kind: ActivityKind.downloaded,
                      relativePath: relPath,
                      detail:
                          'Descargado desde la nube a ~/CucuDrive (MD5 ${newMd5.substring(0, 8)}…)',
                      bytes: remote.size,
                      md5: newMd5,
                    ),
                  );

                  final entry = SyncEntry(
                    relativePath: relPath,
                    name: remote.name,
                    isFolder: false,
                    size: remote.size,
                    modifiedAt: remote.modifiedAt,
                    localModifiedAt: remote.modifiedAt,
                    status: SyncItemStatus.synced,
                    driveFileId: remote.id,
                    localMd5: newMd5,
                    remoteMd5: newMd5,
                    syncedMd5: newMd5,
                    lastActionSummary: 'Descargado desde Google Drive',
                  );
                  nextEntries[relPath] = entry;
                  _entries[relPath] = entry;
                  _invalidateEntriesCache();
                  _saveIndex(immediate: false);
                }
              }
            } catch (itemError) {
              inFlightBytesByWorker[workerId] = 0;
              final isNotFound = itemError is DriveItemNotFoundException ||
                  itemError.toString().contains('404') ||
                  itemError.toString().contains('410') ||
                  itemError.toString().contains('ya no existe en la nube');

              if (isNotFound) {
                // El archivo fue eliminado en Google Drive antes o durante la descarga.
                final cucuTmp =
                    File(p.joinAll([_localSyncPath, ...'$relPath.cucutmp'.split('/')]));
                if (cucuTmp.existsSync()) {
                  try {
                    cucuTmp.deleteSync();
                  } catch (_) {}
                }

                nextEntries.remove(relPath);
                _entries.remove(relPath);
                _invalidateEntriesCache();
                _recordActivity(
                  SyncActivityEvent(
                    timestamp: DateTime.now(),
                    kind: ActivityKind.deletedRemote,
                    relativePath: relPath,
                    detail: 'Eliminado en Google Drive; retirado de la sincronización',
                  ),
                );
                return;
              }

              final errName = local?.name ?? remote?.name ?? p.basename(relPath);
              final errEntry = SyncEntry(
                relativePath: relPath,
                name: errName,
                isFolder: (local?.isFolder ?? remote?.isFolder ?? false),
                size: local?.size ?? remote?.size ?? 0,
                modifiedAt: local?.modifiedAt ?? remote?.modifiedAt ?? DateTime.now(),
                status: SyncItemStatus.error,
                driveFileId: remote?.id ?? prev?.driveFileId,
                localMd5: local?.md5 ?? prev?.localMd5,
                remoteMd5: remote?.md5Checksum ?? prev?.remoteMd5,
                syncedMd5: prev?.syncedMd5,
                lastActionSummary: 'Error tras reintentos (se reintentará en el próximo ciclo)',
                errorMessage: '$itemError',
              );
              nextEntries[relPath] = errEntry;
              _entries[relPath] = errEntry;
              _invalidateEntriesCache();
              _recordActivity(
                SyncActivityEvent(
                  timestamp: DateTime.now(),
                  kind: ActivityKind.error,
                  relativePath: relPath,
                  detail: 'Omitido temporalmente tras reintentos: $itemError',
                ),
              );
            } finally {
              _inFlightTransferPaths.remove(relPath);
            }
          });
        } catch (folderError) {
          final errName = local?.name ?? remote?.name ?? p.basename(relPath);
          final errEntry = SyncEntry(
            relativePath: relPath,
            name: errName,
            isFolder: true,
            size: 0,
            modifiedAt: local?.modifiedAt ?? remote?.modifiedAt ?? DateTime.now(),
            status: SyncItemStatus.error,
            driveFileId: remote?.id ?? prev?.driveFileId,
            lastActionSummary: 'Error en carpeta (se reintentará)',
            errorMessage: '$folderError',
          );
          nextEntries[relPath] = errEntry;
          _entries[relPath] = errEntry;
          _invalidateEntriesCache();
        }
      }

      // Actualizar el registro del Escudo de Seguridad con los elementos bloqueados en esta pasada
      final prevBlockedCount =
          _shieldBlockedRemoteFolderPaths.length + _shieldBlockedRemoteFilePaths.length;
      _shieldBlockedRemoteFolderPaths
        ..clear()
        ..addAll(currentBlockedFolders);
      _shieldBlockedRemoteFilePaths
        ..clear()
        ..addAll(currentBlockedFiles);
      final newBlockedCount =
          _shieldBlockedRemoteFolderPaths.length + _shieldBlockedRemoteFilePaths.length;
      if (newBlockedCount > 0 && newBlockedCount > prevBlockedCount && _notifyMassDeleteShield) {
        unawaited(
          _emitDesktopNotification(
            title: 'CucuDrive · Escudo contra borrado masivo activado',
            body:
                'Se bloquearon $newBlockedCount elementos para evitar un borrado accidental en Google Drive. Ábrelo para confirmar o restaurar.',
            urgency: 'critical',
          ),
        );
      }

      // Guardamos ya el índice con todos los hashes MD5 locales detectados antes de iniciar
      // las transferencias de red, para no recalcular MD5 nunca aunque se cierre la app.
      nextEntries.removeWhere((k, _) => isPathOmitted(k));
      _entries
        ..clear()
        ..addAll(nextEntries);
      _invalidateEntriesCache();
      _saveIndex(immediate: true);

      final allTasks = <Future<void> Function(int workerId)>[
        ...fileTasks,
        ...emptyFolderTasks,
      ];

      // Ejecutar las transferencias pendientes con el pool de workers en paralelo
      if (allTasks.isNotEmpty) {
        _syncProgress = 0.0;
        _transferPhaseStartedAt = DateTime.now();
        if (_batchTotalFiles > 0) {
          _statusMessage = 'Sincronizando en paralelo ($_batchTotalFiles archivos)…';
          _setAndroidTransferNotification(
            active: true,
            text: 'Subiendo $_batchTotalFiles archivos a CucuDrive…',
          );
        }
        notifyListeners();

        var nextTaskIndex = 0;
        final workerCount = allTasks.length < concurrency ? allTasks.length : concurrency;
        await Future.wait(
          List.generate(workerCount, (workerId) async {
            while (!_isPaused) {
              final idx = nextTaskIndex++;
              if (idx >= allTasks.length) break;
              await allTasks[idx](workerId);
            }
          }),
        );
      } else {
        notifyListeners();
      }

      // Si el usuario pausó la sincronización en mitad del lote, guardamos el progreso
      // parcial sin avanzar _lastPageToken ni sobrescribir el mensaje de pausa.
      if (_isPaused) {
        nextEntries.removeWhere((k, _) => isPathOmitted(k));
        _entries
          ..clear()
          ..addAll(nextEntries);
        _invalidateEntriesCache();
        _saveIndex(immediate: true);
        _statusMessage = 'Sincronización en pausa';
        return;
      }

      // Limpieza de carpetas locales vacías cuyo homólogo en Google Drive fue eliminado
      if (!_uploadOnlyMode && !isMassLocalFolderDeletion) {
        try {
          final syncDir = Directory(_localSyncPath);
          if (await syncDir.exists()) {
            final allLocalDirs = await syncDir
                .list(recursive: true, followLinks: false)
                .where((e) => e is Directory)
                .cast<Directory>()
                .toList();
            // Ordenar de mayor profundidad a menor profundidad (de hojas a raíz)
            allLocalDirs.sort((a, b) => b.path.length.compareTo(a.path.length));
            for (final dir in allLocalDirs) {
              final rel = p.posix.joinAll(p.split(p.relative(dir.path, from: syncDir.path)));
              if (GoogleDriveApiClient.isIgnoredRelPath(rel) || isPathOmitted(rel)) continue;
              final prev = _entries[rel];
              final wasDeletedInCloud = prev != null && prev.driveFileId != null && !remoteTree.containsKey(rel);
              if (wasDeletedInCloud && await dir.list().isEmpty) {
                _suppressInotifyForPath(rel);
                await dir.delete();
                _recordRecentlyDeleted(rel);
                nextEntries.remove(rel);
                _entries.remove(rel);
              }
            }
          }
        } catch (_) {}
      }

      nextEntries.removeWhere((k, _) => isPathOmitted(k));
      _entries
        ..clear()
        ..addAll(nextEntries);
      _invalidateEntriesCache();
      _lastSyncAt = DateTime.now();
      if (_useSimulatedCloud || preSyncPageToken == null || preSyncPageToken.isEmpty) {
        _lastPageToken = await backend.getStartPageToken();
      } else {
        // Usamos el token capturado ANTES de listRemoteTree para garantizar que ningún cambio
        // remoto ocurrido durante esta sincronización se pierda silenciosamente.
        _lastPageToken = preSyncPageToken;
      }
      _saveIndex(immediate: true);

      // Actualizar cuota tras las operaciones (si falla por microcorte no invalidar una sync exitosa)
      try {
        final updatedAbout = await backend.getAccountAbout();
        _storageUsedBytes = updatedAbout.usedBytes;
        _storageTotalBytes = updatedAbout.totalBytes;
        _storageTrashBytes = updatedAbout.trashBytes;
      } catch (_) {}
      await refreshLocalTrashStats(notify: false);

      final summaryParts = <String>[];
      if (skippedThisRun > 0 && !isBackground) {
        summaryParts.add('$skippedThisRun ahorrados por MD5');
      }
      if (uploadedThisRun > 0) {
        summaryParts.add('$uploadedThisRun subidos');
      }
      if (downloadedThisRun > 0) {
        summaryParts.add('$downloadedThisRun descargados');
      }

      _statusMessage = summaryParts.isEmpty
          ? 'Al día · Todo sincronizado (${_entries.length} elementos)'
          : 'Al día · ${summaryParts.join(' · ')}';
      if (bytesSavedThisRun > 0 && !isBackground) {
        _notices.add(
          'MD5 comprobado: $skippedThisRun archivos ya estaban en la nube y no se han vuelto a subir.',
        );
      }
    } catch (e) {
      if (e is OAuthTokenExpiredException ||
          e.toString().contains('invalid_grant') ||
          e.toString().contains('OAuthTokenExpiredException')) {
        _isSessionExpired = true;
        _lastError =
            'Tu sesión de Google Drive ha caducado o el token ha sido revocado en Google Cloud. Vuelve a iniciar sesión desde la pestaña Cuenta.';
        _statusMessage = 'Sesión de Google Drive expirada';
      } else {
        _lastError = '$e';
        _statusMessage = 'Error de sincronización';
      }
      _recordActivity(
        SyncActivityEvent(
          timestamp: DateTime.now(),
          kind: ActivityKind.error,
          relativePath: '/',
          detail: '$e',
        ),
      );
    } finally {
      _syncInProgress = false;
      _isSyncing = false;
      _currentTransferFile = null;
      _inFlightTransferPaths.clear();
      _setAndroidTransferNotification(active: false);
      notifyListeners();
      _schedulePendingSyncIfNeeded(reason: 'Cambios pendientes tras sincronización');
    }
  }

  static String _formatConflictTimestamp(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    return '$y-$m-$d $hh-$mm-$ss';
  }

  String _uniqueLocalConflictRelPath(String relPath, String label) {
    final ext = p.extension(relPath);
    final withoutExt = ext.isEmpty ? relPath : relPath.substring(0, relPath.length - ext.length);
    var candidate = '$withoutExt ($label)$ext';
    var counter = 2;
    while (FileSystemEntity.typeSync(
          p.joinAll([_localSyncPath, ...candidate.split('/')]),
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound) {
      candidate = '$withoutExt ($label #$counter)$ext';
      counter++;
    }
    return candidate;
  }

  Future<SyncEntry> _resolveConflict({
    required DriveBackend backend,
    required String relPath,
    required _LocalScanItem local,
    required RemoteDriveItem remote,
    void Function(SyncEntry conflictCopyEntry)? onConflictCopyCreated,
  }) async {
    final localFile = File(local.localAbsolutePath);

    if (_conflictPolicy == ConflictPolicy.newestWins) {
      if (local.modifiedAt.isAfter(remote.modifiedAt)) {
        final up = await backend.uploadFile(
          localFile: localFile,
          relativePath: relPath,
          existingDriveId: remote.id,
          remoteRootFolderName: _remoteRootFolderName,
        );
        final stat = await localFile.stat();
        final actualSize = up.size > 0 ? up.size : stat.size;
        final md5Hex = up.md5Checksum ?? local.md5 ?? await _md5Cache.hashFile(localFile);
        _filesUploaded++;
        _recordActivity(
          SyncActivityEvent(
            timestamp: DateTime.now(),
            kind: ActivityKind.conflictResolved,
            relativePath: relPath,
            detail: 'Conflicto resuelto: prevaleció la versión más reciente del PC',
            bytes: actualSize,
            md5: md5Hex,
          ),
        );
        return SyncEntry(
          relativePath: relPath,
          name: local.name,
          isFolder: false,
          size: actualSize,
          modifiedAt: stat.modified,
          localModifiedAt: stat.modified,
          status: SyncItemStatus.conflict,
          driveFileId: up.id,
          localMd5: md5Hex,
          remoteMd5: md5Hex,
          syncedMd5: md5Hex,
          lastActionSummary: 'Conflicto resuelto (ganó versión más reciente del PC)',
        );
      } else {
        _suppressInotifyForPath(relPath);
        await backend.downloadFile(
          driveFileId: remote.id,
          targetFile: localFile,
          expectedSize: remote.size,
        );
        try {
          await localFile.setLastModified(remote.modifiedAt);
        } catch (_) {}
        _md5Cache.invalidate(localFile.path);
        final newMd5 = await _md5Cache.hashFile(localFile);
        if (remote.md5Checksum != null &&
            remote.md5Checksum!.isNotEmpty &&
            newMd5.toLowerCase() != remote.md5Checksum!.toLowerCase()) {
          try {
            await localFile.delete();
          } catch (_) {}
          throw Exception(
            'Error de integridad en conflicto: el MD5 descargado ($newMd5) no coincide con Google Drive (${remote.md5Checksum})',
          );
        }
        _filesDownloaded++;
        _recordActivity(
          SyncActivityEvent(
            timestamp: DateTime.now(),
            kind: ActivityKind.conflictResolved,
            relativePath: relPath,
            detail: 'Conflicto resuelto: prevaleció la versión más reciente de la nube',
            bytes: remote.size,
            md5: newMd5,
          ),
        );
        return SyncEntry(
          relativePath: relPath,
          name: remote.name,
          isFolder: false,
          size: remote.size,
          modifiedAt: remote.modifiedAt,
          localModifiedAt: remote.modifiedAt,
          status: SyncItemStatus.conflict,
          driveFileId: remote.id,
          localMd5: newMd5,
          remoteMd5: newMd5,
          syncedMd5: newMd5,
          lastActionSummary: 'Conflicto resuelto (ganó versión más reciente de la nube)',
        );
      }
    }

    // Política por defecto: Conservar ambos archivos
    final stamp = _formatConflictTimestamp(DateTime.now());
    final conflictRelPath = _uniqueLocalConflictRelPath(relPath, 'conflicto PC $stamp');
    final conflictFile = File(p.joinAll([_localSyncPath, ...conflictRelPath.split('/')]));
    _suppressInotifyForPath(relPath);
    _suppressInotifyForPath(conflictRelPath);
    await localFile.copy(conflictFile.path);
    final conflictUp = await backend.uploadFile(
      localFile: conflictFile,
      relativePath: conflictRelPath,
      remoteRootFolderName: _remoteRootFolderName,
    );
    final conflictStat = await conflictFile.stat();
    final conflictMd5 = conflictUp.md5Checksum ?? await _md5Cache.hashFile(conflictFile);
    onConflictCopyCreated?.call(
      SyncEntry(
        relativePath: conflictRelPath,
        name: p.basename(conflictRelPath),
        isFolder: false,
        size: conflictStat.size,
        modifiedAt: conflictStat.modified,
        localModifiedAt: conflictStat.modified,
        status: SyncItemStatus.conflict,
        driveFileId: conflictUp.id,
        localMd5: conflictMd5,
        remoteMd5: conflictMd5,
        syncedMd5: conflictMd5,
        lastActionSummary: 'Copia local conservada por conflicto',
      ),
    );
    _filesUploaded++;

    await backend.downloadFile(
      driveFileId: remote.id,
      targetFile: localFile,
      expectedSize: remote.size,
    );
    try {
      await localFile.setLastModified(remote.modifiedAt);
    } catch (_) {}
    _md5Cache.invalidate(localFile.path);
    final newMd5 = await _md5Cache.hashFile(localFile);
    if (remote.md5Checksum != null &&
        remote.md5Checksum!.isNotEmpty &&
        newMd5.toLowerCase() != remote.md5Checksum!.toLowerCase()) {
      try {
        await localFile.delete();
      } catch (_) {}
      throw Exception(
        'Error de integridad en conflicto: el MD5 descargado ($newMd5) no coincide con Google Drive (${remote.md5Checksum})',
      );
    }
    _filesDownloaded++;

    _recordActivity(
      SyncActivityEvent(
        timestamp: DateTime.now(),
        kind: ActivityKind.conflictResolved,
        relativePath: relPath,
        detail: 'Modificado en PC y nube: copia local guardada como "${p.basename(conflictRelPath)}"',
        bytes: local.size,
        md5: newMd5,
      ),
    );
    if (_notifyConflicts) {
      unawaited(
        _emitDesktopNotification(
          title: 'CucuDrive · Conflicto de archivo detectado',
          body:
              '«${p.basename(relPath)}» cambió en PC y nube. Se conservó una copia local como «${p.basename(conflictRelPath)}».',
        ),
      );
    }

    return SyncEntry(
      relativePath: relPath,
      name: remote.name,
      isFolder: false,
      size: remote.size,
      modifiedAt: remote.modifiedAt,
      localModifiedAt: remote.modifiedAt,
      status: SyncItemStatus.conflict,
      driveFileId: remote.id,
      localMd5: newMd5,
      remoteMd5: newMd5,
      syncedMd5: newMd5,
      lastActionSummary: 'Conflicto: se conservaron ambas versiones',
    );
  }

  Future<Map<String, _LocalScanItem>> _scanLocalTree(
    Directory root, {
    required Map<String, RemoteDriveItem> remoteTree,
    bool isBackground = false,
  }) async {
    final result = <String, _LocalScanItem>{};
    if (Platform.isAndroid && _uploadOnlyMode) {
      // Garantizar siempre que la carpeta "Subidas automáticas" (y la subcarpeta de este móvil) existan en Drive
      result[androidAutoUploadFolder] = _LocalScanItem(
        relativePath: androidAutoUploadFolder,
        localAbsolutePath: root.path,
        name: androidAutoUploadFolder,
        isFolder: true,
        size: 0,
        modifiedAt: DateTime.now(),
      );
      if (androidAutoUploadTargetFolder != androidAutoUploadFolder) {
        result[androidAutoUploadTargetFolder] = _LocalScanItem(
          relativePath: androidAutoUploadTargetFolder,
          localAbsolutePath: root.path,
          name: p.posix.basename(androidAutoUploadTargetFolder),
          isFolder: true,
          size: 0,
          modifiedAt: DateTime.now(),
        );
      }
    }
    if (!await root.exists()) return result;

    final entities = <FileSystemEntity>[];
    final dirsToVisit = <Directory>[root];

    while (dirsToVisit.isNotEmpty) {
      final currentDir = dirsToVisit.removeLast();
      try {
        await for (final entity in currentDir.list(followLinks: false)) {
          final base = p.basename(entity.path);
          if (GoogleDriveApiClient.isIgnoredSyncName(base)) continue;
          final rawRel = p.posix.joinAll(p.split(p.relative(entity.path, from: root.path)));
          final rel = (Platform.isAndroid && _uploadOnlyMode)
              ? '$androidAutoUploadTargetFolder/$rawRel'
              : rawRel;
          if (isPathOmitted(rel)) continue;
          if (entity is Directory) {
            dirsToVisit.add(entity);
            entities.add(entity);
          } else if (entity is File) {
            entities.add(entity);
          }
        }
      } catch (e) {
        _log('[SCAN LOCAL] Aviso: fallo parcial listando ${currentDir.path}: $e');
      }
    }
    entities.sort((a, b) => a.path.compareTo(b.path));
    final totalEntities = entities.length;
    var scanned = 0;
    var lastReportMs = 0;

    for (final entity in entities) {
      scanned++;
      final rawRel = p.posix.joinAll(p.split(p.relative(entity.path, from: root.path)));
      if (GoogleDriveApiClient.isIgnoredRelPath(rawRel)) continue;
      final rel = (Platform.isAndroid && _uploadOnlyMode)
          ? '$androidAutoUploadTargetFolder/$rawRel'
          : rawRel;
      if (isPathOmitted(rel)) continue;
      final name = p.basename(entity.path);

      try {
        final stat = await entity.stat();

        if (entity is Directory) {
          result[rel] = _LocalScanItem(
            relativePath: rel,
            localAbsolutePath: entity.path,
            name: name,
            isFolder: true,
            size: 0,
            modifiedAt: stat.modified,
          );
        } else if (entity is File) {
          if (Platform.isAndroid &&
              _uploadOnlyMode &&
              shouldSkipAndroidCameraFile(rawRel, stat.modified)) {
            continue;
          }
          final prevEntry = _entries[rel];
          String? cachedHash;
          if (prevEntry != null && prevEntry.size == stat.size) {
            final knownMd5 = (prevEntry.localMd5 != null && prevEntry.localMd5!.isNotEmpty)
                ? prevEntry.localMd5
                : (prevEntry.syncedMd5 != null && prevEntry.syncedMd5!.isNotEmpty)
                    ? prevEntry.syncedMd5
                    : null;

            if (knownMd5 != null) {
              final mtimeMs = stat.modified.millisecondsSinceEpoch;
              final diffLocal = prevEntry.localModifiedAt != null
                  ? (prevEntry.localModifiedAt!.millisecondsSinceEpoch - mtimeMs).abs()
                  : null;
              final diffModified = (prevEntry.modifiedAt.millisecondsSinceEpoch - mtimeMs).abs();

              final mtimeMatches = (diffLocal != null && diffLocal < 2000) ||
                  (diffLocal == null && diffModified < 2000);

              if (mtimeMatches) {
                cachedHash = knownMd5;
                _md5Cache.seed(
                  entity.path,
                  size: stat.size,
                  mtimeMs: mtimeMs,
                  md5: cachedHash,
                );
              }
            }
          }

          // Solo leemos el archivo del disco para calcular su MD5 antes de subir si:
          // 1) Ya existe un archivo con esa ruta en Google Drive (para comparar MD5 y ahorrar subida), o
          // 2) Ya estaba sincronizado previamente (para detectar si cambió o fue borrado en la nube).
          // Si el archivo NO existe aún en Google Drive, no perdemos tiempo leyendo gigabytes antes de subir:
          // Google Drive nos devuelve su md5Checksum al terminar de subirlo en streaming.
          final needsHashNow = cachedHash == null &&
              (remoteTree.containsKey(rel) ||
                  (prevEntry != null &&
                      (prevEntry.syncedMd5 != null || prevEntry.driveFileId != null)));

          final nowMs = DateTime.now().millisecondsSinceEpoch;
          final shouldReportProgress = !isBackground && (needsHashNow || _entries.isEmpty);
          if (shouldReportProgress && nowMs - lastReportMs >= 200 && totalEntities > 5) {
            lastReportMs = nowMs;
            _syncProgress = (scanned / totalEntities).clamp(0.0, 1.0);
            final pct = (_syncProgress * 100).toStringAsFixed(0);
            _statusMessage = needsHashNow
                ? 'Comprobando MD5 con la nube ($pct% · $scanned de $totalEntities): $name…'
                : 'Indexando archivos locales ($pct% · $scanned de $totalEntities): $name…';
            notifyListeners();
          }

          String? hash = cachedHash;
          if (hash == null && needsHashNow) {
            try {
              hash = await _md5Cache.hashFile(entity);
            } catch (_) {}
          }
          result[rel] = _LocalScanItem(
            relativePath: rel,
            localAbsolutePath: entity.path,
            name: name,
            isFolder: false,
            size: stat.size,
            modifiedAt: stat.modified,
            md5: hash,
          );
        }
      } catch (_) {}
    }
    return result;
  }

  /// Descarga bajo demanda un archivo de CucuDrive en Android para poder abrirlo.
  Future<File?> ensureLocalFileForOpen(SyncEntry entry) async {
    if (Platform.isAndroid && _uploadOnlyMode) {
      final subRel = extractLocalCameraRelPath(entry.relativePath);
      if (subRel != null) {
        final camFile = File(p.joinAll([_localSyncPath, ...subRel.split('/')]));
        if (await camFile.exists()) return camFile;
      }
      final baseDir = _androidStorageGranted
          ? Directory('/storage/emulated/0/Download/CucuDrive')
          : Directory(p.join(supportDir.path, 'cache_drive'));
      final target = File(p.joinAll([baseDir.path, ...entry.relativePath.split('/')]));
      if (await target.exists() && target.lengthSync() == entry.size) {
        return target;
      }
      final backend = _activeBackend;
      if (backend != null && entry.driveFileId != null) {
        _notices.add('Descargando ${entry.name} desde CucuDrive…');
        await backend.downloadFile(
          driveFileId: entry.driveFileId!,
          targetFile: target,
          expectedSize: entry.size,
        );
        return target;
      }
      return null;
    }
    return File(p.joinAll([_localSyncPath, ...entry.relativePath.split('/')]));
  }

  Future<bool> openAndroidFileWithSystem(File file) async {
    if (!Platform.isAndroid) return false;
    try {
      return await const MethodChannel('cucu/android')
              .invokeMethod<bool>('openFile', file.path) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Permite subir archivos sueltos elegidos por el usuario directamente dentro de `targetFolderRelPath`.
  Future<void> uploadFilesIntoFolder(List<File> files, String targetFolderRelPath) async {
    final backend = _activeBackend;
    if (backend == null || files.isEmpty) return;

    _isSyncing = true;
    _batchTotalFiles = files.length;
    _batchCompletedFiles = 0;
    var totalBytes = 0;
    for (final f in files) {
      if (await f.exists()) totalBytes += await f.length();
    }
    _batchTotalBytes = totalBytes;
    _batchTransferredBytes = 0;
    _transferPhaseStartedAt = DateTime.now();
    var completedBytes = 0;
    _setAndroidTransferNotification(
      active: true,
      text: 'Subiendo ${files.length} archivo${files.length > 1 ? 's' : ''} a CucuDrive…',
    );
    notifyListeners();

    try {
      for (final file in files) {
        if (!await file.exists()) continue;
        final name = p.basename(file.path);
        final relPath = targetFolderRelPath.isEmpty ? name : '$targetFolderRelPath/$name';
        final sz = await file.length();

        // Si en PC no estamos en modo solo subida, copiamos también a ~/CucuDrive
        if (!Platform.isAndroid && !_uploadOnlyMode) {
          _suppressInotifyBriefly();
          final destLocal = File(p.joinAll([_localSyncPath, ...relPath.split('/')]));
          if (destLocal.path != file.path) {
            await destLocal.parent.create(recursive: true);
            await file.copy(destLocal.path);
          }
        }

        _currentTransferFile = name;
        _inFlightTransferPaths.add(relPath);
        final RemoteDriveItem up;
        try {
          up = await backend.uploadFile(
            localFile: file,
            relativePath: relPath,
            existingDriveId: _entries[relPath]?.driveFileId,
            remoteRootFolderName: _remoteRootFolderName,
            onProgress: (sent, _) {
              _batchTransferredBytes = completedBytes + sent;
              _syncProgress = _batchTotalBytes > 0
                  ? (_batchTransferredBytes / _batchTotalBytes).clamp(0.0, 1.0)
                  : 0.0;
              final pct = (_syncProgress * 100).toStringAsFixed(0);
              final isFinalizing = sent >= sz;
              _statusMessage = isFinalizing
                  ? '100% · Verificando en Google Drive: $name…'
                  : '$pct% · Subiendo $name';
              _setAndroidTransferNotification(
                active: true,
                text: isFinalizing
                    ? 'Verificando en Google Drive: $name'
                    : 'Subiendo ($pct% · ${_batchCompletedFiles + 1} de $_batchTotalFiles): $name',
              );
              notifyListeners();
            },
          );
        } finally {
          _inFlightTransferPaths.remove(relPath);
        }
        completedBytes += sz;
        _batchCompletedFiles++;
        _filesUploaded++;
        final md5Hex = up.md5Checksum ?? await _md5Cache.hashFile(file);

        _entries[relPath] = SyncEntry(
          relativePath: relPath,
          name: name,
          isFolder: false,
          size: sz,
          modifiedAt: DateTime.now(),
          status: SyncItemStatus.synced,
          driveFileId: up.id,
          localMd5: md5Hex,
          remoteMd5: md5Hex,
          syncedMd5: md5Hex,
          lastActionSummary: 'Subido manualmente a CucuDrive',
          thumbnailLink: up.thumbnailLink,
        );
        _invalidateEntriesCache();
        _recordActivity(
          SyncActivityEvent(
            timestamp: DateTime.now(),
            kind: ActivityKind.uploaded,
            relativePath: relPath,
            detail: 'Subido manualmente a CucuDrive',
            bytes: sz,
            md5: md5Hex,
          ),
        );
      }
      _saveIndex();
      _notices.add('Archivos subidos correctamente a CucuDrive');
    } catch (e) {
      _notices.add('Error al subir archivo: $e');
    } finally {
      _isSyncing = false;
      _currentTransferFile = null;
      _setAndroidTransferNotification(active: false);
      notifyListeners();
      if (_pendingSyncAfterCurrent && !_isPaused) {
        _pendingSyncAfterCurrent = false;
        Future.microtask(() => synchronizeNow(reason: 'Nueva foto tomada durante la sincronización'));
      }
    }
  }

  /// Crea una nueva subcarpeta dentro de `parentFolderRelPath` en CucuDrive.
  Future<void> createNewSubfolder(String parentFolderRelPath, String folderName) async {
    final clean = folderName.trim().replaceAll('/', '-');
    if (clean.isEmpty) return;
    final backend = _activeBackend;
    if (backend == null) return;

    final relPath = parentFolderRelPath.isEmpty ? clean : '$parentFolderRelPath/$clean';
    if (!Platform.isAndroid && !_uploadOnlyMode) {
      _suppressInotifyBriefly();
      final localDir = Directory(p.joinAll([_localSyncPath, ...relPath.split('/')]));
      await localDir.create(recursive: true);
    }
    final created = await backend.ensureRemoteFolder(
      relPath,
      remoteRootFolderName: _remoteRootFolderName,
    );
    _entries[relPath] = SyncEntry(
      relativePath: relPath,
      name: clean,
      isFolder: true,
      size: 0,
      modifiedAt: DateTime.now(),
      status: SyncItemStatus.synced,
      driveFileId: created.id,
      lastActionSummary: 'Carpeta creada en CucuDrive',
    );
    _invalidateEntriesCache();
    _saveIndex();
    notifyListeners();
  }

  void _suppressInotifyBriefly() {
    _ignoreInotifyUntil = DateTime.now().add(const Duration(seconds: 2));
  }

  void _recordActivity(SyncActivityEvent event) {
    _activities.insert(0, event);
    if (_activities.length > 500) {
      _activities.removeRange(500, _activities.length);
    }
    _log('[ACTIVIDAD] [${event.kind.name}] ${event.relativePath} · ${event.detail}');
  }

  /// Número de eventos de error de sincronización pendientes de revisión.
  int get unreviewedActivityErrorCount =>
      _activities.where((e) => e.isUnreviewedAlert).length;

  /// Marca un evento concreto de actividad como revisado (o pendiente).
  void markActivityReviewed(SyncActivityEvent target, {bool reviewed = true}) {
    final idx = _activities.indexWhere(
      (e) => identical(e, target) ||
          (e.timestamp == target.timestamp &&
              e.kind == target.kind &&
              e.relativePath == target.relativePath &&
              e.detail == target.detail),
    );
    if (idx < 0 || _activities[idx].reviewed == reviewed) return;
    _activities[idx] = _activities[idx].copyWith(reviewed: reviewed);
    _saveIndex(immediate: true);
    notifyListeners();
  }

  /// Marca todos los errores de sincronización del historial como revisados.
  void markAllActivityAlertsReviewed() {
    var changed = false;
    for (var i = 0; i < _activities.length; i++) {
      if (_activities[i].isUnreviewedAlert) {
        _activities[i] = _activities[i].copyWith(reviewed: true);
        changed = true;
      }
    }
    if (!changed) return;
    _saveIndex(immediate: true);
    notifyListeners();
  }

  /// Descarta un único evento del historial de actividad de sincronización.
  void dismissActivityEvent(SyncActivityEvent target) {
    final idx = _activities.indexWhere(
      (e) => identical(e, target) ||
          (e.timestamp == target.timestamp &&
              e.kind == target.kind &&
              e.relativePath == target.relativePath &&
              e.detail == target.detail),
    );
    if (idx < 0) return;
    _activities.removeAt(idx);
    _saveIndex(immediate: true);
    notifyListeners();
  }

  /// Limpia el historial de actividades en memoria, en sync_index.json y en el registro local.
  void clearActivities() {
    _activities.clear();
    _saveIndex(immediate: true);
    _log('[ACTIVIDAD] Historial de actividad vaciado por el usuario.');
    notifyListeners();
  }

  /// Confirma y ejecuta el borrado en Google Drive de los elementos bloqueados por el Escudo de Seguridad.
  Future<void> confirmShieldDeletions() async {
    final backend = _activeBackend;
    if (backend == null) return;
    if (_shieldActionInProgress) return;

    final initialFolders = List<String>.from(_shieldBlockedRemoteFolderPaths);
    final initialFiles = List<String>.from(_shieldBlockedRemoteFilePaths);
    final total = initialFolders.length + initialFiles.length;
    if (total == 0) return;

    _shieldActionInProgress = true;
    _shieldActionCancelRequested = false;
    _shieldActionCompleted = 0;
    _shieldActionTotal = total;
    _shieldActionFailed = 0;
    _shieldActionLabel = _syncInProgress
        ? 'Esperando a que finalice la sincronización actual…'
        : 'Eliminando en Google Drive: 0 / $total…';
    _statusMessage = _shieldActionLabel;
    notifyListeners();

    // Esperar de forma cooperativa si hay una sincronización en marcha para evitar carreras
    // con _entries y los conjuntos del escudo.
    while (_syncInProgress && !_shieldActionCancelRequested) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }

    if (_shieldActionCancelRequested) {
      _shieldActionInProgress = false;
      _shieldActionCancelRequested = false;
      _shieldActionLabel = '';
      _statusMessage = 'Borrado en Google Drive cancelado por el usuario.';
      notifyListeners();
      return;
    }

    _syncInProgress = true;
    var deletedCount = 0;
    var failedCount = 0;
    var processedSinceLastSave = 0;

    try {
      // 1. Carpetas primero (de raíz a subcarpetas): al enviar una carpeta padre a la papelera
      // de Google Drive, todos sus descendientes se envían en 1 sola petición HTTP.
      initialFolders.sort((a, b) => a.length.compareTo(b.length));
      final coveredByTrashedParent = <String>{};

      for (final folderRel in initialFolders) {
        if (_shieldActionCancelRequested) break;
        if (coveredByTrashedParent.contains(folderRel)) continue;

        final entry = _entries[folderRel];
        var trashedOk = false;
        if (entry?.driveFileId != null) {
          try {
            _recordRecentlyDeleted(folderRel);
            await backend.trashRemoteItem(entry!.driveFileId!);
            trashedOk = true;
          } catch (e) {
            failedCount++;
            _shieldActionFailed = failedCount;
            _log('[ESCUDO] Error eliminando carpeta $folderRel en Drive: $e');
          }
        } else {
          trashedOk = true;
        }

        if (trashedOk) {
          _entries.remove(folderRel);
          _shieldBlockedRemoteFolderPaths.remove(folderRel);
          deletedCount++;
          _shieldActionCompleted++;

          // Marcar todos los hijos bloqueados bajo esta carpeta como ya eliminados
          final prefix = '$folderRel/';
          for (final subFolder in List<String>.from(_shieldBlockedRemoteFolderPaths)) {
            if (subFolder.startsWith(prefix)) {
              coveredByTrashedParent.add(subFolder);
              _recordRecentlyDeleted(subFolder);
              _entries.remove(subFolder);
              _shieldBlockedRemoteFolderPaths.remove(subFolder);
              deletedCount++;
              _shieldActionCompleted++;
            }
          }
          for (final subFile in List<String>.from(_shieldBlockedRemoteFilePaths)) {
            if (subFile.startsWith(prefix)) {
              coveredByTrashedParent.add(subFile);
              _recordRecentlyDeleted(subFile);
              _entries.remove(subFile);
              _shieldBlockedRemoteFilePaths.remove(subFile);
              deletedCount++;
              _shieldActionCompleted++;
            }
          }
        } else {
          _shieldActionCompleted++;
        }

        final pct = (_shieldActionTotal > 0)
            ? ((_shieldActionCompleted * 100) ~/ _shieldActionTotal).clamp(0, 100)
            : 100;
        _shieldActionLabel =
            'Eliminando en Google Drive: $_shieldActionCompleted / $_shieldActionTotal ($pct%)'
            '${failedCount > 0 ? ' · $failedCount fallidos' : ''}';
        _statusMessage = _shieldActionLabel;
        notifyListeners();
      }

      // 2. Archivos restantes en lotes controlados de 6 (evita saturar cuotas 429 de Drive)
      final remainingFiles =
          initialFiles.where((rel) => !coveredByTrashedParent.contains(rel)).toList();
      const batchSize = 6;
      for (var i = 0; i < remainingFiles.length; i += batchSize) {
        if (_shieldActionCancelRequested) break;
        final end =
            (i + batchSize < remainingFiles.length) ? (i + batchSize) : remainingFiles.length;
        final chunk = remainingFiles.sublist(i, end);

        await Future.wait(chunk.map((rel) async {
          final entry = _entries[rel];
          if (entry?.driveFileId != null) {
            try {
              _recordRecentlyDeleted(rel);
              await backend.trashRemoteItem(entry!.driveFileId!);
              _entries.remove(rel);
              _shieldBlockedRemoteFilePaths.remove(rel);
              deletedCount++;
            } catch (e) {
              failedCount++;
              _log('[ESCUDO] Error eliminando $rel en Drive: $e');
            }
          } else {
            _entries.remove(rel);
            _shieldBlockedRemoteFilePaths.remove(rel);
            deletedCount++;
          }
        }));

        _shieldActionCompleted += chunk.length;
        _shieldActionFailed = failedCount;
        processedSinceLastSave += chunk.length;

        final pct = (_shieldActionTotal > 0)
            ? ((_shieldActionCompleted * 100) ~/ _shieldActionTotal).clamp(0, 100)
            : 100;
        _shieldActionLabel =
            'Eliminando en Google Drive: $_shieldActionCompleted / $_shieldActionTotal ($pct%)'
            '${failedCount > 0 ? ' · $failedCount fallidos' : ''}';
        _statusMessage = _shieldActionLabel;
        notifyListeners();

        // Guardar progreso incremental cada ~48 archivos para no perder avance si se cierra la app
        if (processedSinceLastSave >= 48) {
          processedSinceLastSave = 0;
          _invalidateEntriesCache();
          _saveIndex();
        }
      }

      _lastReportedShieldCount = totalShieldBlockedCount;
      _invalidateEntriesCache();
      _saveIndex(immediate: true);

      // Avanzar siempre el pageToken tras borrados masivos para evitar eco de changes.list
      try {
        _lastPageToken = await backend.getStartPageToken();
      } catch (_) {}

      final remainingCount = totalShieldBlockedCount;
      final String detailMsg;
      if (_shieldActionCancelRequested) {
        detailMsg =
            'Borrado masivo detenido por el usuario: $deletedCount eliminados en Google Drive, $remainingCount pendientes';
        _statusMessage =
            'Borrado detenido ($deletedCount eliminados, $remainingCount pendientes)';
      } else if (failedCount > 0) {
        detailMsg =
            'Borrado masivo completado parcialmente: $deletedCount eliminados en Google Drive, $failedCount no se pudieron eliminar (puedes reintentar)';
        _statusMessage =
            'Borrado parcial: $deletedCount eliminados · $failedCount pendientes';
      } else {
        detailMsg =
            'Borrado masivo confirmado por el usuario: $deletedCount elementos eliminados en Google Drive';
        _statusMessage =
            'Al día · Borrado en Google Drive completado ($deletedCount elementos)';
      }

      _recordActivity(
        SyncActivityEvent(
          timestamp: DateTime.now(),
          kind: ActivityKind.conflictResolved,
          relativePath: '',
          detail: detailMsg,
        ),
      );
      _log('[ESCUDO] $detailMsg');
    } finally {
      _syncInProgress = false;
      _shieldActionInProgress = false;
      _shieldActionCancelRequested = false;
      _shieldActionLabel = '';
      notifyListeners();
    }
  }

  /// Restaura los elementos bloqueados por el Escudo de Seguridad, volviéndolos a descargar desde Google Drive a ~/CucuDrive.
  Future<void> restoreShieldBlockedItems() async {
    if (_shieldActionInProgress) return;
    final folders = List<String>.from(_shieldBlockedRemoteFolderPaths);
    final files = List<String>.from(_shieldBlockedRemoteFilePaths);
    final total = folders.length + files.length;
    if (total == 0) return;

    _shieldActionInProgress = true;
    _shieldActionCancelRequested = false;
    _shieldActionCompleted = 0;
    _shieldActionTotal = total;
    _shieldActionFailed = 0;
    _shieldActionLabel = 'Restaurando $total elementos en ~/CucuDrive…';
    _statusMessage = _shieldActionLabel;
    notifyListeners();

    try {
      while (_syncInProgress) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }

      // Recrear carpetas locales
      for (final rel in folders) {
        try {
          final d = Directory(p.joinAll([_localSyncPath, ...rel.split('/')]));
          if (!d.existsSync()) {
            d.createSync(recursive: true);
          }
        } catch (_) {}
      }

      // Para archivos, remover del índice para que synchronizeNow los descargue de nuevo
      for (final rel in files) {
        _entries.remove(rel);
      }

      _shieldBlockedRemoteFolderPaths.clear();
      _shieldBlockedRemoteFilePaths.clear();
      _lastReportedShieldCount = 0;
      _invalidateEntriesCache();
      _saveIndex(immediate: true);

      _recordActivity(
        SyncActivityEvent(
          timestamp: DateTime.now(),
          kind: ActivityKind.conflictResolved,
          relativePath: '',
          detail: 'Restauración solicitada por el usuario: descargando $total elementos desde Google Drive',
        ),
      );
    } finally {
      _shieldActionInProgress = false;
      _shieldActionLabel = '';
      notifyListeners();
    }

    await synchronizeNow(reason: 'Restauración de elementos bloqueados por el escudo');
  }

  // --- Acciones de Demostración en Vivo ---

  /// Inyecta una entrada directamente en el índice (usado en tests para verificar casos de recuperación).
  void injectEntryForTesting(String relPath, SyncEntry entry) {
    _entries[relPath] = entry;
    _invalidateEntriesCache();
  }

  /// Simula exactamente el caso de uso del usuario:
  /// Añade una carpeta nueva en ~/CucuDrive cuyos archivos grandes YA están en la nube
  /// (con el mismo contenido/MD5) más un archivo nuevo local.
  Future<void> simulateAddExistingCloudFolder() async {
    if (_syncInProgress) return;
    _suppressInotifyBriefly();

    final timestamp = DateTime.now().second;
    final folderName = 'Backups Compartidos';

    // Creamos 3 archivos idénticos tanto en la nube como en ~/CucuDrive
    // pero que AÚN NO están en el índice de sincronización, más 1 archivo nuevo solo en PC.
    final identicalFiles = <String, String>{
      '$folderName/BaseDatos-Clientes-2026.sql':
          '-- Dump SQL idéntico en PC y Google Drive ($timestamp)\n' * 1200,
      '$folderName/Catalogo-Productos-HD.json':
          '{"catalogo": "CucuDrive", "lote": $timestamp, "items": [1,2,3,4,5,6,7,8,9]}\n' * 950,
      '$folderName/Manual-Procedimientos.md':
          '# Manual de Procedimientos ($timestamp)\nContenido idéntico en PC y en la nube.\n' * 600,
    };

    for (final entry in identicalFiles.entries) {
      final rel = entry.key;
      final content = entry.value;

      // Poner en ~/CucuDrive
      final localFile = File(p.joinAll([_localSyncPath, ...rel.split('/')]));
      await localFile.parent.create(recursive: true);
      await localFile.writeAsString(content);

      // Poner también en la nube (para que ya exista allí con el mismo MD5)
      if (_useSimulatedCloud) {
        final cloudFile = File(p.joinAll([_simulatedCloudDir.path, ...rel.split('/')]));
        await cloudFile.parent.create(recursive: true);
        await cloudFile.writeAsString(content);
      }

      // Asegurarnos de que no esté aún registrado en el índice local para forzar la detección MD5
      _entries.remove(rel);
    }

    // Y añadimos 1 archivo que SOLO está en el PC dentro de esa misma carpeta
    final newLocalRel = '$folderName/Nota-Nueva-Solo-En-Ubuntu.txt';
    final newLocalFile = File(p.joinAll([_localSyncPath, ...newLocalRel.split('/')]));
    await newLocalFile.writeAsString(
      'Este archivo sí es nuevo en el PC (${DateTime.now().toIso8601String()}).\n'
      'CucuDrive subirá únicamente este archivo y omitirá los otros 3 porque ya están en la nube con el mismo MD5.\n',
    );
    _entries.remove(newLocalRel);
    _invalidateEntriesCache();

    await synchronizeNow(reason: 'Carpeta añadida con archivos existentes en la nube');
  }

  /// Simula un cambio hecho en la nube desde otro ordenador o desde la web de Google Drive.
  Future<void> simulateCloudIncomingFile() async {
    if (!_useSimulatedCloud) {
      await synchronizeNow(reason: 'Comprobando cambios en Google Drive');
      return;
    }
    final hhmm = formatShortTimeSimple(DateTime.now());
    final rel = 'Recibidos de la Nube/Informe-Nube-${DateTime.now().second}s.md';
    final cloudFile = File(p.joinAll([_simulatedCloudDir.path, ...rel.split('/')]));
    await cloudFile.parent.create(recursive: true);
    await cloudFile.writeAsString(
      '# Documento subido en Google Drive ($hhmm)\n\n'
      'Detectado mediante `changes.list` y descargado automáticamente a `~/CucuDrive`.\n',
    );
    _simulatedBackend.bumpChangeCounter();
    await synchronizeNow(reason: 'Cambio detectado en la nube (changes.list)');
  }

  static String formatShortTimeSimple(DateTime dt) {
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    return '$hh:$mm:$ss';
  }

  static String _shortHomePath(String fullPath) {
    final home = Platform.environment['HOME'] ?? '';
    if (home.isNotEmpty && fullPath.startsWith(home)) {
      return '~${fullPath.substring(home.length)}';
    }
    return fullPath;
  }
}

class _LocalScanItem {
  const _LocalScanItem({
    required this.relativePath,
    required this.localAbsolutePath,
    required this.name,
    required this.isFolder,
    required this.size,
    required this.modifiedAt,
    this.md5,
  });

  final String relativePath;
  final String localAbsolutePath;
  final String name;
  final bool isFolder;
  final int size;
  final DateTime modifiedAt;
  final String? md5;
}

/// Vigilante inotify verdaderamente recursivo para Linux y Android.
///
/// Dado que el inotify del kernel de Linux no es recursivo por naturaleza
/// y `Directory.watch(recursive: true)` en Dart solo vigila la raíz de primer nivel,
/// esta clase engancha una subscripción a cada subdirectorio existente y detecta
/// dinámicamente la creación de nuevas subcarpetas para vigilarlas al instante.
class _RecursiveDirectoryWatcher {
  _RecursiveDirectoryWatcher(this.rootPath, this.onEvent, {this.isOmitted});

  final String rootPath;
  final void Function(FileSystemEvent event) onEvent;
  final bool Function(String relPath)? isOmitted;
  final Map<String, StreamSubscription<FileSystemEvent>> _subs = {};
  bool _cancelled = false;

  void start() {
    _watchDir(Directory(rootPath));
  }

  void _watchDir(Directory dir) {
    if (_cancelled) return;
    final path = dir.path;
    if (_subs.containsKey(path)) return;

    try {
      if (!dir.existsSync()) return;
      final sub = dir.watch(recursive: false).listen(
        (event) {
          if (_cancelled) return;
          onEvent(event);
          if (event is FileSystemCreateEvent && event.isDirectory) {
            final rawRel = p.posix.joinAll(p.split(p.relative(event.path, from: rootPath)));
            if (isOmitted == null || !isOmitted!(rawRel)) {
              _watchDir(Directory(event.path));
            }
          } else if (event is FileSystemMoveEvent && event.isDirectory) {
            _unwatchDir(event.path);
            final dest = event.destination;
            if (dest != null) {
              final rawRel = p.posix.joinAll(p.split(p.relative(dest, from: rootPath)));
              if (isOmitted == null || !isOmitted!(rawRel)) {
                _watchDir(Directory(dest));
              }
            }
          } else if (event is FileSystemDeleteEvent) {
            _unwatchDir(event.path);
          }
        },
        onError: (_) {
          _unwatchDir(path);
        },
      );
      _subs[path] = sub;

      // Recorrer subdirectorios existentes y enganchar vigilancia en cada uno
      dir.list(recursive: false, followLinks: false).listen(
        (entity) {
          if (_cancelled) return;
          if (entity is Directory) {
            final name = p.basename(entity.path);
            if (!GoogleDriveApiClient.isIgnoredSyncName(name)) {
              final rawRel = p.posix.joinAll(p.split(p.relative(entity.path, from: rootPath)));
              if (isOmitted == null || !isOmitted!(rawRel)) {
                _watchDir(entity);
              }
            }
          }
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  void _unwatchDir(String path) {
    _subs.remove(path)?.cancel();
    final prefix = '$path/';
    final toRemove = _subs.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in toRemove) {
      _subs.remove(k)?.cancel();
    }
  }

  void cancel() {
    _cancelled = true;
    for (final s in _subs.values) {
      s.cancel();
    }
    _subs.clear();
  }
}
