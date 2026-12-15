import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'tv_drive_client.dart';
import 'tv_models.dart';
import 'tv_thumbnail_cache.dart';
import 'tv_update.dart';

/// Estado global de CucuDrive TV: sesión de solo lectura, PIN de 4 dígitos,
/// exclusiones de carpetas, accesos directos y ajustes de presentación.
class TvAppState extends ChangeNotifier {
  TvAppState({
    this._supportDirOverride,
    this._driveServiceOverride,
    this._updaterOverride,
    this._thumbnailCacheOverride,
    bool initialLibrarySetupCompleted = false,
  }) : _librarySetupCompleted = initialLibrarySetupCompleted;

  final Directory? _supportDirOverride;
  final TvDriveService? _driveServiceOverride;
  final TvUpdater? _updaterOverride;
  final TvThumbnailCache? _thumbnailCacheOverride;
  TvUpdater? _updater;
  TvThumbnailCache? _thumbnailCache;

  late Directory _supportDir;
  bool _initialized = false;

  // Sesión Google Drive (solo lectura)
  String _accountEmail = '';
  String _cucuRootFolderName = 'CucuDrive';
  TvOAuthConfig? _oauthConfig;
  TvOAuthTokens? _oauthTokens;
  TvDriveService? _driveService;

  // Seguridad con PIN de 4 dígitos
  bool _pinEnabled = false;
  String? _pinSalt;
  String? _pinHash;
  int _pinAutoLockMinutes = 5; // 0 = solo al abrir o al volver del reposo
  bool _isLocked = false;
  bool _pendingOptionalPinSetup = false;
  DateTime _lastInteractionAt = DateTime.now();

  // Preferencias de navegación, biblioteca multimedia y exclusiones
  final Set<String> _customExcludedFolders = {};
  final List<TvFavoriteFolder> _favoriteFolders = [];
  final List<TvFavoriteFolder> _libraryFolders = [];
  bool _librarySetupCompleted;
  bool _startInMyDrive = true;

  // Preferencias de diapositivas y modo marco digital
  int _slideshowIntervalSeconds = 8;
  TvSlideshowOrder _slideshowOrder = TvSlideshowOrder.newestFirst;
  bool _slideshowIncludeVideos = true;
  bool _slideshowIncludeSubfolders = true;
  bool _slideshowMuteVideos = false;
  int _slideshowMaxVideoSeconds = 0; // 0 = vídeo completo
  bool _kenBurnsEnabled = false;
  bool _showPhotoDateOverlay = true;
  bool _showClockOverlay = false;

  bool get initialized => _initialized;
  bool get isLinked =>
      _driveServiceOverride != null ||
      (_oauthConfig != null &&
          _oauthConfig!.isValid &&
          _oauthTokens != null &&
          _oauthTokens!.refreshToken.isNotEmpty);
  String get accountEmail => _accountEmail;
  String get cucuRootFolderName => _cucuRootFolderName;
  TvDriveService? get driveService => _driveServiceOverride ?? _driveService;
  TvUpdater? get updater => _updaterOverride ?? _updater;
  TvThumbnailCache? get thumbnailCache => _thumbnailCacheOverride ?? _thumbnailCache;

  bool get pinEnabled => _pinEnabled;
  int get pinAutoLockMinutes => _pinAutoLockMinutes;
  bool get isLocked => _pinEnabled && _isLocked;
  bool get pendingOptionalPinSetup => _pendingOptionalPinSetup && !_pinEnabled;

  Set<String> get customExcludedFolders => Set.unmodifiable(_customExcludedFolders);
  List<TvFavoriteFolder> get favoriteFolders => List.unmodifiable(_favoriteFolders);
  List<TvFavoriteFolder> get libraryFolders => List.unmodifiable(_libraryFolders);
  bool get hasLibraryFolders => _libraryFolders.isNotEmpty;
  bool get librarySetupCompleted => _librarySetupCompleted;
  bool get needsLibrarySetup => isLinked && !_librarySetupCompleted;
  bool get startInMyDrive => _startInMyDrive;

  int get slideshowIntervalSeconds => _slideshowIntervalSeconds;
  TvSlideshowOrder get slideshowOrder => _slideshowOrder;
  bool get slideshowIncludeVideos => _slideshowIncludeVideos;
  bool get slideshowIncludeSubfolders => _slideshowIncludeSubfolders;
  bool get slideshowMuteVideos => _slideshowMuteVideos;
  int get slideshowMaxVideoSeconds => _slideshowMaxVideoSeconds;
  bool get kenBurnsEnabled => _kenBurnsEnabled;
  bool get showPhotoDateOverlay => _showPhotoDateOverlay;
  bool get showClockOverlay => _showClockOverlay;

  File get _configFile => File(p.join(_supportDir.path, 'cucudrive_tv_config.json'));

  Future<void> init() async {
    if (_initialized) return;
    _supportDir = _supportDirOverride ?? await getApplicationSupportDirectory();
    await _supportDir.create(recursive: true);
    await _loadConfig();
    if (_pinEnabled) {
      _isLocked = true;
    }
    _rebuildDriveClient();
    if (_updaterOverride == null && _supportDirOverride == null) {
      final cacheDir = await getTemporaryDirectory();
      _updater = TvUpdater(
        supportDir: _supportDir,
        downloadDir: Directory(p.join(cacheDir.path, 'updates')),
      )..start();
      _thumbnailCache = TvThumbnailCache(
        cacheDir: Directory(p.join(cacheDir.path, 'tv_thumb_cache')),
      );
    }
    _initialized = true;
    notifyListeners();
  }

  void _rebuildDriveClient() {
    if (_driveServiceOverride != null) return;
    _driveService?.dispose();
    _driveService = null;
    if (_oauthConfig != null &&
        _oauthConfig!.isValid &&
        _oauthTokens != null &&
        _oauthTokens!.refreshToken.isNotEmpty) {
      _driveService = GoogleDriveTvClient(
        config: _oauthConfig!,
        tokens: _oauthTokens!,
        onTokensRefreshed: (updated) async {
          _oauthTokens = updated;
          await _saveConfig();
        },
      );
    }
  }

  /// Importa una sesión `CUCU1:...` enviada desde CucuDrive (móvil o PC).
  Future<void> importSessionBundle(
    String rawCode, {
    bool promptOptionalPin = false,
  }) async {
    final bundle = TvSessionBundle.parse(rawCode);
    _accountEmail = bundle.email;
    _cucuRootFolderName = bundle.folderName;
    _oauthConfig = bundle.config;
    _oauthTokens = bundle.tokens;
    if (promptOptionalPin && !_pinEnabled) {
      _pendingOptionalPinSetup = true;
    }
    _rebuildDriveClient();
    await _saveConfig();
    notifyListeners();
  }

  void dismissOptionalPinSetup() {
    if (!_pendingOptionalPinSetup) return;
    _pendingOptionalPinSetup = false;
    notifyListeners();
  }

  /// Desvincula la cuenta de Google Drive de la tele (no afecta nada en Google Drive).
  Future<void> unlinkAccount() async {
    _accountEmail = '';
    _oauthConfig = null;
    _oauthTokens = null;
    _favoriteFolders.clear();
    _libraryFolders.clear();
    _librarySetupCompleted = false;
    _driveService?.dispose();
    _driveService = null;
    await _saveConfig();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Seguridad por PIN de 4 dígitos
  // ---------------------------------------------------------------------------

  static String _generateSalt() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    return base64Url.encode(bytes);
  }

  static String _hashPin(String pin, String salt) {
    return sha256.convert(utf8.encode('cucudrive-tv-pin-v1:$salt:$pin')).toString();
  }

  /// Activa o actualiza el código PIN de 4 dígitos.
  Future<void> setPin(String pin4Digits) async {
    if (!RegExp(r'^\d{4}$').hasMatch(pin4Digits)) {
      throw ArgumentError('El PIN debe tener exactamente 4 dígitos numéricos.');
    }
    final salt = _generateSalt();
    _pinSalt = salt;
    _pinHash = _hashPin(pin4Digits, salt);
    _pinEnabled = true;
    _isLocked = false;
    _pendingOptionalPinSetup = false;
    _lastInteractionAt = DateTime.now();
    await _saveConfig();
    notifyListeners();
  }

  /// Desactiva el bloqueo por PIN.
  Future<void> disablePin() async {
    _pinEnabled = false;
    _pinSalt = null;
    _pinHash = null;
    _isLocked = false;
    await _saveConfig();
    notifyListeners();
  }

  /// Comprueba el PIN introducido; si es correcto desbloquea la app.
  bool verifyAndUnlockPin(String candidate) {
    if (!_pinEnabled || _pinSalt == null || _pinHash == null) {
      _isLocked = false;
      notifyListeners();
      return true;
    }
    final ok = _hashPin(candidate, _pinSalt!) == _pinHash;
    if (ok) {
      _isLocked = false;
      _lastInteractionAt = DateTime.now();
      notifyListeners();
    }
    return ok;
  }

  /// Comprueba un PIN sin cambiar el estado de bloqueo (p. ej. para entrar a Ajustes).
  bool verifyPinOnly(String candidate) {
    if (!_pinEnabled || _pinSalt == null || _pinHash == null) return true;
    return _hashPin(candidate, _pinSalt!) == _pinHash;
  }

  void lockNow() {
    if (!_pinEnabled || _isLocked) return;
    _isLocked = true;
    notifyListeners();
  }

  void touchActivity() {
    _lastInteractionAt = DateTime.now();
  }

  /// Llamado cuando la app vuelve del reposo o de segundo plano en Android TV.
  void handleAppResumed() {
    if (!_pinEnabled || _isLocked) return;
    if (_pinAutoLockMinutes == 0 ||
        DateTime.now().difference(_lastInteractionAt).inMinutes >= _pinAutoLockMinutes) {
      _isLocked = true;
      notifyListeners();
    }
  }

  Future<void> setPinAutoLockMinutes(int minutes) async {
    _pinAutoLockMinutes = minutes;
    await _saveConfig();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Exclusiones, favoritos y preferencias de diapositivas
  // ---------------------------------------------------------------------------

  bool isFolderExcluded(String folderName) =>
      isTvFolderExcluded(folderName, _customExcludedFolders);

  Future<void> addCustomExcludedFolder(String folderName) async {
    final clean = folderName.trim();
    if (clean.isEmpty) return;
    if (_customExcludedFolders.add(clean)) {
      await _saveConfig();
      notifyListeners();
    }
  }

  Future<void> removeCustomExcludedFolder(String folderName) async {
    if (_customExcludedFolders.remove(folderName)) {
      await _saveConfig();
      notifyListeners();
    }
  }

  bool isFavorite(String folderId) => _favoriteFolders.any((f) => f.id == folderId);

  Future<void> toggleFavoriteFolder(TvFavoriteFolder folder) async {
    final idx = _favoriteFolders.indexWhere((f) => f.id == folder.id);
    if (idx >= 0) {
      _favoriteFolders.removeAt(idx);
    } else {
      _favoriteFolders.add(folder);
    }
    await _saveConfig();
    notifyListeners();
  }

  Future<void> setLibraryFolders(List<TvFavoriteFolder> folders) async {
    _libraryFolders
      ..clear()
      ..addAll(folders);
    _librarySetupCompleted = true;
    await _saveConfig();
    notifyListeners();
  }

  Future<void> useAllMyDriveLibrary() async {
    _libraryFolders.clear();
    _librarySetupCompleted = true;
    await _saveConfig();
    notifyListeners();
  }

  Future<void> setStartInMyDrive(bool value) async {
    if (_startInMyDrive == value) return;
    _startInMyDrive = value;
    await _saveConfig();
    notifyListeners();
  }

  Future<void> updateSlideshowPrefs({
    int? intervalSeconds,
    TvSlideshowOrder? order,
    bool? includeVideos,
    bool? includeSubfolders,
    bool? muteVideos,
    int? maxVideoSeconds,
    bool? kenBurnsEnabled,
    bool? showPhotoDateOverlay,
    bool? showClockOverlay,
  }) async {
    if (intervalSeconds != null) _slideshowIntervalSeconds = intervalSeconds;
    if (order != null) _slideshowOrder = order;
    if (includeVideos != null) _slideshowIncludeVideos = includeVideos;
    if (includeSubfolders != null) _slideshowIncludeSubfolders = includeSubfolders;
    if (muteVideos != null) _slideshowMuteVideos = muteVideos;
    if (maxVideoSeconds != null) _slideshowMaxVideoSeconds = maxVideoSeconds;
    if (kenBurnsEnabled != null) _kenBurnsEnabled = kenBurnsEnabled;
    if (showPhotoDateOverlay != null) _showPhotoDateOverlay = showPhotoDateOverlay;
    if (showClockOverlay != null) _showClockOverlay = showClockOverlay;
    await _saveConfig();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Persistencia JSON local
  // ---------------------------------------------------------------------------

  Future<void> _loadConfig() async {
    try {
      if (!await _configFile.exists()) return;
      final raw = jsonDecode(await _configFile.readAsString()) as Map<String, dynamic>;
      _accountEmail = raw['accountEmail'] as String? ?? '';
      _cucuRootFolderName = raw['cucuRootFolderName'] as String? ?? 'CucuDrive';
      if (raw['oauthConfig'] is Map<String, dynamic>) {
        _oauthConfig = TvOAuthConfig.fromJson(raw['oauthConfig'] as Map<String, dynamic>);
      }
      if (raw['oauthTokens'] is Map<String, dynamic>) {
        _oauthTokens = TvOAuthTokens.fromJson(raw['oauthTokens'] as Map<String, dynamic>);
      }
      _pinEnabled = raw['pinEnabled'] as bool? ?? false;
      _pinSalt = raw['pinSalt'] as String?;
      _pinHash = raw['pinHash'] as String?;
      _pinAutoLockMinutes = (raw['pinAutoLockMinutes'] as num?)?.toInt() ?? 5;
      _startInMyDrive = raw['startInMyDrive'] as bool? ?? true;
      _customExcludedFolders
        ..clear()
        ..addAll(
          (raw['customExcludedFolders'] as List<dynamic>? ?? const []).map((e) => e.toString()),
        );
      _favoriteFolders
        ..clear()
        ..addAll(
          (raw['favoriteFolders'] as List<dynamic>? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(TvFavoriteFolder.fromJson),
        );
      _libraryFolders
        ..clear()
        ..addAll(
          (raw['libraryFolders'] as List<dynamic>? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(TvFavoriteFolder.fromJson),
        );
      if (raw.containsKey('librarySetupCompleted')) {
        _librarySetupCompleted = raw['librarySetupCompleted'] as bool? ?? false;
      }
      _slideshowIntervalSeconds = (raw['slideshowIntervalSeconds'] as num?)?.toInt() ?? 8;
      _slideshowOrder = TvSlideshowOrder.fromName(raw['slideshowOrder'] as String?);
      _slideshowIncludeVideos = raw['slideshowIncludeVideos'] as bool? ?? true;
      _slideshowIncludeSubfolders = raw['slideshowIncludeSubfolders'] as bool? ?? true;
      _slideshowMuteVideos = raw['slideshowMuteVideos'] as bool? ?? false;
      _slideshowMaxVideoSeconds = (raw['slideshowMaxVideoSeconds'] as num?)?.toInt() ?? 0;
      _kenBurnsEnabled = raw['kenBurnsEnabled'] as bool? ?? false;
      _showPhotoDateOverlay = raw['showPhotoDateOverlay'] as bool? ?? true;
      _showClockOverlay = raw['showClockOverlay'] as bool? ?? false;
    } catch (_) {}
  }

  Future<void> _saveConfig() async {
    final payload = {
      'accountEmail': _accountEmail,
      'cucuRootFolderName': _cucuRootFolderName,
      if (_oauthConfig != null) 'oauthConfig': _oauthConfig!.toJson(),
      if (_oauthTokens != null) 'oauthTokens': _oauthTokens!.toJson(),
      'pinEnabled': _pinEnabled,
      if (_pinSalt != null) 'pinSalt': _pinSalt,
      if (_pinHash != null) 'pinHash': _pinHash,
      'pinAutoLockMinutes': _pinAutoLockMinutes,
      'startInMyDrive': _startInMyDrive,
      'customExcludedFolders': _customExcludedFolders.toList()..sort(),
      'favoriteFolders': _favoriteFolders.map((f) => f.toJson()).toList(),
      'libraryFolders': _libraryFolders.map((f) => f.toJson()).toList(),
      'librarySetupCompleted': _librarySetupCompleted,
      'slideshowIntervalSeconds': _slideshowIntervalSeconds,
      'slideshowOrder': _slideshowOrder.name,
      'slideshowIncludeVideos': _slideshowIncludeVideos,
      'slideshowIncludeSubfolders': _slideshowIncludeSubfolders,
      'slideshowMuteVideos': _slideshowMuteVideos,
      'slideshowMaxVideoSeconds': _slideshowMaxVideoSeconds,
      'kenBurnsEnabled': _kenBurnsEnabled,
      'showPhotoDateOverlay': _showPhotoDateOverlay,
      'showClockOverlay': _showClockOverlay,
    };
    final tmp = File('${_configFile.path}.tmp');
    await tmp.writeAsString(jsonEncode(payload), flush: true);
    await tmp.rename(_configFile.path);
  }

  @override
  void dispose() {
    _thumbnailCache?.dispose();
    _updater?.dispose();
    _driveService?.dispose();
    super.dispose();
  }
}
