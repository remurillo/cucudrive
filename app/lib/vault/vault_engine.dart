import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../backup/backup_key_store.dart';
import '../drive_client.dart';
import '../models.dart';
import '../virtual_drive/webdav_server.dart';
import 'encrypted_drive_backend.dart';
import 'vault_crypto.dart';

/// Modo de acceso local que elige el usuario en este equipo para su Bóveda cifrada:
/// - [virtualDrive]: Unidad virtual montada en Nautilus (WebDAV local); cero archivos en claro en disco al bloquear.
/// - [localSynced]: Carpeta física sincronizada (`~/CucuDrive Bóveda`); acceso 100 % offline a velocidad de SSD.
/// - [cloudOnDemand]: Acceso directo bajo demanda (usado en Android); descifra en caché privada y borra al bloquear.
enum VaultAccessMode {
  virtualDrive,
  localSynced,
  cloudOnDemand;

  static VaultAccessMode parse(String? raw) => VaultAccessMode.values.firstWhere(
        (m) => m.name == raw,
        orElse: () => VaultAccessMode.virtualDrive,
      );
}

enum VaultActivityKind {
  created,
  unlocked,
  locked,
  uploaded,
  downloaded,
  deleted,
  folderCreated,
  moved,
  conflict,
  passwordChanged,
  modeChanged,
  error,
}

class VaultActivityEvent {
  const VaultActivityEvent({
    required this.timestamp,
    required this.kind,
    required this.title,
    required this.detail,
    this.bytes,
    this.containsSensitiveName = false,
    this.reviewed = false,
  });

  final DateTime timestamp;
  final VaultActivityKind kind;
  final String title;
  final String detail;
  final int? bytes;
  final bool containsSensitiveName;
  final bool reviewed;

  bool get isAlert =>
      kind == VaultActivityKind.error || kind == VaultActivityKind.conflict;

  bool get isUnreviewedAlert => isAlert && !reviewed;

  bool get isUnreviewedError => kind == VaultActivityKind.error && !reviewed;

  VaultActivityEvent copyWith({bool? reviewed}) {
    return VaultActivityEvent(
      timestamp: timestamp,
      kind: kind,
      title: title,
      detail: detail,
      bytes: bytes,
      containsSensitiveName: containsSensitiveName,
      reviewed: reviewed ?? this.reviewed,
    );
  }
}

class VaultSyncIndexEntry {
  const VaultSyncIndexEntry({
    required this.relativePath,
    required this.driveFileId,
    required this.isFolder,
    required this.plainSize,
    required this.localMtimeMs,
    required this.localSha256,
    required this.remoteMd5,
    required this.remoteMtimeMs,
  });

  final String relativePath;
  final String driveFileId;
  final bool isFolder;
  final int plainSize;
  final int localMtimeMs;
  final String localSha256;
  final String remoteMd5;
  final int remoteMtimeMs;

  Map<String, dynamic> toJson() => {
        'relativePath': relativePath,
        'driveFileId': driveFileId,
        'isFolder': isFolder,
        'plainSize': plainSize,
        'localMtimeMs': localMtimeMs,
        'localSha256': localSha256,
        'remoteMd5': remoteMd5,
        'remoteMtimeMs': remoteMtimeMs,
      };

  static VaultSyncIndexEntry fromJson(Map<String, dynamic> j) => VaultSyncIndexEntry(
        relativePath: (j['relativePath'] as String?) ?? '',
        driveFileId: (j['driveFileId'] as String?) ?? '',
        isFolder: (j['isFolder'] as bool?) ?? false,
        plainSize: (j['plainSize'] as num?)?.toInt() ?? 0,
        localMtimeMs: (j['localMtimeMs'] as num?)?.toInt() ?? 0,
        localSha256: (j['localSha256'] as String?) ?? '',
        remoteMd5: (j['remoteMd5'] as String?) ?? '',
        remoteMtimeMs: (j['remoteMtimeMs'] as num?)?.toInt() ?? 0,
      );
}

/// Motor completo de **CucuDrive Bóveda** (cifrado zero-knowledge de nombres y contenidos).
///
/// Soporta dos modos intercambiables sobre el mismo formato cifrado en Google Drive (`CucuDrive Bóveda`):
/// 1. **Unidad virtual (`VaultAccessMode.virtualDrive`)**: monta `CucuDrive Bóveda` en Nautilus vía WebDAV
///    local y al bloquear desmonta y borra la caché temporal (sin dejar rastro descifrado en SSD).
/// 2. **Carpeta local sincronizada (`VaultAccessMode.localSynced`)**: sincronización bidireccional con
///    vigilancia en tiempo real (`inotify`) y acceso offline desde `~/CucuDrive Bóveda`.
class VaultEngine extends ChangeNotifier {
  VaultEngine({
    required this.supportDir,
    required this.backendProvider,
    Directory? defaultLocalVaultDir,
    BackupKeyStore? keyStore,
    this.cloudOnly = false,
    this.enableBackgroundWatchers = true,
    this.integrateWithDesktop = true,
    this.kdfIterationsOverride,
    this.onLog,
  })  : _defaultLocalVaultDir = defaultLocalVaultDir ?? _resolveDefaultVaultDir(),
        _keyStore = keyStore ??
            (!cloudOnly && Platform.isLinux && !Platform.environment.containsKey('FLUTTER_TEST')
                ? LinuxLibsecretKeyStore.instance
                : const NoopBackupKeyStore()) {
    if (cloudOnly) {
      _mode = VaultAccessMode.cloudOnDemand;
      _autoLockMinutes = 15;
    }
  }

  static const String vaultRootFolderName = GoogleDriveApiClient.internalVaultRootFolder;
  static const String _keyringSecretId = 'cucudrive_vault_master_key_v1';
  static const String _virtualMountName = 'CucuDriveBoveda';
  static const String _virtualBookmarkLabel = 'CucuDrive Bóveda';
  static const int _virtualPreferredPort = 47393;

  final Directory supportDir;
  final DriveBackend? Function() backendProvider;
  final Directory _defaultLocalVaultDir;
  final BackupKeyStore _keyStore;
  final bool cloudOnly;
  final bool enableBackgroundWatchers;
  final bool integrateWithDesktop;
  final int? kdfIterationsOverride;
  final void Function(String message)? onLog;

  static Directory _resolveDefaultVaultDir() {
    final home = Platform.environment['HOME'] ?? Directory.current.path;
    return Directory(p.join(home, 'CucuDrive Bóveda'));
  }

  File get _settingsFile => File(p.join(supportDir.path, 'vault_settings.json'));
  File get _indexFile => File(p.join(supportDir.path, 'vault_index.json'));
  Directory get _cryptoTmpDir => Directory(p.join(supportDir.path, 'vault_crypto_tmp'));
  Directory get _previewCacheDir => Directory(p.join(supportDir.path, 'vault_preview_cache'));

  // Configuración persistida
  VaultAccessMode _mode = VaultAccessMode.virtualDrive;
  late String _localVaultPath = _defaultLocalVaultDir.path;
  int _autoLockMinutes = 30;
  bool _rememberInKeyring = false;

  // Estado remoto / sesión
  bool _initialized = false;
  bool _isCheckingRemote = false;
  bool _hasCheckedRemote = false;
  bool _hasRemoteVault = false;
  VaultManifest? _manifest;
  String? _manifestDriveId;

  // Estado desbloqueado
  VaultMasterKey? _masterKey;
  EncryptedDriveBackend? _encryptedBackend;
  CucuVirtualDriveService? _virtualDrive;
  bool _unlockedWithRecovery = false;

  // Estado de sincronización local
  bool _syncInFlight = false;
  bool _isSyncing = false;
  bool _syncPending = false;
  String _lastRemotePageToken = '';
  String _statusMessage = 'Bóveda bloqueada';
  String? _lastError;
  DateTime? _lastSyncedAt;
  final Map<String, VaultSyncIndexEntry> _syncIndex = {};
  _VaultRecursiveWatcher? _localWatcher;
  Timer? _debounceTimer;
  Timer? _pollTimer;
  Timer? _autoLockTimer;
  DateTime _ignoreWatcherUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastActivityAt = DateTime.now();

  // Estadísticas y actividad (en memoria; los nombres de archivo se borran al bloquear)
  int _cachedItemCount = 0;
  int _cachedTotalBytes = 0;
  final List<VaultActivityEvent> _activities = [];

  // Getters públicos
  bool get isInitialized => _initialized;
  bool get isCheckingRemote => _isCheckingRemote;
  bool get hasCheckedRemote => _hasCheckedRemote;
  bool get hasRemoteVault => _hasRemoteVault;
  bool get isUnlocked => _masterKey != null && !_masterKey!.isDisposed && _encryptedBackend != null;
  bool get unlockedWithRecovery => _unlockedWithRecovery;
  bool get isSyncing => _isSyncing;
  bool get isVirtualMounted => _virtualDrive?.isRunning ?? false;
  bool get isVirtualMountedInOs => _virtualDrive?.isMountedInOs ?? false;
  String? get virtualDavUrl => _virtualDrive?.davUrl;
  String? get virtualHttpUrl => _virtualDrive?.httpUrl;
  bool get canUseKeyring => _keyStore.isAvailable;
  VaultAccessMode get mode => _mode;
  String get localVaultPath => _localVaultPath;
  int get autoLockMinutes => _autoLockMinutes;
  bool get rememberInKeyring => _rememberInKeyring;
  String get statusMessage => _statusMessage;
  String? get lastError => _lastError;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  VaultManifest? get manifest => _manifest;
  EncryptedDriveBackend? get encryptedBackend => _encryptedBackend;
  int get cachedItemCount => _cachedItemCount;
  int get cachedTotalBytes => _cachedTotalBytes;
  List<VaultActivityEvent> get activities => List.unmodifiable(_activities);
  Map<String, VaultSyncIndexEntry> get syncIndex => Map.unmodifiable(_syncIndex);

  void _recordActivity({
    required VaultActivityKind kind,
    required String title,
    required String detail,
    int? bytes,
    bool containsSensitiveName = false,
  }) {
    _activities.insert(
      0,
      VaultActivityEvent(
        timestamp: DateTime.now(),
        kind: kind,
        title: title,
        detail: detail,
        bytes: bytes,
        containsSensitiveName: containsSensitiveName,
      ),
    );
    if (_activities.length > 200) {
      _activities.removeRange(200, _activities.length);
    }
  }

  int get unreviewedErrorCount =>
      _activities.where((e) => e.isUnreviewedError).length;

  int get unreviewedAlertCount =>
      _activities.where((e) => e.isUnreviewedAlert).length;

  void markActivityReviewed(VaultActivityEvent target, {bool reviewed = true}) {
    final idx = _activities.indexWhere(
      (e) => identical(e, target) ||
          (e.timestamp == target.timestamp &&
              e.kind == target.kind &&
              e.title == target.title &&
              e.detail == target.detail),
    );
    if (idx < 0 || _activities[idx].reviewed == reviewed) return;
    _activities[idx] = _activities[idx].copyWith(reviewed: reviewed);
    notifyListeners();
  }

  void markAllAlertsReviewed() {
    var changed = false;
    for (var i = 0; i < _activities.length; i++) {
      if (_activities[i].isUnreviewedAlert) {
        _activities[i] = _activities[i].copyWith(reviewed: true);
        changed = true;
      }
    }
    if (!changed) return;
    notifyListeners();
  }

  void dismissActivityEvent(VaultActivityEvent target) {
    final idx = _activities.indexWhere(
      (e) => identical(e, target) ||
          (e.timestamp == target.timestamp &&
              e.kind == target.kind &&
              e.title == target.title &&
              e.detail == target.detail),
    );
    if (idx < 0) return;
    _activities.removeAt(idx);
    notifyListeners();
  }

  void clearActivities() {
    if (_activities.isEmpty) return;
    _activities.clear();
    notifyListeners();
  }

  void _log(String msg) => onLog?.call('[BOVEDA] $msg');

  Future<void> init() async {
    if (_initialized) return;
    _loadSettings();
    // Limpiar posibles restos temporales descifrados de un cierre inesperado anterior
    await _wipeDirectoryContents(_cryptoTmpDir);
    await _wipeDirectoryContents(_previewCacheDir);
    await _wipeDirectoryContents(Directory(p.join(supportDir.path, 'vault_virtual_cache')));
    await _wipeDirectoryContents(Directory(p.join(supportDir.path, 'vault_virtual_tmp')));
    if (_mode == VaultAccessMode.localSynced) {
      _loadSyncIndex();
    }
    _initialized = true;
    notifyListeners();
  }

  /// Comprueba si ya existe una Bóveda (`cucuvault.json`) en Google Drive y, si el usuario activó
  /// recordar en el llavero (`libsecret`), intenta desbloquearla automáticamente.
  Future<void> checkRemoteStatus({bool attemptAutoUnlock = true}) async {
    final inner = backendProvider();
    if (inner == null) {
      _hasCheckedRemote = false;
      _hasRemoteVault = false;
      _statusMessage = 'Conecta primero tu cuenta de Google Drive';
      notifyListeners();
      return;
    }
    if (_isCheckingRemote) return;
    _isCheckingRemote = true;
    _lastError = null;
    notifyListeners();

    try {
      final fetched = await EncryptedDriveBackend.fetchRemoteManifest(
        inner: inner,
        tempDir: _cryptoTmpDir,
        vaultRootFolderName: vaultRootFolderName,
      );
      _hasCheckedRemote = true;
      if (fetched == null) {
        _hasRemoteVault = false;
        _manifest = null;
        _manifestDriveId = null;
        if (!isUnlocked) {
          _statusMessage = 'Sin bóveda configurada en Google Drive';
        }
      } else {
        _hasRemoteVault = true;
        _manifest = fetched.manifest;
        _manifestDriveId = fetched.driveFileId;
        if (!isUnlocked) {
          _statusMessage = 'Bóveda protegida y bloqueada';
        }
      }
    } catch (e) {
      _lastError = 'No se pudo consultar la Bóveda en Google Drive: $e';
      _log(_lastError!);
    } finally {
      _isCheckingRemote = false;
      notifyListeners();
    }

    if (attemptAutoUnlock && _hasRemoteVault && !isUnlocked && _rememberInKeyring && canUseKeyring) {
      await tryAutoUnlockFromKeyring();
    }
  }

  /// Crea una Bóveda nueva en Google Drive, devuelve la **clave de recuperación** (mostrar una sola vez)
  /// y deja la Bóveda desbloqueada en el modo elegido.
  Future<String> createVault({
    required String password,
    required VaultAccessMode mode,
    String? localVaultPath,
    bool rememberInKeyring = false,
  }) async {
    final inner = backendProvider();
    if (inner == null) {
      throw const VaultCryptoException('Conecta primero tu cuenta de Google Drive.');
    }
    _lastError = null;
    _statusMessage = 'Creando Bóveda cifrada…';
    notifyListeners();

    final created = await VaultCrypto.createVault(
      password: password,
      iterationsOverride: kdfIterationsOverride,
    );

    try {
      await inner.ensureRemoteFolder('', remoteRootFolderName: vaultRootFolderName);
      final uploaded = await EncryptedDriveBackend.uploadRemoteManifest(
        inner: inner,
        tempDir: _cryptoTmpDir,
        manifest: created.manifest,
        vaultRootFolderName: vaultRootFolderName,
      );

      _manifest = created.manifest;
      _manifestDriveId = uploaded.id;
      _hasRemoteVault = true;
      _hasCheckedRemote = true;
      _mode = cloudOnly ? VaultAccessMode.cloudOnDemand : mode;
      if (localVaultPath != null && localVaultPath.trim().isNotEmpty) {
        _localVaultPath = localVaultPath.trim();
      }
      _rememberInKeyring = !cloudOnly && rememberInKeyring && canUseKeyring;
      _saveSettings();

      await _activateUnlockedSession(
        masterKey: created.masterKey,
        inner: inner,
        unlockedByRecovery: false,
        saveToKeyringIfEnabled: true,
      );
      _recordActivity(
        kind: VaultActivityKind.created,
        title: 'Bóveda cifrada creada',
        detail: _mode == VaultAccessMode.cloudOnDemand
            ? 'Modo bajo demanda (móvil) · AES-256-GCM'
            : (_mode == VaultAccessMode.virtualDrive
                ? 'Modo Unidad virtual cifrada · AES-256-GCM'
                : 'Modo Carpeta local sincronizada ($_localVaultPath)'),
      );
      _log('Bóveda creada en modo ${_mode.name}.');
      return created.recoveryKey;
    } catch (e) {
      created.masterKey.zeroize();
      _lastError = '$e';
      _statusMessage = 'Error creando la Bóveda';
      notifyListeners();
      rethrow;
    }
  }

  /// Desbloquea una Bóveda existente usando la contraseña del usuario.
  Future<void> unlockWithPassword(
    String password, {
    bool? rememberInKeyring,
  }) async {
    final inner = backendProvider();
    if (inner == null) {
      throw const VaultCryptoException('Conecta primero tu cuenta de Google Drive.');
    }
    _lastError = null;
    _statusMessage = 'Verificando contraseña…';
    notifyListeners();

    final manifest = await _ensureManifestLoaded(inner);
    final key = await VaultCrypto.unlockWithPassword(manifest: manifest, password: password);

    if (rememberInKeyring != null) {
      _rememberInKeyring = rememberInKeyring && canUseKeyring;
      _saveSettings();
    }

    await _activateUnlockedSession(
      masterKey: key,
      inner: inner,
      unlockedByRecovery: false,
      saveToKeyringIfEnabled: true,
    );
    _recordActivity(
      kind: VaultActivityKind.unlocked,
      title: 'Bóveda desbloqueada',
      detail: _mode == VaultAccessMode.cloudOnDemand
          ? 'Acceso bajo demanda en caché privada'
          : (_mode == VaultAccessMode.virtualDrive
              ? 'Acceso por Unidad virtual cifrada'
              : 'Acceso por Carpeta local sincronizada'),
    );
    notifyListeners();
  }

  /// Desbloquea una Bóveda existente usando la clave de recuperación de 160 bits.
  Future<void> unlockWithRecoveryKey(String recoveryKey) async {
    final inner = backendProvider();
    if (inner == null) {
      throw const VaultCryptoException('Conecta primero tu cuenta de Google Drive.');
    }
    _lastError = null;
    _statusMessage = 'Verificando clave de recuperación…';
    notifyListeners();

    final manifest = await _ensureManifestLoaded(inner);
    final key = await VaultCrypto.unlockWithRecoveryKey(
      manifest: manifest,
      recoveryKey: recoveryKey,
    );

    await _activateUnlockedSession(
      masterKey: key,
      inner: inner,
      unlockedByRecovery: true,
      saveToKeyringIfEnabled: false,
    );
    _recordActivity(
      kind: VaultActivityKind.unlocked,
      title: 'Bóveda desbloqueada con clave de recuperación',
      detail: 'Pendiente de establecer una nueva contraseña',
    );
    notifyListeners();
  }

  /// Intenta desbloquear la Bóveda usando la Master Key guardada en el llavero seguro del sistema.
  Future<bool> tryAutoUnlockFromKeyring() async {
    if (isUnlocked || !_rememberInKeyring || !canUseKeyring) return false;
    final inner = backendProvider();
    if (inner == null) return false;
    try {
      final b64 = await _keyStore.readSecret(_keyringSecretId);
      if (b64 == null || b64.isEmpty) return false;
      final bytes = base64Decode(b64);
      if (bytes.length != VaultMasterKey.totalLength) return false;
      await _ensureManifestLoaded(inner);
      final key = VaultMasterKey(bytes);
      await _activateUnlockedSession(
        masterKey: key,
        inner: inner,
        unlockedByRecovery: false,
        saveToKeyringIfEnabled: false,
      );
      _recordActivity(
        kind: VaultActivityKind.unlocked,
        title: 'Bóveda desbloqueada desde el llavero',
        detail: _mode == VaultAccessMode.virtualDrive
            ? 'Unidad virtual cifrada montada'
            : 'Carpeta local sincronizada activa',
      );
      _log('Bóveda desbloqueada automáticamente desde el llavero del sistema.');
      notifyListeners();
      return true;
    } catch (e) {
      _log('No se pudo auto-desbloquear desde el llavero: $e');
      return false;
    }
  }

  /// Cambia la contraseña de la Bóveda re-envolviendo la Master Key (sin re-cifrar archivos).
  Future<void> changePassword({
    String? currentPassword,
    required String newPassword,
  }) async {
    final inner = backendProvider();
    final key = _masterKey;
    final manifest = _manifest;
    if (inner == null || key == null || manifest == null || !isUnlocked) {
      throw const VaultCryptoException('Desbloquea primero la Bóveda para cambiar la contraseña.');
    }
    // Si no fue desbloqueada con clave de recuperación, verificamos primero la contraseña actual
    if (!_unlockedWithRecovery) {
      if (currentPassword == null || currentPassword.isEmpty) {
        throw const VaultCryptoException('Introduce tu contraseña actual.');
      }
      final check = await VaultCrypto.unlockWithPassword(
        manifest: manifest,
        password: currentPassword,
      );
      check.zeroize();
    }

    final updatedManifest = await VaultCrypto.changePassword(
      manifest: manifest,
      masterKey: key,
      newPassword: newPassword,
    );
    final uploaded = await EncryptedDriveBackend.uploadRemoteManifest(
      inner: inner,
      tempDir: _cryptoTmpDir,
      manifest: updatedManifest,
      existingDriveId: _manifestDriveId,
      vaultRootFolderName: vaultRootFolderName,
    );
    _manifest = updatedManifest;
    _manifestDriveId = uploaded.id;
    _unlockedWithRecovery = false;
    _recordActivity(
      kind: VaultActivityKind.passwordChanged,
      title: 'Contraseña de la Bóveda cambiada',
      detail: 'Master Key re-envuelta sin re-cifrar archivos en Google Drive',
    );
    _log('Contraseña de la Bóveda actualizada correctamente (0 archivos re-cifrados).');
    notifyListeners();
  }

  /// Bloquea la Bóveda: desmonta la unidad virtual, borra cachés temporales descifradas y borra la clave de RAM.
  Future<void> lock({bool forgetKeyring = false}) async {
    _autoLockTimer?.cancel();
    _autoLockTimer = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    await _localWatcher?.cancel();
    _localWatcher = null;

    final vd = _virtualDrive;
    _virtualDrive = null;
    if (vd != null) {
      try {
        await vd.unmount(integrateWithDesktop: integrateWithDesktop);
      } catch (_) {}
      try {
        await vd.clearCache();
      } catch (_) {}
      vd.dispose();
    }

    await _wipeDirectoryContents(_cryptoTmpDir);
    await _wipeDirectoryContents(_previewCacheDir);

    _encryptedBackend = null;
    _masterKey?.zeroize();
    _masterKey = null;
    _unlockedWithRecovery = false;
    _syncInFlight = false;
    _isSyncing = false;
    _syncPending = false;
    _lastRemotePageToken = '';

    if (forgetKeyring) {
      _rememberInKeyring = false;
      _saveSettings();
      if (canUseKeyring) {
        try {
          await _keyStore.deleteSecret(_keyringSecretId);
        } catch (_) {}
      }
    }

    _statusMessage = _hasRemoteVault ? 'Bóveda bloqueada' : 'Sin bóveda configurada';
    // Por privacidad, al bloquear borramos de la actividad cualquier evento con nombres de archivo
    _activities.removeWhere((e) => e.containsSensitiveName);
    _recordActivity(
      kind: VaultActivityKind.locked,
      title: 'Bóveda bloqueada',
      detail: 'Clave borrada de RAM y cachés temporales limpiadas',
    );
    _log('Bóveda bloqueada y claves eliminadas de memoria.');
    notifyListeners();
  }

  /// Cambia entre Unidad virtual y Carpeta local sincronizada.
  /// Si pasa de Local → Virtual y [deleteLocalPlaintextFolder] es `true`, borra la carpeta en claro del SSD.
  Future<void> setMode(
    VaultAccessMode newMode, {
    String? customLocalPath,
    bool deleteLocalPlaintextFolder = false,
  }) async {
    final prevMode = _mode;
    if (customLocalPath != null && customLocalPath.trim().isNotEmpty) {
      _localVaultPath = customLocalPath.trim();
    }
    if (prevMode == newMode && customLocalPath == null) return;

    // Antes de desvincular y borrar la carpeta local, ejecutamos una última sincronización
    // para garantizar que ningún cambio reciente en disco se pierda.
    if (prevMode == VaultAccessMode.localSynced &&
        newMode == VaultAccessMode.virtualDrive &&
        deleteLocalPlaintextFolder &&
        isUnlocked) {
      await syncLocalNow(reason: 'Última sincronización antes de cambiar a Unidad virtual');
    }

    // Detener servicios activos del modo anterior
    _pollTimer?.cancel();
    _pollTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    await _localWatcher?.cancel();
    _localWatcher = null;

    final vd = _virtualDrive;
    _virtualDrive = null;
    if (vd != null) {
      try {
        await vd.unmount(integrateWithDesktop: integrateWithDesktop);
      } catch (_) {}
      try {
        await vd.clearCache();
      } catch (_) {}
      vd.dispose();
    }

    _mode = newMode;
    _saveSettings();

    if (newMode == VaultAccessMode.virtualDrive) {
      // En modo unidad virtual no conservamos índice con nombres en claro en disco
      _syncIndex.clear();
      try {
        if (await _indexFile.exists()) await _indexFile.delete();
      } catch (_) {}
      if (deleteLocalPlaintextFolder) {
        final localDir = Directory(_localVaultPath);
        if (await localDir.exists()) {
          try {
            await localDir.delete(recursive: true);
          } catch (e) {
            _log('Aviso borrando carpeta local al pasar a unidad virtual: $e');
          }
        }
      }
    } else {
      _loadSyncIndex();
    }

    if (isUnlocked) {
      await _startActiveModeServices();
    }
    _recordActivity(
      kind: VaultActivityKind.modeChanged,
      title: newMode == VaultAccessMode.virtualDrive
          ? 'Modo cambiado a Unidad virtual cifrada'
          : 'Modo cambiado a Carpeta local sincronizada',
      detail: newMode == VaultAccessMode.virtualDrive
          ? (deleteLocalPlaintextFolder
              ? 'Copia local eliminada tras sincronizar; acceso bajo demanda en Nautilus'
              : 'Carpeta local desvinculada; acceso bajo demanda en Nautilus')
          : 'Sincronizando en $_localVaultPath',
    );
    notifyListeners();
  }

  Future<void> setLocalVaultPath(String path) async {
    final clean = path.trim();
    if (clean.isEmpty || clean == _localVaultPath) return;
    _localVaultPath = clean;
    _saveSettings();
    if (isUnlocked && _mode == VaultAccessMode.localSynced) {
      await _localWatcher?.cancel();
      _localWatcher = null;
      _syncIndex.clear();
      await _startActiveModeServices();
    }
    notifyListeners();
  }

  void setAutoLockMinutes(int minutes) {
    _autoLockMinutes = minutes.clamp(0, 1440);
    _saveSettings();
    _resetAutoLockTimer();
    notifyListeners();
  }

  Future<void> setRememberInKeyring(bool enabled) async {
    _rememberInKeyring = enabled && canUseKeyring;
    _saveSettings();
    if (_rememberInKeyring && isUnlocked && _masterKey != null) {
      final raw = _masterKey!.rawBytes;
      try {
        await _keyStore.saveSecret(
          secretId: _keyringSecretId,
          label: 'CucuDrive Bóveda (clave maestra)',
          secretValue: base64Encode(raw),
        );
      } finally {
        raw.fillRange(0, raw.length, 0);
      }
    } else if (!_rememberInKeyring && canUseKeyring) {
      try {
        await _keyStore.deleteSecret(_keyringSecretId);
      } catch (_) {}
    }
    notifyListeners();
  }

  void touchActivity() {
    _lastActivityAt = DateTime.now();
    _resetAutoLockTimer();
  }

  /// Abre la Bóveda en el gestor de archivos nativo de Linux (Nautilus):
  /// - En modo Unidad virtual: abre `dav://127.0.0.1:.../CucuDriveBoveda`.
  /// - En modo Carpeta local: abre `~/CucuDrive Bóveda`.
  Future<bool> openInFileManager() async {
    if (!isUnlocked) return false;
    touchActivity();
    if (_mode == VaultAccessMode.virtualDrive) {
      return await _virtualDrive?.openInFileManager() ?? false;
    }
    if (!Platform.isLinux) return false;
    final dir = Directory(_localVaultPath);
    await dir.create(recursive: true);
    try {
      await Process.start('xdg-open', [dir.path], mode: ProcessStartMode.detached);
      return true;
    } catch (_) {
      return false;
    }
  }

  // ===========================================================================
  // Explorador y operaciones directas desde la pestaña Bóveda (ambos modos)
  // ===========================================================================

  Future<List<RemoteDriveItem>> browseFolder(String folderRelPath) async {
    final enc = _encryptedBackend;
    if (enc == null) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
    touchActivity();
    final items = await enc.listFolderChildren(
      folderRelPath,
      remoteRootFolderName: vaultRootFolderName,
    );
    items.sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return items;
  }

  Future<void> uploadFilesToVault(
    List<File> files, {
    String targetFolder = '',
  }) async {
    final enc = _encryptedBackend;
    if (enc == null) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
    touchActivity();
    final cleanFolder = targetFolder.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    _isSyncing = true;
    _lastError = null;
    notifyListeners();
    try {
      for (var i = 0; i < files.length; i++) {
        final f = files[i];
        if (!await f.exists()) continue;
        final name = p.basename(f.path);
        final rel = cleanFolder.isEmpty ? name : '$cleanFolder/$name';
        _statusMessage = 'Cifrando y subiendo $name (${i + 1}/${files.length})…';
        notifyListeners();

        if (_mode == VaultAccessMode.localSynced) {
          final localDest = File(p.joinAll([_localVaultPath, ...rel.split('/')]));
          await localDest.parent.create(recursive: true);
          _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 3));
          if (p.canonicalize(f.path) != p.canonicalize(localDest.path)) {
            await f.copy(localDest.path);
          }
          final uploaded = await enc.uploadFile(
            localFile: localDest,
            relativePath: rel,
            existingDriveId: _syncIndex[rel]?.driveFileId,
            remoteRootFolderName: vaultRootFolderName,
          );
          final stat = await localDest.stat();
          final sha = await VaultCrypto.sha256File(localDest);
          _syncIndex[rel] = VaultSyncIndexEntry(
            relativePath: rel,
            driveFileId: uploaded.id,
            isFolder: false,
            plainSize: stat.size,
            localMtimeMs: stat.modified.millisecondsSinceEpoch,
            localSha256: sha,
            remoteMd5: uploaded.md5Checksum ?? '',
            remoteMtimeMs: uploaded.modifiedAt.millisecondsSinceEpoch,
          );
          _saveSyncIndex();
          _recordActivity(
            kind: VaultActivityKind.uploaded,
            title: name,
            detail: 'Cifrado y subido a la Bóveda',
            bytes: stat.size,
            containsSensitiveName: true,
          );
        } else {
          final uploaded = await enc.uploadFile(
            localFile: f,
            relativePath: rel,
            remoteRootFolderName: vaultRootFolderName,
          );
          _virtualDrive?.invalidateMetadataCache(cleanFolder);
          _recordActivity(
            kind: VaultActivityKind.uploaded,
            title: name,
            detail: 'Cifrado y subido a la Bóveda',
            bytes: uploaded.size,
            containsSensitiveName: true,
          );
        }
      }
      await _refreshStatsSilent();
      _statusMessage = _mode == VaultAccessMode.virtualDrive
          ? 'Bóveda desbloqueada (Unidad virtual)'
          : 'Bóveda al día';
    } catch (e) {
      _lastError = '$e';
      rethrow;
    } finally {
      _isSyncing = false;
      notifyListeners();
    }
  }

  Future<void> createFolderInVault(String folderRelPath) async {
    final enc = _encryptedBackend;
    if (enc == null) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
    touchActivity();
    final cleanRel = folderRelPath.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
    if (cleanRel.isEmpty) return;

    final created = await enc.ensureRemoteFolder(
      cleanRel,
      remoteRootFolderName: vaultRootFolderName,
    );
    if (_mode == VaultAccessMode.localSynced) {
      final dir = Directory(p.joinAll([_localVaultPath, ...cleanRel.split('/')]));
      _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 3));
      await dir.create(recursive: true);
      _syncIndex[cleanRel] = VaultSyncIndexEntry(
        relativePath: cleanRel,
        driveFileId: created.id,
        isFolder: true,
        plainSize: 0,
        localMtimeMs: DateTime.now().millisecondsSinceEpoch,
        localSha256: '',
        remoteMd5: '',
        remoteMtimeMs: created.modifiedAt.millisecondsSinceEpoch,
      );
      _saveSyncIndex();
    } else {
      _virtualDrive?.invalidateMetadataCache(p.posix.dirname(cleanRel) == '.' ? '' : p.posix.dirname(cleanRel));
    }
    _recordActivity(
      kind: VaultActivityKind.folderCreated,
      title: p.posix.basename(cleanRel),
      detail: 'Carpeta cifrada creada en la Bóveda',
      containsSensitiveName: true,
    );
    notifyListeners();
  }

  Future<void> deleteItemFromVault(RemoteDriveItem item) async {
    final enc = _encryptedBackend;
    if (enc == null) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
    touchActivity();
    await enc.trashRemoteItem(item.id);
    if (_mode == VaultAccessMode.localSynced) {
      final targetPath = p.joinAll([_localVaultPath, ...item.relativePath.split('/')]);
      _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 3));
      final type = await FileSystemEntity.type(targetPath, followLinks: false);
      if (type == FileSystemEntityType.file) {
        await File(targetPath).delete();
      } else if (type == FileSystemEntityType.directory) {
        await Directory(targetPath).delete(recursive: true);
      }
      _syncIndex.remove(item.relativePath);
      if (item.isFolder) {
        final prefix = '${item.relativePath}/';
        _syncIndex.removeWhere((k, _) => k.startsWith(prefix));
      }
      _saveSyncIndex();
    } else {
      _virtualDrive?.invalidateMetadataCache(
        p.posix.dirname(item.relativePath) == '.' ? '' : p.posix.dirname(item.relativePath),
      );
    }
    await _refreshStatsSilent();
    _recordActivity(
      kind: VaultActivityKind.deleted,
      title: item.name,
      detail: item.isFolder ? 'Carpeta eliminada de la Bóveda' : 'Archivo eliminado de la Bóveda',
      containsSensitiveName: true,
    );
    notifyListeners();
  }

  /// Devuelve todas las rutas de carpetas descifradas de la Bóveda (incluyendo `''` = raíz).
  Future<List<String>> listAllVaultFolderPaths() async {
    final enc = _encryptedBackend;
    if (enc == null) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
    touchActivity();
    final tree = await enc.listRemoteTree(remoteRootFolderName: vaultRootFolderName);
    final folders = <String>{''};
    for (final item in tree.values) {
      if (item.isFolder) {
        folders.add(item.relativePath);
      } else {
        final parent = p.posix.dirname(item.relativePath);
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

  /// Renombra o mueve un archivo o carpeta dentro de la Bóveda cifrada (operación atómica O(1) en Drive).
  Future<void> renameOrMoveItemInVault(RemoteDriveItem item, String newRelPath) async {
    final enc = _encryptedBackend;
    if (enc == null) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
    touchActivity();
    final oldRel = item.relativePath;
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
    if (item.isFolder && cleanNew.startsWith('$oldRel/')) {
      throw ArgumentError('No se puede mover una carpeta dentro de sí misma.');
    }

    await enc.moveRemoteItem(
      driveFileId: item.id,
      newRelativePath: cleanNew,
      remoteRootFolderName: vaultRootFolderName,
    );

    if (_mode == VaultAccessMode.localSynced) {
      final oldLocal = p.joinAll([_localVaultPath, ...oldRel.split('/')]);
      final newLocal = p.joinAll([_localVaultPath, ...cleanNew.split('/')]);
      _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 3));
      final type = await FileSystemEntity.type(oldLocal, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        await Directory(p.dirname(newLocal)).create(recursive: true);
        if (type == FileSystemEntityType.directory) {
          await Directory(oldLocal).rename(newLocal);
        } else if (type == FileSystemEntityType.file) {
          await File(oldLocal).rename(newLocal);
        }
      }

      final oldIdx = _syncIndex.remove(oldRel);
      if (oldIdx != null) {
        _syncIndex[cleanNew] = VaultSyncIndexEntry(
          relativePath: cleanNew,
          driveFileId: oldIdx.driveFileId,
          isFolder: oldIdx.isFolder,
          plainSize: oldIdx.plainSize,
          localMtimeMs: oldIdx.localMtimeMs,
          localSha256: oldIdx.localSha256,
          remoteMd5: oldIdx.remoteMd5,
          remoteMtimeMs: DateTime.now().millisecondsSinceEpoch,
        );
      }
      if (item.isFolder) {
        final prefix = '$oldRel/';
        final toMove = _syncIndex.entries.where((kv) => kv.key.startsWith(prefix)).toList();
        for (final kv in toMove) {
          _syncIndex.remove(kv.key);
          final childNew = '$cleanNew/${kv.key.substring(prefix.length)}';
          final e = kv.value;
          _syncIndex[childNew] = VaultSyncIndexEntry(
            relativePath: childNew,
            driveFileId: e.driveFileId,
            isFolder: e.isFolder,
            plainSize: e.plainSize,
            localMtimeMs: e.localMtimeMs,
            localSha256: e.localSha256,
            remoteMd5: e.remoteMd5,
            remoteMtimeMs: e.remoteMtimeMs,
          );
        }
      }
      _saveSyncIndex();
    } else {
      final oldParent = p.posix.dirname(oldRel) == '.' ? '' : p.posix.dirname(oldRel);
      final newParent = p.posix.dirname(cleanNew) == '.' ? '' : p.posix.dirname(cleanNew);
      _virtualDrive?.invalidateMetadataCache(oldParent);
      _virtualDrive?.invalidateMetadataCache(newParent);
    }

    final oldParent = p.posix.dirname(oldRel);
    final newParent = p.posix.dirname(cleanNew);
    final isPureRename = oldParent == newParent;
    _recordActivity(
      kind: VaultActivityKind.moved,
      title: p.posix.basename(cleanNew),
      detail: isPureRename
          ? 'Renombrado desde ${item.name}'
          : 'Movido a ${newParent == '.' ? 'Bóveda' : newParent}',
      containsSensitiveName: true,
    );
    notifyListeners();
  }

  List<RemoteDriveItem> _pruneRedundantVaultDescendants(List<RemoteDriveItem> items) {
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

  /// Mueve varios archivos y/o carpetas dentro de la Bóveda a [targetFolderRelPath] (`''` = raíz).
  Future<int> moveItemsInVault(
    List<RemoteDriveItem> items,
    String targetFolderRelPath,
  ) async {
    final cleanTarget = targetFolderRelPath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    final topLevel = _pruneRedundantVaultDescendants(items);
    var moved = 0;
    for (final item in topLevel) {
      final destRel = cleanTarget.isEmpty ? item.name : '$cleanTarget/${item.name}';
      if (destRel == item.relativePath) continue;
      if (item.isFolder &&
          (cleanTarget == item.relativePath || cleanTarget.startsWith('${item.relativePath}/'))) {
        continue;
      }
      await renameOrMoveItemInVault(item, destRel);
      moved++;
    }
    return moved;
  }

  /// Elimina varios archivos y/o carpetas de la Bóveda de forma segura.
  Future<int> deleteItemsFromVault(List<RemoteDriveItem> items) async {
    final topLevel = _pruneRedundantVaultDescendants(items);
    var deleted = 0;
    for (final item in topLevel) {
      await deleteItemFromVault(item);
      deleted++;
    }
    return deleted;
  }

  /// Descifra (si es necesario) y abre un archivo de la Bóveda con la app predeterminada del sistema.
  Future<File> openVaultFile(RemoteDriveItem item) async {
    final enc = _encryptedBackend;
    if (enc == null) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
    touchActivity();
    File targetFile;
    if (_mode == VaultAccessMode.localSynced) {
      targetFile = File(p.joinAll([_localVaultPath, ...item.relativePath.split('/')]));
      if (!await targetFile.exists()) {
        await targetFile.parent.create(recursive: true);
        await enc.downloadFile(
          driveFileId: item.id,
          targetFile: targetFile,
          expectedSize: item.size,
        );
      }
    } else {
      await _previewCacheDir.create(recursive: true);
      final safeId = item.id.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      targetFile = File(p.join(_previewCacheDir.path, '${safeId}_${item.name}'));
      if (!await targetFile.exists() || targetFile.lengthSync() != item.size) {
        await enc.downloadFile(
          driveFileId: item.id,
          targetFile: targetFile,
          expectedSize: item.size,
        );
      }
    }
    if (Platform.isAndroid && !Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        await const MethodChannel('cucu/android').invokeMethod('openFile', targetFile.path);
      } catch (_) {}
    } else if (Platform.isLinux && !Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        await Process.start('xdg-open', [targetFile.path], mode: ProcessStartMode.detached);
      } catch (_) {}
    }
    return targetFile;
  }

  // ===========================================================================
  // Sincronización bidireccional cifrada (Modo Carpeta local sincronizada)
  // ===========================================================================

  /// Comprobación rápida y silenciosa en disco (<5 ms) para saber si hay cambios locales
  /// respecto a [_syncIndex] sin alterar la interfaz ni consultar Google Drive.
  Future<bool> _hasLocalVaultChangesSilent(Directory localRoot) async {
    final localTree = await _scanLocalVaultDir(localRoot);
    if (localTree.length != _syncIndex.length) return true;
    for (final entry in localTree.entries) {
      final idx = _syncIndex[entry.key];
      if (idx == null || idx.isFolder != entry.value.isFolder) return true;
      if (!entry.value.isFolder) {
        if (entry.value.size != idx.plainSize) return true;
        if ((entry.value.mtimeMs - idx.localMtimeMs).abs() > 2000) return true;
      }
    }
    return false;
  }

  Future<void> syncLocalNow({
    String reason = 'Sincronización de Bóveda',
    bool isBackground = false,
  }) async {
    if (!isUnlocked || _mode != VaultAccessMode.localSynced) return;
    if (_syncInFlight) {
      _syncPending = true;
      return;
    }
    final enc = _encryptedBackend;
    if (enc == null) return;

    _syncInFlight = true;
    var uiActivated = false;
    void activateSyncUi(String msg) {
      _isSyncing = true;
      _statusMessage = msg;
      uiActivated = true;
      notifyListeners();
    }

    if (!isBackground) {
      _lastError = null;
      activateSyncUi('Sincronizando Bóveda cifrada…');
    }

    try {
      final localRoot = Directory(_localVaultPath);
      await localRoot.create(recursive: true);

      // En segundo plano, comprobamos primero de forma 100 % silenciosa si hubo algún cambio
      // remoto (1 petición changes.list) o local (stat en disco). Si no cambió nada, salimos
      // sin activar "Sincronizando…" ni parpadear la UI.
      if (isBackground && _lastRemotePageToken.isNotEmpty) {
        var remoteHasChanges = false;
        try {
          final check = await enc.checkChangesSince(_lastRemotePageToken);
          remoteHasChanges = check.hasChanges;
          if (!remoteHasChanges && check.newPageToken.isNotEmpty) {
            _lastRemotePageToken = check.newPageToken;
          }
        } catch (_) {
          remoteHasChanges = true;
        }
        final localHasChanges = await _hasLocalVaultChangesSilent(localRoot);
        if (!remoteHasChanges && !localHasChanges) {
          return;
        }
      }

      // Capturar token antes de listRemoteTree para no perder cambios concurrentes
      String? preSyncToken;
      try {
        preSyncToken = await enc.getStartPageToken();
      } catch (_) {}

      // 1. Listar árbol remoto descifrado
      final remoteTree = await enc.listRemoteTree(
        remoteRootFolderName: vaultRootFolderName,
      );

      // 2. Escanear árbol local
      final localTree = await _scanLocalVaultDir(localRoot);

      // 3. Reconciliar carpetas y archivos
      final allPaths = <String>{
        ...remoteTree.keys,
        ...localTree.keys,
        ..._syncIndex.keys,
      }.toList()
        ..sort((a, b) => a.length.compareTo(b.length));

      var changesApplied = 0;

      // 3a. Carpetas primero (de menos profunda a más profunda)
      for (final rel in allPaths) {
        final local = localTree[rel];
        final remote = remoteTree[rel];
        final indexed = _syncIndex[rel];
        final isFolderCase = (local?.isFolder ?? false) ||
            (remote?.isFolder ?? false) ||
            (indexed?.isFolder ?? false);
        if (!isFolderCase) continue;

        if (local != null && remote == null) {
          if (indexed != null && indexed.isFolder) {
            activateSyncUi('Actualizando carpetas de la Bóveda…');
            // Borrada remotamente -> eliminar local si está vacía o completa
            _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 3));
            final d = Directory(local.absPath);
            if (await d.exists()) {
              try {
                await d.delete(recursive: true);
              } catch (_) {}
            }
            _syncIndex.remove(rel);
            changesApplied++;
          } else {
            activateSyncUi('Creando carpeta cifrada ${p.posix.basename(rel)}…');
            // Carpeta nueva local -> crear cifrada en Drive
            final created = await enc.ensureRemoteFolder(
              rel,
              remoteRootFolderName: vaultRootFolderName,
            );
            _syncIndex[rel] = VaultSyncIndexEntry(
              relativePath: rel,
              driveFileId: created.id,
              isFolder: true,
              plainSize: 0,
              localMtimeMs: local.mtimeMs,
              localSha256: '',
              remoteMd5: '',
              remoteMtimeMs: created.modifiedAt.millisecondsSinceEpoch,
            );
            changesApplied++;
          }
        } else if (local == null && remote != null) {
          if (indexed != null && indexed.isFolder) {
            activateSyncUi('Eliminando carpeta en Drive…');
            // Borrada localmente -> papelera en Drive
            await enc.trashRemoteItem(remote.id);
            _syncIndex.remove(rel);
            changesApplied++;
          } else {
            activateSyncUi('Creando carpeta local ${p.posix.basename(rel)}…');
            // Carpeta nueva remota -> crear en local
            _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 3));
            await Directory(p.joinAll([localRoot.path, ...rel.split('/')])).create(recursive: true);
            _syncIndex[rel] = VaultSyncIndexEntry(
              relativePath: rel,
              driveFileId: remote.id,
              isFolder: true,
              plainSize: 0,
              localMtimeMs: DateTime.now().millisecondsSinceEpoch,
              localSha256: '',
              remoteMd5: '',
              remoteMtimeMs: remote.modifiedAt.millisecondsSinceEpoch,
            );
            changesApplied++;
          }
        } else if (local != null && remote != null) {
          _syncIndex[rel] = VaultSyncIndexEntry(
            relativePath: rel,
            driveFileId: remote.id,
            isFolder: true,
            plainSize: 0,
            localMtimeMs: local.mtimeMs,
            localSha256: '',
            remoteMd5: '',
            remoteMtimeMs: remote.modifiedAt.millisecondsSinceEpoch,
          );
        } else {
          _syncIndex.remove(rel);
        }
      }

      // 3b. Archivos
      for (final rel in allPaths) {
        final local = localTree[rel];
        final remote = remoteTree[rel];
        final indexed = _syncIndex[rel];
        if ((local?.isFolder ?? false) || (remote?.isFolder ?? false) || (indexed?.isFolder ?? false)) {
          continue;
        }

        if (local != null && remote == null) {
          if (indexed != null) {
            activateSyncUi('Eliminando ${p.posix.basename(rel)}…');
            // Borrado en Drive desde otro dispositivo -> eliminar local
            _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 3));
            final f = File(local.absPath);
            if (await f.exists()) {
              await f.delete();
            }
            _syncIndex.remove(rel);
            changesApplied++;
          } else {
            // Archivo nuevo local -> cifrar y subir
            activateSyncUi('Cifrando y subiendo ${p.posix.basename(rel)}…');
            final f = File(local.absPath);
            final sha = await VaultCrypto.sha256File(f);
            final uploaded = await enc.uploadFile(
              localFile: f,
              relativePath: rel,
              remoteRootFolderName: vaultRootFolderName,
            );
            _syncIndex[rel] = VaultSyncIndexEntry(
              relativePath: rel,
              driveFileId: uploaded.id,
              isFolder: false,
              plainSize: local.size,
              localMtimeMs: local.mtimeMs,
              localSha256: sha,
              remoteMd5: uploaded.md5Checksum ?? '',
              remoteMtimeMs: uploaded.modifiedAt.millisecondsSinceEpoch,
            );
            _recordActivity(
              kind: VaultActivityKind.uploaded,
              title: p.posix.basename(rel),
              detail: 'Cifrado y subido desde carpeta local',
              bytes: local.size,
              containsSensitiveName: true,
            );
            changesApplied++;
          }
        } else if (local == null && remote != null) {
          if (indexed != null) {
            activateSyncUi('Eliminando ${p.posix.basename(rel)} en Drive…');
            // Borrado localmente -> papelera en Drive
            await enc.trashRemoteItem(remote.id);
            _syncIndex.remove(rel);
            changesApplied++;
          } else {
            // Archivo nuevo remoto -> descargar y descifrar
            activateSyncUi('Descifrando ${p.posix.basename(rel)}…');
            final target = File(p.joinAll([localRoot.path, ...rel.split('/')]));
            _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 4));
            await enc.downloadFile(
              driveFileId: remote.id,
              targetFile: target,
              expectedSize: remote.size,
            );
            final stat = await target.stat();
            final sha = await VaultCrypto.sha256File(target);
            _syncIndex[rel] = VaultSyncIndexEntry(
              relativePath: rel,
              driveFileId: remote.id,
              isFolder: false,
              plainSize: stat.size,
              localMtimeMs: stat.modified.millisecondsSinceEpoch,
              localSha256: sha,
              remoteMd5: remote.md5Checksum ?? '',
              remoteMtimeMs: remote.modifiedAt.millisecondsSinceEpoch,
            );
            _recordActivity(
              kind: VaultActivityKind.downloaded,
              title: p.posix.basename(rel),
              detail: 'Descargado y descifrado en carpeta local',
              bytes: stat.size,
              containsSensitiveName: true,
            );
            changesApplied++;
          }
        } else if (local != null && remote != null) {
          final f = File(local.absPath);
          final remoteMd5 = remote.md5Checksum ?? '';
          if (indexed == null) {
            // Primera sincronización con archivo presente en ambos lados:
            // descargamos a temporal para comparar SHA-256 real y evitar conflictos falsos.
            final localSha = await VaultCrypto.sha256File(f);
            if (local.size == remote.size) {
              final probe = File(
                p.join(_cryptoTmpDir.path, 'probe_${DateTime.now().microsecondsSinceEpoch}.tmp'),
              );
              try {
                await enc.downloadFile(
                  driveFileId: remote.id,
                  targetFile: probe,
                  expectedSize: remote.size,
                );
                final remoteSha = await VaultCrypto.sha256File(probe);
                if (remoteSha == localSha) {
                  _syncIndex[rel] = VaultSyncIndexEntry(
                    relativePath: rel,
                    driveFileId: remote.id,
                    isFolder: false,
                    plainSize: local.size,
                    localMtimeMs: local.mtimeMs,
                    localSha256: localSha,
                    remoteMd5: remoteMd5,
                    remoteMtimeMs: remote.modifiedAt.millisecondsSinceEpoch,
                  );
                  continue;
                }
              } finally {
                try {
                  if (await probe.exists()) await probe.delete();
                } catch (_) {}
              }
            }
            activateSyncUi('Resolviendo conflicto en ${p.posix.basename(rel)}…');
            // Contenido distinto -> conservar ambos (copia conflicto local + bajar remoto)
            await _preserveConflictAndDownloadRemote(
              localRoot: localRoot,
              rel: rel,
              localFile: f,
              remote: remote,
              enc: enc,
            );
            changesApplied++;
            continue;
          }

          final remoteChanged = remoteMd5.isNotEmpty
              ? remoteMd5 != indexed.remoteMd5
              : (remote.modifiedAt.millisecondsSinceEpoch - indexed.remoteMtimeMs).abs() > 2000;

          var localChanged = false;
          String? computedLocalSha;
          if (local.size != indexed.plainSize) {
            localChanged = true;
          } else if ((local.mtimeMs - indexed.localMtimeMs).abs() > 2000) {
            computedLocalSha = await VaultCrypto.sha256File(f);
            localChanged = computedLocalSha != indexed.localSha256;
          }

          if (!localChanged && !remoteChanged) {
            continue;
          } else if (localChanged && !remoteChanged) {
            activateSyncUi('Actualizando ${p.posix.basename(rel)} en Bóveda…');
            final sha = computedLocalSha ?? await VaultCrypto.sha256File(f);
            final uploaded = await enc.uploadFile(
              localFile: f,
              relativePath: rel,
              existingDriveId: remote.id,
              remoteRootFolderName: vaultRootFolderName,
            );
            _syncIndex[rel] = VaultSyncIndexEntry(
              relativePath: rel,
              driveFileId: uploaded.id,
              isFolder: false,
              plainSize: local.size,
              localMtimeMs: local.mtimeMs,
              localSha256: sha,
              remoteMd5: uploaded.md5Checksum ?? '',
              remoteMtimeMs: uploaded.modifiedAt.millisecondsSinceEpoch,
            );
            _recordActivity(
              kind: VaultActivityKind.uploaded,
              title: p.posix.basename(rel),
              detail: 'Cifrado y subido desde carpeta local',
              bytes: local.size,
              containsSensitiveName: true,
            );
            changesApplied++;
          } else if (!localChanged && remoteChanged) {
            activateSyncUi('Descargando actualización de ${p.posix.basename(rel)}…');
            _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 4));
            await enc.downloadFile(
              driveFileId: remote.id,
              targetFile: f,
              expectedSize: remote.size,
            );
            final stat = await f.stat();
            final sha = await VaultCrypto.sha256File(f);
            _syncIndex[rel] = VaultSyncIndexEntry(
              relativePath: rel,
              driveFileId: remote.id,
              isFolder: false,
              plainSize: stat.size,
              localMtimeMs: stat.modified.millisecondsSinceEpoch,
              localSha256: sha,
              remoteMd5: remoteMd5,
              remoteMtimeMs: remote.modifiedAt.millisecondsSinceEpoch,
            );
            changesApplied++;
          } else {
            activateSyncUi('Resolviendo conflicto en ${p.posix.basename(rel)}…');
            await _preserveConflictAndDownloadRemote(
              localRoot: localRoot,
              rel: rel,
              localFile: f,
              remote: remote,
              enc: enc,
            );
            changesApplied++;
          }
        } else {
          _syncIndex.remove(rel);
        }
      }

      if (changesApplied > 0 || !isBackground) {
        _saveSyncIndex();
      }
      if (changesApplied > 0) {
        try {
          _lastRemotePageToken = await enc.getStartPageToken();
        } catch (_) {}
      } else if (preSyncToken != null && preSyncToken.isNotEmpty) {
        _lastRemotePageToken = preSyncToken;
      }

      final newCount = _syncIndex.values.where((e) => !e.isFolder).length;
      final newBytes = _syncIndex.values
          .where((e) => !e.isFolder)
          .fold<int>(0, (sum, e) => sum + e.plainSize);
      final statsChanged = newCount != _cachedItemCount || newBytes != _cachedTotalBytes;
      _cachedItemCount = newCount;
      _cachedTotalBytes = newBytes;
      _lastSyncedAt = DateTime.now();
      if (uiActivated || statsChanged || !isBackground) {
        _statusMessage = 'Bóveda al día · $_cachedItemCount archivo${_cachedItemCount == 1 ? '' : 's'}';
      }
      if (changesApplied > 0) {
        _log('Sincronización de Bóveda ($reason): $changesApplied cambios aplicados.');
      }
    } catch (e) {
      _lastError = 'Error sincronizando Bóveda: $e';
      _statusMessage = 'Error en sincronización de Bóveda';
      uiActivated = true;
      _recordActivity(
        kind: VaultActivityKind.error,
        title: 'Error en sincronización de Bóveda',
        detail: '$e',
      );
      _log(_lastError!);
    } finally {
      _syncInFlight = false;
      final wasUiActive = _isSyncing || uiActivated;
      _isSyncing = false;
      if (wasUiActive) {
        notifyListeners();
      }
      if (_syncPending && isUnlocked && _mode == VaultAccessMode.localSynced) {
        _syncPending = false;
        unawaited(syncLocalNow(reason: 'Cambios pendientes en Bóveda', isBackground: true));
      }
    }
  }

  Future<void> _preserveConflictAndDownloadRemote({
    required Directory localRoot,
    required String rel,
    required File localFile,
    required RemoteDriveItem remote,
    required EncryptedDriveBackend enc,
  }) async {
    final now = DateTime.now();
    final stamp =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}-${now.minute.toString().padLeft(2, '0')}';
    final ext = p.posix.extension(rel);
    final stem = ext.isEmpty ? rel : rel.substring(0, rel.length - ext.length);
    final conflictRel = '$stem (conflicto $stamp)$ext';
    final conflictFile = File(p.joinAll([localRoot.path, ...conflictRel.split('/')]));

    _ignoreWatcherUntil = DateTime.now().add(const Duration(seconds: 5));
    await localFile.copy(conflictFile.path);

    // Subir la copia conflicto cifrada para no perder nada
    final conflictSha = await VaultCrypto.sha256File(conflictFile);
    final uploadedConflict = await enc.uploadFile(
      localFile: conflictFile,
      relativePath: conflictRel,
      remoteRootFolderName: vaultRootFolderName,
    );
    final conflictStat = await conflictFile.stat();
    _syncIndex[conflictRel] = VaultSyncIndexEntry(
      relativePath: conflictRel,
      driveFileId: uploadedConflict.id,
      isFolder: false,
      plainSize: conflictStat.size,
      localMtimeMs: conflictStat.modified.millisecondsSinceEpoch,
      localSha256: conflictSha,
      remoteMd5: uploadedConflict.md5Checksum ?? '',
      remoteMtimeMs: uploadedConflict.modifiedAt.millisecondsSinceEpoch,
    );

    // Descargar versión remota en la ruta original
    await enc.downloadFile(
      driveFileId: remote.id,
      targetFile: localFile,
      expectedSize: remote.size,
    );
    final stat = await localFile.stat();
    final sha = await VaultCrypto.sha256File(localFile);
    _syncIndex[rel] = VaultSyncIndexEntry(
      relativePath: rel,
      driveFileId: remote.id,
      isFolder: false,
      plainSize: stat.size,
      localMtimeMs: stat.modified.millisecondsSinceEpoch,
      localSha256: sha,
      remoteMd5: remote.md5Checksum ?? '',
      remoteMtimeMs: remote.modifiedAt.millisecondsSinceEpoch,
    );
  }

  // ===========================================================================
  // Helpers internos
  // ===========================================================================

  Future<VaultManifest> _ensureManifestLoaded(DriveBackend inner) async {
    if (_manifest != null) return _manifest!;
    final fetched = await EncryptedDriveBackend.fetchRemoteManifest(
      inner: inner,
      tempDir: _cryptoTmpDir,
      vaultRootFolderName: vaultRootFolderName,
    );
    if (fetched == null) {
      throw const VaultCryptoException('No existe ninguna Bóveda en Google Drive todavía.');
    }
    _manifest = fetched.manifest;
    _manifestDriveId = fetched.driveFileId;
    _hasRemoteVault = true;
    _hasCheckedRemote = true;
    return fetched.manifest;
  }

  Future<void> _activateUnlockedSession({
    required VaultMasterKey masterKey,
    required DriveBackend inner,
    required bool unlockedByRecovery,
    required bool saveToKeyringIfEnabled,
  }) async {
    _masterKey?.zeroize();
    _masterKey = masterKey;
    _unlockedWithRecovery = unlockedByRecovery;
    _encryptedBackend = EncryptedDriveBackend(
      inner: inner,
      masterKey: masterKey,
      tempDir: _cryptoTmpDir,
      chunkSize: _manifest?.chunkSize ?? VaultManifest.defaultChunkSize,
      vaultRootFolderName: vaultRootFolderName,
    );

    if (saveToKeyringIfEnabled && _rememberInKeyring && canUseKeyring) {
      final raw = masterKey.rawBytes;
      try {
        await _keyStore.saveSecret(
          secretId: _keyringSecretId,
          label: 'CucuDrive Bóveda (clave maestra)',
          secretValue: base64Encode(raw),
        );
      } finally {
        raw.fillRange(0, raw.length, 0);
      }
    }

    _lastActivityAt = DateTime.now();
    _resetAutoLockTimer();
    await _startActiveModeServices();
    notifyListeners();
  }

  Future<void> _startActiveModeServices() async {
    if (!isUnlocked) return;
    if (_mode == VaultAccessMode.cloudOnDemand || cloudOnly) {
      await _refreshStatsSilent();
      _statusMessage = 'Bóveda desbloqueada (bajo demanda)';
    } else if (_mode == VaultAccessMode.virtualDrive) {
      final vd = CucuVirtualDriveService(
        supportDir: supportDir,
        backendProvider: () => _encryptedBackend,
        remoteRootFolderProvider: () => vaultRootFolderName,
        mountName: _virtualMountName,
        bookmarkLabel: _virtualBookmarkLabel,
        cacheDirName: 'vault_virtual_cache',
        tmpDirName: 'vault_virtual_tmp',
        preferredPort: _virtualPreferredPort,
        onCloudWrite: (relPath) {
          touchActivity();
          if (relPath.isNotEmpty) {
            _recordActivity(
              kind: VaultActivityKind.uploaded,
              title: p.posix.basename(relPath),
              detail: 'Guardado y cifrado desde Unidad virtual',
              containsSensitiveName: true,
            );
          }
          unawaited(_refreshStatsSilent());
        },
        onActivity: touchActivity,
        onLog: onLog,
      );
      _virtualDrive = vd;
      await vd.mount(integrateWithDesktop: integrateWithDesktop);
      await _refreshStatsSilent();
      _statusMessage = 'Bóveda desbloqueada (Unidad virtual)';
    } else {
      _loadSyncIndex();
      await Directory(_localVaultPath).create(recursive: true);
      await syncLocalNow(reason: 'Desbloqueo de Bóveda');
      if (enableBackgroundWatchers) {
        _startLocalWatcher();
        _pollTimer?.cancel();
        _pollTimer = Timer.periodic(const Duration(seconds: 20), (_) {
          if (isUnlocked && _mode == VaultAccessMode.localSynced && !_syncInFlight) {
            unawaited(syncLocalNow(reason: 'Sondeo periódico de Bóveda', isBackground: true));
          }
        });
      }
    }
  }

  void _startLocalWatcher() {
    _localWatcher?.cancel();
    _localWatcher = _VaultRecursiveWatcher(
      _localVaultPath,
      () {
        if (!isUnlocked || _mode != VaultAccessMode.localSynced) return;
        if (DateTime.now().isBefore(_ignoreWatcherUntil)) return;
        touchActivity();
        _debounceTimer?.cancel();
        _debounceTimer = Timer(const Duration(milliseconds: 1200), () {
          if (isUnlocked && _mode == VaultAccessMode.localSynced) {
            unawaited(syncLocalNow(reason: 'Cambio local en Bóveda', isBackground: true));
          }
        });
      },
    )..start();
  }

  void _resetAutoLockTimer() {
    _autoLockTimer?.cancel();
    _autoLockTimer = null;
    if (!isUnlocked || _autoLockMinutes <= 0) return;
    _autoLockTimer = Timer(Duration(minutes: _autoLockMinutes), () {
      if (!isUnlocked) return;
      final elapsed = DateTime.now().difference(_lastActivityAt);
      if (elapsed.inMinutes >= _autoLockMinutes) {
        _log('Bloqueo automático de la Bóveda tras $_autoLockMinutes min de inactividad.');
        unawaited(lock());
      } else {
        _resetAutoLockTimer();
      }
    });
  }

  Future<void> _refreshStatsSilent() async {
    final enc = _encryptedBackend;
    if (enc == null) return;
    try {
      final tree = await enc.listRemoteTree(remoteRootFolderName: vaultRootFolderName);
      var count = 0;
      var bytes = 0;
      for (final item in tree.values) {
        if (!item.isFolder) {
          count++;
          bytes += item.size;
        }
      }
      _cachedItemCount = count;
      _cachedTotalBytes = bytes;
      notifyListeners();
    } catch (_) {}
  }

  Future<Map<String, ({String absPath, bool isFolder, int size, int mtimeMs})>>
      _scanLocalVaultDir(Directory root) async {
    final result = <String, ({String absPath, bool isFolder, int size, int mtimeMs})>{};
    if (!await root.exists()) return result;
    final stack = <Directory>[root];
    while (stack.isNotEmpty) {
      final dir = stack.removeLast();
      try {
        await for (final entity in dir.list(followLinks: false)) {
          final name = p.basename(entity.path);
          if (GoogleDriveApiClient.isIgnoredSyncName(name)) continue;
          final rel = p.posix.joinAll(p.split(p.relative(entity.path, from: root.path)));
          if (rel.isEmpty || GoogleDriveApiClient.isIgnoredRelPath(rel)) continue;
          final stat = await entity.stat();
          if (entity is Directory) {
            stack.add(entity);
            result[rel] = (
              absPath: entity.path,
              isFolder: true,
              size: 0,
              mtimeMs: stat.modified.millisecondsSinceEpoch,
            );
          } else if (entity is File) {
            result[rel] = (
              absPath: entity.path,
              isFolder: false,
              size: stat.size,
              mtimeMs: stat.modified.millisecondsSinceEpoch,
            );
          }
        }
      } catch (_) {}
    }
    return result;
  }

  Future<void> _wipeDirectoryContents(Directory dir) async {
    try {
      if (!await dir.exists()) return;
      await for (final entity in dir.list()) {
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  void _loadSettings() {
    if (!_settingsFile.existsSync()) return;
    try {
      final raw = jsonDecode(_settingsFile.readAsStringSync()) as Map<String, dynamic>;
      _mode = cloudOnly
          ? VaultAccessMode.cloudOnDemand
          : VaultAccessMode.parse(raw['mode'] as String?);
      final savedPath = (raw['localVaultPath'] as String?)?.trim();
      if (savedPath != null && savedPath.isNotEmpty) {
        _localVaultPath = savedPath;
      }
      _autoLockMinutes = ((raw['autoLockMinutes'] as num?)?.toInt() ?? (cloudOnly ? 15 : 30)).clamp(0, 1440);
      _rememberInKeyring = !cloudOnly && (raw['rememberInKeyring'] as bool? ?? false) && canUseKeyring;
    } catch (_) {}
  }

  void _saveSettings() {
    try {
      _settingsFile.parent.createSync(recursive: true);
      _settingsFile.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'mode': _mode.name,
          'localVaultPath': _localVaultPath,
          'autoLockMinutes': _autoLockMinutes,
          'rememberInKeyring': _rememberInKeyring,
        }),
      );
    } catch (_) {}
  }

  void _loadSyncIndex() {
    _syncIndex.clear();
    if (!_indexFile.existsSync()) return;
    try {
      final raw = jsonDecode(_indexFile.readAsStringSync()) as Map<String, dynamic>;
      final rawEntries = raw['entries'] as Map<String, dynamic>? ?? const {};
      for (final e in rawEntries.entries) {
        if (e.value is Map<String, dynamic>) {
          _syncIndex[e.key] = VaultSyncIndexEntry.fromJson(e.value as Map<String, dynamic>);
        }
      }
    } catch (_) {}
  }

  void _saveSyncIndex() {
    if (_mode != VaultAccessMode.localSynced) return;
    try {
      _indexFile.parent.createSync(recursive: true);
      final data = {
        'version': 1,
        'entries': {
          for (final e in _syncIndex.entries) e.key: e.value.toJson(),
        },
      };
      _indexFile.writeAsStringSync(jsonEncode(data));
    } catch (_) {}
  }

  /// Limpieza segura síncrona al cerrar la aplicación (desmonta unidad virtual, borra cachés y clave de RAM).
  void prepareForShutdownSync() {
    _autoLockTimer?.cancel();
    _autoLockTimer = null;
    _pollTimer?.cancel();
    _pollTimer = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    unawaited(_localWatcher?.cancel());
    _localWatcher = null;

    final vd = _virtualDrive;
    _virtualDrive = null;
    if (vd != null) {
      vd.unmountAndWipeSync(integrateWithDesktop: integrateWithDesktop);
      vd.dispose();
    }

    for (final dir in [_cryptoTmpDir, _previewCacheDir]) {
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

    _encryptedBackend = null;
    _masterKey?.zeroize();
    _masterKey = null;
    _unlockedWithRecovery = false;
  }

  /// Limpieza segura asíncrona al cerrar la aplicación.
  Future<void> prepareForShutdown() async {
    await lock();
  }

  @override
  void dispose() {
    _autoLockTimer?.cancel();
    _pollTimer?.cancel();
    _debounceTimer?.cancel();
    unawaited(_localWatcher?.cancel());
    final vd = _virtualDrive;
    _virtualDrive = null;
    if (vd != null) {
      vd.dispose();
    }
    _masterKey?.zeroize();
    _masterKey = null;
    super.dispose();
  }
}

class _VaultRecursiveWatcher {
  _VaultRecursiveWatcher(this.rootPath, this.onChange);

  final String rootPath;
  final VoidCallback onChange;
  final Map<String, StreamSubscription<FileSystemEvent>> _subs = {};
  bool _disposed = false;

  Future<void> start() async {
    final root = Directory(rootPath);
    if (!await root.exists()) return;
    await _watchDir(root);
  }

  Future<void> _watchDir(Directory dir) async {
    if (_disposed || _subs.containsKey(dir.path)) return;
    try {
      final sub = dir.watch(recursive: false).listen((event) {
        if (_disposed) return;
        final base = p.basename(event.path);
        if (GoogleDriveApiClient.isIgnoredSyncName(base)) return;
        if (event is FileSystemCreateEvent && event.isDirectory) {
          unawaited(_watchDir(Directory(event.path)));
        } else if (event is FileSystemDeleteEvent) {
          final removed = _subs.remove(event.path);
          unawaited(removed?.cancel());
        }
        onChange();
      }, onError: (_) {});
      _subs[dir.path] = sub;

      await for (final entity in dir.list(followLinks: false)) {
        if (_disposed) return;
        if (entity is Directory && !GoogleDriveApiClient.isIgnoredSyncName(p.basename(entity.path))) {
          await _watchDir(entity);
        }
      }
    } catch (_) {}
  }

  Future<void> cancel() async {
    _disposed = true;
    final list = _subs.values.toList();
    _subs.clear();
    for (final s in list) {
      try {
        await s.cancel();
      } catch (_) {}
    }
  }
}
