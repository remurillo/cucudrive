import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../drive_client.dart';
import 'backup_audit.dart';
import 'backup_crypto.dart';
import 'backup_journal.dart';
import 'backup_key_store.dart';
import 'backup_models.dart';
import 'chunker.dart';
import 'pack_store.dart';
import 'posix_metadata.dart';
import 'retention_engine.dart';
import 'sftp_client.dart';

/// Firma inyectable para ejecutar comandos/scripts locales (facilita tests deterministas).
typedef BackupLocalCommandRunner = Future<BackupCommandResult> Function(
  String command, {
  Duration timeout,
  Map<String, String>? environment,
});

/// Motor de Backups de CucuDrive Desktop:
/// - FULL inicial + incrementales eternos con deduplicación por extensiones (FastCDC + SHA-256).
/// - Compresión inteligente Zlib y cifrado opcional AES-256-GCM en cliente.
/// - Retención por ciclo de vida Activo / Inactivo de cada archivo (los activos nunca caducan;
///   los días de retención empiezan a contar cuando una versión pasa a inactiva).
/// - Expiración en memoria y Reclamation controlado (umbral >= 50 %, límite de packs por ciclo).
/// - Autocontenido en Google Drive (`plan.json` + catálogo + packs) para recuperación total
///   tras formatear o cambiar de PC.
class BackupManager extends ChangeNotifier {
  BackupManager({
    required this.supportDir,
    required this.backendProvider,
    this.hostNameOverride,
    this.maxPackBytes = kDefaultMaxPackBytes,
    this.checkpointEveryPacks = defaultCheckpointEveryPacks,
    this.checkpointInterval = defaultCheckpointInterval,
    this.chunker,
    this.kdfIterationsOverride,
    BackupKeyStore? keyStore,
    BackupSftpConnector? sftpConnector,
    BackupLocalCommandRunner? localCommandRunner,
    int? journalMaxWatchesOverride,
    int journalMaxConsecutiveRuns = BackupJournalManager.defaultMaxConsecutiveJournalRuns,
    Duration journalMaxAge = BackupJournalManager.defaultMaxJournalAge,
    this.onLog,
    this.onBackgroundCleanupCompleted,
    this.onScheduledBackupFailed,
  })  : _keyStore = keyStore ?? defaultBackupKeyStore(),
        _sftpConnector = sftpConnector ?? const DartSshSftpConnector(),
        _localCommandRunner = localCommandRunner ?? _defaultRunLocalCommand {
    _journal = BackupJournalManager(
      storageDir: Directory(p.join(supportDir.path, 'backups_journals')),
      onStateChanged: () {
        if (!_disposed) notifyListeners();
      },
      onLog: _log,
      maxWatchesOverride: journalMaxWatchesOverride,
      maxConsecutiveJournalRuns: journalMaxConsecutiveRuns,
      maxJournalAge: journalMaxAge,
    );
  }

  final Directory supportDir;
  final DriveBackend? Function() backendProvider;
  final String? hostNameOverride;
  final int maxPackBytes;
  final int checkpointEveryPacks;
  final Duration checkpointInterval;
  final FastCdcChunker? chunker;
  final int? kdfIterationsOverride;
  final BackupKeyStore _keyStore;
  final BackupSftpConnector _sftpConnector;
  final BackupLocalCommandRunner _localCommandRunner;
  late final BackupJournalManager _journal;
  final void Function(String message)? onLog;
  final void Function()? onBackgroundCleanupCompleted;
  final void Function(BackupPlan plan, Object error)? onScheduledBackupFailed;
  bool _disposed = false;

  /// Frecuencia de checkpoints persistentes por número de packs (0 = desactivado por defecto;
  /// se usa `checkpointInterval` para no sobrecargar backups con cientos de miles de archivos).
  static const int defaultCheckpointEveryPacks = 0;

  /// Intervalo de tiempo entre checkpoints persistentes (local + Drive) en backups largos.
  static const Duration defaultCheckpointInterval = Duration(minutes: 10);

  /// Umbral mínimo de espacio muerto para compactar un pack en Reclamation automático (50 %).
  static const double defaultCompactionDeadThreshold = 0.50;

  /// Límite de contenedores a compactar por ciclo automático para no saturar red ni CPU.
  static const int defaultMaxPacksPerAutoCycle = 4;

  final List<BackupPlan> _plans = [];
  final List<RetentionPolicy> _customPolicies = [];
  final List<BackupExecutionEvent> _events = [];
  final Map<String, BackupCatalog> _catalogs = {};
  final Map<String, BackupVersionIndex> _versionIndexes = {};
  final Map<String, List<SnapshotFileEntry>> _snapshotFoldersCache = {};
  final Map<String, SecretKey> _unlockedKeys = {};
  final Set<String> _rememberedInKeyring = {};
  final Map<String, String> _sftpSessionPasswords = {};
  final Map<String, String> _sftpSessionPassphrases = {};
  final Set<String> _rememberedSftpSecrets = {};
  final Set<String> _loggedLockedPlanIds = {};
  final Map<String, BackupMissingFilesWarning> _pendingMissingFilesWarnings = {};
  final Map<String, DateTime> _scheduledRetryNotBefore = {};
  final Map<String, int> _scheduledConsecutiveFailures = {};
  final Map<String, String> _lastScheduledFailureSignature = {};
  final Map<String, DateTime> _lastScheduledFailureNotifiedAt = {};
  final Random _rng = Random.secure();

  static const int _maxStoredEvents = 200;
  static const Duration _scheduledRepeatNotificationCooldown = Duration(hours: 12);

  bool _initialized = false;
  bool _isRunning = false;
  bool _isRunPaused = false;
  bool _isRunCancelRequested = false;
  Completer<void>? _pauseCompleter;
  Completer<void>? _cancelCompleter;
  BackupSftpSession? _activeRunSftpSession;
  String? _activeRunOperationLabel;
  BackupBatchState? _batchState;
  bool _batchCancelRequested = false;
  BackupProgress? _progress;
  String? _lastGlobalError;
  String? _customDeviceName;
  Timer? _schedulerTimer;
  bool _lastRunUsedJournal = false;
  int _lastRunInspectedFiles = 0;

  // Cola persistente de limpieza silenciosa en segundo plano (NO bloquea _isRunning)
  final List<PendingRemoteDeleteItem> _gcQueue = [];
  bool _gcRunning = false;
  bool _gcPaused = false;
  Completer<void>? _gcPauseCompleter;
  Future<void>? _gcWorkerFuture;
  int _gcBatchTotal = 0;
  int _gcBatchCompleted = 0;
  int _gcBatchReclaimedBytes = 0;
  String? _gcCurrentLabel;
  static const int _gcParallelBatchSize = 6;

  bool get initialized => _initialized;
  bool get isRunning => _isRunning;
  bool get isRunPaused => _isRunPaused;
  bool get isRunCancelRequested => _isRunCancelRequested;
  String? get activeRunPlanId => _isRunning ? _progress?.planId : null;
  String? get activeRunOperationLabel => _isRunning ? _activeRunOperationLabel : null;
  bool isPlanRunning(String planId) => _isRunning && _progress?.planId == planId;
  BackupBatchState? get batchState => _batchState;
  bool get isBatchRunning => _batchState?.active ?? false;
  BatchPlanRunItem? batchItemForPlan(String planId) => _batchState?.itemForPlan(planId);
  BackupProgress? get progress => _progress;
  String? get lastGlobalError => _lastGlobalError;
  bool get lastRunUsedJournal => _lastRunUsedJournal;
  int get lastRunInspectedFiles => _lastRunInspectedFiles;

  /// Estado en vivo de la limpieza silenciosa en segundo plano (contenedores/snapshots huérfanos).
  BackgroundCleanupStatus get backgroundCleanupStatus => BackgroundCleanupStatus(
        active: _gcRunning,
        paused: _gcPaused,
        completedCount: _gcBatchCompleted,
        totalCount: _gcBatchTotal > 0 ? _gcBatchTotal : (_gcBatchCompleted + _gcQueue.length),
        pendingCount: _gcQueue.length,
        reclaimedBytes: _gcBatchReclaimedBytes,
        currentLabel: _gcCurrentLabel,
      );

  bool get hasBackgroundCleanup => _gcRunning || _gcQueue.isNotEmpty;

  void pauseBackgroundCleanup() {
    if (_gcPaused) return;
    _gcPaused = true;
    _gcPauseCompleter = Completer<void>();
    _log('[BACKUP] Limpieza silenciosa en segundo plano pausada por el usuario.');
    notifyListeners();
  }

  void resumeBackgroundCleanup() {
    if (_gcPaused) {
      _gcPaused = false;
      final c = _gcPauseCompleter;
      _gcPauseCompleter = null;
      if (c != null && !c.isCompleted) c.complete();
      _log('[BACKUP] Limpieza silenciosa en segundo plano reanudada.');
    }
    if (_gcQueue.isNotEmpty && !_gcRunning) {
      _ensureBackgroundCleanupRunning();
    }
    notifyListeners();
  }

  /// Espera a que termine la cola actual de limpieza silenciosa (útil para tests).
  Future<void> waitForBackgroundCleanup() async {
    final f = _gcWorkerFuture;
    if (f != null) {
      await f;
    }
  }

  /// Pausa de forma cooperativa la operación de backup, restauración o verificación en curso.
  void pauseCurrentRun() {
    if (!_isRunning || _isRunPaused) return;
    _isRunPaused = true;
    _pauseCompleter = Completer<void>();
    final cur = _progress;
    if (cur != null) {
      _progress = cur.copyWith(isPaused: true);
    }
    _log('[BACKUP] Operación en curso pausada por el usuario.');
    notifyListeners();
  }

  /// Reanuda una operación en curso previamente pausada con [pauseCurrentRun].
  void resumeCurrentRun() {
    if (!_isRunPaused) return;
    _isRunPaused = false;
    final c = _pauseCompleter;
    _pauseCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    final cur = _progress;
    if (cur != null) {
      _progress = cur.copyWith(isPaused: false);
    }
    _log('[BACKUP] Operación en curso reanudada por el usuario.');
    notifyListeners();
  }

  /// Solicita cancelar de forma segura una operación cancelable en curso (p. ej. backup o verificación profunda).
  void cancelCurrentRun() {
    if (isBatchRunning) {
      _batchCancelRequested = true;
    }
    if (!_isRunning || _isRunCancelRequested) {
      if (isBatchRunning) notifyListeners();
      return;
    }
    _isRunCancelRequested = true;
    final cancelC = _cancelCompleter;
    if (cancelC != null && !cancelC.isCompleted) {
      cancelC.complete();
    }
    final activeSftp = _activeRunSftpSession;
    if (activeSftp != null) {
      unawaited(activeSftp.close());
    }
    if (_isRunPaused) {
      resumeCurrentRun();
    }
    final cur = _progress;
    if (cur != null) {
      _progress = cur.copyWith(
        phase: 'Cancelando operación…',
        isPaused: false,
        canPause: false,
        canCancel: false,
      );
    }
    _log('[BACKUP] Cancelación solicitada por el usuario.');
    notifyListeners();
  }

  void _resetRunPauseState() {
    _isRunPaused = false;
    _isRunCancelRequested = false;
    _activeRunSftpSession = null;
    _activeRunOperationLabel = null;
    final c = _pauseCompleter;
    _pauseCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    _cancelCompleter = null;
  }

  Future<void> _waitIfPaused(
    BackupAuditWriter? audit, {
    bool checkCancel = false,
  }) async {
    if (checkCancel && _isRunCancelRequested) {
      throw const BackupCancelledException();
    }
    if (!_isRunPaused) return;
    audit?.add(AuditEntryAction.paused, 'Ejecución pausada por el usuario.');
    while (_isRunPaused) {
      final cur = _progress;
      if (cur != null && !cur.isPaused) {
        _progress = cur.copyWith(isPaused: true);
        notifyListeners();
      }
      final waiter = _pauseCompleter;
      if (waiter != null) {
        await waiter.future;
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (checkCancel && _isRunCancelRequested) {
        throw const BackupCancelledException();
      }
    }
    audit?.add(AuditEntryAction.resumed, 'Ejecución reanudada por el usuario.');
    if (checkCancel && _isRunCancelRequested) {
      throw const BackupCancelledException();
    }
  }

  /// Cede periódicamente el hilo principal al bucle de eventos GTK/Wayland (cada ~12 ms)
  /// para evitar que GNOME muestre «CucuDrive no responde» durante backups o restauraciones largas.
  final Stopwatch _uiYieldWatch = Stopwatch()..start();

  Future<void> _yieldUiIfNeeded() async {
    if (_uiYieldWatch.elapsedMilliseconds >= 12) {
      _uiYieldWatch.reset();
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Límite de watches `inotify` configurado en el kernel de Linux (o `null` fuera de Linux).
  int? get linuxInotifyMaxWatches => _journal.systemMaxWatches;

  /// Presupuesto seguro de carpetas vigilables por el diario (reservando margen al sistema).
  int? get linuxInotifySafeWatchBudget => _journal.safeWatchBudget;

  /// Estado actual del diario de cambios (Journal) para un plan.
  BackupJournalState journalStateForPlan(String planId) {
    final plan = planById(planId);
    if (plan == null) {
      return BackupJournalState(
        status: BackupJournalStatus.disabled,
        systemMaxWatches: _journal.systemMaxWatches,
      );
    }
    return _journal.stateForPlan(plan);
  }

  /// Fuerza la invalidación manual del Journal de un plan (útil en tests o diagnóstico).
  void invalidateJournalForPlan(String planId, {String reason = 'Reinicio manual del diario.'}) {
    _journal.invalidatePlan(planId, reason: reason);
  }

  List<BackupPlan> get plans => List.unmodifiable(_plans);

  /// Planes activos (no retirados al histórico).
  List<BackupPlan> get activePlans =>
      List.unmodifiable(_plans.where((p) => !p.isRetired));

  /// Planes retirados al histórico (solo lectura/restauración), ordenados del más reciente al más antiguo.
  List<BackupPlan> get retiredPlans {
    final list = _plans.where((p) => p.isRetired).toList()
      ..sort((a, b) {
        final da = a.retiredAt ?? a.createdAt;
        final db = b.retiredAt ?? b.createdAt;
        return db.compareTo(da);
      });
    return List.unmodifiable(list);
  }

  List<RetentionPolicy> get customPolicies => List.unmodifiable(_customPolicies);
  List<BackupExecutionEvent> get events => List.unmodifiable(_events);
  List<RetentionPolicy> get allPolicies => [
        ...RetentionPolicy.builtInPolicies,
        ..._customPolicies,
      ];

  String get localHostSegment {
    final raw = (hostNameOverride ?? Platform.localHostname).trim();
    final safe = raw.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return safe.isEmpty ? 'equipo-linux' : safe;
  }

  /// Nombre amigable y editable de este equipo (mostrado en Backups y guardado en Drive).
  String get deviceName {
    final custom = _customDeviceName?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    return localHostSegment;
  }

  /// Indica si un plan pertenece a este equipo (y no fue importado de otro PC distinto).
  bool isLocalPlan(BackupPlan plan) {
    final remote = plan.remoteHostOverride?.trim();
    return remote == null || remote.isEmpty || remote == localHostSegment;
  }

  /// Nombre visible del equipo propietario de un plan concreto.
  String deviceLabelForPlan(BackupPlan plan) {
    if (isLocalPlan(plan)) return deviceName;
    final dn = plan.deviceName?.trim();
    if (dn != null && dn.isNotEmpty) return dn;
    return plan.remoteHostOverride ?? deviceName;
  }

  /// Agrupa todos los planes activos (no retirados) por equipo/máquina, colocando primero este equipo.
  List<({String deviceLabel, bool isThisDevice, List<BackupPlan> plans})> get plansGroupedByDevice {
    final localPlans = <BackupPlan>[];
    final otherByDevice = <String, List<BackupPlan>>{};
    for (final plan in _plans) {
      if (plan.isRetired) continue;
      if (isLocalPlan(plan)) {
        localPlans.add(plan);
      } else {
        final label = deviceLabelForPlan(plan);
        otherByDevice.putIfAbsent(label, () => []).add(plan);
      }
    }
    final groups = <({String deviceLabel, bool isThisDevice, List<BackupPlan> plans})>[];
    if (localPlans.isNotEmpty) {
      groups.add((deviceLabel: deviceName, isThisDevice: true, plans: localPlans));
    }
    final otherKeys = otherByDevice.keys.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    for (final key in otherKeys) {
      groups.add((deviceLabel: key, isThisDevice: false, plans: otherByDevice[key]!));
    }
    return groups;
  }

  /// Cambia el nombre visible de este equipo y actualiza sus manifiestos en Drive.
  Future<void> setDeviceName(String newName) async {
    final clean = newName.trim();
    if (clean.isEmpty) {
      throw ArgumentError('El nombre del equipo no puede estar vacío.');
    }
    _customDeviceName = clean;
    for (var i = 0; i < _plans.length; i++) {
      if (isLocalPlan(_plans[i])) {
        _plans[i] = _plans[i].copyWith(deviceName: clean);
      }
    }
    await _saveConfig();
    final backend = backendProvider();
    if (backend != null) {
      for (final plan in _plans.where((p) => isLocalPlan(p) && p.lastSnapshotId != null)) {
        unawaited(_uploadPlanManifest(plan, backend));
      }
    }
    notifyListeners();
  }

  /// Cambia el nombre visible de un equipo remoto/importado en todos sus planes.
  Future<void> setRemoteDeviceName(String remoteHost, String newName) async {
    final clean = newName.trim();
    if (clean.isEmpty) {
      throw ArgumentError('El nombre del equipo no puede estar vacío.');
    }
    var changed = false;
    final affected = <BackupPlan>[];
    for (var i = 0; i < _plans.length; i++) {
      if (_plans[i].remoteHostOverride == remoteHost) {
        _plans[i] = _plans[i].copyWith(deviceName: clean);
        affected.add(_plans[i]);
        changed = true;
      }
    }
    if (!changed) return;
    await _saveConfig();
    final backend = backendProvider();
    if (backend != null) {
      for (final plan in affected.where((p) => p.lastSnapshotId != null)) {
        unawaited(_uploadPlanManifest(plan, backend));
      }
    }
    notifyListeners();
  }

  File get _configFile => File(p.join(supportDir.path, 'backups_config.json'));
  File get _gcQueueFile => File(p.join(supportDir.path, 'backups_gc_queue.json'));
  Directory get _catalogsDir => Directory(p.join(supportDir.path, 'backups_catalogs'));
  Directory get _tempDir => Directory(p.join(supportDir.path, 'backups_tmp'));
  Directory get _auditDir => Directory(p.join(supportDir.path, 'backups_audit'));

  String _remoteHostForPlan(BackupPlan plan) =>
      (plan.remoteHostOverride != null && plan.remoteHostOverride!.trim().isNotEmpty)
          ? plan.remoteHostOverride!.trim()
          : localHostSegment;

  String _remotePlanPrefix(BackupPlan plan) => '${_remoteHostForPlan(plan)}/${plan.id}';

  File _localCatalogFile(String planId) =>
      File(p.join(_catalogsDir.path, '$planId.catalog.json.gz'));

  File _localVersionIndexFile(String planId) =>
      File(p.join(_catalogsDir.path, '$planId.versions.idx'));

  File _localSnapshotCacheFile(String planId, String snapshotId) =>
      File(p.join(_catalogsDir.path, planId, 'snapshots', '$snapshotId.snap'));

  BackupPlan? planById(String id) {
    for (final plan in _plans) {
      if (plan.id == id) return plan;
    }
    return null;
  }

  RetentionPolicy policyById(String id) {
    for (final pol in allPolicies) {
      if (pol.id == id) return pol;
    }
    return RetentionPolicy.builtInPolicies[1]; // 30 días por defecto
  }

  BackupCatalog? catalogForPlan(String planId) => _catalogs[planId];

  bool isPlanUnlocked(String planId) {
    final plan = planById(planId);
    if (plan == null || !plan.enableEncryption) return true;
    return _unlockedKeys.containsKey(planId);
  }

  /// Indica si el llavero cifrado del sistema operativo está disponible para recordar claves.
  bool get isKeyringAvailable => _keyStore.isAvailable;

  /// Indica si la clave AES-256 de este plan está recordada en el llavero del sistema.
  bool isKeyRememberedInKeyring(String planId) => _rememberedInKeyring.contains(planId);

  /// Planes cifrados con planificación automática vencida que no pueden ejecutarse
  /// porque su clave aún no ha sido desbloqueada en esta sesión.
  List<BackupPlan> lockedDueScheduledPlans({DateTime? nowOverride}) {
    final now = nowOverride ?? DateTime.now();
    final out = <BackupPlan>[];
    for (final plan in _plans) {
      if (plan.isRetired || !plan.enabled || plan.isPausedAt(now)) continue;
      if (!plan.enableEncryption || _unlockedKeys.containsKey(plan.id)) continue;
      final interval = plan.schedule.interval;
      if (interval == null) continue;
      final due = plan.lastRunAt == null || now.difference(plan.lastRunAt!) >= interval;
      if (due) out.add(plan);
    }
    return out;
  }

  /// Planes retirados al histórico que están cifrados y bloqueados, y cuya retención
  /// estimada ya venció (necesitan desbloqueo para ejecutar la purga final automática).
  List<BackupPlan> lockedRetiredPlansDueForRetention({DateTime? nowOverride}) {
    final nowUtc = (nowOverride ?? DateTime.now()).toUtc();
    final out = <BackupPlan>[];
    for (final plan in _plans) {
      if (!plan.isRetired) continue;
      if (!plan.enableEncryption || _unlockedKeys.containsKey(plan.id)) continue;
      final policy = policyById(plan.retentionPolicyId);
      final expiry = plan.estimatedRetirementExpiry(policy);
      if (expiry != null && !nowUtc.isBefore(expiry)) {
        out.add(plan);
      }
    }
    return out;
  }

  ({int totalLogical, int totalStored, int totalSnapshots, double savingsRatio}) get globalStats {
    var logical = 0;
    var stored = 0;
    var snaps = 0;
    var logicalAllSnaps = 0;
    for (final cat in _catalogs.values) {
      logical += cat.latestLogicalBytes;
      logicalAllSnaps += cat.totalLogicalAcrossSnapshots;
      stored += cat.totalStoredBytes;
      snaps += cat.snapshots.length;
    }
    final ratio = logicalAllSnaps > 0
        ? ((logicalAllSnaps - stored) / logicalAllSnaps).clamp(0.0, 0.999)
        : 0.0;
    return (
      totalLogical: logical,
      totalStored: stored,
      totalSnapshots: snaps,
      savingsRatio: ratio,
    );
  }

  Future<void> init({bool enableScheduler = true}) async {
    if (_initialized) return;
    await _loadConfig();
    await _loadLocalCatalogs();
    await _loadGcQueue();
    await _restoreRememberedKeysFromKeyring();
    await _journal.restorePersistedPlans(_plans.where((p) => !p.isRetired).toList());
    _initialized = true;
    if (enableScheduler) {
      _startScheduler();
    }
    if (_gcQueue.isNotEmpty && !_gcPaused) {
      _ensureBackgroundCleanupRunning();
    }
    notifyListeners();
  }

  Future<void> _loadGcQueue() async {
    if (!await _gcQueueFile.exists()) return;
    try {
      final raw = jsonDecode(await _gcQueueFile.readAsString());
      if (raw is List<dynamic>) {
        _gcQueue
          ..clear()
          ..addAll(
            raw
                .map((e) => PendingRemoteDeleteItem.fromJson(e as Map<String, dynamic>))
                .where((i) => i.driveFileId.isNotEmpty),
          );
        if (_gcQueue.isNotEmpty) {
          _gcBatchTotal = _gcQueue.length;
          _gcBatchCompleted = 0;
          _gcBatchReclaimedBytes = 0;
        }
      }
    } catch (_) {}
  }

  void _saveGcQueueSync() {
    try {
      if (!supportDir.existsSync()) {
        supportDir.createSync(recursive: true);
      }
      if (_gcQueue.isEmpty) {
        if (_gcQueueFile.existsSync()) {
          _gcQueueFile.deleteSync();
        }
        return;
      }
      final tmp = File('${_gcQueueFile.path}.tmp');
      tmp.writeAsStringSync(
        jsonEncode(_gcQueue.map((e) => e.toJson()).toList()),
        flush: true,
      );
      tmp.renameSync(_gcQueueFile.path);
    } catch (_) {}
  }

  void _enqueueBackgroundDeletes(List<PendingRemoteDeleteItem> items) {
    if (items.isEmpty) return;
    final existingIds = _gcQueue.map((e) => e.driveFileId).toSet();
    var added = 0;
    for (final item in items) {
      if (item.driveFileId.isEmpty) continue;
      if (existingIds.add(item.driveFileId)) {
        _gcQueue.add(item);
        added++;
      }
    }
    if (added == 0) return;
    if (!_gcRunning && _gcBatchCompleted > 0 && _gcQueue.length == added) {
      _gcBatchCompleted = 0;
      _gcBatchTotal = added;
      _gcBatchReclaimedBytes = 0;
    } else {
      _gcBatchTotal = _gcBatchCompleted + _gcQueue.length;
    }
    _saveGcQueueSync();
    _log(
      '[BACKUP] Encolados $added archivos remotos para limpieza silenciosa en segundo plano '
      '(pendientes: ${_gcQueue.length}).',
    );
    _ensureBackgroundCleanupRunning();
    notifyListeners();
  }

  void _ensureBackgroundCleanupRunning() {
    if (_gcRunning || _disposed || _gcQueue.isEmpty) return;
    _gcRunning = true;
    _gcWorkerFuture = _runBackgroundCleanupWorker();
  }

  Future<void> _runBackgroundCleanupWorker() async {
    var consecutiveErrors = 0;
    try {
      while (!_disposed && _gcQueue.isNotEmpty) {
        if (_gcPaused) {
          final waiter = _gcPauseCompleter;
          if (waiter != null) {
            await waiter.future;
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          if (_disposed) break;
          continue;
        }

        final backend = backendProvider();
        if (backend == null) {
          // Sin conexión a Drive ahora mismo: detener trabajador sin perder la cola persistida
          break;
        }

        final batchCount = min(_gcParallelBatchSize, _gcQueue.length);
        final batch = _gcQueue.sublist(0, batchCount);
        _gcCurrentLabel = batch.first.label;
        notifyListeners();

        final succeededIds = <String>{};
        var batchReclaimed = 0;
        var batchErrors = 0;

        await Future.wait(
          batch.map((item) async {
            try {
              await backend.trashRemoteItem(item.driveFileId);
              succeededIds.add(item.driveFileId);
              batchReclaimed += item.sizeBytes;
            } on DriveItemNotFoundException {
              // Ya no existe en Drive: considerarlo completado
              succeededIds.add(item.driveFileId);
              batchReclaimed += item.sizeBytes;
            } catch (_) {
              batchErrors++;
            }
          }),
        );

        if (succeededIds.isNotEmpty) {
          _gcQueue.removeWhere((e) => succeededIds.contains(e.driveFileId));
          _gcBatchCompleted += succeededIds.length;
          _gcBatchReclaimedBytes += batchReclaimed;
          consecutiveErrors = 0;
          _saveGcQueueSync();
        }

        if (batchErrors > 0) {
          consecutiveErrors++;
          // Mover los fallidos al final para no atascar el lote
          for (final item in batch) {
            if (!succeededIds.contains(item.driveFileId)) {
              _gcQueue.removeWhere((e) => e.driveFileId == item.driveFileId);
              _gcQueue.add(item);
            }
          }
          _saveGcQueueSync();
          if (consecutiveErrors >= 5) {
            _log('[BACKUP] Limpieza silenciosa pospuesta tras errores transitorios (${_gcQueue.length} pendientes).');
            break;
          }
          await Future<void>.delayed(Duration(seconds: min(10, consecutiveErrors * 2)));
        }

        if (!_disposed) {
          notifyListeners();
        }
        await Future<void>.delayed(Duration.zero);
      }

      if (_gcQueue.isEmpty && _gcBatchCompleted > 0) {
        _log(
          '[BACKUP] Limpieza silenciosa en segundo plano completada: '
          '$_gcBatchCompleted archivos movidos a la papelera de Drive.',
        );
        _gcBatchCompleted = 0;
        _gcBatchTotal = 0;
        _gcBatchReclaimedBytes = 0;
        _gcCurrentLabel = null;
        _saveGcQueueSync();
        onBackgroundCleanupCompleted?.call();
      }
    } finally {
      _gcRunning = false;
      _gcCurrentLabel = null;
      _gcWorkerFuture = null;
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  Future<void> _restoreRememberedKeysFromKeyring() async {
    if (!_keyStore.isAvailable) return;
    for (final plan in _plans) {
      if (plan.enableEncryption &&
          plan.encryptionVerifierBase64 != null &&
          !_unlockedKeys.containsKey(plan.id)) {
        try {
          final rawBytes = await _keyStore.readKey(plan.id);
          if (rawBytes != null) {
            final verified = await BackupCrypto.verifyDerivedKeyBytes(
              keyBytes: rawBytes,
              verifierBase64: plan.encryptionVerifierBase64!,
            );
            if (verified != null) {
              _unlockedKeys[plan.id] = verified;
              _rememberedInKeyring.add(plan.id);
              _log('[BACKUP] Clave AES-256 recuperada del llavero para «${plan.name}».');
            } else {
              // Clave obsoleta o corrupta en el llavero: limpiarla para evitar reintentos inútiles.
              await _keyStore.deleteKey(plan.id);
            }
          }
        } catch (_) {}
      }

      if (plan.isSftpPlan) {
        try {
          final savedPass = await _keyStore.readSecret(_sftpPasswordSecretId(plan.id));
          if (savedPass != null && savedPass.isNotEmpty) {
            _sftpSessionPasswords[plan.id] = savedPass;
            _rememberedSftpSecrets.add(plan.id);
          }
          final savedPhrase = await _keyStore.readSecret(_sftpPassphraseSecretId(plan.id));
          if (savedPhrase != null && savedPhrase.isNotEmpty) {
            _sftpSessionPassphrases[plan.id] = savedPhrase;
            _rememberedSftpSecrets.add(plan.id);
          }
        } catch (_) {}
      }
    }
  }

  static String _sftpPasswordSecretId(String planId) => 'sftp_pass:$planId';
  static String _sftpPassphraseSecretId(String planId) => 'sftp_keypass:$planId';

  /// Indica si el plan SFTP tiene credenciales guardadas en el llavero del sistema.
  bool isSftpSecretRememberedInKeyring(String planId) =>
      _rememberedSftpSecrets.contains(planId);

  /// Indica si el plan SFTP requiere pedir contraseña antes de ejecutarse.
  bool needsSftpPasswordPrompt(BackupPlan plan) {
    final sftp = plan.sftpSource;
    if (sftp == null) return false;
    if (sftp.authType != SftpAuthType.password) return false;
    return !(_sftpSessionPasswords[plan.id]?.isNotEmpty ?? false);
  }

  /// Guarda en memoria (y opcionalmente en el llavero del sistema) la contraseña SFTP
  /// o passphrase de clave SSH asociada a un plan.
  Future<void> setSftpCredentials(
    String planId, {
    String? password,
    String? passphrase,
    bool rememberInKeyring = false,
  }) async {
    final plan = planById(planId);
    final labelName = plan?.name ?? planId;
    if (password != null && password.isNotEmpty) {
      _sftpSessionPasswords[planId] = password;
      if (rememberInKeyring && _keyStore.isAvailable) {
        final saved = await _keyStore.saveSecret(
          secretId: _sftpPasswordSecretId(planId),
          label: 'CucuDrive Backup SFTP · $labelName',
          secretValue: password,
        );
        if (saved) _rememberedSftpSecrets.add(planId);
      }
    }
    if (passphrase != null && passphrase.isNotEmpty) {
      _sftpSessionPassphrases[planId] = passphrase;
      if (rememberInKeyring && _keyStore.isAvailable) {
        final saved = await _keyStore.saveSecret(
          secretId: _sftpPassphraseSecretId(planId),
          label: 'CucuDrive Backup SSH Passphrase · $labelName',
          secretValue: passphrase,
        );
        if (saved) _rememberedSftpSecrets.add(planId);
      }
    }
    notifyListeners();
  }

  /// Borra las credenciales SFTP en memoria y del llavero para [planId].
  Future<void> clearSftpCredentials(String planId) async {
    _sftpSessionPasswords.remove(planId);
    _sftpSessionPassphrases.remove(planId);
    _rememberedSftpSecrets.remove(planId);
    await _keyStore.deleteSecret(_sftpPasswordSecretId(planId));
    await _keyStore.deleteSecret(_sftpPassphraseSecretId(planId));
  }

  Future<({String? password, String? passphrase})> _resolveSftpSecrets(
    BackupPlan plan, {
    String? passwordOverride,
    String? passphraseOverride,
  }) async {
    var pwd = (passwordOverride != null && passwordOverride.isNotEmpty)
        ? passwordOverride
        : _sftpSessionPasswords[plan.id];
    var phrase = (passphraseOverride != null && passphraseOverride.isNotEmpty)
        ? passphraseOverride
        : _sftpSessionPassphrases[plan.id];

    if ((pwd == null || pwd.isEmpty) && _keyStore.isAvailable) {
      final fromRing = await _keyStore.readSecret(_sftpPasswordSecretId(plan.id));
      if (fromRing != null && fromRing.isNotEmpty) {
        pwd = fromRing;
        _sftpSessionPasswords[plan.id] = fromRing;
        _rememberedSftpSecrets.add(plan.id);
      }
    }
    if ((phrase == null || phrase.isEmpty) && _keyStore.isAvailable) {
      final fromRing = await _keyStore.readSecret(_sftpPassphraseSecretId(plan.id));
      if (fromRing != null && fromRing.isNotEmpty) {
        phrase = fromRing;
        _sftpSessionPassphrases[plan.id] = fromRing;
        _rememberedSftpSecrets.add(plan.id);
      }
    }
    return (password: pwd, passphrase: phrase);
  }

  /// Prueba la conexión SSH/SFTP, captura la huella del servidor y comprueba que
  /// las rutas remotas indicadas existen y son legibles.
  Future<SftpConnectionTestResult> testSftpConnection({
    required SftpSourceConfig config,
    List<String> checkPaths = const [],
    String? password,
    String? passphrase,
    String? existingPlanId,
  }) async {
    var resolvedPassword = password;
    var resolvedPassphrase = passphrase;
    if (existingPlanId != null) {
      final existing = planById(existingPlanId);
      if (existing != null) {
        final saved = await _resolveSftpSecrets(
          existing,
          passwordOverride: password,
          passphraseOverride: passphrase,
        );
        resolvedPassword = saved.password;
        resolvedPassphrase = saved.passphrase;
      }
    }
    if (config.authType == SftpAuthType.password &&
        (resolvedPassword == null || resolvedPassword.isEmpty)) {
      return const SftpConnectionTestResult(
        ok: false,
        message: 'Introduce la contraseña SFTP para probar la conexión.',
      );
    }

    BackupSftpSession? session;
    try {
      session = await _sftpConnector.connect(
        config,
        password: resolvedPassword,
        passphrase: resolvedPassphrase,
      );
      final verified = <String>[];
      final missing = <String>[];
      var verifiedDirs = 0;
      var verifiedFiles = 0;
      for (final raw in checkPaths) {
        final norm = SftpSourceConfig.normalizeRemotePath(raw);
        SftpRemoteEntry? st;
        try {
          st = await session.lstat(norm);
        } catch (_) {
          missing.add(norm);
          continue;
        }
        if (st == null || st.isSpecialFile) {
          missing.add(norm);
        } else if (st.isDirectory) {
          // Confirmar permiso de lectura listando el directorio
          try {
            await session.listDirectory(norm);
            verified.add(norm);
            verifiedDirs++;
          } catch (_) {
            missing.add(norm);
          }
        } else if (st.isSymlink) {
          try {
            await session.readlink(norm);
            verified.add(norm);
            verifiedFiles++;
          } catch (_) {
            missing.add(norm);
          }
        } else {
          // Fichero individual regular: confirmar permiso de lectura antes de respaldar
          try {
            final probe = StreamIterator<Uint8List>(session.openRead(norm));
            try {
              await probe.moveNext();
            } finally {
              try {
                await probe.cancel();
              } catch (_) {}
            }
            verified.add(norm);
            verifiedFiles++;
          } catch (_) {
            missing.add(norm);
          }
        }
      }
      final fp = session.serverHostFingerprint;
      if (missing.isNotEmpty) {
        return SftpConnectionTestResult(
          ok: false,
          hostKeyFingerprint: fp,
          verifiedPaths: verified,
          missingPaths: missing,
          message:
              'Conexión SFTP correcta, pero no se encontraron o no son accesibles estas rutas remotas: ${missing.join(', ')}.',
        );
      }
      final String pathsSummary;
      if (verified.isEmpty) {
        pathsSummary = 'Conexión SFTP establecida correctamente.';
      } else if (verifiedDirs > 0 && verifiedFiles > 0) {
        pathsSummary =
            'Conexión SFTP verificada ($verifiedDirs ${verifiedDirs == 1 ? 'carpeta' : 'carpetas'} y '
            '$verifiedFiles ${verifiedFiles == 1 ? 'archivo' : 'archivos'} accesibles).';
      } else if (verifiedFiles > 0) {
        pathsSummary =
            'Conexión SFTP verificada ($verifiedFiles ${verifiedFiles == 1 ? 'archivo accesible' : 'archivos accesibles'}).';
      } else {
        pathsSummary =
            'Conexión SFTP verificada ($verifiedDirs ${verifiedDirs == 1 ? 'carpeta accesible' : 'carpetas accesibles'}).';
      }
      return SftpConnectionTestResult(
        ok: true,
        hostKeyFingerprint: fp,
        verifiedPaths: verified,
        message: pathsSummary,
      );
    } catch (e) {
      return SftpConnectionTestResult(
        ok: false,
        message: '$e',
      );
    } finally {
      await session?.close();
    }
  }

  void _startScheduler() {
    _schedulerTimer?.cancel();
    _schedulerTimer = Timer.periodic(const Duration(minutes: 10), (_) {
      unawaited(_checkScheduledBackups());
    });
  }

  /// Pausa un plan de backup durante [duration], hasta [until], o indefinidamente si ambos son null.
  Future<void> pausePlan(
    String planId, {
    Duration? duration,
    DateTime? until,
    DateTime? nowOverride,
  }) async {
    final idx = _plans.indexWhere((p) => p.id == planId);
    if (idx < 0) return;
    final baseNow = (nowOverride ?? DateTime.now()).toUtc();
    final targetUntil = until?.toUtc() ?? (duration != null ? baseNow.add(duration) : null);
    _plans[idx] = _plans[idx].copyWith(
      paused: true,
      pausedUntil: targetUntil,
      clearPausedUntil: targetUntil == null,
    );
    await _saveConfig();
    _log(
      '[BACKUP] Plan «${_plans[idx].name}» pausado'
      '${targetUntil == null ? ' indefinidamente' : ' hasta ${targetUntil.toIso8601String()}'}.',
    );
    notifyListeners();
  }

  /// Planes detenidos por el escudo de seguridad (faltan muchos archivos activos) a la espera
  /// de confirmación del usuario o corrección de las rutas origen.
  List<BackupMissingFilesWarning> get pendingMissingFilesWarnings =>
      List.unmodifiable(_pendingMissingFilesWarnings.values);

  BackupMissingFilesWarning? pendingMissingFilesWarningFor(String planId) =>
      _pendingMissingFilesWarnings[planId];

  /// Limpia manualmente el estado de bloqueo/backoff del planificador para un plan concreto.
  void clearScheduledFailureState(String planId) {
    if (_clearScheduledFailureState(planId)) {
      unawaited(_saveConfig());
      notifyListeners();
    }
  }

  bool _clearScheduledFailureState(String planId) {
    var changed = false;
    if (_pendingMissingFilesWarnings.remove(planId) != null) changed = true;
    if (_scheduledRetryNotBefore.remove(planId) != null) changed = true;
    if (_scheduledConsecutiveFailures.remove(planId) != null) changed = true;
    if (_lastScheduledFailureSignature.remove(planId) != null) changed = true;
    if (_lastScheduledFailureNotifiedAt.remove(planId) != null) changed = true;
    return changed;
  }

  static Duration _scheduledRetryBackoffFor(int consecutiveFailures) {
    return switch (consecutiveFailures) {
      <= 1 => const Duration(minutes: 30),
      2 => const Duration(hours: 1),
      3 => const Duration(hours: 2),
      _ => const Duration(hours: 6),
    };
  }

  /// Reanuda un plan de backup previamente pausado.
  Future<void> resumePlan(String planId) async {
    final idx = _plans.indexWhere((p) => p.id == planId);
    if (idx < 0) return;
    final clearedFailure = _clearScheduledFailureState(planId);
    if (!_plans[idx].paused && _plans[idx].pausedUntil == null) {
      if (clearedFailure) notifyListeners();
      return;
    }
    _plans[idx] = _plans[idx].copyWith(
      paused: false,
      clearPausedUntil: true,
    );
    await _saveConfig();
    _log('[BACKUP] Plan «${_plans[idx].name}» reanudado.');
    notifyListeners();
  }

  /// Evalúa y ejecuta los planes programados vencidos (respetando pausas activas y
  /// reanudando automáticamente las pausas temporales ya cumplidas).
  Future<void> checkScheduledBackups({DateTime? nowOverride}) async {
    if (_gcQueue.isNotEmpty && !_gcPaused && !_gcRunning && backendProvider() != null) {
      _ensureBackgroundCleanupRunning();
    }
    if (_isRunning) return;
    if (backendProvider() == null) return;
    final now = nowOverride ?? DateTime.now();
    var configChanged = false;
    for (var i = 0; i < _plans.length; i++) {
      final p = _plans[i];
      if (p.paused && p.pausedUntil != null && !p.isPausedAt(now)) {
        _plans[i] = p.copyWith(paused: false, clearPausedUntil: true);
        configChanged = true;
      }
    }
    if (configChanged) {
      await _saveConfig();
      notifyListeners();
    }
    for (final plan in List<BackupPlan>.from(_plans)) {
      if (plan.isRetired || !plan.enabled) continue;
      if (plan.isPausedAt(now)) continue;
      if (_pendingMissingFilesWarnings.containsKey(plan.id)) continue;
      final retryNotBefore = _scheduledRetryNotBefore[plan.id];
      if (retryNotBefore != null && now.isBefore(retryNotBefore)) continue;
      final interval = plan.schedule.interval;
      if (interval == null) continue;
      final due = plan.lastRunAt == null || now.difference(plan.lastRunAt!) >= interval;
      if (!due) continue;
      if (plan.enableEncryption && !_unlockedKeys.containsKey(plan.id)) {
        if (_loggedLockedPlanIds.add(plan.id)) {
          _log(
            '[BACKUP SCHEDULER] Plan cifrado «${plan.name}» pendiente de desbloqueo '
            'para ejecutar su copia automática.',
          );
          notifyListeners();
        }
        continue;
      }
      if (needsSftpPasswordPrompt(plan)) {
        if (_loggedLockedPlanIds.add('sftp:${plan.id}')) {
          _log(
            '[BACKUP SCHEDULER] Plan SFTP «${plan.name}» pendiente de contraseña '
            '(guárdala en el llavero o usa clave SSH para copias automáticas).',
          );
          notifyListeners();
        }
        continue;
      }
      try {
        await runBackup(plan.id);
      } on BackupMissingFilesWarning catch (w) {
        // runBackup ya registró el evento de aviso y marcó _pendingMissingFilesWarnings[plan.id].
        // Notificamos una única vez y detenemos reintentos automáticos cada 10 min hasta que el
        // usuario confirme cómo proceder o actualice las carpetas del plan.
        _log(
          '[BACKUP SCHEDULER] Plan «${plan.name}» detenido por escudo de seguridad '
          '(faltan ${w.missingCount} de ${w.totalActiveCount} archivos activos). '
          'Copias automáticas en espera de confirmación del usuario.',
        );
        final sig = 'missing:${w.missingCount}/${w.totalActiveCount}';
        if (_lastScheduledFailureSignature[plan.id] != sig) {
          _lastScheduledFailureSignature[plan.id] = sig;
          _lastScheduledFailureNotifiedAt[plan.id] = now;
          onScheduledBackupFailed?.call(plan, w);
        }
      } catch (e) {
        final failures = (_scheduledConsecutiveFailures[plan.id] ?? 0) + 1;
        _scheduledConsecutiveFailures[plan.id] = failures;
        final backoff = _scheduledRetryBackoffFor(failures);
        _scheduledRetryNotBefore[plan.id] = now.add(backoff);
        _log(
          '[BACKUP SCHEDULER] Error ejecutando plan ${plan.name} '
          '(intento #$failures, próximo reintento en ${backoff.inMinutes} min): $e',
        );
        final sig = 'err:$e';
        final lastNotified = _lastScheduledFailureNotifiedAt[plan.id];
        final shouldNotify = _lastScheduledFailureSignature[plan.id] != sig ||
            lastNotified == null ||
            now.difference(lastNotified) >= _scheduledRepeatNotificationCooldown;
        if (shouldNotify) {
          _lastScheduledFailureSignature[plan.id] = sig;
          _lastScheduledFailureNotifiedAt[plan.id] = now;
          onScheduledBackupFailed?.call(plan, e);
        }
      }
    }

    // Evaluar retención periódica en planes retirados (Histórico) para auto-expirar y limpiar
    final nowUtc = now.toUtc();
    for (final plan in _plans.where((p) => p.isRetired).toList()) {
      if (_isRunning || backendProvider() == null) break;
      final policy = policyById(plan.retentionPolicyId);
      if (policy.isUnlimited) continue;
      final expiry = plan.estimatedRetirementExpiry(policy);
      final lastCheck = plan.lastRetentionCheckAt?.toUtc();
      final expiredSinceLastCheck = expiry != null &&
          !nowUtc.isBefore(expiry) &&
          (lastCheck == null || lastCheck.isBefore(expiry));
      final dueByInterval =
          lastCheck == null || nowUtc.difference(lastCheck) >= const Duration(hours: 24);
      if (!dueByInterval && !expiredSinceLastCheck) continue;

      if (plan.enableEncryption && !_unlockedKeys.containsKey(plan.id)) {
        if (expiry != null &&
            !nowUtc.isBefore(expiry) &&
            _loggedLockedPlanIds.add('retired:${plan.id}')) {
          _log(
            '[BACKUP SCHEDULER] Plan histórico cifrado «${plan.name}» ya venció su retención '
            'y requiere desbloqueo para completar la limpieza automática.',
          );
          notifyListeners();
        }
        continue;
      }
      try {
        await applyRetentionAndReclaim(plan.id, nowOverride: now);
      } catch (e) {
        _log('[BACKUP SCHEDULER] Error aplicando retención en plan histórico ${plan.name}: $e');
      }
    }
  }

  Future<void> _checkScheduledBackups() => checkScheduledBackups();

  @override
  void dispose() {
    _disposed = true;
    _schedulerTimer?.cancel();
    _resetRunPauseState();
    final gcWait = _gcPauseCompleter;
    _gcPauseCompleter = null;
    if (gcWait != null && !gcWait.isCompleted) gcWait.complete();
    _journal.dispose();
    super.dispose();
  }

  void _log(String msg) {
    onLog?.call(msg);
  }

  // ---------------------------------------------------------------------------
  // Persistencia local
  // ---------------------------------------------------------------------------

  Future<void> _loadConfig() async {
    try {
      if (!await _configFile.exists()) return;
      final raw = jsonDecode(await _configFile.readAsString()) as Map<String, dynamic>;
      final savedDevice = (raw['deviceName'] as String?)?.trim();
      if (savedDevice != null && savedDevice.isNotEmpty) {
        _customDeviceName = savedDevice;
      }
      _customPolicies
        ..clear()
        ..addAll(
          (raw['customPolicies'] as List<dynamic>? ?? const [])
              .map((e) => RetentionPolicy.fromJson(e as Map<String, dynamic>))
              .where((p) => !p.isBuiltIn),
        );
      _plans
        ..clear()
        ..addAll(
          (raw['plans'] as List<dynamic>? ?? const [])
              .map((e) => BackupPlan.fromJson(e as Map<String, dynamic>)),
        );
      _events
        ..clear()
        ..addAll(
          (raw['events'] as List<dynamic>? ?? const [])
              .map((e) => BackupExecutionEvent.fromJson(e as Map<String, dynamic>)),
        );
      _pendingMissingFilesWarnings.clear();
      if (raw.containsKey('pendingMissingFilesWarnings')) {
        final activeIds = _plans.where((p) => !p.isRetired).map((p) => p.id).toSet();
        for (final item in (raw['pendingMissingFilesWarnings'] as List<dynamic>? ?? const [])) {
          final w = BackupMissingFilesWarning.fromJson(item as Map<String, dynamic>);
          if (w.planId.isNotEmpty && activeIds.contains(w.planId)) {
            _pendingMissingFilesWarnings[w.planId] = w;
          }
        }
      } else {
        _hydratePendingMissingFilesWarningsFromEvents();
      }
    } catch (e) {
      _log('[BACKUP] Error cargando backups_config.json: $e');
    }
  }

  static final RegExp _shieldSummaryRe = RegExp(
    r'Detenido por seguridad: faltan (\d+) de (\d+) archivos activos',
  );

  /// Reconstruye avisos pendientes del escudo al actualizar desde versiones anteriores
  /// que aún no persistían `pendingMissingFilesWarnings` en `backups_config.json`.
  void _hydratePendingMissingFilesWarningsFromEvents() {
    for (final plan in _plans) {
      if (plan.isRetired || !plan.enabled) continue;
      if (_pendingMissingFilesWarnings.containsKey(plan.id)) continue;
      final latestBackupEvent = _events
          .where(
            (e) =>
                e.planId == plan.id &&
                (e.kind == BackupEventKind.backupFull ||
                    e.kind == BackupEventKind.backupIncremental),
          )
          .firstOrNull;
      if (latestBackupEvent == null) continue;
      if (latestBackupEvent.status != BackupEventStatus.warning) continue;
      if (plan.lastRunAt != null &&
          !latestBackupEvent.startedAt.toUtc().isAfter(plan.lastRunAt!.toUtc())) {
        continue;
      }
      final match = _shieldSummaryRe.firstMatch(latestBackupEvent.summary);
      if (match == null) continue;
      final missing = int.tryParse(match.group(1) ?? '');
      final total = int.tryParse(match.group(2) ?? '');
      if (missing == null || total == null || missing <= 0 || total <= 0) continue;
      final pol = policyById(plan.retentionPolicyId);
      _pendingMissingFilesWarnings[plan.id] = BackupMissingFilesWarning(
        planId: plan.id,
        planName: plan.name,
        missingCount: missing,
        totalActiveCount: total,
        allSourcesEmpty: missing >= total,
        policyName: pol.name,
        retainOnlyDays: pol.retainOnlyDays,
      );
    }
  }

  Future<void> _saveConfig() async {
    if (!supportDir.existsSync()) {
      supportDir.createSync(recursive: true);
    }
    final payload = jsonEncode({
      'version': 2,
      if (_customDeviceName != null) 'deviceName': _customDeviceName,
      'customPolicies': _customPolicies.map((p) => p.toJson()).toList(),
      'plans': _plans.map((p) => p.toJson()).toList(),
      'events': _events.map((e) => e.toJson()).toList(),
      'pendingMissingFilesWarnings':
          _pendingMissingFilesWarnings.values.map((w) => w.toJson()).toList(),
    });
    final tmp = File('${_configFile.path}.tmp');
    tmp.writeAsStringSync(payload, flush: true);
    tmp.renameSync(_configFile.path);
  }

  Future<void> _recordEvent({
    String? eventId,
    required String planId,
    required String planName,
    required BackupEventKind kind,
    required BackupEventStatus status,
    required DateTime startedAt,
    required Stopwatch stopwatch,
    required String summary,
    String? errorDetail,
    int filesCount = 0,
    int transferredBytes = 0,
    int savedBytes = 0,
    BackupAuditWriter? auditWriter,
  }) async {
    stopwatch.stop();
    final id = eventId ?? auditWriter?.eventId ?? _generateId('ev');
    if (auditWriter != null) {
      await auditWriter.close();
    }
    final event = BackupExecutionEvent(
      id: id,
      planId: planId,
      planName: planName,
      kind: kind,
      status: status,
      startedAt: startedAt.toUtc(),
      finishedAt: DateTime.now().toUtc(),
      durationMs: stopwatch.elapsedMilliseconds,
      summary: summary,
      errorDetail: errorDetail,
      filesCount: filesCount,
      transferredBytes: transferredBytes,
      savedBytes: savedBytes,
      hasAuditLog: auditWriter != null && auditWriter.count > 0,
      auditEntriesCount: auditWriter?.count ?? 0,
    );
    _events.insert(0, event);
    if (_events.length > _maxStoredEvents) {
      _events.removeRange(_maxStoredEvents, _events.length);
      unawaited(BackupAuditWriter.pruneOrphanLogs(_auditDir, _events.map((e) => e.id).toSet()));
    }
    await _saveConfig();
    notifyListeners();
  }

  /// Carga las líneas del registro de auditoría detallado de una ejecución concreta.
  Future<List<BackupAuditEntry>> loadAuditEntries(String eventId) {
    return BackupAuditWriter.loadEntries(_auditDir, eventId);
  }

  /// Genera un informe de auditoría en texto plano listo para copiar o exportar a `.log`.
  Future<String> exportAuditLogText(BackupExecutionEvent event) async {
    final entries = await loadAuditEntries(event.id);
    final buf = StringBuffer()
      ..writeln('=== CucuDrive · Registro de auditoría ===')
      ..writeln('Plan: ${event.planName} (${event.planId})')
      ..writeln('Operación: ${event.kind.label}')
      ..writeln('Estado: ${event.status.label}')
      ..writeln('Inicio: ${event.startedAt.toLocal().toIso8601String()}')
      ..writeln('Fin: ${event.finishedAt.toLocal().toIso8601String()}')
      ..writeln('Duración: ${event.formattedDuration}')
      ..writeln('Resumen: ${event.summary}');
    if (event.errorDetail != null && event.errorDetail!.isNotEmpty) {
      buf.writeln('Error: ${event.errorDetail}');
    }
    buf.writeln('Entradas registradas: ${entries.length}');
    buf.writeln('----------------------------------------');
    for (final e in entries) {
      buf.writeln(e.toReadableLine());
    }
    return buf.toString();
  }

  /// Número de eventos de backup con error que aún no han sido marcados como revisados.
  int get unreviewedErrorCount => _events.where((e) => e.isUnreviewedError).length;

  /// Número de eventos de backup con aviso (warning) que aún no han sido marcados como revisados.
  int get unreviewedWarningCount => _events.where((e) => e.isUnreviewedWarning).length;

  /// Total de avisos y errores de backup pendientes de revisión.
  int get unreviewedAlertCount => _events.where((e) => e.isUnreviewedAlert).length;

  /// Marca un evento concreto como revisado (o pendiente) y persiste el cambio.
  Future<void> markEventReviewed(String eventId, {bool reviewed = true}) async {
    final idx = _events.indexWhere((e) => e.id == eventId);
    if (idx < 0 || _events[idx].reviewed == reviewed) return;
    _events[idx] = _events[idx].copyWith(reviewed: reviewed);
    await _saveConfig();
    notifyListeners();
  }

  /// Marca todos los errores y avisos de backup como revisados.
  Future<void> markAllAlertsReviewed() async {
    var changed = false;
    for (var i = 0; i < _events.length; i++) {
      if (_events[i].isUnreviewedAlert) {
        _events[i] = _events[i].copyWith(reviewed: true);
        changed = true;
      }
    }
    if (!changed) return;
    await _saveConfig();
    notifyListeners();
  }

  /// Elimina un único evento de backup y su archivo de auditoría asociado.
  Future<void> deleteEvent(String eventId) async {
    final before = _events.length;
    _events.removeWhere((e) => e.id == eventId);
    if (_events.length == before) return;
    await BackupAuditWriter.pruneOrphanLogs(_auditDir, _events.map((e) => e.id).toSet());
    await _saveConfig();
    notifyListeners();
  }

  Future<void> clearEvents() async {
    if (_events.isEmpty) return;
    _events.clear();
    await BackupAuditWriter.pruneOrphanLogs(_auditDir, const {});
    await _saveConfig();
    notifyListeners();
  }

  Future<void> _loadLocalCatalogs() async {
    for (final plan in _plans) {
      final f = _localCatalogFile(plan.id);
      if (await f.exists()) {
        try {
          final bytes = await f.readAsBytes();
          final decoded = utf8.decode(gzip.decode(bytes));
          _catalogs[plan.id] = BackupCatalog.fromJson(jsonDecode(decoded) as Map<String, dynamic>);
        } catch (e) {
          _log('[BACKUP] Error leyendo catálogo local de ${plan.id}: $e');
        }
      }
    }
  }

  Future<void> _saveLocalCatalog(BackupCatalog catalog) async {
    await _catalogsDir.create(recursive: true);
    final f = _localCatalogFile(catalog.planId);
    await _runEncodeCatalogInIsolate(catalog, f.path);
    _catalogs[catalog.planId] = catalog;
  }

  String _generateId(String prefix) {
    final ts = DateTime.now().toUtc().millisecondsSinceEpoch.toRadixString(36);
    final rand = List<String>.generate(5, (_) => _rng.nextInt(36).toRadixString(36)).join();
    return '${prefix}_${ts}_$rand';
  }

  // ---------------------------------------------------------------------------
  // Manifiesto remoto `plan.json` y Descubrimiento en Drive (Cambio de PC / Formateo)
  // ---------------------------------------------------------------------------

  Future<void> _uploadPlanManifest(BackupPlan plan, DriveBackend backend) async {
    try {
      await _tempDir.create(recursive: true);
      final policy = policyById(plan.retentionPolicyId);
      final manifestFile = File(p.join(_tempDir.path, '${plan.id}_plan.json'));
      final payload = jsonEncode({
        'version': 1,
        'remoteHost': _remoteHostForPlan(plan),
        'deviceName': deviceLabelForPlan(plan),
        'updatedAt': DateTime.now().toUtc().toIso8601String(),
        'plan': plan.copyWith(deviceName: deviceLabelForPlan(plan)).toJson(),
        'policy': policy.toJson(),
      });
      await manifestFile.writeAsString(payload, flush: true);
      try {
        final uploaded = await backend.uploadFile(
          localFile: manifestFile,
          relativePath: '${_remotePlanPrefix(plan)}/plan.json',
          existingDriveId: plan.planManifestDriveFileId,
          remoteRootFolderName: kBackupDriveRootFolder,
          skipRemoteExistenceCheck: plan.planManifestDriveFileId != null,
        );
        final idx = _plans.indexWhere((p) => p.id == plan.id);
        if (idx >= 0 && _plans[idx].planManifestDriveFileId != uploaded.id) {
          _plans[idx] = _plans[idx].copyWith(planManifestDriveFileId: uploaded.id);
          await _saveConfig();
        }
      } finally {
        try {
          if (await manifestFile.exists()) await manifestFile.delete();
        } catch (_) {}
      }
    } catch (e) {
      _log('[BACKUP] Aviso subiendo plan.json de ${plan.name}: $e');
    }
  }

  /// Escanea `CucuDrive Backups/` en Google Drive para descubrir backups existentes
  /// de este PC o de equipos anteriores (recuperación tras formateo o cambio de PC).
  Future<List<DiscoveredRemoteBackup>> discoverRemotePlans() async {
    final backend = backendProvider();
    if (backend == null) {
      throw StateError('Conecta primero tu cuenta de Google Drive para buscar backups en la nube.');
    }

    final discovered = <DiscoveredRemoteBackup>[];
    final hostFolders = await backend.listFolderChildren(
      '',
      remoteRootFolderName: kBackupDriveRootFolder,
    );

    await _tempDir.create(recursive: true);

    for (final hostFolder in hostFolders.where((e) => e.isFolder)) {
      final hostName = hostFolder.name;
      final planFolders = await backend.listFolderChildren(
        hostName,
        remoteRootFolderName: kBackupDriveRootFolder,
      );

      for (final planFolder in planFolders.where((e) => e.isFolder)) {
        final planRel = '$hostName/${planFolder.name}';
        final files = await backend.listFolderChildren(
          planRel,
          remoteRootFolderName: kBackupDriveRootFolder,
        );
        final manifestItem = files.where((f) => f.name == 'plan.json').firstOrNull;
        if (manifestItem == null) continue;

        final tmpManifest = File(p.join(_tempDir.path, 'disc_${planFolder.name}_plan.json'));
        try {
          await backend.downloadFile(driveFileId: manifestItem.id, targetFile: tmpManifest);
          final data = jsonDecode(await tmpManifest.readAsString()) as Map<String, dynamic>;
          final remoteHost = (data['remoteHost'] as String?) ?? hostName;
          final planJson = data['plan'] as Map<String, dynamic>;
          final policyJson = data['policy'] as Map<String, dynamic>?;
          final remoteDeviceName = ((data['deviceName'] as String?) ??
                  (planJson['deviceName'] as String?) ??
                  remoteHost)
              .trim();

          final remotePlan = BackupPlan.fromJson(planJson).copyWith(
            deviceName: remoteDeviceName.isEmpty ? remoteHost : remoteDeviceName,
            remoteHostOverride: remoteHost,
            planManifestDriveFileId: manifestItem.id,
          );
          final remotePolicy = policyJson != null
              ? RetentionPolicy.fromJson(policyJson)
              : policyById(remotePlan.retentionPolicyId);

          var snapCount = 0;
          var storedBytes = 0;
          DateTime? lastBackupAt = remotePlan.lastRunAt;

          final catItem = files.where((f) => f.name == 'catalog.json.gz').firstOrNull;
          if (catItem != null) {
            final tmpCat = File(p.join(_tempDir.path, 'disc_${planFolder.name}_cat.json.gz'));
            try {
              await backend.downloadFile(driveFileId: catItem.id, targetFile: tmpCat);
              final catJson = utf8.decode(gzip.decode(await tmpCat.readAsBytes()));
              final cat = BackupCatalog.fromJson(jsonDecode(catJson) as Map<String, dynamic>);
              snapCount = cat.snapshots.length;
              storedBytes = cat.totalStoredBytes;
              if (cat.snapshots.isNotEmpty) {
                lastBackupAt = cat.snapshots.last.createdAt;
              }
            } catch (_) {
            } finally {
              try {
                if (await tmpCat.exists()) await tmpCat.delete();
              } catch (_) {}
            }
          }

          discovered.add(
            DiscoveredRemoteBackup(
              remoteHost: remoteHost,
              deviceName: remotePlan.deviceName ?? remoteHost,
              plan: remotePlan,
              policy: remotePolicy,
              alreadyImported: _plans.any((p) => p.id == remotePlan.id),
              snapshotCount: snapCount,
              storedBytes: storedBytes,
              lastBackupAt: lastBackupAt,
            ),
          );
        } catch (e) {
          _log('[BACKUP DISCOVER] Error leyendo $planRel/plan.json: $e');
        } finally {
          try {
            if (await tmpManifest.exists()) await tmpManifest.delete();
          } catch (_) {}
        }
      }
    }

    discovered.sort((a, b) {
      final da = a.lastBackupAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final db = b.lastBackupAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return db.compareTo(da);
    });
    return discovered;
  }

  /// Importa un backup descubierto en Google Drive a este PC (tras formatear o cambiar de equipo),
  /// trayendo su política personalizada, sal/verificador AES-256 y catálogo listo para restaurar
  /// o continuar haciendo incrementales.
  Future<BackupPlan> importRemotePlan(
    DiscoveredRemoteBackup discovered, {
    List<String>? overrideSourcePaths,
  }) async {
    final backend = backendProvider();
    if (backend == null) {
      throw StateError('Google Drive no está conectado.');
    }

    // 1. Si usa una política personalizada que no existe en este equipo, importarla también
    if (!discovered.policy.isBuiltIn &&
        !_customPolicies.any((p) => p.id == discovered.policy.id)) {
      _customPolicies.add(discovered.policy);
    }

    // 2. Registrar o actualizar el plan apuntando a su host remoto original.
    // Por seguridad entra en frecuencia Manual para evitar backups automáticos antes de restaurar.
    final imported = discovered.plan.copyWith(
      deviceName: discovered.deviceName,
      remoteHostOverride: discovered.remoteHost,
      sourcePaths: overrideSourcePaths ?? discovered.plan.sourcePaths,
      schedule: BackupSchedule.manual,
    );
    final existingIdx = _plans.indexWhere((p) => p.id == imported.id);
    if (existingIdx >= 0) {
      _plans[existingIdx] = imported;
    } else {
      _plans.add(imported);
    }
    await _saveConfig();

    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();
    // 3. Descargar su catálogo para que el restaurador y estadísticas estén listos al instante
    _catalogs.remove(imported.id);
    await _loadOrInitCatalog(imported, backend);

    await _recordEvent(
      planId: imported.id,
      planName: imported.name,
      kind: BackupEventKind.importPlan,
      status: BackupEventStatus.success,
      startedAt: startedAt,
      stopwatch: sw,
      summary: 'Importado desde «${discovered.remoteHost}» en modo Manual.',
    );

    notifyListeners();
    return imported;
  }

  // ---------------------------------------------------------------------------
  // Gestión de Políticas de Retención Personalizadas (Activo / Inactivo)
  // ---------------------------------------------------------------------------

  Future<RetentionPolicy> createCustomPolicy({
    required String name,
    String description = '',
    int? maxVersionsExists,
    int? retainExtraDays,
    int? maxVersionsDeleted,
    int? retainOnlyDays,
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError('El nombre de la política de retención no puede estar vacío.');
    }
    final policy = RetentionPolicy(
      id: _generateId('pol'),
      name: cleanName,
      description: description.trim(),
      maxVersionsExists:
          maxVersionsExists != null && maxVersionsExists > 0 ? maxVersionsExists : null,
      retainExtraDays: retainExtraDays != null && retainExtraDays > 0 ? retainExtraDays : null,
      maxVersionsDeleted:
          maxVersionsDeleted != null && maxVersionsDeleted >= 0 ? maxVersionsDeleted : null,
      retainOnlyDays: retainOnlyDays != null && retainOnlyDays > 0 ? retainOnlyDays : null,
      isBuiltIn: false,
    );
    _customPolicies.add(policy);
    await _saveConfig();
    notifyListeners();
    return policy;
  }

  Future<RetentionPolicy> updateCustomPolicy(RetentionPolicy updated) async {
    if (updated.isBuiltIn) {
      throw StateError('Las políticas predeterminadas no se pueden modificar.');
    }
    final idx = _customPolicies.indexWhere((p) => p.id == updated.id);
    if (idx < 0) {
      throw StateError('Política no encontrada: ${updated.id}');
    }
    _customPolicies[idx] = updated;
    await _saveConfig();
    final backend = backendProvider();
    if (backend != null) {
      for (final plan in _plans.where((p) => p.retentionPolicyId == updated.id)) {
        unawaited(_uploadPlanManifest(plan, backend));
      }
    }
    notifyListeners();
    return updated;
  }

  Future<void> deleteCustomPolicy(String policyId) async {
    final idx = _customPolicies.indexWhere((p) => p.id == policyId);
    if (idx < 0) return;
    _customPolicies.removeAt(idx);
    for (var i = 0; i < _plans.length; i++) {
      if (_plans[i].retentionPolicyId == policyId) {
        _plans[i] = _plans[i].copyWith(retentionPolicyId: RetentionPolicy.preset30DaysId);
      }
    }
    await _saveConfig();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Exportación e Importación portable de configuración de planes de backup
  // ---------------------------------------------------------------------------

  static Map<String, dynamic> _sanitizePlanForExport(BackupPlan plan) {
    final json = plan.toJson();
    // Eliminar estado transitorio de ejecución / caché remota del equipo origen
    for (final k in const [
      'lastRunAt',
      'lastSnapshotId',
      'lastStatus',
      'lastError',
      'lastVerifiedAt',
      'lastVerifyOk',
      'lastVerifySummary',
      'planManifestDriveFileId',
      'lastRetentionCheckAt',
      'remoteHostOverride',
      'retiredAt',
    ]) {
      json.remove(k);
    }
    // Garantizar explícitamente que nunca se incluyan secretos en texto plano
    json.remove('password');
    json.remove('sftpPassword');
    json.remove('sftpPassphrase');
    if (json['sftpSource'] is Map<String, dynamic>) {
      final sftp = Map<String, dynamic>.from(json['sftpSource'] as Map<String, dynamic>);
      sftp.remove('password');
      sftp.remove('passphrase');
      json['sftpSource'] = sftp;
    }
    return json;
  }

  /// Serializa a JSON legible la configuración de los planes de backup (rutas, exclusiones,
  /// políticas de retención personalizadas, hooks y SFTP sin contraseñas en claro).
  String exportPlansConfigJson({
    Set<String>? planIds,
    bool includeRetired = false,
  }) {
    final selectedPlans = _plans.where((p) {
      if (planIds != null) return planIds.contains(p.id);
      return includeRetired || !p.isRetired;
    }).toList();

    final usedPolicyIds = selectedPlans.map((p) => p.retentionPolicyId).toSet();
    final exportedPolicies = _customPolicies
        .where((pol) => !pol.isBuiltIn && (planIds == null || usedPolicyIds.contains(pol.id)))
        .toList();

    final payload = <String, dynamic>{
      'format': BackupConfigBundle.formatId,
      'schemaVersion': BackupConfigBundle.currentSchemaVersion,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'sourceDeviceName': deviceName,
      'customPolicies': exportedPolicies.map((pol) => pol.toJson()).toList(),
      'plans': selectedPlans.map(_sanitizePlanForExport).toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(payload);
  }

  /// Exporta la configuración de planes de backup a [targetFile].
  Future<({File file, int plansCount, int customPoliciesCount})> exportPlansConfigToFile(
    File targetFile, {
    Set<String>? planIds,
    bool includeRetired = false,
  }) async {
    final raw = exportPlansConfigJson(planIds: planIds, includeRetired: includeRetired);
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final plansCount = (decoded['plans'] as List<dynamic>).length;
    final policiesCount = (decoded['customPolicies'] as List<dynamic>).length;
    await targetFile.parent.create(recursive: true);
    await targetFile.writeAsString('$raw\n', flush: true);
    _log(
      '[BACKUP] Configuración exportada a ${targetFile.path} '
      '($plansCount planes, $policiesCount políticas personalizadas).',
    );
    return (file: targetFile, plansCount: plansCount, customPoliciesCount: policiesCount);
  }

  /// Parsea y valida un archivo JSON exportado previamente por [exportPlansConfigJson].
  static BackupConfigBundle parsePlansConfigJson(String rawJson) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (e) {
      throw FormatException('El archivo no contiene un JSON válido: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Formato de configuración de backup no válido.');
    }
    final format = decoded['format'] as String?;
    if (format != BackupConfigBundle.formatId) {
      throw const FormatException(
        'Este archivo no es una exportación de planes de backup de CucuDrive.',
      );
    }
    final schemaVersion = decoded['schemaVersion'] as int? ?? 1;
    if (schemaVersion > BackupConfigBundle.currentSchemaVersion) {
      throw FormatException(
        'Versión de esquema no soportada ($schemaVersion). Actualiza CucuDrive para importarlo.',
      );
    }

    final rawPolicies = decoded['customPolicies'];
    final customPolicies = <RetentionPolicy>[];
    if (rawPolicies is List<dynamic>) {
      for (final item in rawPolicies) {
        if (item is Map<String, dynamic>) {
          customPolicies.add(RetentionPolicy.fromJson(item));
        }
      }
    }

    final rawPlans = decoded['plans'];
    if (rawPlans is! List<dynamic>) {
      throw const FormatException('El archivo no contiene una lista de planes válida.');
    }
    final plans = <BackupPlan>[];
    for (final item in rawPlans) {
      if (item is Map<String, dynamic> && (item['id'] as String?)?.isNotEmpty == true) {
        plans.add(BackupPlan.fromJson(item));
      }
    }

    return BackupConfigBundle(
      schemaVersion: schemaVersion,
      exportedAt: DateTime.tryParse(decoded['exportedAt'] as String? ?? '')?.toUtc() ??
          DateTime.now().toUtc(),
      sourceDeviceName: (decoded['sourceDeviceName'] as String?)?.trim().isNotEmpty == true
          ? (decoded['sourceDeviceName'] as String).trim()
          : 'Otro equipo',
      customPolicies: List.unmodifiable(customPolicies),
      plans: List.unmodifiable(plans),
    );
  }

  /// Lee y valida un archivo de configuración exportado desde disco.
  static Future<BackupConfigBundle> parsePlansConfigFile(File file) async {
    if (!await file.exists()) {
      throw StateError('El archivo no existe: ${file.path}');
    }
    return parsePlansConfigJson(await file.readAsString());
  }

  /// Importa los planes (y sus políticas personalizadas) de [bundle] en este equipo.
  /// - [selectedPlanIds]: si se indica, solo importa esos planes.
  /// - [overwriteExisting]: si es `true`, actualiza la configuración de planes con mismo `id`
  ///   preservando su historial/estado local; si es `false`, los omite.
  /// - [forceManualSchedule]: por seguridad (por defecto `true`), importa los planes en modo
  ///   Manual para revisar rutas, hooks o contraseñas antes de la primera ejecución.
  Future<BackupConfigImportResult> importPlansConfig(
    BackupConfigBundle bundle, {
    Set<String>? selectedPlanIds,
    bool overwriteExisting = false,
    bool forceManualSchedule = true,
  }) async {
    final targetPlans = bundle.plans
        .where((p) => selectedPlanIds == null || selectedPlanIds.contains(p.id))
        .toList();

    var importedPoliciesCount = 0;
    final neededPolicyIds = targetPlans.map((p) => p.retentionPolicyId).toSet();
    for (final pol in bundle.customPolicies) {
      if (pol.isBuiltIn) continue;
      if (selectedPlanIds != null && !neededPolicyIds.contains(pol.id)) continue;
      final existingIdx = _customPolicies.indexWhere((e) => e.id == pol.id);
      if (existingIdx < 0) {
        _customPolicies.add(pol);
        importedPoliciesCount++;
      } else if (overwriteExisting) {
        _customPolicies[existingIdx] = pol;
      }
    }

    var importedCount = 0;
    var updatedCount = 0;
    var skippedCount = 0;
    final importedPlanNames = <String>[];

    for (final rawPlan in targetPlans) {
      // Asegurar que la política referenciada existe; si no, usar 30 días por defecto
      final hasPolicy = allPolicies.any((pol) => pol.id == rawPlan.retentionPolicyId);
      final effectivePolicyId =
          hasPolicy ? rawPlan.retentionPolicyId : RetentionPolicy.preset30DaysId;
      final effectiveSchedule = forceManualSchedule ? BackupSchedule.manual : rawPlan.schedule;

      final existingIdx = _plans.indexWhere((p) => p.id == rawPlan.id);
      if (existingIdx >= 0) {
        if (!overwriteExisting) {
          skippedCount++;
          continue;
        }
        final current = _plans[existingIdx];
        final merged = current.copyWith(
          name: rawPlan.name,
          sourcePaths: rawPlan.sourcePaths,
          sftpSource: rawPlan.sftpSource,
          clearSftpSource: rawPlan.sftpSource == null,
          excludePatterns: rawPlan.excludePatterns,
          retentionPolicyId: effectivePolicyId,
          schedule: effectiveSchedule,
          enableCompression: rawPlan.enableCompression,
          enableDeduplication: rawPlan.enableDeduplication,
          enableEncryption: rawPlan.enableEncryption,
          encryptionSaltBase64: rawPlan.encryptionSaltBase64,
          encryptionVerifierBase64: rawPlan.encryptionVerifierBase64,
          clearEncryption: !rawPlan.enableEncryption,
          autoReclamation: rawPlan.autoReclamation,
          autoVerifyAfterBackup: rawPlan.autoVerifyAfterBackup,
          enableJournal: rawPlan.isSftpPlan ? false : rawPlan.enableJournal,
          journalPersistAcrossRestarts:
              rawPlan.isSftpPlan ? false : rawPlan.journalPersistAcrossRestarts,
          preservePermissions: rawPlan.preservePermissions,
          preserveAcl: rawPlan.isSftpPlan ? false : rawPlan.preserveAcl,
          preserveXattrs: rawPlan.isSftpPlan ? false : rawPlan.preserveXattrs,
          preserveLinks: rawPlan.preserveLinks,
          ignoreVanishedFiles: rawPlan.ignoreVanishedFiles,
          preBackupCommand: rawPlan.preBackupCommand,
          clearPreBackupCommand: !rawPlan.hasPreBackupCommand,
          postBackupCommand: rawPlan.postBackupCommand,
          clearPostBackupCommand: !rawPlan.hasPostBackupCommand,
          runHooksLocallyOnSftp: rawPlan.runHooksLocallyOnSftp,
          enabled: rawPlan.enabled,
          paused: rawPlan.paused,
          pausedUntil: rawPlan.pausedUntil,
          clearPausedUntil: rawPlan.pausedUntil == null,
        );
        _plans[existingIdx] = merged;
        _journal.syncPlanConfig(merged);
        updatedCount++;
        importedPlanNames.add(merged.name);
      } else {
        final fresh = BackupPlan(
          id: rawPlan.id,
          name: rawPlan.name,
          sourcePaths: rawPlan.isSftpPlan
              ? rawPlan.sourcePaths
                  .map(SftpSourceConfig.normalizeRemotePath)
                  .toSet()
                  .toList()
              : List<String>.from(rawPlan.sourcePaths),
          sftpSource: rawPlan.sftpSource,
          excludePatterns: List<String>.from(rawPlan.excludePatterns),
          retentionPolicyId: effectivePolicyId,
          schedule: effectiveSchedule,
          enableCompression: rawPlan.enableCompression,
          enableDeduplication: rawPlan.enableDeduplication,
          enableEncryption: rawPlan.enableEncryption,
          encryptionSaltBase64: rawPlan.enableEncryption ? rawPlan.encryptionSaltBase64 : null,
          encryptionVerifierBase64:
              rawPlan.enableEncryption ? rawPlan.encryptionVerifierBase64 : null,
          autoReclamation: rawPlan.autoReclamation,
          autoVerifyAfterBackup: rawPlan.autoVerifyAfterBackup,
          enableJournal: rawPlan.isSftpPlan ? false : rawPlan.enableJournal,
          journalPersistAcrossRestarts:
              rawPlan.isSftpPlan ? false : rawPlan.journalPersistAcrossRestarts,
          preservePermissions: rawPlan.preservePermissions,
          preserveAcl: rawPlan.isSftpPlan ? false : rawPlan.preserveAcl,
          preserveXattrs: rawPlan.isSftpPlan ? false : rawPlan.preserveXattrs,
          preserveLinks: rawPlan.preserveLinks,
          ignoreVanishedFiles: rawPlan.ignoreVanishedFiles,
          preBackupCommand: rawPlan.preBackupCommand,
          postBackupCommand: rawPlan.postBackupCommand,
          runHooksLocallyOnSftp: rawPlan.runHooksLocallyOnSftp,
          deviceName: deviceName,
          enabled: rawPlan.enabled,
          paused: rawPlan.paused,
          pausedUntil: rawPlan.pausedUntil,
          createdAt: DateTime.now(),
          lastStatus: 'Importado desde configuración (${bundle.sourceDeviceName})',
        );
        _plans.add(fresh);
        importedCount++;
        importedPlanNames.add(fresh.name);
      }
    }

    if (importedCount > 0 || updatedCount > 0 || importedPoliciesCount > 0) {
      await _saveConfig();
      notifyListeners();
    }

    _log(
      '[BACKUP] Configuración importada desde «${bundle.sourceDeviceName}»: '
      '$importedCount nuevos, $updatedCount actualizados, $skippedCount omitidos, '
      '$importedPoliciesCount políticas nuevas.',
    );

    return BackupConfigImportResult(
      importedCount: importedCount,
      updatedCount: updatedCount,
      skippedCount: skippedCount,
      importedPoliciesCount: importedPoliciesCount,
      importedPlanNames: List.unmodifiable(importedPlanNames),
    );
  }

  // ---------------------------------------------------------------------------
  // Gestión de Planes de Backup y Cifrado AES-256-GCM
  // ---------------------------------------------------------------------------

  static Future<BackupCommandResult> _defaultRunLocalCommand(
    String command, {
    Duration timeout = const Duration(minutes: 10),
    Map<String, String>? environment,
  }) async {
    final trimmed = command.trim();
    final sw = Stopwatch()..start();
    final mergedEnv = <String, String>{
      ...Platform.environment,
      ...?environment,
    };

    var executable = '/bin/sh';
    var args = <String>['-c', trimmed];

    // Si es una ruta directa a un script .sh local, expandir `~/` y ejecutarlo
    // directamente si tiene +x (respetando shebang) o vía `/bin/sh` en caso contrario.
    final isSingleShPath =
        trimmed.endsWith('.sh') && !trimmed.contains(RegExp(r'''\s|[;&|<>`$()"']'''));
    if (isSingleShPath) {
      var scriptPath = trimmed;
      if (scriptPath.startsWith('~/')) {
        final home = Platform.environment['HOME'];
        if (home != null && home.isNotEmpty) {
          scriptPath = p.join(home, scriptPath.substring(2));
        }
      }
      final file = File(scriptPath);
      if (await file.exists()) {
        final stat = await file.stat();
        final isExecutable = (stat.mode & 0x49) != 0;
        if (isExecutable) {
          executable = scriptPath;
          args = const [];
        } else {
          executable = '/bin/sh';
          args = [scriptPath];
        }
      }
    }

    final res = await Process.run(
      executable,
      args,
      environment: mergedEnv,
      runInShell: false,
    ).timeout(timeout);
    sw.stop();
    return BackupCommandResult(
      command: trimmed,
      exitCode: res.exitCode,
      stdout: '${res.stdout ?? ''}',
      stderr: '${res.stderr ?? ''}',
      durationMs: sw.elapsedMilliseconds,
      isRemoteSsh: false,
    );
  }

  Future<BackupPlan> createPlan({
    required String name,
    required List<String> sourcePaths,
    SftpSourceConfig? sftpSource,
    String? sftpPassword,
    String? sftpPassphrase,
    bool rememberSftpSecret = false,
    List<String>? excludePatterns,
    String retentionPolicyId = RetentionPolicy.preset30DaysId,
    BackupSchedule schedule = BackupSchedule.daily,
    bool enableCompression = true,
    bool enableDeduplication = true,
    bool enableEncryption = false,
    String? encryptionPassword,
    bool rememberInKeyring = false,
    bool autoReclamation = true,
    bool autoVerifyAfterBackup = true,
    bool enableJournal = false,
    bool journalPersistAcrossRestarts = false,
    bool preservePermissions = true,
    bool preserveAcl = true,
    bool preserveXattrs = true,
    bool preserveLinks = true,
    bool ignoreVanishedFiles = false,
    String? preBackupCommand,
    String? postBackupCommand,
    bool runHooksLocallyOnSftp = false,
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      throw ArgumentError('El nombre del plan de backup no puede estar vacío.');
    }
    final isSftp = sftpSource != null;
    if (isSftp) {
      if (sftpSource.host.trim().isEmpty) {
        throw ArgumentError('Debes indicar el host o dirección IP del servidor SFTP.');
      }
      if (sftpSource.username.trim().isEmpty) {
        throw ArgumentError('Debes indicar el usuario del servidor SFTP.');
      }
      if (sftpSource.port <= 0 || sftpSource.port > 65535) {
        throw ArgumentError('El puerto SFTP debe estar entre 1 y 65535.');
      }
    }
    final cleanSources = sourcePaths
        .map((s) => isSftp ? SftpSourceConfig.normalizeRemotePath(s) : s.trim())
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    if (cleanSources.isEmpty) {
      throw ArgumentError(
        isSftp
            ? 'Debes añadir al menos una ruta remota SFTP (p. ej. /var/www).'
            : 'Debes elegir al menos una carpeta local para respaldar.',
      );
    }

    String? saltB64;
    String? verifierB64;
    SecretKey? derivedKey;
    if (enableEncryption) {
      if (encryptionPassword == null || encryptionPassword.length < 4) {
        throw ArgumentError('La contraseña de cifrado debe tener al menos 4 caracteres.');
      }
      saltB64 = BackupCrypto.generateSaltBase64();
      derivedKey = await BackupCrypto.deriveKey(
        password: encryptionPassword,
        saltBase64: saltB64,
        iterationsOverride: kdfIterationsOverride,
      );
      verifierB64 = await BackupCrypto.createVerifier(derivedKey);
    }

    final effectiveJournal = !isSftp && enableJournal;
    final plan = BackupPlan(
      id: _generateId('plan'),
      name: cleanName,
      sourcePaths: cleanSources,
      sftpSource: sftpSource,
      excludePatterns: excludePatterns ?? BackupPlan.defaultExcludePatterns,
      retentionPolicyId: retentionPolicyId,
      schedule: schedule,
      enableCompression: enableCompression,
      enableDeduplication: enableDeduplication,
      enableEncryption: enableEncryption,
      encryptionSaltBase64: saltB64,
      encryptionVerifierBase64: verifierB64,
      autoReclamation: autoReclamation,
      autoVerifyAfterBackup: autoVerifyAfterBackup,
      enableJournal: effectiveJournal,
      journalPersistAcrossRestarts: effectiveJournal && journalPersistAcrossRestarts,
      preservePermissions: preservePermissions,
      preserveAcl: !isSftp && preserveAcl,
      preserveXattrs: !isSftp && preserveXattrs,
      preserveLinks: preserveLinks,
      ignoreVanishedFiles: ignoreVanishedFiles,
      preBackupCommand:
          (preBackupCommand?.trim().isNotEmpty ?? false) ? preBackupCommand!.trim() : null,
      postBackupCommand:
          (postBackupCommand?.trim().isNotEmpty ?? false) ? postBackupCommand!.trim() : null,
      runHooksLocallyOnSftp: isSftp && runHooksLocallyOnSftp,
      deviceName: deviceName,
      createdAt: DateTime.now().toUtc(),
    );

    _plans.add(plan);
    if (isSftp &&
        ((sftpPassword != null && sftpPassword.isNotEmpty) ||
            (sftpPassphrase != null && sftpPassphrase.isNotEmpty))) {
      await setSftpCredentials(
        plan.id,
        password: sftpPassword,
        passphrase: sftpPassphrase,
        rememberInKeyring: rememberSftpSecret,
      );
    }
    if (derivedKey != null) {
      _unlockedKeys[plan.id] = derivedKey;
      if (rememberInKeyring && _keyStore.isAvailable) {
        final raw = await derivedKey.extractBytes();
        final saved = await _keyStore.saveKey(
          planId: plan.id,
          label: 'CucuDrive Backup · ${plan.name}',
          keyBytes: raw,
        );
        if (saved) {
          _rememberedInKeyring.add(plan.id);
        }
      }
    }
    await _saveConfig();
    notifyListeners();
    return plan;
  }

  Future<BackupPlan> updatePlan(
    BackupPlan updated, {
    String? sftpPassword,
    String? sftpPassphrase,
    bool? rememberSftpSecret,
    bool clearSavedSftpSecret = false,
  }) async {
    final idx = _plans.indexWhere((p) => p.id == updated.id);
    if (idx < 0) throw StateError('Plan no encontrado: ${updated.id}');
    final normalized = updated.isSftpPlan
        ? updated.copyWith(
            sourcePaths: updated.sourcePaths
                .map(SftpSourceConfig.normalizeRemotePath)
                .toSet()
                .toList(),
            enableJournal: false,
            journalPersistAcrossRestarts: false,
            preserveAcl: false,
            preserveXattrs: false,
          )
        : updated;
    _plans[idx] = normalized;
    if (clearSavedSftpSecret || !normalized.isSftpPlan) {
      await clearSftpCredentials(normalized.id);
    }
    if (normalized.isSftpPlan &&
        ((sftpPassword != null && sftpPassword.isNotEmpty) ||
            (sftpPassphrase != null && sftpPassphrase.isNotEmpty))) {
      await setSftpCredentials(
        normalized.id,
        password: sftpPassword,
        passphrase: sftpPassphrase,
        rememberInKeyring:
            rememberSftpSecret ?? isSftpSecretRememberedInKeyring(normalized.id),
      );
    }
    _journal.syncPlanConfig(normalized);
    _clearScheduledFailureState(normalized.id);
    await _saveConfig();
    final backend = backendProvider();
    if (backend != null && normalized.lastSnapshotId != null) {
      unawaited(_uploadPlanManifest(normalized, backend));
    }
    notifyListeners();
    return normalized;
  }

  /// Retira un plan activo al **Histórico** (solo lectura / restauración):
  /// - Marca todas sus versiones activas como **inactivas** con fecha actual para que empiece a
  ///   contar su política de retención.
  /// - Detiene copias futuras y el diario de cambios (Journal).
  /// - Persiste `retiredAt` tanto en local como en `plan.json` de Google Drive.
  /// Devuelve el número de versiones activas pasadas a inactivas.
  Future<int> retirePlan(
    String planId, {
    String? password,
    DateTime? nowOverride,
  }) async {
    if (_isRunning) {
      throw StateError('Hay otra operación de backup en curso.');
    }
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado: $planId');
    if (plan.isRetired) return 0;
    final backend = backendProvider();
    if (backend == null) {
      throw StateError('Google Drive no está conectado.');
    }

    final secretKey =
        plan.enableEncryption ? await _resolveKeyForPlan(plan, password: password) : null;
    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();

    _isRunning = true;
    _activeRunOperationLabel = 'Retirando a histórico';
    _progress = BackupProgress(
      planId: planId,
      phase: 'Pasando versiones activas a inactivas…',
    );
    notifyListeners();

    try {
      final catalog = await _loadOrInitCatalog(plan, backend);
      final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);
      final now = (nowOverride ?? DateTime.now()).toUtc();
      var deactivatedCount = 0;

      for (final list in versionIndex.versionsByPath.values) {
        for (var i = 0; i < list.length; i++) {
          final v = list[i];
          if (!v.isActive) continue;
          list[i] = v.copyWith(deactivatedAt: now, deletedInSource: true);
          deactivatedCount++;
        }
      }

      if (deactivatedCount > 0) {
        await _saveAndUploadVersionIndex(plan, catalog, versionIndex, backend, secretKey);
        await _uploadCatalog(plan, catalog, backend);
      }

      _journal.removePlan(planId);
      _clearScheduledFailureState(planId);
      _loggedLockedPlanIds.remove(planId);
      _loggedLockedPlanIds.remove('sftp:$planId');
      _loggedLockedPlanIds.remove('retired:$planId');

      final idx = _plans.indexWhere((p) => p.id == planId);
      final policy = policyById(plan.retentionPolicyId);
      if (idx >= 0) {
        _plans[idx] = _plans[idx].copyWith(
          retiredAt: now,
          enabled: false,
          schedule: BackupSchedule.manual,
          paused: false,
          clearPausedUntil: true,
          clearLastError: true,
          clearLastRetentionCheckAt: true,
          lastStatus: deactivatedCount > 0
              ? 'Retirado a histórico · $deactivatedCount versiones pasadas a inactivas'
              : 'Retirado a histórico (solo lectura)',
        );
        await _saveConfig();
        await _uploadPlanManifest(_plans[idx], backend);
      }

      final retentionDesc = policy.isUnlimited
          ? 'política «${policy.name}» (sin caducidad automática)'
          : 'política «${policy.name}»';
      await _recordEvent(
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.retirePlan,
        status: BackupEventStatus.success,
        startedAt: startedAt,
        stopwatch: sw,
        summary: deactivatedCount > 0
            ? 'Plan retirado al histórico: $deactivatedCount versiones pasadas a inactivas ($retentionDesc).'
            : 'Plan retirado al histórico en modo solo lectura ($retentionDesc).',
        filesCount: deactivatedCount,
      );
      _log(
        '[BACKUP] Plan «${plan.name}» retirado al histórico '
        '($deactivatedCount versiones pasadas a inactivas).',
      );
      return deactivatedCount;
    } catch (e) {
      await _recordEvent(
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.retirePlan,
        status: BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Error retirando el plan al histórico.',
        errorDetail: '$e',
      );
      rethrow;
    } finally {
      _activeRunOperationLabel = null;
      _isRunning = false;
      _progress = null;
      notifyListeners();
    }
  }

  /// Reactiva un plan previamente retirado al histórico para volver a usarlo como plan activo
  /// (entra en programación Manual por seguridad).
  Future<BackupPlan> reactivatePlan(String planId) async {
    final idx = _plans.indexWhere((p) => p.id == planId);
    if (idx < 0) throw StateError('Plan no encontrado: $planId');
    final current = _plans[idx];
    if (!current.isRetired) return current;

    final reactivated = current.copyWith(
      clearRetiredAt: true,
      clearLastRetentionCheckAt: true,
      enabled: true,
      schedule: BackupSchedule.manual,
      lastStatus: 'Reactivado desde histórico (modo Manual)',
    );
    _plans[idx] = reactivated;
    _clearScheduledFailureState(planId);
    _loggedLockedPlanIds.remove('retired:$planId');
    _journal.syncPlanConfig(reactivated);
    await _saveConfig();

    final backend = backendProvider();
    if (backend != null && reactivated.lastSnapshotId != null) {
      unawaited(_uploadPlanManifest(reactivated, backend));
    }
    _log('[BACKUP] Plan «${reactivated.name}» reactivado desde el histórico.');
    notifyListeners();
    return reactivated;
  }

  Future<void> deletePlan(String planId, {bool deleteRemoteData = false}) async {
    final removedPlan = planById(planId);
    var cat = _catalogs.remove(planId);
    if (deleteRemoteData && cat == null && removedPlan != null) {
      // Asegurar que tenemos el catálogo (desde disco o Drive) para no dejar packs huérfanos en Drive
      final localCatFile = _localCatalogFile(planId);
      if (await localCatFile.exists()) {
        try {
          final bytes = await localCatFile.readAsBytes();
          final decoded = utf8.decode(gzip.decode(bytes));
          cat = BackupCatalog.fromJson(jsonDecode(decoded) as Map<String, dynamic>);
        } catch (_) {}
      }
      if (cat == null) {
        final backend = backendProvider();
        if (backend != null) {
          try {
            cat = await _loadOrInitCatalog(removedPlan, backend);
            _catalogs.remove(planId);
          } catch (_) {}
        }
      }
    }

    _plans.removeWhere((p) => p.id == planId);
    _clearScheduledFailureState(planId);
    _journal.removePlan(planId);
    _versionIndexes.remove(planId);
    _snapshotFoldersCache.removeWhere((k, _) => k.startsWith('$planId:'));
    _unlockedKeys.remove(planId);
    _rememberedInKeyring.remove(planId);
    _loggedLockedPlanIds.remove(planId);
    _loggedLockedPlanIds.remove('sftp:$planId');
    _loggedLockedPlanIds.remove('retired:$planId');
    await _keyStore.deleteKey(planId);
    await clearSftpCredentials(planId);
    await _saveConfig();

    try {
      final f = _localCatalogFile(planId);
      if (await f.exists()) await f.delete();
      final vf = _localVersionIndexFile(planId);
      if (await vf.exists()) await vf.delete();
      final dir = Directory(p.join(_catalogsDir.path, planId));
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}

    if (deleteRemoteData) {
      final planLabel = removedPlan?.name ?? planId;
      final toDelete = <PendingRemoteDeleteItem>[];
      if (cat != null) {
        for (final pack in cat.packs.values) {
          toDelete.add(
            PendingRemoteDeleteItem(
              driveFileId: pack.driveFileId,
              planId: planId,
              planName: planLabel,
              label: '${pack.packId}.cucupack',
              sizeBytes: pack.sizeBytes,
            ),
          );
        }
        for (final snap in cat.snapshots) {
          if (snap.driveFileId.isNotEmpty) {
            toDelete.add(
              PendingRemoteDeleteItem(
                driveFileId: snap.driveFileId,
                planId: planId,
                planName: planLabel,
                label: '${snap.id}.snap',
              ),
            );
          }
        }
        if (cat.versionIndexDriveFileId != null) {
          toDelete.add(
            PendingRemoteDeleteItem(
              driveFileId: cat.versionIndexDriveFileId!,
              planId: planId,
              planName: planLabel,
              label: 'versions.idx',
            ),
          );
        }
        if (cat.driveFileId != null) {
          toDelete.add(
            PendingRemoteDeleteItem(
              driveFileId: cat.driveFileId!,
              planId: planId,
              planName: planLabel,
              label: 'catalog.json.gz',
            ),
          );
        }
      }
      if (removedPlan?.planManifestDriveFileId != null) {
        toDelete.add(
          PendingRemoteDeleteItem(
            driveFileId: removedPlan!.planManifestDriveFileId!,
            planId: planId,
            planName: planLabel,
            label: 'plan.json',
          ),
        );
      }
      _enqueueBackgroundDeletes(toDelete);
    }
    notifyListeners();
  }

  Future<SecretKey> unlockPlan(
    String planId,
    String password, {
    bool rememberInKeyring = false,
  }) async {
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado.');
    if (!plan.enableEncryption ||
        plan.encryptionSaltBase64 == null ||
        plan.encryptionVerifierBase64 == null) {
      throw StateError('Este plan no tiene cifrado habilitado.');
    }
    final key = await BackupCrypto.deriveAndVerifyKey(
      password: password,
      saltBase64: plan.encryptionSaltBase64!,
      verifierBase64: plan.encryptionVerifierBase64!,
      iterationsOverride: kdfIterationsOverride,
    );
    _unlockedKeys[planId] = key;
    _loggedLockedPlanIds.remove(planId);
    if (rememberInKeyring && _keyStore.isAvailable) {
      final raw = await key.extractBytes();
      final saved = await _keyStore.saveKey(
        planId: planId,
        label: 'CucuDrive Backup · ${plan.name}',
        keyBytes: raw,
      );
      if (saved) {
        _rememberedInKeyring.add(planId);
      }
    }
    notifyListeners();
    return key;
  }

  /// Borra la clave recordada del llavero del sistema y opcionalmente bloquea el plan en memoria.
  Future<void> forgetPlanKeyFromKeyring(String planId, {bool lockNow = false}) async {
    await _keyStore.deleteKey(planId);
    _rememberedInKeyring.remove(planId);
    if (lockNow) {
      _unlockedKeys.remove(planId);
      _versionIndexes.remove(planId);
      _snapshotFoldersCache.removeWhere((k, _) => k.startsWith('$planId:'));
    }
    notifyListeners();
  }

  void lockPlan(String planId) {
    _unlockedKeys.remove(planId);
    _versionIndexes.remove(planId);
    _snapshotFoldersCache.removeWhere((k, _) => k.startsWith('$planId:'));
    notifyListeners();
  }

  Future<SecretKey?> _resolveKeyForPlan(BackupPlan plan, {String? password}) async {
    if (!plan.enableEncryption) return null;
    if (password != null && password.isNotEmpty) {
      return unlockPlan(plan.id, password);
    }
    final cached = _unlockedKeys[plan.id];
    if (cached != null) return cached;
    throw const BackupDecryptionException(
      'Este plan está cifrado con AES-256-GCM. Introduce la contraseña para continuar.',
    );
  }

  // ---------------------------------------------------------------------------
  // Catálogo e Índice de Versiones Activo / Inactivo
  // ---------------------------------------------------------------------------

  Future<BackupCatalog> _loadOrInitCatalog(BackupPlan plan, DriveBackend backend) async {
    var cat = _catalogs[plan.id];
    if (cat != null) return cat;

    try {
      final children = await backend.listFolderChildren(
        _remotePlanPrefix(plan),
        remoteRootFolderName: kBackupDriveRootFolder,
      );
      final match = children.where((c) => c.name == 'catalog.json.gz').firstOrNull;
      if (match != null) {
        await _tempDir.create(recursive: true);
        final tmp = File(p.join(_tempDir.path, '${plan.id}_dl_cat.json.gz'));
        try {
          await backend.downloadFile(driveFileId: match.id, targetFile: tmp);
          final jsonStr = utf8.decode(gzip.decode(await tmp.readAsBytes()));
          cat = BackupCatalog.fromJson(jsonDecode(jsonStr) as Map<String, dynamic>)
            ..driveFileId = match.id;
          await _saveLocalCatalog(cat);
          return cat;
        } finally {
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}

    cat = BackupCatalog(planId: plan.id, updatedAt: DateTime.now().toUtc());
    _catalogs[plan.id] = cat;
    return cat;
  }

  Future<void> _uploadCatalog(BackupPlan plan, BackupCatalog catalog, DriveBackend backend) async {
    catalog.updatedAt = DateTime.now().toUtc();
    await _saveLocalCatalog(catalog);
    final localCat = _localCatalogFile(plan.id);
    final uploaded = await backend.uploadFile(
      localFile: localCat,
      relativePath: '${_remotePlanPrefix(plan)}/catalog.json.gz',
      existingDriveId: catalog.driveFileId,
      remoteRootFolderName: kBackupDriveRootFolder,
      skipRemoteExistenceCheck: catalog.driveFileId != null,
    );
    catalog.driveFileId = uploaded.id;
    await _saveLocalCatalog(catalog);
  }

  Future<BackupVersionIndex> _loadOrInitVersionIndex(
    BackupPlan plan,
    BackupCatalog catalog,
    DriveBackend backend,
    SecretKey? secretKey,
  ) async {
    final cached = _versionIndexes[plan.id];
    if (cached != null) return cached;

    final localFile = _localVersionIndexFile(plan.id);
    if (!await localFile.exists() && catalog.versionIndexDriveFileId != null) {
      await localFile.parent.create(recursive: true);
      try {
        await backend.downloadFile(
          driveFileId: catalog.versionIndexDriveFileId!,
          targetFile: localFile,
        );
      } catch (_) {}
    }

    if (await localFile.exists()) {
      Uint8List? keyBytes;
      if (plan.enableEncryption) {
        if (secretKey == null) {
          throw const BackupDecryptionException(
            'Introduce la contraseña para descifrar el catálogo de versiones.',
          );
        }
        keyBytes = Uint8List.fromList(await secretKey.extractBytes());
      }
      final filePath = localFile.path;
      final idx = await _runDecodeVersionIndexInIsolate(filePath, keyBytes);
      _versionIndexes[plan.id] = idx;
      return idx;
    }

    // Migración automática transparente si el plan venía de v1.1.0 sin `versions.idx`
    final idx = BackupVersionIndex();
    if (catalog.snapshots.isNotEmpty) {
      final activeByPath = <String, FileVersionRecord>{};
      for (final s in catalog.snapshots) {
        final snap = await loadSnapshot(plan.id, s.id);
        final seenInSnap = <String>{};
        for (final e in snap.entries) {
          if (e.isFolder) continue;
          seenInSnap.add(e.relativePath);
          final prev = activeByPath[e.relativePath];
          final sameAsPrev = prev != null &&
              prev.size == e.size &&
              (prev.modifiedAt.millisecondsSinceEpoch - e.modifiedAt.millisecondsSinceEpoch).abs() <
                  1000;
          if (!sameAsPrev) {
            if (prev != null) {
              final list = idx.versionsByPath[e.relativePath]!;
              final pos = list.indexWhere((v) => v.versionId == prev.versionId);
              if (pos >= 0) {
                list[pos] = prev.copyWith(deactivatedAt: s.createdAt.toUtc(), deletedInSource: false);
              }
            }
            final rec = FileVersionRecord(
              versionId: _generateId('ver'),
              relativePath: e.relativePath,
              sourceRoot: e.sourceRoot,
              snapshotId: s.id,
              backedUpAt: s.createdAt.toUtc(),
              size: e.size,
              modifiedAt: e.modifiedAt.toUtc(),
              mode: e.mode,
              chunks: e.chunks,
            );
            idx.versionsByPath.putIfAbsent(e.relativePath, () => []).add(rec);
            activeByPath[e.relativePath] = rec;
          }
        }
        // Archivos que desaparecieron en este snapshot pasan a inactivos
        final disappeared =
            activeByPath.keys.where((path) => !seenInSnap.contains(path)).toList();
        for (final path in disappeared) {
          final prev = activeByPath.remove(path)!;
          final list = idx.versionsByPath[path]!;
          final pos = list.indexWhere((v) => v.versionId == prev.versionId);
          if (pos >= 0) {
            list[pos] = prev.copyWith(deactivatedAt: s.createdAt.toUtc(), deletedInSource: true);
          }
        }
      }
    }

    _versionIndexes[plan.id] = idx;
    return idx;
  }

  Future<void> _saveAndUploadVersionIndex(
    BackupPlan plan,
    BackupCatalog catalog,
    BackupVersionIndex versionIndex,
    DriveBackend backend,
    SecretKey? secretKey,
  ) async {
    await _catalogsDir.create(recursive: true);
    final f = _localVersionIndexFile(plan.id);
    final keyBytes = secretKey != null ? Uint8List.fromList(await secretKey.extractBytes()) : null;
    await _runEncodeVersionIndexInIsolate(versionIndex, keyBytes, f.path);
    _versionIndexes[plan.id] = versionIndex;

    final uploaded = await backend.uploadFile(
      localFile: f,
      relativePath: '${_remotePlanPrefix(plan)}/versions.idx',
      existingDriveId: catalog.versionIndexDriveFileId,
      remoteRootFolderName: kBackupDriveRootFolder,
      skipRemoteExistenceCheck: catalog.versionIndexDriveFileId != null,
    );
    catalog.versionIndexDriveFileId = uploaded.id;
    catalog.activeFilesCount = versionIndex.activeFileCount;
    catalog.inactiveVersionsCount = versionIndex.inactiveVersionsCount;
  }

  // ---------------------------------------------------------------------------
  // Ejecución de Backup (FULL inicial + Incremental Eterno Activo/Inactivo)
  // ---------------------------------------------------------------------------

  bool _matchesExcludePattern(String relativePath, String name, List<String> patterns) =>
      matchesBackupExcludePattern(relativePath, name, patterns);

  /// Cancela la cola secuencial de backups en curso (deteniendo el plan activo y los pendientes).
  void cancelBatchRun() {
    if (!isBatchRunning) return;
    _batchCancelRequested = true;
    final cur = _batchState;
    if (cur != null) {
      final updated = [
        for (final item in cur.items)
          item.status == BatchPlanRunStatus.pending
              ? item.copyWith(
                  status: BatchPlanRunStatus.cancelled,
                  detail: 'Cancelado por el usuario',
                )
              : item,
      ];
      _batchState = BackupBatchState(
        active: true,
        items: List.unmodifiable(updated),
        startedAt: cur.startedAt,
        cancelled: true,
      );
    }
    if (_isRunning) {
      cancelCurrentRun();
    } else {
      notifyListeners();
    }
  }

  /// Oculta el resumen de la última ejecución secuencial una vez finalizada.
  void dismissBatchSummary() {
    if (_batchState == null || isBatchRunning) return;
    _batchState = null;
    notifyListeners();
  }

  /// Ejecuta de forma estrictamente secuencial (uno tras otro, nunca en paralelo)
  /// todos los planes locales del equipo en su orden configurado.
  Future<BackupBatchState> runAllPlansSequentially({
    List<String>? planIds,
    bool includePaused = false,
  }) async {
    if (_isRunning || isBatchRunning) {
      throw StateError('Ya hay una operación de backup en curso.');
    }

    final List<BackupPlan> targetPlans;
    if (planIds != null) {
      targetPlans = [
        for (final id in planIds) ?planById(id),
      ];
    } else {
      targetPlans = _plans.where((p) => !p.isRetired && isLocalPlan(p)).toList();
    }

    if (targetPlans.isEmpty) {
      throw StateError('No hay planes de backup configurados en este equipo.');
    }

    final startedAt = DateTime.now();
    _batchCancelRequested = false;
    final items = <BatchPlanRunItem>[
      for (final p in targetPlans)
        BatchPlanRunItem(
          planId: p.id,
          planName: p.name,
          status: BatchPlanRunStatus.pending,
        ),
    ];

    void publish({required bool active, DateTime? finishedAt}) {
      _batchState = BackupBatchState(
        active: active,
        items: List.unmodifiable(List<BatchPlanRunItem>.from(items)),
        startedAt: startedAt,
        finishedAt: finishedAt,
        cancelled: _batchCancelRequested,
      );
      notifyListeners();
    }

    void markRemainingCancelled(int fromIndex) {
      for (var j = fromIndex; j < items.length; j++) {
        if (items[j].status == BatchPlanRunStatus.pending) {
          items[j] = items[j].copyWith(
            status: BatchPlanRunStatus.cancelled,
            detail: 'Cancelado por el usuario',
          );
        }
      }
    }

    _log('[BACKUP] Iniciando ejecución secuencial de ${targetPlans.length} planes.');
    publish(active: true);

    try {
      for (var i = 0; i < targetPlans.length; i++) {
        if (_batchCancelRequested) {
          markRemainingCancelled(i);
          break;
        }
        final latest = planById(targetPlans[i].id);
        if (latest == null) {
          items[i] = items[i].copyWith(
            status: BatchPlanRunStatus.skipped,
            detail: 'Plan eliminado',
          );
          publish(active: true);
          continue;
        }
        if (latest.isRetired) {
          items[i] = items[i].copyWith(
            status: BatchPlanRunStatus.skipped,
            detail: 'Plan retirado en histórico',
          );
          publish(active: true);
          continue;
        }
        if (!includePaused && (!latest.enabled || latest.isCurrentlyPaused)) {
          items[i] = items[i].copyWith(
            status: BatchPlanRunStatus.skipped,
            detail: 'Plan pausado',
          );
          publish(active: true);
          continue;
        }

        items[i] = items[i].copyWith(
          status: BatchPlanRunStatus.running,
          detail: 'En ejecución…',
        );
        publish(active: true);

        try {
          await runBackup(latest.id);
          final latestEv = _events.where((e) => e.planId == latest.id).firstOrNull;
          if (latestEv != null && latestEv.status == BackupEventStatus.warning) {
            items[i] = items[i].copyWith(
              status: BatchPlanRunStatus.warning,
              detail: latestEv.summary,
            );
          } else {
            items[i] = items[i].copyWith(
              status: BatchPlanRunStatus.completed,
              detail: latestEv?.summary ?? 'Completado',
            );
          }
        } on BackupCancelledException {
          items[i] = items[i].copyWith(
            status: BatchPlanRunStatus.cancelled,
            detail: 'Cancelado por el usuario',
          );
          _batchCancelRequested = true;
          markRemainingCancelled(i + 1);
          publish(active: true);
          break;
        } on BackupMissingFilesWarning catch (w) {
          items[i] = items[i].copyWith(
            status: BatchPlanRunStatus.warning,
            detail: 'Escudo de seguridad: faltan ${w.missingCount} archivos activos',
          );
        } on SftpAuthRequiredException catch (a) {
          items[i] = items[i].copyWith(
            status: BatchPlanRunStatus.failed,
            detail: a.message,
          );
        } catch (e) {
          items[i] = items[i].copyWith(
            status: BatchPlanRunStatus.failed,
            detail: '$e',
          );
        }
        publish(active: true);
      }
    } finally {
      final wasCancelled = _batchCancelRequested;
      _batchCancelRequested = false;
      _batchState = BackupBatchState(
        active: false,
        items: List.unmodifiable(List<BatchPlanRunItem>.from(items)),
        startedAt: startedAt,
        finishedAt: DateTime.now(),
        cancelled: wasCancelled,
      );
      _log(
        '[BACKUP] Ejecución secuencial finalizada: '
        '${_batchState!.completedCount} completados, '
        '${_batchState!.warningCount} con avisos, '
        '${_batchState!.failedCount} con errores, '
        '${_batchState!.skippedCount} omitidos.',
      );
      notifyListeners();
    }
    return _batchState!;
  }

  Future<BackupSnapshotSummary> runBackup(
    String planId, {
    String? password,
    String? sftpPassword,
    String? sftpPassphrase,
    DateTime? timestampOverride,
    bool autoApplyRetention = true,
    bool forceFullScan = false,
    MissingFilesBehavior missingFilesBehavior = MissingFilesBehavior.askIfMassive,
  }) async {
    if (_isRunning) {
      throw StateError('Ya hay una operación de backup en curso.');
    }
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan de backup no encontrado.');
    if (plan.isRetired) {
      throw StateError(
        'El plan «${plan.name}» está retirado en el histórico. Reactívalo si deseas volver a hacer copias.',
      );
    }

    final backend = backendProvider();
    if (backend == null) {
      throw StateError('Conecta primero tu cuenta de Google Drive para ejecutar el backup.');
    }

    final secretKey = await _resolveKeyForPlan(plan, password: password);
    ({String? password, String? passphrase}) sftpSecrets = (password: null, passphrase: null);
    if (plan.isSftpPlan) {
      sftpSecrets = await _resolveSftpSecrets(
        plan,
        passwordOverride: sftpPassword,
        passphraseOverride: sftpPassphrase,
      );
      if (plan.sftpSource!.authType == SftpAuthType.password &&
          (sftpSecrets.password == null || sftpSecrets.password!.isEmpty)) {
        throw SftpAuthRequiredException(
          planId: plan.id,
          planName: plan.name,
          needsPassphrase: false,
          message: 'Introduce la contraseña SFTP para ejecutar el plan «${plan.name}».',
        );
      }
    }

    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();
    var resolvedIsFull = (_catalogs[planId]?.snapshots.isEmpty ?? true);
    final runEventId = _generateId('ev');
    final audit = BackupAuditWriter(auditDir: _auditDir, eventId: runEventId);
    audit.add(
      AuditEntryAction.info,
      plan.isSftpPlan
          ? 'Iniciando backup SFTP del plan «${plan.name}» (${plan.sftpSource!.endpointLabel} · ${plan.sourcePaths.length} rutas remotas).'
          : 'Iniciando backup del plan «${plan.name}» (${plan.sourcePaths.length} ${plan.sourcePaths.length == 1 ? 'ruta origen' : 'rutas origen'}).',
    );

    _isRunning = true;
    _resetRunPauseState();
    _cancelCompleter = Completer<void>();
    _activeRunOperationLabel = resolvedIsFull ? 'Backup FULL' : 'Backup incremental';
    _lastGlobalError = null;
    _progress = BackupProgress(planId: planId, phase: 'Cargando catálogo…', canCancel: true);
    notifyListeners();

    Future<T> runCancelable<T>(Future<T> future) async {
      if (_isRunCancelRequested) throw const BackupCancelledException();
      final cancelC = _cancelCompleter;
      if (cancelC == null) return future;
      final sentinel = Object();
      final res = await Future.any<Object?>([
        future,
        cancelC.future.then((_) => sentinel),
      ]);
      if (identical(res, sentinel) || _isRunCancelRequested) {
        unawaited(future.then((_) {}, onError: (_) {}));
        throw const BackupCancelledException();
      }
      return res as T;
    }

    final writeTempDir = Directory(p.join(_tempDir.path, 'write_$planId'));
    await PackWriter.cleanupStaleTempFiles(writeTempDir);

    BackupCatalog? activeCatalog;
    BackupSftpSession? sftpSession;
    final hooksRunRemoteSsh = plan.isSftpPlan && !plan.runHooksLocallyOnSftp;
    var preHookExecutedOk = false;
    var preHookFailed = false;
    var postHookExecuted = false;

    Future<BackupCommandResult> runSingleHook({
      required String hookPhase,
      required String rawCommand,
      required String backupStatus,
      bool reconnectSftpIfNeeded = false,
      bool allowCancelRace = false,
    }) async {
      final env = <String, String>{
        'CUCUDRIVE_PLAN_ID': plan.id,
        'CUCUDRIVE_PLAN_NAME': plan.name,
        'CUCUDRIVE_HOOK_PHASE': hookPhase,
        'CUCUDRIVE_BACKUP_STATUS': backupStatus,
      };
      if (hooksRunRemoteSsh) {
        BackupSftpSession? tempSession;
        try {
          var targetSession = sftpSession;
          if (targetSession == null || reconnectSftpIfNeeded) {
            tempSession = await _sftpConnector.connect(
              plan.sftpSource!,
              password: sftpSecrets.password,
              passphrase: sftpSecrets.passphrase,
            );
            targetSession = tempSession;
          }
          final execFuture = targetSession.executeCommand(rawCommand, environment: env);
          return allowCancelRace ? await runCancelable(execFuture) : await execFuture;
        } finally {
          if (tempSession != null) {
            try {
              await tempSession.close();
            } catch (_) {}
          }
        }
      }
      final localFuture = _localCommandRunner(rawCommand, environment: env);
      return allowCancelRace ? await runCancelable(localFuture) : await localFuture;
    }

    Future<void> runPreBackupHookIfConfigured() async {
      if (!plan.hasPreBackupCommand) return;
      final cmd = plan.preBackupCommand!.trim();
      final scope = hooksRunRemoteSsh ? 'SSH remoto' : 'local';
      await _waitIfPaused(audit, checkCancel: true);
      _progress = BackupProgress(
        planId: planId,
        phase: 'Ejecutando comando previo ($scope)…',
        currentFile: cmd,
        canCancel: true,
      );
      notifyListeners();
      audit.add(AuditEntryAction.info, 'Ejecutando comando previo ($scope): $cmd');
      try {
        final res = await runSingleHook(
          hookPhase: 'pre',
          rawCommand: cmd,
          backupStatus: 'running',
          allowCancelRace: true,
        );
        final snippet = res.combinedOutputSnippet;
        if (!res.ok) {
          preHookFailed = true;
          final msg =
              'Comando previo ($scope) falló (código ${res.exitCode}, ${res.durationMs} ms): $cmd'
              '${snippet.isNotEmpty ? ' — $snippet' : ''}';
          audit.add(AuditEntryAction.error, msg);
          _log('[BACKUP] $msg');
          throw StateError(msg);
        }
        preHookExecutedOk = true;
        audit.add(
          AuditEntryAction.info,
          'Comando previo ($scope) completado (código 0, ${res.durationMs} ms): $cmd'
          '${snippet.isNotEmpty ? ' · Salida: $snippet' : ''}',
        );
        _log('[BACKUP] Comando previo ($scope) OK («${plan.name}»): $cmd (${res.durationMs} ms)');
      } on BackupCancelledException {
        preHookFailed = true;
        rethrow;
      } catch (e) {
        if (_isRunCancelRequested) {
          preHookFailed = true;
          throw const BackupCancelledException();
        }
        if (!preHookFailed) {
          preHookFailed = true;
          final msg = 'Error ejecutando comando previo ($scope) «$cmd»: $e';
          audit.add(AuditEntryAction.error, msg);
          _log('[BACKUP] $msg');
          throw StateError(msg);
        }
        rethrow;
      }
    }

    Future<({bool warning, String? note})> runPostBackupHookIfConfigured({
      required String backupStatus,
      bool reconnectSftp = false,
    }) async {
      if (!plan.hasPostBackupCommand || postHookExecuted || preHookFailed) {
        return (warning: false, note: null);
      }
      postHookExecuted = true;
      final cmd = plan.postBackupCommand!.trim();
      final scope = hooksRunRemoteSsh ? 'SSH remoto' : 'local';
      _progress = BackupProgress(
        planId: planId,
        phase: 'Ejecutando comando posterior ($scope)…',
        currentFile: cmd,
        canCancel: false,
        canPause: false,
      );
      notifyListeners();
      audit.add(AuditEntryAction.info, 'Ejecutando comando posterior ($scope): $cmd');
      try {
        final res = await runSingleHook(
          hookPhase: 'post',
          rawCommand: cmd,
          backupStatus: backupStatus,
          reconnectSftpIfNeeded: reconnectSftp,
        );
        final snippet = res.combinedOutputSnippet;
        if (!res.ok) {
          final note =
              'Comando posterior ($scope) falló (código ${res.exitCode}, ${res.durationMs} ms): $cmd'
              '${snippet.isNotEmpty ? ' — $snippet' : ''}';
          audit.add(AuditEntryAction.warning, note);
          _log('[BACKUP] $note');
          return (warning: true, note: note);
        }
        audit.add(
          AuditEntryAction.info,
          'Comando posterior ($scope) completado (código 0, ${res.durationMs} ms): $cmd'
          '${snippet.isNotEmpty ? ' · Salida: $snippet' : ''}',
        );
        _log('[BACKUP] Comando posterior ($scope) OK («${plan.name}»): $cmd (${res.durationMs} ms)');
        return (warning: false, note: null);
      } catch (e) {
        final note = 'Error ejecutando comando posterior ($scope) «$cmd»: $e';
        audit.add(AuditEntryAction.warning, note);
        _log('[BACKUP] $note');
        return (warning: true, note: note);
      }
    }
    var packsUploadedSinceCheckpoint = 0;
    var packsSinceLocalCatalogSave = 0;
    var packsUploadedTotal = 0;
    var lastCheckpointAt = DateTime.now();
    var lastLocalCatalogSaveAt = lastCheckpointAt;
    var lastNotifyAt = DateTime.fromMillisecondsSinceEpoch(0);

    final packWriter = PackWriter(
      backend: backend,
      remotePlanPrefix: _remotePlanPrefix(plan),
      tempDir: writeTempDir,
      maxPackBytes: maxPackBytes,
      retainCommittedInMemory: false,
      beforeUploadPack: () => _waitIfPaused(audit, checkCancel: true),
      onPackUploaded: (info, packChunks) {
        final cat = activeCatalog;
        if (cat != null) {
          cat.packs[info.packId] = info;
          cat.chunkIndex.addAll(packChunks);
        }
        packsUploadedSinceCheckpoint++;
        packsSinceLocalCatalogSave++;
        packsUploadedTotal++;
      },
    );

    try {
      final catalog = await _loadOrInitCatalog(plan, backend);
      activeCatalog = catalog;
      await _waitIfPaused(audit, checkCancel: true);
      final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);
      await _waitIfPaused(audit, checkCancel: true);
      final isFull = catalog.snapshots.isEmpty;
      resolvedIsFull = isFull;
      _activeRunOperationLabel = isFull ? 'Backup FULL' : 'Backup incremental';
      final snapNow = (timestampOverride ?? DateTime.now()).toUtc();
      final snapId = _generateId('snap');
      _log(
        '[BACKUP] Iniciando ${isFull ? 'FULL' : 'Incremental'} de «${plan.name}» '
        '(AES-256: ${plan.enableEncryption ? (BackupCrypto.isNativeAccelerated ? 'OpenSSL nativo' : 'Dart') : 'desactivado'}, '
        'packs previos en catálogo: ${catalog.packs.length}).',
      );

      // Mapa de versiones ACTIVAS actuales para comparación incremental instantánea
      final activeByRel = <String, FileVersionRecord>{};
      for (final kv in versionIndex.versionsByPath.entries) {
        final act = kv.value.where((v) => v.isActive).firstOrNull;
        if (act != null) activeByRel[kv.key] = act;
      }

      // 1. Escanear carpetas origen (o aplicar el delta del diario Journal sin recorrer todo el disco)
      final posix = PosixMetadataBridge.instance;
      SnapshotFileEntry buildFolderEntry(
        String relPath,
        String sourceRoot,
        String absPath,
        FileStat stat,
      ) {
        final meta = posix?.readMetadata(
          absPath,
          readPermissions: plan.preservePermissions,
          readAcl: plan.preserveAcl,
          readXattrs: plan.preserveXattrs,
        );
        return SnapshotFileEntry(
          relativePath: relPath,
          sourceRoot: sourceRoot,
          isFolder: true,
          size: 0,
          modifiedAt: stat.modified.toUtc(),
          mode: meta?.statInfo?.mode ?? stat.mode,
          entryType: SnapshotEntryType.dir,
          uid: plan.preservePermissions ? meta?.statInfo?.uid : null,
          gid: plan.preservePermissions ? meta?.statInfo?.gid : null,
          aclAccessBase64: plan.preserveAcl ? meta?.aclAccessBase64 : null,
          aclDefaultBase64: plan.preserveAcl ? meta?.aclDefaultBase64 : null,
          xattrs: plan.preserveXattrs ? (meta?.xattrs ?? const {}) : const {},
        );
      }

      final scannedFiles = <({
        String relPath,
        String sourceRoot,
        String absPath,
        File? file,
        String? symlinkTarget,
        int size,
        DateTime modifiedAt,
        int mode,
        int? uid,
        int? gid,
        bool isRemoteSftp,
      })>[];
      final scannedFolders = <SnapshotFileEntry>[];
      final carriedEntries = <SnapshotFileEntry>[];
      final journalRemovedRels = <String>{};
      var totalBytesToInspect = 0;
      var carriedLogicalBytes = 0;
      var carriedDeduplicatedBytes = 0;
      var usedJournalFastPath = false;
      var excludedCount = 0;
      var scanWarningCount = 0;
      final scanWarningDetails = <String>[];

      final journalEval = (!isFull && !plan.isSftpPlan && !plan.hasPreBackupCommand)
          ? _journal.evaluateFastPath(plan, now: snapNow, forceFullScan: forceFullScan)
          : (canUse: false, fallbackReason: null);
      final journalDelta = journalEval.canUse ? _journal.takeDelta(planId) : null;

      if (!plan.isSftpPlan) {
        await runPreBackupHookIfConfigured();
      }

      if (plan.isSftpPlan) {
        final sftpCfg = plan.sftpSource!;
        await _waitIfPaused(audit, checkCancel: true);
        _progress = BackupProgress(
          planId: planId,
          phase: 'Conectando por SFTP a ${sftpCfg.endpointLabel}…',
          canCancel: true,
        );
        notifyListeners();
        final connectFuture = _sftpConnector.connect(
          sftpCfg,
          password: sftpSecrets.password,
          passphrase: sftpSecrets.passphrase,
        );
        final connected = await runCancelable(connectFuture);
        if (_isRunCancelRequested) {
          unawaited(connected.close());
          throw const BackupCancelledException();
        }
        sftpSession = connected;
        _activeRunSftpSession = connected;
        // Fijar automáticamente la huella SSH del servidor en el primer backup si aún no estaba fijada
        final observedFp = sftpSession.serverHostFingerprint;
        if ((sftpCfg.hostKeyFingerprint == null || sftpCfg.hostKeyFingerprint!.trim().isEmpty) &&
            observedFp != null &&
            observedFp.isNotEmpty) {
          final updatedSftp = sftpCfg.copyWith(hostKeyFingerprint: observedFp);
          final pIdx = _plans.indexWhere((p) => p.id == planId);
          if (pIdx >= 0) {
            _plans[pIdx] = _plans[pIdx].copyWith(sftpSource: updatedSftp);
            await _saveConfig();
          }
          audit.add(AuditEntryAction.info, 'Huella SSH fijada automáticamente: $observedFp');
        }

        // Ejecutar comando previo (por SSH remoto por defecto, o local si el plan así lo indica)
        // antes de escanear las rutas remotas para incluir datos recién preparados.
        await runPreBackupHookIfConfigured();

        await _waitIfPaused(audit, checkCancel: true);
        _progress = BackupProgress(
          planId: planId,
          phase: 'Escaneando rutas remotas SFTP…',
          canCancel: true,
        );
        notifyListeners();

        final rootMappings = computeBackupRootMappings(plan.sourcePaths);
        var accessibleSftpRoots = 0;
        var ignoredMissingSftpRoots = 0;
        final missingOrInaccessibleSftpRoots = <String>[];
        var lastScanNotifyAt = DateTime.now();

        for (final mapping in rootMappings) {
          await _waitIfPaused(audit, checkCancel: true);
          final rawRoot = SftpSourceConfig.normalizeRemotePath(mapping.sourceRoot);
          final rootPrefix = mapping.rootPrefix;
          SftpRemoteEntry? rootStat;
          try {
            rootStat = await runCancelable(sftpSession.lstat(rawRoot));
          } on BackupCancelledException {
            rethrow;
          } catch (e) {
            if (_isRunCancelRequested) throw const BackupCancelledException();
            scanWarningCount++;
            missingOrInaccessibleSftpRoots.add(rawRoot);
            scanWarningDetails.add('Ruta remota SFTP inaccesible: $rawRoot ($e)');
            audit.add(
              AuditEntryAction.warning,
              'Ruta remota SFTP inaccesible: $rawRoot ($e)',
              path: rawRoot,
            );
            _log('[BACKUP] Ruta remota SFTP inaccesible («${plan.name}»): $rawRoot ($e)');
            continue;
          }
          if (rootStat == null) {
            if (plan.ignoreVanishedFiles) {
              ignoredMissingSftpRoots++;
              audit.add(
                AuditEntryAction.info,
                'Ruta remota SFTP inexistente al iniciar el backup; ignorada según configuración del plan: $rawRoot',
                path: rawRoot,
              );
              _log('[BACKUP] Ruta remota SFTP inexistente («${plan.name}»), ignorada sin aviso: $rawRoot');
            } else {
              scanWarningCount++;
              missingOrInaccessibleSftpRoots.add(rawRoot);
              scanWarningDetails.add('Ruta remota SFTP no encontrada: $rawRoot');
              audit.add(
                AuditEntryAction.warning,
                'Ruta remota SFTP no encontrada o inaccesible: $rawRoot',
                path: rawRoot,
              );
              _log('[BACKUP] Ruta remota SFTP no encontrada («${plan.name}»): $rawRoot');
            }
            continue;
          }
          if (rootStat.isSpecialFile) {
            scanWarningCount++;
            missingOrInaccessibleSftpRoots.add(rawRoot);
            scanWarningDetails.add('Archivo especial remoto no soportado: $rawRoot');
            audit.add(
              AuditEntryAction.warning,
              'Ruta remota SFTP omitida (archivo especial no respaldable): $rawRoot',
              path: rawRoot,
            );
            continue;
          }

          // 1) Enlace simbólico individual configurado directamente como ruta origen SFTP
          if (rootStat.isSymlink) {
            final fullRel = rawRoot.replaceFirst(RegExp(r'^/+'), '');
            if (_matchesExcludePattern(fullRel, rootStat.name, plan.excludePatterns)) {
              accessibleSftpRoots++;
              excludedCount++;
              audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: fullRel);
              continue;
            }
            if (!plan.preserveLinks) {
              scanWarningCount++;
              missingOrInaccessibleSftpRoots.add(rawRoot);
              scanWarningDetails.add(
                'Enlace simbólico remoto omitido (preservación de enlaces desactivada): $rawRoot',
              );
              audit.add(
                AuditEntryAction.warning,
                'Enlace simbólico remoto omitido porque la preservación de enlaces está desactivada: $rawRoot',
                path: fullRel,
              );
              continue;
            }
            try {
              final target = rootStat.symlinkTarget ?? await runCancelable(sftpSession.readlink(rawRoot));
              accessibleSftpRoots++;
              scannedFiles.add((
                relPath: fullRel,
                sourceRoot: rawRoot,
                absPath: rawRoot,
                file: null,
                symlinkTarget: target,
                size: 0,
                modifiedAt: rootStat.modifiedAt.toUtc(),
                mode: rootStat.mode,
                uid: rootStat.uid,
                gid: rootStat.gid,
                isRemoteSftp: true,
              ));
            } on BackupCancelledException {
              rethrow;
            } catch (e) {
              if (_isRunCancelRequested) throw const BackupCancelledException();
              scanWarningCount++;
              missingOrInaccessibleSftpRoots.add(rawRoot);
              scanWarningDetails.add('No se pudo leer enlace simbólico remoto: $rawRoot ($e)');
              audit.add(
                AuditEntryAction.warning,
                'No se pudo leer enlace simbólico remoto: $e',
                path: fullRel,
              );
            }
            continue;
          }

          // 2) Fichero individual regular configurado directamente como ruta origen SFTP
          //    (ej. `/var/spool/cron/crontabs/root`): conserva su ruta completa `var/spool/cron/crontabs/root`.
          if (rootStat.isRegularFile) {
            final fullRel = rawRoot.replaceFirst(RegExp(r'^/+'), '');
            if (_matchesExcludePattern(fullRel, rootStat.name, plan.excludePatterns)) {
              accessibleSftpRoots++;
              excludedCount++;
              audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: fullRel);
              continue;
            }
            // Verificar accesibilidad real de lectura antes de respaldar
            try {
              final probe = StreamIterator<Uint8List>(sftpSession.openRead(rawRoot));
              try {
                await runCancelable(probe.moveNext());
              } finally {
                try {
                  await probe.cancel();
                } catch (_) {}
              }
            } on BackupCancelledException {
              rethrow;
            } catch (e) {
              if (_isRunCancelRequested) throw const BackupCancelledException();
              if (plan.ignoreVanishedFiles && isSftpNotFoundError(e)) {
                ignoredMissingSftpRoots++;
                audit.add(
                  AuditEntryAction.info,
                  'Fichero remoto SFTP desaparecido al iniciar el backup; ignorado según configuración del plan: $rawRoot',
                  path: rawRoot,
                );
                continue;
              }
              scanWarningCount++;
              missingOrInaccessibleSftpRoots.add(rawRoot);
              scanWarningDetails.add('Fichero remoto SFTP inaccesible: $rawRoot ($e)');
              audit.add(
                AuditEntryAction.warning,
                'Fichero remoto SFTP no accesible para lectura: $rawRoot ($e)',
                path: rawRoot,
              );
              _log('[BACKUP] Fichero remoto SFTP inaccesible («${plan.name}»): $rawRoot ($e)');
              continue;
            }
            accessibleSftpRoots++;
            scannedFiles.add((
              relPath: fullRel,
              sourceRoot: rawRoot,
              absPath: rawRoot,
              file: null,
              symlinkTarget: null,
              size: rootStat.size,
              modifiedAt: rootStat.modifiedAt.toUtc(),
              mode: rootStat.mode,
              uid: rootStat.uid,
              gid: rootStat.gid,
              isRemoteSftp: true,
            ));
            totalBytesToInspect += rootStat.size;
            continue;
          }

          // 3) Carpeta remota SFTP: recorrido recursivo
          List<SftpRemoteEntry> rootChildren;
          try {
            rootChildren = await runCancelable(sftpSession.listDirectory(rawRoot));
          } on BackupCancelledException {
            rethrow;
          } catch (e) {
            if (_isRunCancelRequested) throw const BackupCancelledException();
            scanWarningCount++;
            missingOrInaccessibleSftpRoots.add(rawRoot);
            scanWarningDetails.add('No se pudo listar carpeta remota SFTP: $rawRoot ($e)');
            audit.add(
              AuditEntryAction.warning,
              'No se pudo listar carpeta remota SFTP: $e',
              path: rawRoot,
            );
            continue;
          }

          accessibleSftpRoots++;
          scannedFolders.add(
            SnapshotFileEntry(
              relativePath: rootPrefix,
              sourceRoot: rawRoot,
              isFolder: true,
              size: 0,
              modifiedAt: rootStat.modifiedAt.toUtc(),
              mode: rootStat.mode,
              entryType: SnapshotEntryType.dir,
              uid: plan.preservePermissions ? rootStat.uid : null,
              gid: plan.preservePermissions ? rootStat.gid : null,
            ),
          );

          final queue = <({String path, List<SftpRemoteEntry>? preloaded})>[
            (path: rawRoot, preloaded: rootChildren),
          ];
          while (queue.isNotEmpty) {
            await _waitIfPaused(audit, checkCancel: true);
            final current = queue.removeAt(0);
            final currentPath = current.path;
            final nowScan = DateTime.now();
            if (nowScan.difference(lastScanNotifyAt).inMilliseconds >= 250) {
              lastScanNotifyAt = nowScan;
              _progress = BackupProgress(
                planId: planId,
                phase: 'Escaneando rutas remotas SFTP (${scannedFiles.length} archivos)…',
                currentFile: currentPath,
                isPaused: _isRunPaused,
                canCancel: true,
              );
              notifyListeners();
            }
            List<SftpRemoteEntry> children;
            if (current.preloaded != null) {
              children = current.preloaded!;
            } else {
              try {
                children = await runCancelable(sftpSession.listDirectory(currentPath));
              } on BackupCancelledException {
                rethrow;
              } catch (e) {
                if (_isRunCancelRequested) throw const BackupCancelledException();
                if (plan.ignoreVanishedFiles && isSftpNotFoundError(e)) {
                  audit.add(
                    AuditEntryAction.info,
                    'Subcarpeta remota SFTP eliminada durante el escaneo; ignorada según configuración del plan.',
                    path: currentPath,
                  );
                  continue;
                }
                scanWarningCount++;
                scanWarningDetails.add('No se pudo listar carpeta remota SFTP: $currentPath ($e)');
                audit.add(
                  AuditEntryAction.warning,
                  'No se pudo listar carpeta remota SFTP: $e',
                  path: currentPath,
                );
                continue;
              }
            }
            for (final entry in children) {
              await _waitIfPaused(audit, checkCancel: true);
              await _yieldUiIfNeeded();
              final subRel = rawRoot == '/'
                  ? entry.path.replaceFirst(RegExp(r'^/+'), '')
                  : p.posix.relative(entry.path, from: rawRoot);
              final fullRel = '$rootPrefix/$subRel';

              if (_matchesExcludePattern(fullRel, entry.name, plan.excludePatterns)) {
                excludedCount++;
                audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: fullRel);
                continue;
              }

              if (entry.isSymlink) {
                if (!plan.preserveLinks) continue;
                try {
                  final target = entry.symlinkTarget ?? await runCancelable(sftpSession.readlink(entry.path));
                  scannedFiles.add((
                    relPath: fullRel,
                    sourceRoot: rawRoot,
                    absPath: entry.path,
                    file: null,
                    symlinkTarget: target,
                    size: 0,
                    modifiedAt: entry.modifiedAt.toUtc(),
                    mode: entry.mode,
                    uid: entry.uid,
                    gid: entry.gid,
                    isRemoteSftp: true,
                  ));
                } on BackupCancelledException {
                  rethrow;
                } catch (e) {
                  if (_isRunCancelRequested) throw const BackupCancelledException();
                  if (plan.ignoreVanishedFiles && isSftpNotFoundError(e)) {
                    audit.add(
                      AuditEntryAction.info,
                      'Enlace simbólico remoto eliminado durante el escaneo; ignorado según configuración del plan.',
                      path: fullRel,
                    );
                    continue;
                  }
                  scanWarningCount++;
                  scanWarningDetails.add('No se pudo leer enlace simbólico remoto: $fullRel ($e)');
                  audit.add(
                    AuditEntryAction.warning,
                    'No se pudo leer enlace simbólico remoto: $e',
                    path: fullRel,
                  );
                }
                continue;
              }

              if (entry.isDirectory) {
                scannedFolders.add(
                  SnapshotFileEntry(
                    relativePath: fullRel,
                    sourceRoot: rawRoot,
                    isFolder: true,
                    size: 0,
                    modifiedAt: entry.modifiedAt.toUtc(),
                    mode: entry.mode,
                    entryType: SnapshotEntryType.dir,
                    uid: plan.preservePermissions ? entry.uid : null,
                    gid: plan.preservePermissions ? entry.gid : null,
                  ),
                );
                queue.add((path: entry.path, preloaded: null));
              } else if (entry.isRegularFile) {
                scannedFiles.add((
                  relPath: fullRel,
                  sourceRoot: rawRoot,
                  absPath: entry.path,
                  file: null,
                  symlinkTarget: null,
                  size: entry.size,
                  modifiedAt: entry.modifiedAt.toUtc(),
                  mode: entry.mode,
                  uid: entry.uid,
                  gid: entry.gid,
                  isRemoteSftp: true,
                ));
                totalBytesToInspect += entry.size;
              }
            }
          }
        }

        if (!isFull && activeByRel.isNotEmpty && missingFilesBehavior == MissingFilesBehavior.askIfMassive) {
          final scannedPaths = scannedFiles.map((f) => f.relPath).toSet();
          final missingCount =
              activeByRel.keys.where((rel) => !scannedPaths.contains(rel)).length;
          final allEmpty = scannedFiles.isEmpty;
          final massiveDrop =
              activeByRel.length >= 4 && missingCount >= (activeByRel.length * 0.5).ceil();
          if (allEmpty || massiveDrop) {
            final pol = policyById(plan.retentionPolicyId);
            throw BackupMissingFilesWarning(
              planId: plan.id,
              planName: plan.name,
              missingCount: missingCount,
              totalActiveCount: activeByRel.length,
              allSourcesEmpty: allEmpty,
              policyName: pol.name,
              retainOnlyDays: pol.retainOnlyDays,
            );
          }
        }

        if (accessibleSftpRoots == 0 &&
            ignoredMissingSftpRoots == 0 &&
            rootMappings.isNotEmpty) {
          throw StateError(
            'Ninguna de las rutas remotas SFTP configuradas existe o es accesible: '
            '${missingOrInaccessibleSftpRoots.join(', ')}',
          );
        }
      } else if (journalDelta != null) {
        usedJournalFastPath = true;
        final deltaOps = journalDelta.dirtyPaths.length +
            journalDelta.deletedPaths.length +
            journalDelta.dirtyDirs.length;
        _progress = BackupProgress(
          planId: planId,
          phase: deltaOps == 0
              ? 'Verificando diario de cambios (sin modificaciones)…'
              : 'Aplicando diario de cambios ($deltaOps rutas)…',
          canCancel: true,
        );
        notifyListeners();
        _log(
          '[BACKUP] Aceleración por diario (Journal) activa en «${plan.name}»: '
          '${journalDelta.dirtyPaths.length} ficheros, '
          '${journalDelta.dirtyDirs.length} carpetas, '
          '${journalDelta.deletedPaths.length} eliminados.',
        );

        final knownFoldersMap = Map<String, SnapshotFileEntry>.from(journalDelta.knownFolders);
        final touchedByRel = <String,
            ({
              String relPath,
              String sourceRoot,
              String absPath,
              File? file,
              String? symlinkTarget,
              int size,
              DateTime modifiedAt,
              int mode,
              int? uid,
              int? gid,
              bool isRemoteSftp,
            })>{};
        final scannedDirPrefixes = <String>{};

        ({String sourceRoot, String rootPrefix, String absPath})? resolveRel(String relPath) {
          for (final m in journalDelta.rootMappings) {
            if (relPath == m.rootPrefix) {
              return (sourceRoot: m.sourceRoot, rootPrefix: m.rootPrefix, absPath: m.sourceRoot);
            }
            if (relPath.startsWith('${m.rootPrefix}/')) {
              final sub = relPath.substring(m.rootPrefix.length + 1);
              return (
                sourceRoot: m.sourceRoot,
                rootPrefix: m.rootPrefix,
                absPath: p.joinAll([m.sourceRoot, ...sub.split('/')]),
              );
            }
          }
          return null;
        }

        void markSubtreeDeleted(String rel) {
          knownFoldersMap.remove(rel);
          knownFoldersMap.removeWhere((k, _) => k.startsWith('$rel/'));
          if (activeByRel.containsKey(rel)) {
            journalRemovedRels.add(rel);
          }
          for (final k in activeByRel.keys) {
            if (k.startsWith('$rel/')) {
              journalRemovedRels.add(k);
            }
          }
        }

        Future<void> scanSubtreeOnly(String dirRel) async {
          final resolved = resolveRel(dirRel);
          if (resolved == null) return;
          final dir = Directory(resolved.absPath);
          if (!await dir.exists()) {
            markSubtreeDeleted(dirRel);
            return;
          }
          scannedDirPrefixes.add(dirRel);
          final discoveredFolders = <String>{};
          final discoveredFiles = <String>{};
          final rootDir = Directory(resolved.sourceRoot);

          try {
            final dStat = await dir.stat();
            knownFoldersMap[dirRel] = buildFolderEntry(
              dirRel,
              resolved.sourceRoot,
              dir.path,
              dStat,
            );
            discoveredFolders.add(dirRel);
          } catch (_) {}

          final queue = <Directory>[dir];
          while (queue.isNotEmpty) {
            await _waitIfPaused(audit, checkCancel: true);
            final current = queue.removeAt(0);
            List<FileSystemEntity> children;
            try {
              children = await current.list(followLinks: false).toList();
            } catch (_) {
              continue;
            }
            children.sort((a, b) => a.path.compareTo(b.path));
            for (final entity in children) {
              await _waitIfPaused(audit, checkCancel: true);
              await _yieldUiIfNeeded();
              final name = p.basename(entity.path);
              final subRel = p.posix.joinAll(p.split(p.relative(entity.path, from: rootDir.path)));
              final fullRel = '${resolved.rootPrefix}/$subRel';
              if (_matchesExcludePattern(fullRel, name, plan.excludePatterns)) {
                excludedCount++;
                audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: fullRel);
                continue;
              }

              if (entity is Link) {
                if (!plan.preserveLinks) continue;
                try {
                  final target = await entity.target();
                  final stat = await entity.stat();
                  discoveredFiles.add(fullRel);
                  journalRemovedRels.remove(fullRel);
                  touchedByRel[fullRel] = (
                    relPath: fullRel,
                    sourceRoot: resolved.sourceRoot,
                    absPath: entity.path,
                    file: null,
                    symlinkTarget: target,
                    size: 0,
                    modifiedAt: stat.modified.toUtc(),
                    mode: stat.mode,
                    uid: null,
                    gid: null,
                    isRemoteSftp: false,
                  );
                } catch (_) {}
                continue;
              }

              FileStat stat;
              try {
                stat = await entity.stat();
              } catch (_) {
                continue;
              }
              if (entity is Directory) {
                knownFoldersMap[fullRel] = buildFolderEntry(
                  fullRel,
                  resolved.sourceRoot,
                  entity.path,
                  stat,
                );
                discoveredFolders.add(fullRel);
                queue.add(entity);
              } else if (entity is File) {
                discoveredFiles.add(fullRel);
                journalRemovedRels.remove(fullRel);
                touchedByRel[fullRel] = (
                  relPath: fullRel,
                  sourceRoot: resolved.sourceRoot,
                  absPath: entity.path,
                  file: entity,
                  symlinkTarget: null,
                  size: stat.size,
                  modifiedAt: stat.modified.toUtc(),
                  mode: stat.mode,
                  uid: null,
                  gid: null,
                  isRemoteSftp: false,
                );
              }
            }
          }

          // Eliminar carpetas y archivos previos bajo dirRel que ya no existan en disco
          knownFoldersMap.removeWhere(
            (k, _) => (k == dirRel || k.startsWith('$dirRel/')) && !discoveredFolders.contains(k),
          );
          for (final k in activeByRel.keys) {
            if (k.startsWith('$dirRel/') && !discoveredFiles.contains(k)) {
              journalRemovedRels.add(k);
            }
          }
        }

        // a) Procesar rutas eliminadas (confirmando en disco por si hubo guardado atómico)
        for (final delRel in journalDelta.deletedPaths) {
          final resolved = resolveRel(delRel);
          if (resolved == null) continue;
          final entityType = await FileSystemEntity.type(resolved.absPath, followLinks: false);
          if (entityType == FileSystemEntityType.notFound) {
            markSubtreeDeleted(delRel);
          } else if (entityType == FileSystemEntityType.directory) {
            await scanSubtreeOnly(delRel);
          } else if (entityType == FileSystemEntityType.link) {
            if (plan.preserveLinks &&
                !_matchesExcludePattern(delRel, p.basename(resolved.absPath), plan.excludePatterns)) {
              try {
                final l = Link(resolved.absPath);
                final target = await l.target();
                final stat = await l.stat();
                journalRemovedRels.remove(delRel);
                touchedByRel[delRel] = (
                  relPath: delRel,
                  sourceRoot: resolved.sourceRoot,
                  absPath: resolved.absPath,
                  file: null,
                  symlinkTarget: target,
                  size: 0,
                  modifiedAt: stat.modified.toUtc(),
                  mode: stat.mode,
                  uid: null,
                  gid: null,
                  isRemoteSftp: false,
                );
              } catch (_) {}
            }
          } else if (entityType == FileSystemEntityType.file) {
            if (!_matchesExcludePattern(delRel, p.basename(resolved.absPath), plan.excludePatterns)) {
              try {
                final f = File(resolved.absPath);
                final stat = await f.stat();
                journalRemovedRels.remove(delRel);
                touchedByRel[delRel] = (
                  relPath: delRel,
                  sourceRoot: resolved.sourceRoot,
                  absPath: resolved.absPath,
                  file: f,
                  symlinkTarget: null,
                  size: stat.size,
                  modifiedAt: stat.modified.toUtc(),
                  mode: stat.mode,
                  uid: null,
                  gid: null,
                  isRemoteSftp: false,
                );
              } catch (_) {}
            }
          }
        }

        // b) Procesar carpetas creadas/movidas escaneando únicamente esas subcarpetas
        final sortedDirtyDirs = journalDelta.dirtyDirs.toList()..sort();
        for (final dirRel in sortedDirtyDirs) {
          final coveredByParent = scannedDirPrefixes.any((pDir) => dirRel == pDir || dirRel.startsWith('$pDir/'));
          if (coveredByParent) continue;
          await scanSubtreeOnly(dirRel);
        }

        // c) Procesar archivos concretos modificados/creados
        for (final fileRel in journalDelta.dirtyPaths) {
          final coveredByDir = scannedDirPrefixes.any((pDir) => fileRel.startsWith('$pDir/'));
          if (coveredByDir) continue;
          final resolved = resolveRel(fileRel);
          if (resolved == null) continue;
          final entityType = await FileSystemEntity.type(resolved.absPath, followLinks: false);
          if (entityType == FileSystemEntityType.notFound) {
            markSubtreeDeleted(fileRel);
          } else if (entityType == FileSystemEntityType.directory) {
            await scanSubtreeOnly(fileRel);
          } else if (entityType == FileSystemEntityType.link) {
            if (plan.preserveLinks &&
                !_matchesExcludePattern(fileRel, p.basename(resolved.absPath), plan.excludePatterns)) {
              try {
                final l = Link(resolved.absPath);
                final target = await l.target();
                final stat = await l.stat();
                journalRemovedRels.remove(fileRel);
                touchedByRel[fileRel] = (
                  relPath: fileRel,
                  sourceRoot: resolved.sourceRoot,
                  absPath: resolved.absPath,
                  file: null,
                  symlinkTarget: target,
                  size: 0,
                  modifiedAt: stat.modified.toUtc(),
                  mode: stat.mode,
                  uid: null,
                  gid: null,
                  isRemoteSftp: false,
                );
              } catch (_) {}
            }
          } else if (entityType == FileSystemEntityType.file) {
            if (_matchesExcludePattern(fileRel, p.basename(resolved.absPath), plan.excludePatterns)) {
              excludedCount++;
              audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: fileRel);
              continue;
            }
            try {
              final f = File(resolved.absPath);
              final stat = await f.stat();
              journalRemovedRels.remove(fileRel);
              touchedByRel[fileRel] = (
                relPath: fileRel,
                sourceRoot: resolved.sourceRoot,
                absPath: resolved.absPath,
                file: f,
                symlinkTarget: null,
                size: stat.size,
                modifiedAt: stat.modified.toUtc(),
                mode: stat.mode,
                uid: null,
                gid: null,
                isRemoteSftp: false,
              );
              // Asegurar que las carpetas ancestro existan en knownFoldersMap
              var anc = fileRel;
              while (true) {
                final slash = anc.lastIndexOf('/');
                if (slash < 0) break;
                anc = anc.substring(0, slash);
                if (knownFoldersMap.containsKey(anc)) break;
                final ancRes = resolveRel(anc);
                if (ancRes != null && Directory(ancRes.absPath).existsSync()) {
                  final ancStat = Directory(ancRes.absPath).statSync();
                  knownFoldersMap[anc] = buildFolderEntry(
                    anc,
                    ancRes.sourceRoot,
                    ancRes.absPath,
                    ancStat,
                  );
                }
              }
            } catch (_) {}
          }
        }

        scannedFolders.addAll(knownFoldersMap.values);
        scannedFiles.addAll(touchedByRel.values);
        totalBytesToInspect = scannedFiles.fold<int>(0, (s, f) => s + f.size);

        // Escudo de seguridad ante borrado masivo también en modo Journal
        if (activeByRel.isNotEmpty && missingFilesBehavior == MissingFilesBehavior.askIfMassive) {
          final missingCount = journalRemovedRels.length;
          final allEmpty = missingCount == activeByRel.length && touchedByRel.isEmpty;
          final massiveDrop =
              activeByRel.length >= 4 && missingCount >= (activeByRel.length * 0.5).ceil();
          if (allEmpty || massiveDrop) {
            final pol = policyById(plan.retentionPolicyId);
            throw BackupMissingFilesWarning(
              planId: plan.id,
              planName: plan.name,
              missingCount: missingCount,
              totalActiveCount: activeByRel.length,
              allSourcesEmpty: allEmpty,
              policyName: pol.name,
              retainOnlyDays: pol.retainOnlyDays,
            );
          }
        }

        // Arrastrar directamente desde memoria todos los archivos activos no tocados (0 llamadas a disco)
        for (final kv in activeByRel.entries) {
          if (!touchedByRel.containsKey(kv.key) && !journalRemovedRels.contains(kv.key)) {
            carriedEntries.add(kv.value.toSnapshotEntry());
            carriedLogicalBytes += kv.value.size;
            carriedDeduplicatedBytes += kv.value.size;
          }
        }
      } else {
        // Escaneo completo estándar (y anclaje del Journal si está activado en el plan)
        if (plan.enableJournal) {
          if (journalEval.fallbackReason != null) {
            _log('[BACKUP] Diario en escaneo base («${plan.name}»): ${journalEval.fallbackReason}');
          }
          _journal.beginBaseline(plan);
        }

        _progress = BackupProgress(
          planId: planId,
          phase: 'Escaneando carpetas y archivos locales…',
          canCancel: true,
        );
        notifyListeners();

        final rootMappings = computeBackupRootMappings(plan.sourcePaths);
        for (final mapping in rootMappings) {
          await _waitIfPaused(audit, checkCancel: true);
          final rawRoot = mapping.sourceRoot;
          final rootPrefix = mapping.rootPrefix;
          final rootType = await FileSystemEntity.type(rawRoot, followLinks: false);
          if (rootType == FileSystemEntityType.notFound) continue;

          // 1) Enlace simbólico individual configurado directamente como ruta origen local
          if (rootType == FileSystemEntityType.link) {
            if (plan.enableJournal) {
              _journal.watchDirectoryDuringScan(planId, p.dirname(rawRoot));
            }
            final name = p.basename(rawRoot);
            if (_matchesExcludePattern(rootPrefix, name, plan.excludePatterns)) {
              excludedCount++;
              audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: rootPrefix);
              continue;
            }
            if (!plan.preserveLinks) continue;
            try {
              final link = Link(rawRoot);
              final target = await link.target();
              final stat = await link.stat();
              scannedFiles.add((
                relPath: rootPrefix,
                sourceRoot: rawRoot,
                absPath: rawRoot,
                file: null,
                symlinkTarget: target,
                size: 0,
                modifiedAt: stat.modified.toUtc(),
                mode: stat.mode,
                uid: null,
                gid: null,
                isRemoteSftp: false,
              ));
            } catch (e) {
              audit.add(AuditEntryAction.warning, 'No se pudo leer enlace simbólico: $e', path: rootPrefix);
            }
            continue;
          }

          // 2) Fichero individual regular configurado directamente como ruta origen local
          if (rootType == FileSystemEntityType.file) {
            if (plan.enableJournal) {
              _journal.watchDirectoryDuringScan(planId, p.dirname(rawRoot));
            }
            final name = p.basename(rawRoot);
            if (_matchesExcludePattern(rootPrefix, name, plan.excludePatterns)) {
              excludedCount++;
              audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: rootPrefix);
              continue;
            }
            try {
              final file = File(rawRoot);
              final stat = await file.stat();
              scannedFiles.add((
                relPath: rootPrefix,
                sourceRoot: rawRoot,
                absPath: rawRoot,
                file: file,
                symlinkTarget: null,
                size: stat.size,
                modifiedAt: stat.modified.toUtc(),
                mode: stat.mode,
                uid: null,
                gid: null,
                isRemoteSftp: false,
              ));
              totalBytesToInspect += stat.size;
            } catch (e) {
              audit.add(AuditEntryAction.warning, 'No se pudo leer archivo origen: $e', path: rootPrefix);
            }
            continue;
          }

          if (rootType != FileSystemEntityType.directory) continue;

          final rootDir = Directory(rawRoot);
          if (!await rootDir.exists()) continue;

          if (plan.enableJournal) {
            _journal.watchDirectoryDuringScan(planId, rootDir.path);
          }

          scannedFolders.add(
            buildFolderEntry(rootPrefix, rawRoot, rootDir.path, await rootDir.stat()),
          );

          final queue = <Directory>[rootDir];
          while (queue.isNotEmpty) {
            await _waitIfPaused(audit, checkCancel: true);
            final current = queue.removeAt(0);
            List<FileSystemEntity> children;
            try {
              children = await current.list(followLinks: false).toList();
            } catch (e) {
              audit.add(AuditEntryAction.warning, 'No se pudo listar carpeta: $e', path: current.path);
              continue;
            }
            children.sort((a, b) => a.path.compareTo(b.path));
            for (final entity in children) {
              await _waitIfPaused(audit, checkCancel: true);
              await _yieldUiIfNeeded();
              final name = p.basename(entity.path);
              final subRel = p.posix.joinAll(p.split(p.relative(entity.path, from: rootDir.path)));
              final fullRel = '$rootPrefix/$subRel';

              if (_matchesExcludePattern(fullRel, name, plan.excludePatterns)) {
                excludedCount++;
                audit.add(AuditEntryAction.excluded, 'Excluido por patrón del plan', path: fullRel);
                continue;
              }

              if (entity is Link) {
                if (!plan.preserveLinks) continue;
                try {
                  final target = await entity.target();
                  final stat = await entity.stat();
                  scannedFiles.add((
                    relPath: fullRel,
                    sourceRoot: rawRoot,
                    absPath: entity.path,
                    file: null,
                    symlinkTarget: target,
                    size: 0,
                    modifiedAt: stat.modified.toUtc(),
                    mode: stat.mode,
                    uid: null,
                    gid: null,
                    isRemoteSftp: false,
                  ));
                } catch (e) {
                  audit.add(AuditEntryAction.warning, 'No se pudo leer enlace simbólico: $e', path: fullRel);
                }
                continue;
              }

              FileStat stat;
              try {
                stat = await entity.stat();
              } catch (_) {
                continue;
              }

              if (entity is Directory) {
                if (plan.enableJournal) {
                  _journal.watchDirectoryDuringScan(planId, entity.path);
                }
                scannedFolders.add(buildFolderEntry(fullRel, rawRoot, entity.path, stat));
                queue.add(entity);
              } else if (entity is File) {
                scannedFiles.add((
                  relPath: fullRel,
                  sourceRoot: rawRoot,
                  absPath: entity.path,
                  file: entity,
                  symlinkTarget: null,
                  size: stat.size,
                  modifiedAt: stat.modified.toUtc(),
                  mode: stat.mode,
                  uid: null,
                  gid: null,
                  isRemoteSftp: false,
                ));
                totalBytesToInspect += stat.size;
              }
            }
          }
        }

        // 1b. Escudo de seguridad ante carpetas vacías/desmontadas o restauración parcial tras formateo.
        // Solo aplica si ya existe al menos un snapshot completado (!isFull) para no bloquear
        // la reanudación de un FULL inicial interrumpido con checkpoints previos.
        if (!isFull && activeByRel.isNotEmpty && missingFilesBehavior == MissingFilesBehavior.askIfMassive) {
          final scannedPaths = scannedFiles.map((f) => f.relPath).toSet();
          final missingCount =
              activeByRel.keys.where((rel) => !scannedPaths.contains(rel)).length;
          final allEmpty = scannedFiles.isEmpty;
          final massiveDrop =
              activeByRel.length >= 4 && missingCount >= (activeByRel.length * 0.5).ceil();
          if (allEmpty || massiveDrop) {
            final pol = policyById(plan.retentionPolicyId);
            throw BackupMissingFilesWarning(
              planId: plan.id,
              planName: plan.name,
              missingCount: missingCount,
              totalActiveCount: activeByRel.length,
              allSourcesEmpty: allEmpty,
              policyName: pol.name,
              retainOnlyDays: pol.retainOnlyDays,
            );
          }
        }
      }

      _lastRunUsedJournal = usedJournalFastPath;
      _lastRunInspectedFiles = scannedFiles.length;

      // 2. Procesar archivos: reutilizar activos sin cambios o segmentar con FastCDC
      // Reiniciamos el temporizador de checkpoint tras el escaneo inicial para no disparar
      // un guardado prematuro justo al primer pack en árboles con cientos de miles de archivos.
      lastCheckpointAt = DateTime.now();
      lastLocalCatalogSaveAt = lastCheckpointAt;
      final activeChunker = chunker ?? FastCdcChunker();
      final entries = <SnapshotFileEntry>[...scannedFolders, ...carriedEntries];
      final currentFileRelSet = <String>{};

      var processedFiles = 0;
      var processedBytes = 0;
      var changedFiles = 0;
      var logicalBytes = carriedLogicalBytes;
      var newRawBytes = 0;
      var newStoredBytes = 0;
      var deduplicatedBytes = carriedDeduplicatedBytes;
      var compressedSavedBytes = 0;
      var skippedVanishedFiles = 0;
      var ignoredVanishedFiles = 0;
      var skippedUnreadableFiles = 0;
      final skippedFilePaths = <String>[];

      bool isLocalNotFoundError(Object error) {
        if (error is PathNotFoundException) return true;
        if (error is FileSystemException) {
          final code = error.osError?.errorCode;
          return code == 2 || code == 3;
        }
        return false;
      }

      bool isLocalPermissionDeniedError(Object error) {
        if (error is PathAccessException) return true;
        if (error is FileSystemException) {
          final code = error.osError?.errorCode;
          return code == 13 || code == 1 || code == 5;
        }
        return false;
      }

      var chunksSinceYield = 0;
      final inodeToPrimary = <String, ({String relPath, List<ChunkRef> chunks})>{};

      bool mapsEqual(Map<String, String> a, Map<String, String> b) {
        if (a.length != b.length) return false;
        for (final kv in a.entries) {
          if (b[kv.key] != kv.value) return false;
        }
        return true;
      }

      void notifyProgressThrottled(BackupProgress next, {bool force = false}) {
        _progress = next.copyWith(isPaused: _isRunPaused, canCancel: true);
        final now = DateTime.now();
        if (force || now.difference(lastNotifyAt).inMilliseconds >= 250) {
          lastNotifyAt = now;
          notifyListeners();
        }
      }

      audit.add(
        AuditEntryAction.info,
        'Escaneo completado: ${scannedFiles.length} elementos a inspeccionar, '
        '${scannedFolders.length} carpetas, ${carriedEntries.length} arrastrados por diario'
        '${excludedCount > 0 ? ', $excludedCount excluidos' : ''}.',
      );

      for (final item in scannedFiles) {
        await _waitIfPaused(audit, checkCancel: true);
        await _yieldUiIfNeeded();
        currentFileRelSet.add(item.relPath);
        final isSymlink = item.symlinkTarget != null;
        final itemSize = isSymlink ? 0 : item.size;
        logicalBytes += itemSize;

        final posixMeta = item.isRemoteSftp
            ? null
            : posix?.readMetadata(
                item.absPath,
                readPermissions: plan.preservePermissions || plan.preserveLinks,
                readAcl: !isSymlink && plan.preserveAcl,
                readXattrs: plan.preserveXattrs,
              );
        final statInfo = posixMeta?.statInfo;
        final effectiveMode = item.isRemoteSftp ? item.mode : (statInfo?.mode ?? item.mode);
        final effectiveUid =
            plan.preservePermissions ? (item.isRemoteSftp ? item.uid : statInfo?.uid) : null;
        final effectiveGid =
            plan.preservePermissions ? (item.isRemoteSftp ? item.gid : statInfo?.gid) : null;
        final effectiveAclAccess =
            (!item.isRemoteSftp && !isSymlink && plan.preserveAcl) ? posixMeta?.aclAccessBase64 : null;
        final effectiveAclDefault =
            (!item.isRemoteSftp && !isSymlink && plan.preserveAcl) ? posixMeta?.aclDefaultBase64 : null;
        final effectiveXattrs = (!item.isRemoteSftp && plan.preserveXattrs)
            ? (posixMeta?.xattrs ?? const <String, String>{})
            : const <String, String>{};

        // Detectar hard links (varios nombres apuntando al mismo inodo en el mismo dispositivo)
        ({String relPath, List<ChunkRef> chunks})? matchedHardlinkPrimary;
        final inodeKey = (!isSymlink && plan.preserveLinks && statInfo != null && statInfo.nlink > 1)
            ? statInfo.inodeKey
            : null;
        if (inodeKey != null) {
          matchedHardlinkPrimary = inodeToPrimary[inodeKey];
        }

        final desiredType = isSymlink
            ? SnapshotEntryType.symlink
            : (matchedHardlinkPrimary != null ? SnapshotEntryType.hardlink : SnapshotEntryType.file);
        final desiredHardlinkTarget = matchedHardlinkPrimary?.relPath;

        final prevActive = activeByRel[item.relPath];
        final metaMatches = prevActive != null &&
            prevActive.entryType == desiredType &&
            prevActive.symlinkTarget == item.symlinkTarget &&
            prevActive.hardlinkTarget == desiredHardlinkTarget &&
            (!plan.preservePermissions ||
                (prevActive.mode & 0x0FFF) == (effectiveMode & 0x0FFF)) &&
            (item.isRemoteSftp ||
                !plan.preserveAcl ||
                (prevActive.aclAccessBase64 == effectiveAclAccess &&
                    prevActive.aclDefaultBase64 == effectiveAclDefault)) &&
            (item.isRemoteSftp ||
                !plan.preserveXattrs ||
                mapsEqual(prevActive.xattrs, effectiveXattrs));

        final unchanged = prevActive != null &&
            metaMatches &&
            (isSymlink ||
                (prevActive.size == itemSize &&
                    (prevActive.modifiedAt.millisecondsSinceEpoch -
                                item.modifiedAt.toUtc().millisecondsSinceEpoch)
                            .abs() <
                        1000 &&
                    (prevActive.size == 0 || prevActive.chunks.isNotEmpty)));

        if (unchanged) {
          if (inodeKey != null && matchedHardlinkPrimary == null) {
            inodeToPrimary[inodeKey] = (relPath: item.relPath, chunks: prevActive.chunks);
          }
          entries.add(prevActive.toSnapshotEntry());
          deduplicatedBytes += itemSize;
          processedFiles++;
          processedBytes += itemSize;
          audit.add(
            AuditEntryAction.skippedUnchanged,
            'Sin cambios (reutilizado del índice)',
            path: item.relPath,
            bytes: itemSize,
          );
          notifyProgressThrottled(
            BackupProgress(
              planId: planId,
              phase: isFull ? 'Reanudando FULL (reutilizando checkpoint)…' : 'Backup incremental…',
              currentFile: item.relPath,
              processedFiles: processedFiles,
              totalFiles: scannedFiles.length,
              processedBytes: processedBytes,
              totalBytes: totalBytesToInspect,
              deduplicatedBytes: deduplicatedBytes,
              storedBytes: newStoredBytes,
            ),
          );
          continue;
        }

        changedFiles++;
        notifyProgressThrottled(
          BackupProgress(
            planId: planId,
            phase: isFull ? 'Backup inicial (FULL)…' : 'Backup incremental…',
            currentFile: item.relPath,
            processedFiles: processedFiles,
            totalFiles: scannedFiles.length,
            processedBytes: processedBytes,
            totalBytes: totalBytesToInspect,
            deduplicatedBytes: deduplicatedBytes,
            storedBytes: newStoredBytes,
          ),
        );

        final fileChunks = <ChunkRef>[];
        if (isSymlink) {
          audit.add(
            AuditEntryAction.symlink,
            'Enlace simbólico → ${item.symlinkTarget}',
            path: item.relPath,
          );
        } else if (matchedHardlinkPrimary != null) {
          fileChunks.addAll(matchedHardlinkPrimary.chunks);
          deduplicatedBytes += itemSize;
          audit.add(
            AuditEntryAction.hardlink,
            'Enlace duro → ${matchedHardlinkPrimary.relPath} (sin duplicar bloques)',
            path: item.relPath,
            bytes: itemSize,
          );
        } else if (item.file != null || item.isRemoteSftp) {
          final allowCompress =
              plan.enableCompression && BackupCompression.shouldAttemptCompression(item.absPath);

          var skippedItemDueToReadError = false;
          if (itemSize > 0) {
            var fileProcessedInStream = 0;
            final dataChunksStream = item.isRemoteSftp
                ? activeChunker.chunkStream(sftpSession!.openRead(item.absPath))
                : activeChunker.chunkFile(item.file!);
            final chunkIterator = StreamIterator<DataChunk>(dataChunksStream);
            try {
              while (true) {
                final bool hasNext;
                try {
                  hasNext = await runCancelable(chunkIterator.moveNext());
                } on BackupCancelledException {
                  rethrow;
                } catch (readErr) {
                  if (_isRunCancelRequested) throw const BackupCancelledException();
                  final vanished = item.isRemoteSftp
                      ? isSftpNotFoundError(readErr)
                      : isLocalNotFoundError(readErr);
                  if (vanished) {
                    skippedItemDueToReadError = true;
                    currentFileRelSet.remove(item.relPath);
                    if (usedJournalFastPath && prevActive != null) {
                      journalRemovedRels.add(item.relPath);
                    }
                    if (plan.ignoreVanishedFiles) {
                      ignoredVanishedFiles++;
                      audit.add(
                        AuditEntryAction.info,
                        'Archivo eliminado o movido durante el backup; ignorado según configuración del plan.',
                        path: item.relPath,
                      );
                      _log(
                        '[BACKUP] Archivo desaparecido durante el backup («${plan.name}»), ignorado sin aviso: '
                        '${item.absPath}',
                      );
                    } else {
                      skippedVanishedFiles++;
                      skippedFilePaths.add(item.absPath);
                      audit.add(
                        AuditEntryAction.warning,
                        'Archivo eliminado o movido durante el backup; omitido sin abortar la copia.',
                        path: item.relPath,
                      );
                      _log(
                        '[BACKUP] Archivo desaparecido durante el backup («${plan.name}»), omitido: '
                        '${item.absPath}',
                      );
                    }
                    break;
                  }
                  final permissionDenied = item.isRemoteSftp
                      ? isSftpPermissionDeniedError(readErr)
                      : isLocalPermissionDeniedError(readErr);
                  if (permissionDenied) {
                    skippedItemDueToReadError = true;
                    skippedUnreadableFiles++;
                    skippedFilePaths.add(item.absPath);
                    audit.add(
                      AuditEntryAction.warning,
                      'Sin permisos para leer el archivo; omitido ($readErr).',
                      path: item.relPath,
                    );
                    _log(
                      '[BACKUP] Archivo sin permisos de lectura («${plan.name}»), omitido: '
                      '${item.absPath} ($readErr)',
                    );
                    break;
                  }
                  if (readErr is SftpPathException) rethrow;
                  throw BackupFileReadException(path: item.absPath, cause: readErr);
                }
                if (!hasNext) break;
                final chunk = chunkIterator.current;
                await _waitIfPaused(audit, checkCancel: true);
                fileChunks.add(ChunkRef(sha256: chunk.sha256Hex, rawSize: chunk.size));
                fileProcessedInStream += chunk.size;

                final chunkAlreadyKnown = plan.enableDeduplication &&
                    (catalog.chunkIndex.containsKey(chunk.sha256Hex) ||
                        packWriter.containsPendingChunk(chunk.sha256Hex));

                if (chunkAlreadyKnown) {
                  deduplicatedBytes += chunk.size;
                } else {
                  final comp = BackupCompression.compressSmart(
                    chunk.bytes,
                    allowCompression: allowCompress,
                  );
                  if (comp.compressed) {
                    compressedSavedBytes += (chunk.size - comp.data.length);
                  }
                  var payload = comp.data;
                  var isEncrypted = false;
                  if (secretKey != null) {
                    payload = await BackupCrypto.encryptBytes(payload, secretKey);
                    isEncrypted = true;
                  }
                  await packWriter.appendChunk(
                    sha256Hex: chunk.sha256Hex,
                    storedPayload: payload,
                    rawSize: chunk.size,
                    compressed: comp.compressed,
                    encrypted: isEncrypted,
                  );
                  newRawBytes += chunk.size;
                  newStoredBytes += payload.length;

                  // En archivos gigantes (varios GB), persistir el catálogo local conforme pasan
                  // los intervalos de checkpoint para que, si se corta a mitad del archivo, los
                  // packs ya subidos se deduplican al instante sin volver a subirse.
                  final localSaveDue = packsSinceLocalCatalogSave > 0 &&
                      fileProcessedInStream >= maxPackBytes * 2 &&
                      ((checkpointEveryPacks > 0 &&
                              packsSinceLocalCatalogSave >= checkpointEveryPacks) ||
                          (checkpointInterval > Duration.zero &&
                              DateTime.now().difference(lastLocalCatalogSaveAt) >= checkpointInterval));
                  if (localSaveDue) {
                    await _saveLocalCatalog(catalog);
                    packsSinceLocalCatalogSave = 0;
                    lastLocalCatalogSaveAt = DateTime.now();
                  }
                }

                chunksSinceYield++;
                if (chunksSinceYield >= 16 || _uiYieldWatch.elapsedMilliseconds >= 12) {
                  chunksSinceYield = 0;
                  notifyProgressThrottled(
                    BackupProgress(
                      planId: planId,
                      phase: isFull ? 'Backup inicial (FULL)…' : 'Backup incremental…',
                      currentFile: item.relPath,
                      processedFiles: processedFiles,
                      totalFiles: scannedFiles.length,
                      processedBytes: processedBytes + fileProcessedInStream,
                      totalBytes: totalBytesToInspect,
                      deduplicatedBytes: deduplicatedBytes,
                      storedBytes: newStoredBytes,
                    ),
                  );
                  _uiYieldWatch.reset();
                  await Future<void>.delayed(Duration.zero);
                }
              }
            } finally {
              try {
                await chunkIterator.cancel();
              } catch (_) {}
            }
          }

          if (skippedItemDueToReadError) {
            logicalBytes -= itemSize;
            changedFiles--;
            processedFiles++;
            processedBytes += itemSize;
            notifyProgressThrottled(
              BackupProgress(
                planId: planId,
                phase: isFull ? 'Backup inicial (FULL)…' : 'Backup incremental…',
                currentFile: item.relPath,
                processedFiles: processedFiles,
                totalFiles: scannedFiles.length,
                processedBytes: processedBytes,
                totalBytes: totalBytesToInspect,
                deduplicatedBytes: deduplicatedBytes,
                storedBytes: newStoredBytes,
              ),
            );
            continue;
          }

          if (inodeKey != null) {
            inodeToPrimary[inodeKey] = (relPath: item.relPath, chunks: fileChunks);
          }

          final metaTags = <String>[];
          if (plan.preservePermissions && effectiveMode != 0) {
            metaTags.add('modo ${PosixMetadataBridge.formatModeOctal(effectiveMode)}');
          }
          if (effectiveAclAccess != null || effectiveAclDefault != null) metaTags.add('ACL');
          if (effectiveXattrs.isNotEmpty) metaTags.add('${effectiveXattrs.length} xattrs');
          audit.add(
            AuditEntryAction.uploaded,
            prevActive == null
                ? 'Archivo nuevo respaldado${metaTags.isNotEmpty ? ' (${metaTags.join(', ')})' : ''}'
                : 'Nueva versión respaldada${metaTags.isNotEmpty ? ' (${metaTags.join(', ')})' : ''}',
            path: item.relPath,
            bytes: itemSize,
          );
        }

        // Si había una versión ACTIVA previa, pasa ahora a INACTIVA por modificación
        final pathVersions = versionIndex.versionsByPath.putIfAbsent(item.relPath, () => []);
        if (prevActive != null) {
          final pos = pathVersions.indexWhere((v) => v.versionId == prevActive.versionId);
          if (pos >= 0) {
            pathVersions[pos] = prevActive.copyWith(
              deactivatedAt: snapNow,
              deletedInSource: false,
            );
          }
        }

        // La nueva versión entra como ACTIVA (`deactivatedAt == null`)
        final newVer = FileVersionRecord(
          versionId: _generateId('ver'),
          relativePath: item.relPath,
          sourceRoot: item.sourceRoot,
          snapshotId: snapId,
          backedUpAt: snapNow,
          deactivatedAt: null,
          deletedInSource: false,
          size: itemSize,
          modifiedAt: item.modifiedAt.toUtc(),
          mode: effectiveMode,
          chunks: fileChunks,
          entryType: desiredType,
          symlinkTarget: item.symlinkTarget,
          hardlinkTarget: desiredHardlinkTarget,
          uid: effectiveUid,
          gid: effectiveGid,
          aclAccessBase64: effectiveAclAccess,
          aclDefaultBase64: effectiveAclDefault,
          xattrs: effectiveXattrs,
        );
        pathVersions.add(newVer);
        entries.add(newVer.toSnapshotEntry());

        processedFiles++;
        processedBytes += itemSize;

        // Checkpoint persistente (local + Drive) por intervalo de tiempo (por defecto cada 10 min)
        // o por número de packs si se configuró explícitamente: garantiza que un cierre o corte
        // nunca pierda más que los últimos minutos de trabajo sin penalizar backups con cientos
        // de miles de archivos ni re-subir el catálogo continuamente.
        final nowCp = DateTime.now();
        final checkpointDue = packsUploadedSinceCheckpoint > 0 &&
            ((checkpointEveryPacks > 0 && packsUploadedSinceCheckpoint >= checkpointEveryPacks) ||
                (checkpointInterval > Duration.zero &&
                    nowCp.difference(lastCheckpointAt) >= checkpointInterval));
        if (checkpointDue && processedFiles < scannedFiles.length) {
          await _waitIfPaused(audit, checkCancel: true);
          notifyProgressThrottled(
            BackupProgress(
              planId: planId,
              phase: 'Guardando checkpoint ($processedFiles/${scannedFiles.length})…',
              currentFile: item.relPath,
              processedFiles: processedFiles,
              totalFiles: scannedFiles.length,
              processedBytes: processedBytes,
              totalBytes: totalBytesToInspect,
              deduplicatedBytes: deduplicatedBytes,
              storedBytes: newStoredBytes,
            ),
            force: true,
          );
          await packWriter.flushCurrentPack();
          await _saveAndUploadVersionIndex(plan, catalog, versionIndex, backend, secretKey);
          await _uploadCatalog(plan, catalog, backend);
          final pIdx = _plans.indexWhere((p) => p.id == planId);
          if (pIdx >= 0 && _plans[pIdx].lastSnapshotId == null) {
            _plans[pIdx] = _plans[pIdx].copyWith(
              lastStatus: 'Checkpoint guardado · $processedFiles/${scannedFiles.length} archivos',
            );
            await _saveConfig();
          }
          packsUploadedSinceCheckpoint = 0;
          packsSinceLocalCatalogSave = 0;
          lastCheckpointAt = DateTime.now();
          lastLocalCatalogSaveAt = lastCheckpointAt;
          _log(
            '[BACKUP] Checkpoint guardado («${plan.name}»): '
            '$processedFiles/${scannedFiles.length} archivos · ${catalog.packs.length} packs en Drive.',
          );
        }
      }

      // 3. Archivos que estaban ACTIVOS y ya no existen en el PC
      var deletedSincePrev = 0;
      var keptMissingActiveCount = 0;
      final missingCandidates = usedJournalFastPath
          ? journalRemovedRels
          : activeByRel.keys.where((k) => !currentFileRelSet.contains(k));
      for (final rel in missingCandidates) {
        await _waitIfPaused(audit, checkCancel: true);
        await _yieldUiIfNeeded();
        final prevActive = activeByRel[rel];
        if (prevActive == null) continue;
        if (missingFilesBehavior == MissingFilesBehavior.keepMissingActive) {
          // El usuario eligió conservar los ausentes como ACTIVOS (ej. restauración parcial tras formateo)
          entries.add(prevActive.toSnapshotEntry());
          logicalBytes += prevActive.size;
          keptMissingActiveCount++;
          audit.add(
            AuditEntryAction.keptMissing,
            'Ausente en disco, conservado como activo por petición del usuario',
            path: rel,
          );
          continue;
        }
        deletedSincePrev++;
        audit.add(
          AuditEntryAction.deleted,
          'Eliminado del origen; marcado como inactivo según política de retención',
          path: rel,
          bytes: prevActive.size,
        );
        final list = versionIndex.versionsByPath[rel];
        if (list != null) {
          final pos = list.indexWhere((v) => v.versionId == prevActive.versionId);
          if (pos >= 0) {
            list[pos] = prevActive.copyWith(
              deactivatedAt: snapNow,
              deletedInSource: true,
            );
          }
        }
      }

      final totalSkippedReadFiles = skippedVanishedFiles + skippedUnreadableFiles;
      final totalFilesInSnapshot = carriedEntries.length +
          (scannedFiles.length - totalSkippedReadFiles - ignoredVanishedFiles) +
          keptMissingActiveCount;

      // 4. Subir el packfile pendiente
      await _waitIfPaused(audit, checkCancel: true);
      _progress = BackupProgress(
        planId: planId,
        phase: 'Subiendo contenedor a Google Drive…',
        processedFiles: processedFiles,
        totalFiles: scannedFiles.length,
        processedBytes: processedBytes,
        totalBytes: totalBytesToInspect,
        deduplicatedBytes: deduplicatedBytes,
        storedBytes: newStoredBytes,
        isPaused: _isRunPaused,
        canCancel: true,
      );
      notifyListeners();

      await packWriter.flushCurrentPack();

      // 5. Subir snapshot puntual (punto temporal)
      await _waitIfPaused(audit);
      var summary = BackupSnapshotSummary(
        id: snapId,
        planId: planId,
        createdAt: snapNow,
        isFull: isFull,
        totalFiles: totalFilesInSnapshot,
        totalFolders: scannedFolders.length,
        changedFiles: changedFiles,
        deletedFilesSincePrev: deletedSincePrev,
        logicalBytes: logicalBytes,
        newRawBytes: newRawBytes,
        newStoredBytes: newStoredBytes,
        deduplicatedBytes: deduplicatedBytes,
        compressedSavedBytes: compressedSavedBytes,
        encrypted: secretKey != null,
        driveFileId: '',
      );

      final snapshot = BackupSnapshot(summary: summary, entries: entries);
      final localSnapFile = _localSnapshotCacheFile(planId, snapId);
      await localSnapFile.parent.create(recursive: true);
      final snapKeyBytes =
          secretKey != null ? Uint8List.fromList(await secretKey.extractBytes()) : null;
      await _runEncodeSnapshotInIsolate(snapshot, snapKeyBytes, localSnapFile.path);

      await _waitIfPaused(audit);
      final uploadedSnap = await backend.uploadFile(
        localFile: localSnapFile,
        relativePath: '${_remotePlanPrefix(plan)}/snapshots/$snapId.snap',
        remoteRootFolderName: kBackupDriveRootFolder,
        skipRemoteExistenceCheck: true,
      );

      summary = BackupSnapshotSummary(
        id: snapId,
        planId: planId,
        createdAt: snapNow,
        isFull: isFull,
        totalFiles: totalFilesInSnapshot,
        totalFolders: scannedFolders.length,
        changedFiles: changedFiles,
        deletedFilesSincePrev: deletedSincePrev,
        logicalBytes: logicalBytes,
        newRawBytes: newRawBytes,
        newStoredBytes: newStoredBytes,
        deduplicatedBytes: deduplicatedBytes,
        compressedSavedBytes: compressedSavedBytes,
        encrypted: secretKey != null,
        driveFileId: uploadedSnap.id,
      );

      catalog.snapshots.add(summary);
      catalog.snapshots.sort((a, b) => a.createdAt.compareTo(b.createdAt));

      // 6. Guardar índice de versiones, catálogo y manifiesto `plan.json` en Drive
      await _waitIfPaused(audit);
      _progress = BackupProgress(
        planId: planId,
        phase: 'Guardando catálogo y versiones…',
        processedFiles: processedFiles,
        totalFiles: scannedFiles.length,
        processedBytes: processedBytes,
        totalBytes: totalBytesToInspect,
        deduplicatedBytes: deduplicatedBytes,
        storedBytes: newStoredBytes,
        isPaused: _isRunPaused,
      );
      notifyListeners();

      await _saveAndUploadVersionIndex(plan, catalog, versionIndex, backend, secretKey);
      await _waitIfPaused(audit);
      await _uploadCatalog(plan, catalog, backend);
      await _waitIfPaused(audit);

      // Anclar o avanzar el diario Journal tras confirmar persistencia en Drive
      if (plan.enableJournal) {
        if (usedJournalFastPath) {
          _journal.commitJournalRun(
            planId,
            updatedFolders: {for (final f in scannedFolders) f.relativePath: f},
          );
        } else {
          _journal.commitBaseline(planId, scannedFolders: scannedFolders);
        }
      }

      final idx = _plans.indexWhere((p) => p.id == planId);
      if (idx >= 0) {
        final warningBadgeParts = <String>[];
        if (totalSkippedReadFiles > 0) {
          warningBadgeParts.add(
            '$totalSkippedReadFiles ${totalSkippedReadFiles == 1 ? 'omitido' : 'omitidos'}',
          );
        }
        if (scanWarningCount > 0) {
          warningBadgeParts.add(
            '$scanWarningCount ${scanWarningCount == 1 ? 'aviso' : 'avisos'}',
          );
        }
        final warningSuffix =
            warningBadgeParts.isNotEmpty ? ' · ${warningBadgeParts.join(', ')}' : '';
        _plans[idx] = _plans[idx].copyWith(
          lastRunAt: snapNow,
          lastSnapshotId: snapId,
          lastStatus:
              '${isFull ? 'Full inicial' : (usedJournalFastPath ? 'Incremental (Diario)' : 'Incremental')} · $totalFilesInSnapshot archivos$warningSuffix',
          clearLastError: true,
        );
        _clearScheduledFailureState(planId);
        await _saveConfig();
        await _waitIfPaused(audit);
        await _uploadPlanManifest(_plans[idx], backend);
      }

      // 7. Expiración rápida en memoria + Reclamation controlado al cierre del backup
      if (autoApplyRetention) {
        await _waitIfPaused(audit);
        final currentPlan = planById(planId)!;
        await _applyRetentionInternal(
          plan: currentPlan,
          catalog: catalog,
          versionIndex: versionIndex,
          backend: backend,
          secretKey: secretKey,
          nowOverride: snapNow,
          compactionDeadThreshold: defaultCompactionDeadThreshold,
          maxPacksToCompact:
              currentPlan.autoReclamation ? defaultMaxPacksPerAutoCycle : 0,
        );
      }

      // 8. Verificación rápida de integridad tras finalizar el backup (~1-2 s, sin descargas)
      var autoVerifyWarning = false;
      String? autoVerifyNote;
      final latestPlan = planById(planId);
      if (latestPlan != null && latestPlan.autoVerifyAfterBackup) {
        await _waitIfPaused(audit);
        _progress = BackupProgress(
          planId: planId,
          phase: 'Verificando integridad rápida en Drive…',
          processedFiles: processedFiles,
          totalFiles: scannedFiles.length,
          processedBytes: processedBytes,
          totalBytes: totalBytesToInspect,
          deduplicatedBytes: deduplicatedBytes,
          storedBytes: newStoredBytes,
          isPaused: _isRunPaused,
        );
        notifyListeners();
        try {
          final verifyRes = await _runQuickIntegrityCheckInternal(
            plan: latestPlan,
            catalog: catalog,
            versionIndex: versionIndex,
            backend: backend,
            audit: audit,
          );
          final pIdx = _plans.indexWhere((p) => p.id == planId);
          if (pIdx >= 0) {
            _plans[pIdx] = _plans[pIdx].copyWith(
              lastVerifiedAt: verifyRes.checkedAt,
              lastVerifyOk: verifyRes.isHealthy,
              lastVerifySummary: verifyRes.summaryText,
            );
            await _saveConfig();
          }
          if (!verifyRes.isHealthy) {
            autoVerifyWarning = true;
            autoVerifyNote = verifyRes.summaryText;
          }
        } catch (ve) {
          audit.add(AuditEntryAction.warning, 'No se pudo completar la verificación rápida post-backup: $ve');
        }
      }

      // 9. Ejecutar comando/script posterior al backup si está configurado
      final prePostHasWarnings =
          autoVerifyWarning || totalSkippedReadFiles > 0 || scanWarningCount > 0 || audit.warningCount > 0;
      final postHookRes = await runPostBackupHookIfConfigured(
        backupStatus: prePostHasWarnings ? 'warning' : 'success',
      );

      String? scanWarningsNote;
      if (scanWarningCount > 0) {
        final sample = scanWarningDetails.take(5).join('; ');
        final extra = scanWarningDetails.length > 5
            ? ' (+${scanWarningDetails.length - 5} más; consulta el registro de auditoría)'
            : '';
        scanWarningsNote = '$sample$extra';
      }
      String? skippedFilesNote;
      if (totalSkippedReadFiles > 0) {
        final sample = skippedFilePaths.take(5).join(', ');
        final extra = skippedFilePaths.length > 5
            ? ' (+${skippedFilePaths.length - 5} más; consulta el registro de auditoría)'
            : '';
        final label = totalSkippedReadFiles == 1
            ? '1 archivo omitido durante el backup (eliminado o sin permisos)'
            : '$totalSkippedReadFiles archivos omitidos durante el backup (eliminados o sin permisos)';
        skippedFilesNote = '$label: $sample$extra';
      }
      final combinedWarningDetail = [
        ?scanWarningsNote,
        ?skippedFilesNote,
        if (autoVerifyNote != null && autoVerifyNote.isNotEmpty) autoVerifyNote,
        ?postHookRes.note,
      ].join('\n');
      final hasRunWarnings = prePostHasWarnings || postHookRes.warning || audit.warningCount > 0;
      final hooksBadge = postHookRes.warning
          ? ' · Error en script posterior'
          : ((preHookExecutedOk || postHookExecuted) ? ' · Scripts OK' : '');

      audit.add(
        AuditEntryAction.info,
        'Backup finalizado: $totalFilesInSnapshot archivos ($changedFiles cambiados, '
        '$deletedSincePrev inactivados'
        '${totalSkippedReadFiles > 0 ? ', $totalSkippedReadFiles omitidos' : ''}'
        '${scanWarningCount > 0 ? ', $scanWarningCount ${scanWarningCount == 1 ? 'aviso de escaneo' : 'avisos de escaneo'}' : ''}, '
        '${catalog.packs.length} packs en Drive).',
        bytes: newStoredBytes,
      );

      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: isFull ? BackupEventKind.backupFull : BackupEventKind.backupIncremental,
        status: hasRunWarnings ? BackupEventStatus.warning : BackupEventStatus.success,
        startedAt: startedAt,
        stopwatch: sw,
        summary:
            '${usedJournalFastPath ? 'Diario · ' : ''}$totalFilesInSnapshot archivos ($changedFiles cambiados${deletedSincePrev > 0 ? ', $deletedSincePrev inactivados' : ''}${totalSkippedReadFiles > 0 ? ', $totalSkippedReadFiles ${totalSkippedReadFiles == 1 ? 'omitido' : 'omitidos'}' : ''}${scanWarningCount > 0 ? ', $scanWarningCount ${scanWarningCount == 1 ? 'aviso' : 'avisos'}' : ''})'
            '${autoVerifyWarning ? ' · Aviso de integridad' : (latestPlan?.autoVerifyAfterBackup == true ? ' · Integridad OK' : '')}$hooksBadge',
        errorDetail: combinedWarningDetail.isEmpty ? null : combinedWarningDetail,
        filesCount: totalFilesInSnapshot,
        transferredBytes: newStoredBytes,
        savedBytes: deduplicatedBytes + compressedSavedBytes,
        auditWriter: audit,
      );

      return summary;
    } on BackupCancelledException {
      audit.add(AuditEntryAction.warning, 'Backup cancelado por el usuario.');
      final postCancelHook = await runPostBackupHookIfConfigured(
        backupStatus: 'cancelled',
        reconnectSftp: hooksRunRemoteSsh,
      );
      if (plan.enableJournal) {
        _journal.invalidatePlan(
          planId,
          reason: 'Copia cancelada manualmente; la próxima copia hará escaneo completo.',
        );
      }
      await packWriter.abort();
      if (activeCatalog != null && packsUploadedTotal > 0) {
        try {
          await _saveLocalCatalog(activeCatalog);
          _log(
            '[BACKUP] Catálogo local preservado tras cancelación '
            '(${activeCatalog.packs.length} packs listos para deduplicar al reintentar).',
          );
        } catch (_) {}
      }
      _versionIndexes.remove(planId);
      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: resolvedIsFull ? BackupEventKind.backupFull : BackupEventKind.backupIncremental,
        status: BackupEventStatus.warning,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Backup cancelado por el usuario.',
        errorDetail: postCancelHook.note,
        auditWriter: audit,
      );
      rethrow;
    } on BackupMissingFilesWarning catch (w) {
      _pendingMissingFilesWarnings[planId] = w;
      audit.add(
        AuditEntryAction.warning,
        'Escudo de seguridad activado: faltan ${w.missingCount} de ${w.totalActiveCount} archivos activos.',
      );
      final postShieldHook = await runPostBackupHookIfConfigured(
        backupStatus: 'warning',
      );
      if (plan.enableJournal) {
        _journal.invalidatePlan(
          planId,
          reason: 'Escudo de seguridad activado; la próxima copia hará escaneo completo.',
        );
      }
      await packWriter.abort();
      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: resolvedIsFull ? BackupEventKind.backupFull : BackupEventKind.backupIncremental,
        status: BackupEventStatus.warning,
        startedAt: startedAt,
        stopwatch: sw,
        summary:
            'Detenido por seguridad: faltan ${w.missingCount} de ${w.totalActiveCount} archivos activos.',
        errorDetail: postShieldHook.note,
        auditWriter: audit,
      );
      rethrow;
    } catch (e) {
      audit.add(AuditEntryAction.error, 'Error fatal durante el backup: $e');
      final postErrHook = await runPostBackupHookIfConfigured(
        backupStatus: 'failed',
        reconnectSftp: hooksRunRemoteSsh,
      );
      if (plan.enableJournal) {
        _journal.invalidatePlan(
          planId,
          reason: 'La copia se interrumpió; la próxima copia hará escaneo completo.',
        );
      }
      await packWriter.abort();
      // Preservar en el catálogo local los packs que sí llegaron a subirse a Drive antes del fallo
      // (para deduplicarlos al instante en el reintento), y descartar el índice de versiones en RAM
      // para que se recargue únicamente hasta el último checkpoint consistente en disco.
      if (activeCatalog != null && packsUploadedTotal > 0) {
        try {
          await _saveLocalCatalog(activeCatalog);
          _log(
            '[BACKUP] Catálogo local preservado tras interrupción '
            '(${activeCatalog.packs.length} packs listos para reanudar sin resubir).',
          );
        } catch (_) {}
      }
      _versionIndexes.remove(planId);
      final combinedErrDetail = postErrHook.note != null ? '$e\n${postErrHook.note}' : '$e';
      _lastGlobalError = combinedErrDetail;
      final idx = _plans.indexWhere((p) => p.id == planId);
      if (idx >= 0) {
        _plans[idx] = _plans[idx].copyWith(lastError: combinedErrDetail);
        await _saveConfig();
      }
      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: resolvedIsFull ? BackupEventKind.backupFull : BackupEventKind.backupIncremental,
        status: BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Falló la ejecución del backup.',
        errorDetail: combinedErrDetail,
        auditWriter: audit,
      );
      rethrow;
    } finally {
      await sftpSession?.close();
      _resetRunPauseState();
      _isRunning = false;
      _progress = null;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Lectura de Snapshots, Historial Activo/Inactivo y Restauración Temporal
  // ---------------------------------------------------------------------------

  Future<BackupSnapshot> loadSnapshot(
    String planId,
    String snapshotId, {
    String? password,
  }) async {
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado: $planId');
    final backend = backendProvider();
    if (backend == null) throw StateError('Google Drive no está conectado.');
    final catalog = await _loadOrInitCatalog(plan, backend);
    final summary = catalog.snapshots.where((s) => s.id == snapshotId).firstOrNull;
    if (summary == null) throw StateError('Snapshot no encontrado: $snapshotId');

    final secretKey =
        summary.encrypted ? await _resolveKeyForPlan(plan, password: password) : null;
    final keyBytes = secretKey != null ? Uint8List.fromList(await secretKey.extractBytes()) : null;

    // Reconstruimos el punto temporal usando `versions.idx` si existe, para mostrar
    // únicamente las versiones que siguen vigentes (no expiradas) en esa fecha.
    // Todo el descifrado, descompresión, parseo JSON y ordenación se ejecutan en un Isolate
    // para que la ventana nunca se congele ni muestre «No responde» en árboles de 300k+ archivos.
    if (catalog.versionIndexDriveFileId != null || _versionIndexes.containsKey(planId)) {
      final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);

      // Preservar también las carpetas (incluidas carpetas vacías) registradas en el `.snap`.
      List<SnapshotFileEntry> snapFolders = const [];
      if (summary.totalFolders > 0) {
        final cacheKey = '$planId:$snapshotId';
        final cachedFolders = _snapshotFoldersCache[cacheKey];
        if (cachedFolders != null) {
          snapFolders = cachedFolders;
        } else {
          try {
            final localFile = _localSnapshotCacheFile(planId, snapshotId);
            if (!await localFile.exists() && summary.driveFileId.isNotEmpty) {
              await localFile.parent.create(recursive: true);
              await backend.downloadFile(
                driveFileId: summary.driveFileId,
                targetFile: localFile,
              );
            }
            if (await localFile.exists()) {
              final snapPath = localFile.path;
              final encrypted = summary.encrypted;
              snapFolders = await _runExtractFoldersFromSnapshotInIsolate(
                snapPath,
                encrypted ? keyBytes : null,
              );
              _snapshotFoldersCache[cacheKey] = snapFolders;
            }
          } catch (_) {
            // Si el `.snap` no está disponible, las carpetas con archivos se reconstruyen desde `versions.idx`.
          }
        }
      }

      final createdAt = summary.createdAt;
      final pointEntries = <SnapshotFileEntry>[...snapFolders];
      var yielded = 0;
      for (final list in versionIndex.versionsByPath.values) {
        for (final v in list) {
          if (v.existedAt(createdAt)) {
            pointEntries.add(v.toSnapshotEntry());
            break;
          }
        }
        if ((++yielded & 0x3FFF) == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      await Future<void>.delayed(Duration.zero);
      pointEntries.sort((a, b) => a.relativePath.compareTo(b.relativePath));
      return BackupSnapshot(summary: summary, entries: pointEntries);
    }

    final localFile = _localSnapshotCacheFile(planId, snapshotId);
    if (!await localFile.exists()) {
      await localFile.parent.create(recursive: true);
      await backend.downloadFile(
        driveFileId: summary.driveFileId,
        targetFile: localFile,
      );
    }

    final snapPath = localFile.path;
    final encrypted = summary.encrypted;
    final entries = await _runDecodeFullSnapshotEntriesInIsolate(
      snapPath,
      encrypted ? keyBytes : null,
    );
    return BackupSnapshot(summary: summary, entries: entries);
  }

  /// Lista todas las versiones (Activas e Inactivas) de un archivo concreto.
  Future<List<FileVersionItem>> listFileVersions(
    String planId,
    String relativePath, {
    String? password,
  }) async {
    final plan = planById(planId);
    if (plan == null) return const [];
    final backend = backendProvider();
    if (backend == null) return const [];
    final catalog = await _loadOrInitCatalog(plan, backend);
    final secretKey =
        plan.enableEncryption ? await _resolveKeyForPlan(plan, password: password) : null;
    final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);

    final list = List<FileVersionRecord>.from(
      versionIndex.versionsByPath[relativePath] ?? const [],
    )..sort((a, b) {
        if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
        return b.backedUpAt.compareTo(a.backedUpAt);
      });

    final hasActive = list.any((v) => v.isActive);
    final snapById = {for (final s in catalog.snapshots) s.id: s};

    return [
      for (final v in list)
        FileVersionItem(
          version: v,
          snapshot: snapById[v.snapshotId],
          entry: v.toSnapshotEntry(),
          deletedInLatest: !hasActive,
        ),
    ];
  }

  /// Devuelve todos los archivos con al menos una versión vigente (Activos e Inactivos/Eliminados).
  Future<List<({String relativePath, FileVersionRecord latestVersion, int versionCount, bool deletedInLatest})>>
      listAllHistoricalFiles(String planId, {String? password}) async {
    final plan = planById(planId);
    if (plan == null) return const [];
    final backend = backendProvider();
    if (backend == null) return const [];
    final catalog = await _loadOrInitCatalog(plan, backend);
    final secretKey =
        plan.enableEncryption ? await _resolveKeyForPlan(plan, password: password) : null;
    final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);
    final list = <({
      String relativePath,
      FileVersionRecord latestVersion,
      int versionCount,
      bool deletedInLatest,
    })>[];

    var yielded = 0;
    for (final kv in versionIndex.versionsByPath.entries) {
      final versions = kv.value;
      if (versions.isEmpty) continue;
      var latest = versions.first;
      for (var i = 1; i < versions.length; i++) {
        final candidate = versions[i];
        if (candidate.isActive != latest.isActive) {
          if (candidate.isActive) latest = candidate;
        } else if (candidate.backedUpAt.isAfter(latest.backedUpAt)) {
          latest = candidate;
        }
      }
      list.add((
        relativePath: kv.key,
        latestVersion: latest,
        versionCount: versions.length,
        deletedInLatest: !latest.isActive,
      ));
      if ((++yielded & 0x3FFF) == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    await Future<void>.delayed(Duration.zero);
    list.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    return list;
  }

  /// Resuelve la ruta absoluta de destino de una entrada durante una restauración o estimación.
  String _resolveRestoreDestinationPath(
    SnapshotFileEntry entry, {
    required String? onlyRelativePath,
    required String? targetDirectory,
    required bool restoreToOriginalPaths,
    bool isPosixRemote = false,
  }) {
    if (restoreToOriginalPaths && entry.sourceRoot.isNotEmpty) {
      if (isPosixRemote) {
        final root = SftpSourceConfig.normalizeRemotePath(entry.sourceRoot);
        final rootAsRel = root.replaceFirst(RegExp(r'^/+'), '');
        if (rootAsRel.isNotEmpty && entry.relativePath == rootAsRel) {
          return root;
        }
        final slashIdx = entry.relativePath.indexOf('/');
        final subRel = slashIdx < 0 ? '' : entry.relativePath.substring(slashIdx + 1);
        return subRel.isEmpty
            ? root
            : SftpSourceConfig.normalizeRemotePath(p.posix.joinAll([root, ...subRel.split('/')]));
      }
      final slashIdx = entry.relativePath.indexOf('/');
      final subRel = slashIdx < 0 ? '' : entry.relativePath.substring(slashIdx + 1);
      return subRel.isEmpty
          ? entry.sourceRoot
          : p.joinAll([entry.sourceRoot, ...subRel.split('/')]);
    }
    var relForTarget = entry.relativePath;
    if (onlyRelativePath != null && onlyRelativePath.isNotEmpty) {
      final baseName = p.posix.basename(onlyRelativePath);
      if (entry.relativePath == onlyRelativePath) {
        relForTarget = baseName;
      } else if (entry.relativePath.startsWith('$onlyRelativePath/')) {
        final suffix = entry.relativePath.substring(onlyRelativePath.length + 1);
        relForTarget = '$baseName/$suffix';
      }
    }
    if (isPosixRemote) {
      final base = SftpSourceConfig.normalizeRemotePath(targetDirectory!);
      return SftpSourceConfig.normalizeRemotePath(
        p.posix.joinAll([base, ...relForTarget.split('/')]),
      );
    }
    return p.joinAll([targetDirectory!, ...relForTarget.split('/')]);
  }

  /// Calcula la velocidad histórica media de transferencia (bytes/s) a partir de eventos previos.
  ({double bytesPerSec, String speedSource}) _historicalRestoreThroughput() {
    var restoreBytes = 0;
    var restoreMs = 0;
    var restoreSamples = 0;
    var backupBytes = 0;
    var backupMs = 0;
    var backupSamples = 0;

    for (final ev in _events) {
      if (ev.status != BackupEventStatus.success) continue;
      if (ev.transferredBytes <= 0 || ev.durationMs <= 0) continue;
      if (ev.kind == BackupEventKind.restore) {
        restoreBytes += ev.transferredBytes;
        restoreMs += ev.durationMs;
        restoreSamples++;
      } else if (ev.kind == BackupEventKind.backupFull ||
          ev.kind == BackupEventKind.backupIncremental) {
        backupBytes += ev.transferredBytes;
        backupMs += ev.durationMs;
        backupSamples++;
      }
    }

    if (restoreSamples > 0 && restoreMs > 0) {
      final bps = (restoreBytes / (restoreMs / 1000.0)).clamp(256 * 1024.0, 500 * 1024 * 1024.0);
      return (
        bytesPerSec: bps,
        speedSource: 'Rendimiento histórico ($restoreSamples ${restoreSamples == 1 ? 'restauración' : 'restauraciones'})',
      );
    }
    if (backupSamples > 0 && backupMs > 0) {
      final bps = (backupBytes / (backupMs / 1000.0)).clamp(256 * 1024.0, 500 * 1024 * 1024.0);
      return (
        bytesPerSec: bps,
        speedSource: 'Rendimiento histórico ($backupSamples ${backupSamples == 1 ? 'copia previa' : 'copias previas'})',
      );
    }
    return (
      bytesPerSec: 15.0 * 1024 * 1024,
      speedSource: 'Estimación base (~15 MB/s, sin historial previo)',
    );
  }

  /// Estima espacio requerido, espacio libre en destino y tiempo aproximado antes de restaurar.
  Future<RestoreEstimate> estimateRestore({
    required List<SnapshotFileEntry> entries,
    required String? onlyRelativePath,
    required String? targetDirectory,
    required bool restoreToOriginalPaths,
    RestoreConflictPolicy conflictPolicy = RestoreConflictPolicy.overwrite,
    bool isSftpTarget = false,
  }) async {
    final fileEntries = entries.where((e) => !e.isFolder).toList();
    var filesToRestore = 0;
    var skippedExisting = 0;
    var requiredBytes = 0;
    String? diskProbePath = (isSftpTarget || restoreToOriginalPaths) ? null : targetDirectory;

    for (final entry in fileEntries) {
      await _yieldUiIfNeeded();
      if (!isSftpTarget &&
          restoreToOriginalPaths &&
          diskProbePath == null &&
          entry.sourceRoot.isNotEmpty) {
        diskProbePath = entry.sourceRoot;
      }
      final canResolve =
          !isSftpTarget &&
          (restoreToOriginalPaths ||
              (targetDirectory != null && targetDirectory.trim().isNotEmpty));
      var existsAtDest = false;
      if (canResolve && conflictPolicy == RestoreConflictPolicy.skipExisting) {
        final destPath = _resolveRestoreDestinationPath(
          entry,
          onlyRelativePath: onlyRelativePath,
          targetDirectory: targetDirectory,
          restoreToOriginalPaths: restoreToOriginalPaths,
        );
        final t = await FileSystemEntity.type(destPath, followLinks: false);
        existsAtDest = t != FileSystemEntityType.notFound;
      }
      if (existsAtDest) {
        skippedExisting++;
      } else {
        filesToRestore++;
        if (!entry.isSymlink && !entry.isHardlink) {
          requiredBytes += entry.size;
        }
      }
    }

    int? availBytes;
    if (!isSftpTarget && diskProbePath != null && diskProbePath.trim().isNotEmpty) {
      availBytes = await PosixMetadataBridge.getAvailableDiskBytes(diskProbePath.trim());
    }

    final perf = _historicalRestoreThroughput();
    // Añadir ~15 ms de sobrecarga por archivo para creación/verificación/metadatos
    final transferSecs = requiredBytes / perf.bytesPerSec;
    final overheadSecs = filesToRestore * 0.015;
    final totalMs = filesToRestore == 0 ? 0 : ((transferSecs + overheadSecs) * 1000).round();

    return RestoreEstimate(
      totalFiles: fileEntries.length,
      filesToRestore: filesToRestore,
      skippedExistingFiles: skippedExisting,
      requiredBytes: requiredBytes,
      availableDiskBytes: availBytes,
      estimatedSpeedBytesPerSec: perf.bytesPerSec,
      speedSource: perf.speedSource,
      estimatedDuration: Duration(milliseconds: totalMs),
    );
  }

  /// Restaura una versión específica de un archivo verificando SHA-256 en cada extensión.
  Future<({int restoredFiles, int restoredBytes, int skippedFiles})> restoreFileVersion({
    required String planId,
    required FileVersionRecord version,
    String? targetDirectory,
    bool restoreToOriginalPath = false,
    RestoreConflictPolicy conflictPolicy = RestoreConflictPolicy.overwrite,
    String? password,
    SftpRestoreTarget? sftpTarget,
  }) async {
    return _restoreEntries(
      planId: planId,
      entries: [version.toSnapshotEntry()],
      onlyRelativePath: version.relativePath,
      targetDirectory: targetDirectory,
      restoreToOriginalPaths: restoreToOriginalPath,
      conflictPolicy: conflictPolicy,
      password: password,
      sftpTarget: sftpTarget,
    );
  }

  /// Restaura un archivo, una carpeta (recursivamente) o un punto temporal completo verificando SHA-256.
  Future<({int restoredFiles, int restoredBytes, int skippedFiles})> restoreFromSnapshot({
    required String planId,
    required String snapshotId,
    String? targetDirectory,
    String? onlyRelativePath,
    bool restoreToOriginalPaths = false,
    RestoreConflictPolicy conflictPolicy = RestoreConflictPolicy.overwrite,
    String? password,
    SftpRestoreTarget? sftpTarget,
  }) async {
    final snapshot = await loadSnapshot(planId, snapshotId, password: password);
    final cleanFilter = onlyRelativePath?.replaceAll(RegExp(r'^/+|/+$'), '');
    final selectedEntries = snapshot.entries.where((e) {
      if (cleanFilter == null || cleanFilter.isEmpty) return true;
      return e.relativePath == cleanFilter || e.relativePath.startsWith('$cleanFilter/');
    }).toList();

    return _restoreEntries(
      planId: planId,
      entries: selectedEntries,
      onlyRelativePath: cleanFilter,
      targetDirectory: targetDirectory,
      restoreToOriginalPaths: restoreToOriginalPaths,
      conflictPolicy: conflictPolicy,
      password: password,
      sftpTarget: sftpTarget,
    );
  }

  /// Restaura la versión más reciente (activa y/o eliminada) de todos los archivos
  /// contenidos dentro de una carpeta del catálogo histórico Activo / Inactivo.
  Future<({int restoredFiles, int restoredBytes, int skippedFiles})> restoreFolderFromHistory({
    required String planId,
    required String folderRelativePath,
    String? targetDirectory,
    bool restoreToOriginalPaths = false,
    bool includeDeleted = true,
    RestoreConflictPolicy conflictPolicy = RestoreConflictPolicy.overwrite,
    String? password,
    SftpRestoreTarget? sftpTarget,
  }) async {
    final cleanFolder = folderRelativePath.replaceAll(RegExp(r'^/+|/+$'), '');
    if (cleanFolder.isEmpty) {
      throw ArgumentError('Debes indicar una carpeta válida para restaurar.');
    }
    final allHistorical = await listAllHistoricalFiles(planId, password: password);
    final matching = allHistorical.where((item) {
      if (!includeDeleted && item.deletedInLatest) return false;
      return item.relativePath.startsWith('$cleanFolder/');
    }).toList();
    if (matching.isEmpty) {
      throw StateError('No se encontraron archivos recuperables en la carpeta «$cleanFolder».');
    }
    final entries = matching.map((m) => m.latestVersion.toSnapshotEntry()).toList();
    return _restoreEntries(
      planId: planId,
      entries: entries,
      onlyRelativePath: cleanFolder,
      targetDirectory: targetDirectory,
      restoreToOriginalPaths: restoreToOriginalPaths,
      conflictPolicy: conflictPolicy,
      password: password,
      sftpTarget: sftpTarget,
    );
  }

  Future<({int restoredFiles, int restoredBytes, int skippedFiles})> _restoreEntries({
    required String planId,
    required List<SnapshotFileEntry> entries,
    required String? onlyRelativePath,
    required String? targetDirectory,
    required bool restoreToOriginalPaths,
    RestoreConflictPolicy conflictPolicy = RestoreConflictPolicy.overwrite,
    String? password,
    SftpRestoreTarget? sftpTarget,
  }) async {
    if (_isRunning) {
      throw StateError('Hay otra operación de backup en curso.');
    }
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado: $planId');
    final backend = backendProvider();
    if (backend == null) throw StateError('Google Drive no está conectado.');

    // Si es un plan SFTP y se pide restaurar en "ubicación original" sin pasar sftpTarget explícito,
    // restaurar automáticamente en el servidor SFTP origen (nunca sobreescribir el disco local).
    final effectiveSftpTarget = sftpTarget ??
        ((plan.isSftpPlan && restoreToOriginalPaths)
            ? SftpRestoreTarget(config: plan.sftpSource!)
            : null);

    if (!restoreToOriginalPaths && (targetDirectory == null || targetDirectory.trim().isEmpty)) {
      throw ArgumentError(
        effectiveSftpTarget != null
            ? 'Debes indicar una carpeta remota SFTP de destino para restaurar.'
            : 'Debes indicar una carpeta local de destino para restaurar.',
      );
    }

    final secretKey = await _resolveKeyForPlan(plan, password: password);

    String? resolvedSftpPassword;
    String? resolvedSftpPassphrase;
    if (effectiveSftpTarget != null) {
      final matchesPlanServer = plan.isSftpPlan &&
          plan.sftpSource!.host == effectiveSftpTarget.config.host &&
          plan.sftpSource!.port == effectiveSftpTarget.config.port &&
          plan.sftpSource!.username == effectiveSftpTarget.config.username;
      if (matchesPlanServer) {
        final saved = await _resolveSftpSecrets(
          plan,
          passwordOverride: effectiveSftpTarget.password,
          passphraseOverride: effectiveSftpTarget.passphrase,
        );
        resolvedSftpPassword = saved.password;
        resolvedSftpPassphrase = saved.passphrase;
      } else {
        resolvedSftpPassword = effectiveSftpTarget.password;
        resolvedSftpPassphrase = effectiveSftpTarget.passphrase;
      }
      if (effectiveSftpTarget.config.authType == SftpAuthType.password &&
          (resolvedSftpPassword == null || resolvedSftpPassword.isEmpty)) {
        throw SftpAuthRequiredException(
          planId: plan.id,
          planName: plan.name,
          needsPassphrase: false,
          message:
              'Introduce la contraseña SFTP para restaurar en ${effectiveSftpTarget.config.endpointLabel}.',
        );
      }
    }

    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();
    final runEventId = _generateId('ev');
    final audit = BackupAuditWriter(auditDir: _auditDir, eventId: runEventId);
    final destDesc = effectiveSftpTarget != null
        ? 'SFTP ${effectiveSftpTarget.config.endpointLabel} (${restoreToOriginalPaths ? 'ruta original' : targetDirectory})'
        : (restoreToOriginalPaths ? 'ubicación original' : '$targetDirectory');
    audit.add(
      AuditEntryAction.info,
      'Iniciando restauración del plan «${plan.name}» '
      '(política: ${conflictPolicy == RestoreConflictPolicy.skipExisting ? 'solo si no existe en destino' : 'sobrescribir si existe'}, '
      'destino: $destDesc).',
    );

    _isRunning = true;
    _resetRunPauseState();
    _activeRunOperationLabel = 'Restauración';
    _progress = BackupProgress(
      planId: planId,
      phase: effectiveSftpTarget != null
          ? 'Conectando por SFTP a ${effectiveSftpTarget.config.endpointLabel}…'
          : 'Preparando restauración…',
    );
    notifyListeners();

    final catalog = await _loadOrInitCatalog(plan, backend);
    final packReader = PackReader(
      backend: backend,
      packs: catalog.packs,
      cacheDir: Directory(p.join(_tempDir.path, 'restore_$planId')),
      decryptionKey: secretKey,
    );
    final posix = effectiveSftpTarget == null ? PosixMetadataBridge.instance : null;
    BackupSftpSession? sftpSession;

    try {
      if (effectiveSftpTarget != null) {
        sftpSession = await _sftpConnector.connect(
          effectiveSftpTarget.config,
          password: resolvedSftpPassword,
          passphrase: resolvedSftpPassphrase,
        );
      }

      final totalFiles = entries.where((e) => !e.isFolder).length;
      final totalBytes = entries.where((e) => !e.isFolder).fold<int>(0, (s, e) => s + e.size);

      var restoredFiles = 0;
      var skippedFiles = 0;
      var restoredBytes = 0;
      var metadataWarnings = 0;
      final restoredPathByRel = <String, String>{};
      final restoredFolders = <({SnapshotFileEntry entry, String destPath})>[];

      // Procesar primero carpetas, luego archivos regulares/enlaces simbólicos y al final hard links
      final ordered = List<SnapshotFileEntry>.from(entries)
        ..sort((a, b) {
          int rank(SnapshotFileEntry e) {
            if (e.isFolder) return 0;
            if (e.isHardlink) return 2;
            return 1;
          }
          final r = rank(a).compareTo(rank(b));
          return r != 0 ? r : a.relativePath.compareTo(b.relativePath);
        });

      for (final entry in ordered) {
        await _waitIfPaused(audit);
        await _yieldUiIfNeeded();
        final destPath = _resolveRestoreDestinationPath(
          entry,
          onlyRelativePath: onlyRelativePath,
          targetDirectory: targetDirectory,
          restoreToOriginalPaths: restoreToOriginalPaths,
          isPosixRemote: sftpSession != null,
        );

        if (entry.isFolder) {
          if (sftpSession != null) {
            await sftpSession.mkdirRecursive(destPath);
          } else {
            await Directory(destPath).create(recursive: true);
          }
          restoredFolders.add((entry: entry, destPath: destPath));
          continue;
        }

        _progress = BackupProgress(
          planId: planId,
          phase: sftpSession != null ? 'Restaurando en servidor SFTP…' : 'Restaurando archivos…',
          currentFile: entry.relativePath,
          processedFiles: restoredFiles + skippedFiles,
          totalFiles: totalFiles,
          processedBytes: restoredBytes,
          totalBytes: totalBytes,
          isPaused: _isRunPaused,
        );
        notifyListeners();

        if (sftpSession != null) {
          final existingRemote = await sftpSession.lstat(destPath);
          if (existingRemote != null && conflictPolicy == RestoreConflictPolicy.skipExisting) {
            skippedFiles++;
            restoredPathByRel[entry.relativePath] = destPath;
            audit.add(
              AuditEntryAction.skippedExisting,
              'Ya existe en el servidor SFTP; omitido según política de restauración',
              path: entry.relativePath,
            );
            continue;
          }

          // 1) Enlace simbólico en SFTP
          if (entry.isSymlink && entry.symlinkTarget != null) {
            await sftpSession.createSymlink(destPath, entry.symlinkTarget!);
            restoredPathByRel[entry.relativePath] = destPath;
            restoredFiles++;
            audit.add(
              AuditEntryAction.symlink,
              'Enlace simbólico restaurado por SFTP → ${entry.symlinkTarget}',
              path: entry.relativePath,
            );
            continue;
          }

          // 2) Archivo regular en SFTP (verificando SHA-256 bloque a bloque en streaming)
          Stream<Uint8List> verifiedChunksStream() async* {
            for (final chunkRef in entry.chunks) {
              await _waitIfPaused(audit);
              await _yieldUiIfNeeded();
              final loc = catalog.chunkIndex[chunkRef.sha256];
              if (loc == null) {
                throw Exception(
                  'Bloque faltante en el catálogo (${chunkRef.sha256}) para ${entry.relativePath}.',
                );
              }
              final plainBytes = await packReader.readVerifiedChunk(
                expectedSha256: chunkRef.sha256,
                loc: loc,
              );
              yield plainBytes;
            }
          }

          await sftpSession.writeStream(
            destPath,
            verifiedChunksStream(),
            mode: plan.preservePermissions ? entry.mode : null,
            modifiedAt: entry.modifiedAt,
            uid: plan.preservePermissions ? entry.uid : null,
            gid: plan.preservePermissions ? entry.gid : null,
          );
          restoredPathByRel[entry.relativePath] = destPath;
          restoredFiles++;
          restoredBytes += entry.size;
          audit.add(
            AuditEntryAction.restored,
            'Archivo restaurado por SFTP y verificado por SHA-256',
            path: entry.relativePath,
            bytes: entry.size,
          );
          continue;
        }

        final existingType = await FileSystemEntity.type(destPath, followLinks: false);
        if (existingType != FileSystemEntityType.notFound &&
            conflictPolicy == RestoreConflictPolicy.skipExisting) {
          skippedFiles++;
          restoredPathByRel[entry.relativePath] = destPath;
          audit.add(
            AuditEntryAction.skippedExisting,
            'Ya existe en destino; omitido según política de restauración',
            path: entry.relativePath,
          );
          continue;
        }

        await Directory(p.dirname(destPath)).create(recursive: true);

        // 1) Enlace simbólico (symlink)
        if (entry.isSymlink && entry.symlinkTarget != null) {
          if (existingType != FileSystemEntityType.notFound) {
            try {
              if (existingType == FileSystemEntityType.link) {
                await Link(destPath).delete();
              } else if (existingType == FileSystemEntityType.file) {
                await File(destPath).delete();
              }
            } catch (_) {}
          }
          await Link(destPath).create(entry.symlinkTarget!);
          if (posix != null && plan.preserveXattrs && entry.xattrs.isNotEmpty) {
            final metaRes = posix.applyMetadata(
              destPath,
              isSymlink: true,
              xattrs: entry.xattrs,
              restorePermissions: false,
              restoreAcl: false,
              restoreXattrs: true,
            );
            for (final w in metaRes.warnings) {
              metadataWarnings++;
              audit.add(AuditEntryAction.warning, w, path: entry.relativePath);
            }
          }
          restoredPathByRel[entry.relativePath] = destPath;
          restoredFiles++;
          audit.add(
            AuditEntryAction.symlink,
            'Enlace simbólico restaurado → ${entry.symlinkTarget}',
            path: entry.relativePath,
          );
          continue;
        }

        // 2) Enlace duro (hard link) si su destino primario ya fue restaurado en esta pasada
        if (entry.isHardlink &&
            plan.preserveLinks &&
            entry.hardlinkTarget != null &&
            posix != null) {
          final targetAbs = restoredPathByRel[entry.hardlinkTarget!];
          if (targetAbs != null && await File(targetAbs).exists()) {
            if (existingType != FileSystemEntityType.notFound) {
              try {
                if (existingType == FileSystemEntityType.link) {
                  await Link(destPath).delete();
                } else if (existingType == FileSystemEntityType.file) {
                  await File(destPath).delete();
                }
              } catch (_) {}
            }
            if (posix.createHardLink(targetAbs, destPath)) {
              restoredPathByRel[entry.relativePath] = destPath;
              restoredFiles++;
              audit.add(
                AuditEntryAction.hardlink,
                'Enlace duro restaurado → ${entry.hardlinkTarget}',
                path: entry.relativePath,
              );
              continue;
            }
          }
        }

        // 3) Archivo regular (o fallback de hard link si se restauró de forma aislada)
        final outFile = File(destPath);
        final tmpFile = File('$destPath.cucurestore');
        final sink = tmpFile.openWrite();
        try {
          for (final chunkRef in entry.chunks) {
            await _waitIfPaused(audit);
            await _yieldUiIfNeeded();
            final loc = catalog.chunkIndex[chunkRef.sha256];
            if (loc == null) {
              throw Exception(
                'Bloque faltante en el catálogo (${chunkRef.sha256}) para ${entry.relativePath}.',
              );
            }
            final plainBytes = await packReader.readVerifiedChunk(
              expectedSha256: chunkRef.sha256,
              loc: loc,
            );
            sink.add(plainBytes);
          }
          await sink.flush();
          await sink.close();
          if (existingType == FileSystemEntityType.link) {
            try {
              await Link(destPath).delete();
            } catch (_) {}
          }
          await tmpFile.rename(outFile.path);
          try {
            await outFile.setLastModified(entry.modifiedAt.toLocal());
          } catch (_) {}
        } catch (_) {
          try {
            await sink.close();
          } catch (_) {}
          try {
            if (await tmpFile.exists()) await tmpFile.delete();
          } catch (_) {}
          rethrow;
        }

        if (posix != null) {
          final metaRes = posix.applyMetadata(
            outFile.path,
            isSymlink: false,
            mode: entry.mode,
            uid: entry.uid,
            gid: entry.gid,
            aclAccessBase64: entry.aclAccessBase64,
            aclDefaultBase64: entry.aclDefaultBase64,
            xattrs: entry.xattrs,
            restorePermissions: plan.preservePermissions,
            restoreAcl: plan.preserveAcl,
            restoreXattrs: plan.preserveXattrs,
          );
          for (final w in metaRes.warnings) {
            metadataWarnings++;
            audit.add(AuditEntryAction.warning, w, path: entry.relativePath);
          }
        }

        restoredPathByRel[entry.relativePath] = outFile.path;
        restoredFiles++;
        restoredBytes += entry.size;
        audit.add(
          AuditEntryAction.restored,
          'Archivo restaurado y verificado por SHA-256',
          path: entry.relativePath,
          bytes: entry.size,
        );
      }

      // Aplicar permisos, ACL y xattrs de directorios al final y de más profundo a raíz
      // (evita errores de permiso si una carpeta tenía modo 0555/solo lectura).
      if (sftpSession != null && restoredFolders.isNotEmpty) {
        restoredFolders.sort((a, b) => b.destPath.length.compareTo(a.destPath.length));
        for (final rf in restoredFolders) {
          await sftpSession.setMetadata(
            rf.destPath,
            mode: plan.preservePermissions ? rf.entry.mode : null,
            modifiedAt: rf.entry.modifiedAt,
            uid: plan.preservePermissions ? rf.entry.uid : null,
            gid: plan.preservePermissions ? rf.entry.gid : null,
          );
        }
      } else if (posix != null && restoredFolders.isNotEmpty) {
        restoredFolders.sort((a, b) => b.destPath.length.compareTo(a.destPath.length));
        for (final rf in restoredFolders) {
          final metaRes = posix.applyMetadata(
            rf.destPath,
            isSymlink: false,
            mode: rf.entry.mode,
            uid: rf.entry.uid,
            gid: rf.entry.gid,
            aclAccessBase64: rf.entry.aclAccessBase64,
            aclDefaultBase64: rf.entry.aclDefaultBase64,
            xattrs: rf.entry.xattrs,
            restorePermissions: plan.preservePermissions,
            restoreAcl: plan.preserveAcl,
            restoreXattrs: plan.preserveXattrs,
          );
          for (final w in metaRes.warnings) {
            metadataWarnings++;
            audit.add(AuditEntryAction.warning, w, path: rf.entry.relativePath);
          }
        }
      }

      final targetLabel = (onlyRelativePath == null || onlyRelativePath.isEmpty)
          ? ''
          : ' (${p.posix.basename(onlyRelativePath)})';
      final skippedSuffix = skippedFiles > 0 ? ', $skippedFiles omitidos (ya existían)' : '';
      final warnSuffix = metadataWarnings > 0 ? ' · $metadataWarnings avisos de metadatos' : '';
      final remoteSuffix = effectiveSftpTarget != null
          ? ' en SFTP ${effectiveSftpTarget.config.endpointLabel}'
          : '';
      final summaryText =
          'Restaurados $restoredFiles archivos$skippedSuffix$targetLabel$remoteSuffix'
          '${restoreToOriginalPaths ? ' en ubicación original' : ''}$warnSuffix.';
      audit.add(AuditEntryAction.info, summaryText, bytes: restoredBytes);

      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.restore,
        status: metadataWarnings > 0 ? BackupEventStatus.warning : BackupEventStatus.success,
        startedAt: startedAt,
        stopwatch: sw,
        summary: summaryText,
        filesCount: restoredFiles,
        transferredBytes: restoredBytes,
        auditWriter: audit,
      );

      return (restoredFiles: restoredFiles, restoredBytes: restoredBytes, skippedFiles: skippedFiles);
    } catch (e) {
      audit.add(AuditEntryAction.error, 'Error durante la restauración: $e');
      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.restore,
        status: BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Falló la restauración.',
        errorDetail: '$e',
        auditWriter: audit,
      );
      rethrow;
    } finally {
      await sftpSession?.close();
      await packReader.dispose();
      _resetRunPauseState();
      _isRunning = false;
      _progress = null;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Verificación de integridad (Rápida y Profunda SHA-256)
  // ---------------------------------------------------------------------------

  /// Verificación rápida reutilizable al cierre de un backup (comprueba presencia remota
  /// de packs y snapshots y consistencia de referencias sin descargar contenido).
  Future<BackupIntegrityReport> _runQuickIntegrityCheckInternal({
    required BackupPlan plan,
    required BackupCatalog catalog,
    required BackupVersionIndex versionIndex,
    required DriveBackend backend,
    required BackupAuditWriter audit,
  }) async {
    final sw = Stopwatch()..start();
    final issues = <String>[];

    final remotePacks = await backend.listFolderChildren(
      '${_remotePlanPrefix(plan)}/packs',
      remoteRootFolderName: kBackupDriveRootFolder,
    );
    final remotePackIds = {for (final r in remotePacks) r.id};
    final remotePackNames = {for (final r in remotePacks) r.name};
    final missingPackIds = <String>[];
    var packsPresent = 0;
    for (final pack in catalog.packs.values) {
      final found = remotePackIds.contains(pack.driveFileId) ||
          remotePackNames.contains('${pack.packId}.cucupack');
      if (found) {
        packsPresent++;
      } else {
        missingPackIds.add(pack.packId);
        final msg = 'Pack ausente en Google Drive: ${pack.packId}.cucupack';
        issues.add(msg);
        audit.add(AuditEntryAction.verifiedError, msg, path: '${pack.packId}.cucupack');
      }
    }

    final remoteSnaps = await backend.listFolderChildren(
      '${_remotePlanPrefix(plan)}/snapshots',
      remoteRootFolderName: kBackupDriveRootFolder,
    );
    final remoteSnapIds = {for (final r in remoteSnaps) r.id};
    final remoteSnapNames = {for (final r in remoteSnaps) r.name};
    var snapshotsPresent = 0;
    for (final snap in catalog.snapshots) {
      final found = remoteSnapIds.contains(snap.driveFileId) ||
          remoteSnapNames.contains('${snap.id}.snap');
      if (found) {
        snapshotsPresent++;
      } else {
        final msg = 'Snapshot ausente en Google Drive: ${snap.id}.snap';
        issues.add(msg);
        audit.add(AuditEntryAction.verifiedError, msg, path: '${snap.id}.snap');
      }
    }

    final liveChunkHashes = <String>{};
    var missingChunks = 0;
    final missingPackSet = missingPackIds.toSet();
    for (final kv in versionIndex.versionsByPath.entries) {
      await _yieldUiIfNeeded();
      for (final ver in kv.value) {
        for (final cref in ver.chunks) {
          final loc = catalog.chunkIndex[cref.sha256];
          if (loc == null ||
              !catalog.packs.containsKey(loc.packId) ||
              missingPackSet.contains(loc.packId)) {
            missingChunks++;
            if (issues.length < 50) {
              issues.add('${kv.key}: bloque sin referencia (${cref.sha256.substring(0, 12)}…)');
            }
          } else {
            liveChunkHashes.add(cref.sha256);
          }
        }
      }
    }

    sw.stop();
    final report = BackupIntegrityReport(
      planId: plan.id,
      planName: plan.name,
      checkedAt: DateTime.now().toUtc(),
      deepVerify: false,
      totalSnapshots: catalog.snapshots.length,
      snapshotsPresent: snapshotsPresent,
      totalPacksExpected: catalog.packs.length,
      packsPresent: packsPresent,
      missingPackIds: missingPackIds,
      totalChunksReferenced: liveChunkHashes.length + missingChunks,
      missingChunksCount: missingChunks,
      verifiedChunksCount: 0,
      corruptedChunksCount: 0,
      verifiedBytes: 0,
      durationMs: sw.elapsedMilliseconds,
      issues: issues,
    );
    audit.add(
      report.isHealthy ? AuditEntryAction.verifiedOk : AuditEntryAction.verifiedError,
      report.summaryText,
    );
    return report;
  }

  /// Verifica la integridad de un plan en Google Drive:
  /// - Rápida (`deepVerify = false`): comprueba presencia en Drive de todos los snapshots y packs
  ///   y que no existan bloques referenciados rotos en el catálogo/índice de versiones.
  /// - Profunda (`deepVerify = true`): además descarga los packs y valida criptográficamente
  ///   (AES-256-GCM + SHA-256) todos los bloques vivos.
  Future<BackupIntegrityReport> verifyPlanIntegrity(
    String planId, {
    bool deepVerify = false,
    String? password,
  }) async {
    if (_isRunning) {
      throw StateError('Hay otra operación de backup en curso.');
    }
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado: $planId');
    final backend = backendProvider();
    if (backend == null) throw StateError('Google Drive no está conectado.');

    final secretKey =
        plan.enableEncryption ? await _resolveKeyForPlan(plan, password: password) : null;
    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();
    final runEventId = _generateId('ev');
    final audit = BackupAuditWriter(auditDir: _auditDir, eventId: runEventId);
    audit.add(
      AuditEntryAction.info,
      'Iniciando verificación de integridad ${deepVerify ? 'profunda (SHA-256)' : 'rápida'} del plan «${plan.name}».',
    );

    _isRunning = true;
    _resetRunPauseState();
    _activeRunOperationLabel = 'Verificación';
    _progress = BackupProgress(
      planId: planId,
      phase: deepVerify ? 'Verificando integridad profunda (SHA-256)…' : 'Verificando catálogo y packs en Drive…',
      canCancel: true,
      unitLabel: 'bloques',
    );
    notifyListeners();

    PackReader? packReader;
    try {
      final catalog = await _loadOrInitCatalog(plan, backend);
      await _waitIfPaused(audit);
      final issues = <String>[];

      // 1. Verificar presencia remota de packs en Google Drive
      final remotePacks = await backend.listFolderChildren(
        '${_remotePlanPrefix(plan)}/packs',
        remoteRootFolderName: kBackupDriveRootFolder,
      );
      await _waitIfPaused(audit);
      final remotePackIds = {for (final r in remotePacks) r.id};
      final remotePackNames = {for (final r in remotePacks) r.name};
      final missingPackIds = <String>[];
      var packsPresent = 0;
      for (final pack in catalog.packs.values) {
        final found = remotePackIds.contains(pack.driveFileId) ||
            remotePackNames.contains('${pack.packId}.cucupack');
        if (found) {
          packsPresent++;
          audit.add(
            AuditEntryAction.verifiedOk,
            'Pack presente en Google Drive (${pack.chunkCount} bloques)',
            path: '${pack.packId}.cucupack',
            bytes: pack.sizeBytes,
          );
        } else {
          missingPackIds.add(pack.packId);
          final msg = 'Pack ausente en Google Drive: ${pack.packId}.cucupack';
          issues.add(msg);
          audit.add(AuditEntryAction.verifiedError, msg, path: '${pack.packId}.cucupack');
        }
      }

      // 2. Verificar presencia remota de snapshots en Google Drive
      final remoteSnaps = await backend.listFolderChildren(
        '${_remotePlanPrefix(plan)}/snapshots',
        remoteRootFolderName: kBackupDriveRootFolder,
      );
      await _waitIfPaused(audit);
      final remoteSnapIds = {for (final r in remoteSnaps) r.id};
      final remoteSnapNames = {for (final r in remoteSnaps) r.name};
      var snapshotsPresent = 0;
      for (final snap in catalog.snapshots) {
        final found = remoteSnapIds.contains(snap.driveFileId) ||
            remoteSnapNames.contains('${snap.id}.snap');
        if (found) {
          snapshotsPresent++;
        } else {
          final msg = 'Snapshot ausente en Google Drive: ${snap.id}.snap';
          issues.add(msg);
          audit.add(AuditEntryAction.verifiedError, msg, path: '${snap.id}.snap');
        }
      }

      // 3. Verificar referencias de bloques en el índice de versiones
      final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);
      await _waitIfPaused(audit);
      final liveChunkHashes = <String>{};
      var missingChunks = 0;
      final missingPackSet = missingPackIds.toSet();

      for (final kv in versionIndex.versionsByPath.entries) {
        await _waitIfPaused(audit);
        await _yieldUiIfNeeded();
        for (final ver in kv.value) {
          for (final cref in ver.chunks) {
            final loc = catalog.chunkIndex[cref.sha256];
            if (loc == null || !catalog.packs.containsKey(loc.packId) || missingPackSet.contains(loc.packId)) {
              missingChunks++;
              final msg = 'Bloque huérfano o en pack ausente (${cref.sha256.substring(0, 12)}…)';
              if (issues.length < 50) issues.add('${kv.key}: $msg');
              audit.add(AuditEntryAction.verifiedError, msg, path: kv.key);
            } else {
              liveChunkHashes.add(cref.sha256);
            }
          }
        }
      }

      // 4. Verificación profunda: descargar y comprobar SHA-256 + AES-256-GCM de cada bloque vivo
      var verifiedChunks = 0;
      var corruptedChunks = 0;
      var verifiedBytes = 0;

      if (deepVerify && liveChunkHashes.isNotEmpty) {
        packReader = PackReader(
          backend: backend,
          packs: catalog.packs,
          cacheDir: Directory(p.join(_tempDir.path, 'verify_$planId')),
          decryptionKey: secretKey,
        );
        // Agrupar bloques por packId para descargar cada pack exactamente una vez
        final byPack = <String, List<String>>{};
        for (final h in liveChunkHashes) {
          final loc = catalog.chunkIndex[h];
          if (loc != null) {
            byPack.putIfAbsent(loc.packId, () => []).add(h);
          }
        }
        final totalToVerify = liveChunkHashes.length;
        final totalExpectedBytes = liveChunkHashes.fold<int>(
          0,
          (sum, h) => sum + (catalog.chunkIndex[h]?.rawSize ?? 0),
        );
        final deepSw = Stopwatch()..start();
        var checkedCount = 0;

        String formatEta(int remainingSec) {
          if (remainingSec < 60) return '~${remainingSec.clamp(1, 59)} s restantes';
          final min = remainingSec ~/ 60;
          if (min < 60) return '~$min min restantes';
          final h = min ~/ 60;
          final remM = min % 60;
          return '~$h h $remM min restantes';
        }

        for (final entry in byPack.entries) {
          for (final hash in entry.value) {
            await _waitIfPaused(audit);
            if (_isRunCancelRequested) {
              throw BackupOperationCancelledException(
                'Verificación profunda cancelada ($checkedCount / $totalToVerify bloques comprobados).',
              );
            }
            await _yieldUiIfNeeded();
            final loc = catalog.chunkIndex[hash]!;
            checkedCount++;
            if (checkedCount == 1 || checkedCount % 16 == 0 || checkedCount == totalToVerify) {
              var etaSuffix = '';
              final elapsedSec = deepSw.elapsedMilliseconds / 1000.0;
              if (elapsedSec >= 4.0 && checkedCount > 0 && checkedCount < totalToVerify) {
                final rate = checkedCount / elapsedSec;
                final remSec = ((totalToVerify - checkedCount) / rate).round();
                etaSuffix = ' · ${formatEta(remSec)}';
              }
              _progress = BackupProgress(
                planId: planId,
                phase: 'Verificando SHA-256 ($checkedCount/$totalToVerify bloques$etaSuffix)…',
                currentFile: '${entry.key}.cucupack',
                processedFiles: checkedCount,
                totalFiles: totalToVerify,
                processedBytes: verifiedBytes,
                totalBytes: totalExpectedBytes,
                isPaused: _isRunPaused,
                canCancel: true,
                unitLabel: 'bloques',
              );
              notifyListeners();
            }
            try {
              final plain = await packReader.readVerifiedChunk(
                expectedSha256: hash,
                loc: loc,
              );
              verifiedChunks++;
              verifiedBytes += plain.length;
            } catch (e) {
              corruptedChunks++;
              final msg = 'Bloque corrupto (${hash.substring(0, 12)}… en ${entry.key}): $e';
              if (issues.length < 50) issues.add(msg);
              audit.add(AuditEntryAction.verifiedError, msg, path: '${entry.key}.cucupack');
            }
          }
          // Evictar el pack ya verificado para no acumular gigabytes en la caché temporal
          await packReader.evictPack(entry.key);
        }
      }

      final checkedAt = DateTime.now().toUtc();
      final report = BackupIntegrityReport(
        planId: planId,
        planName: plan.name,
        checkedAt: checkedAt,
        deepVerify: deepVerify,
        totalSnapshots: catalog.snapshots.length,
        snapshotsPresent: snapshotsPresent,
        totalPacksExpected: catalog.packs.length,
        packsPresent: packsPresent,
        missingPackIds: missingPackIds,
        totalChunksReferenced: liveChunkHashes.length + missingChunks,
        missingChunksCount: missingChunks,
        verifiedChunksCount: verifiedChunks,
        corruptedChunksCount: corruptedChunks,
        verifiedBytes: verifiedBytes,
        durationMs: sw.elapsedMilliseconds,
        issues: issues,
      );

      final idx = _plans.indexWhere((p) => p.id == planId);
      if (idx >= 0) {
        _plans[idx] = _plans[idx].copyWith(
          lastVerifiedAt: checkedAt,
          lastVerifyOk: report.isHealthy,
          lastVerifySummary: report.summaryText,
        );
        await _saveConfig();
      }

      audit.add(
        report.isHealthy ? AuditEntryAction.verifiedOk : AuditEntryAction.error,
        report.summaryText,
        bytes: verifiedBytes,
      );

      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.verify,
        status: report.isHealthy ? BackupEventStatus.success : BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: report.summaryText,
        errorDetail: report.isHealthy ? null : issues.take(5).join('\n'),
        filesCount: deepVerify ? verifiedChunks : packsPresent,
        transferredBytes: verifiedBytes,
        auditWriter: audit,
      );

      return report;
    } on BackupOperationCancelledException catch (c) {
      audit.add(AuditEntryAction.warning, c.message);
      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.verify,
        status: BackupEventStatus.warning,
        startedAt: startedAt,
        stopwatch: sw,
        summary: c.message,
        auditWriter: audit,
      );
      rethrow;
    } catch (e) {
      audit.add(AuditEntryAction.error, 'Error ejecutando la verificación de integridad: $e');
      await _recordEvent(
        eventId: runEventId,
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.verify,
        status: BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Error al verificar la integridad del backup.',
        errorDetail: '$e',
        auditWriter: audit,
      );
      rethrow;
    } finally {
      if (packReader != null) {
        await packReader.dispose();
      }
      _resetRunPauseState();
      _isRunning = false;
      _progress = null;
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Panel de Salud del Backup
  // ---------------------------------------------------------------------------

  /// Evalúa el estado de protección de todos los planes activos de backup de un vistazo
  /// (los planes retirados en el histórico se excluyen de alertas y errores).
  BackupGlobalHealth computeHealthReport({DateTime? now}) {
    final current = (now ?? DateTime.now()).toUtc();
    final activeList = _plans.where((p) => !p.isRetired).toList();
    if (activeList.isEmpty) {
      if (_plans.isNotEmpty) {
        final retiredCount = _plans.length;
        return BackupGlobalHealth(
          overallLevel: BackupHealthLevel.warning,
          protectedPlansCount: 0,
          warningPlansCount: 0,
          criticalPlansCount: 0,
          planStatuses: const [],
          headline: 'Sin planes de backup activos',
          summary: retiredCount == 1
              ? 'Tienes 1 plan retirado en el histórico (solo lectura). Crea un plan nuevo si deseas proteger carpetas actuales.'
              : 'Tienes $retiredCount planes retirados en el histórico (solo lectura). Crea un plan nuevo si deseas proteger carpetas actuales.',
        );
      }
      return const BackupGlobalHealth(
        overallLevel: BackupHealthLevel.warning,
        protectedPlansCount: 0,
        warningPlansCount: 0,
        criticalPlansCount: 0,
        planStatuses: [],
        headline: 'Sin planes de backup configurados',
        summary: 'Crea tu primer plan para proteger tus carpetas locales en Google Drive.',
      );
    }

    final statuses = <PlanHealthStatus>[];
    var protectedCount = 0;
    var warningCount = 0;
    var criticalCount = 0;

    for (final plan in activeList) {
      final cat = _catalogs[plan.id];
      final snapCount = cat?.snapshots.length ?? 0;
      final storedBytes = cat?.packs.values.fold<int>(0, (s, p) => s + p.sizeBytes) ?? 0;
      final isPaused = plan.isPausedAt(current);
      final isLocked = plan.enableEncryption && !isPlanUnlocked(plan.id);
      final neverRun = plan.lastRunAt == null || snapCount == 0;

      final issues = <String>[];
      final recommendations = <String>[];
      var level = BackupHealthLevel.healthy;

      void raiseLevel(BackupHealthLevel next) {
        if (next.index > level.index) level = next;
      }

      // 1. Verificar si las rutas origen locales (carpetas o archivos) existen (solo para planes locales de este equipo)
      final missingSources = <String>[];
      if (isLocalPlan(plan) && !plan.isSftpPlan) {
        for (final src in plan.sourcePaths) {
          if (FileSystemEntity.typeSync(src, followLinks: false) == FileSystemEntityType.notFound) {
            missingSources.add(src);
          }
        }
        if (missingSources.isNotEmpty) {
          raiseLevel(BackupHealthLevel.critical);
          issues.add(
            missingSources.length == 1
                ? 'Ruta origen no encontrada: ${missingSources.first}'
                : '${missingSources.length} rutas origen no encontradas en este equipo.',
          );
          recommendations.add('Revisa la ruta o conecta el disco externo del plan.');
        }
      } else if (plan.isSftpPlan) {
        final sftp = plan.sftpSource!;
        if (sftp.authType == SftpAuthType.sshKey &&
            sftp.privateKeyPath != null &&
            sftp.privateKeyPath!.trim().isNotEmpty &&
            !File(sftp.privateKeyPath!).existsSync()) {
          raiseLevel(BackupHealthLevel.warning);
          issues.add('Archivo de clave privada SSH no encontrado: ${sftp.privateKeyPath}');
          recommendations.add('Edita el plan SFTP y selecciona una clave privada SSH válida.');
        } else if (plan.schedule != BackupSchedule.manual && needsSftpPasswordPrompt(plan)) {
          raiseLevel(BackupHealthLevel.warning);
          issues.add('Plan SFTP programado sin contraseña guardada en el llavero.');
          recommendations.add(
            'Usa clave SSH (ssh-copy-id) o guarda la contraseña SFTP en el llavero para copias automáticas.',
          );
        }
      }

      // 2. Escudo de seguridad detenido / Error en última ejecución
      final pendingShield = _pendingMissingFilesWarnings[plan.id];
      if (pendingShield != null) {
        raiseLevel(BackupHealthLevel.warning);
        issues.add(
          'Escudo de seguridad activado: faltan ${pendingShield.missingCount} de '
          '${pendingShield.totalActiveCount} archivos activos (copias automáticas en pausa).',
        );
        recommendations.add(
          'Edita las carpetas del plan si renombraste alguna o ejecuta el backup manualmente para confirmar.',
        );
      }
      if (plan.lastError != null && plan.lastError!.trim().isNotEmpty) {
        raiseLevel(BackupHealthLevel.critical);
        issues.add('La última copia falló: ${plan.lastError}');
        recommendations.add('Ejecuta el plan de nuevo y revisa el log de auditoría.');
      }

      // 3. Fallo en última verificación de integridad
      if (plan.lastVerifyOk == false) {
        raiseLevel(BackupHealthLevel.critical);
        issues.add(plan.lastVerifySummary ?? 'La última verificación de integridad detectó incidencias.');
        recommendations.add('Ejecuta una verificación profunda o revisa los packs en Drive.');
      }

      // 4. Plan nunca ejecutado
      if (neverRun && plan.enabled) {
        raiseLevel(isLocalPlan(plan) ? BackupHealthLevel.warning : BackupHealthLevel.warning);
        issues.add('Este plan aún no tiene ninguna copia completada.');
        recommendations.add('Lanza el backup inicial (FULL) para proteger tus datos.');
      }

      // 5. Retraso respecto a su programación automática
      var isOverdue = false;
      final interval = plan.schedule.interval;
      if (plan.enabled && !isPaused && interval != null && plan.lastRunAt != null) {
        final elapsed = current.difference(plan.lastRunAt!.toUtc());
        final grace = Duration(minutes: (interval.inMinutes * 0.25).round().clamp(30, 360));
        if (elapsed > interval * 2) {
          isOverdue = true;
          raiseLevel(BackupHealthLevel.critical);
          issues.add('Copia muy atrasada (${elapsed.inHours} h desde la última ejecución).');
          recommendations.add('Ejecuta un backup incremental ahora.');
        } else if (elapsed > interval + grace) {
          isOverdue = true;
          raiseLevel(BackupHealthLevel.warning);
          issues.add('Copia pendiente según su programación (${plan.schedule.label}).');
          recommendations.add('Lanza una copia incremental para ponerla al día.');
        }
      }

      // 6. Plan pausado o cifrado bloqueado
      if (isPaused) {
        raiseLevel(BackupHealthLevel.warning);
        issues.add(
          plan.pausedUntil != null
              ? 'Plan pausado temporalmente.'
              : 'Plan pausado indefinidamente.',
        );
        recommendations.add('Reanuda el plan cuando quieras reactivar las copias automáticas.');
      }
      if (isLocked && plan.enabled) {
        raiseLevel(BackupHealthLevel.warning);
        issues.add('Plan cifrado bloqueado (requiere contraseña para copias automáticas).');
        recommendations.add('Desbloquea el plan o recuerda su clave en el llavero.');
      }

      // 7. Verificación de integridad antigua o nunca realizada
      if (snapCount > 0 && plan.lastVerifyOk != false) {
        if (plan.lastVerifiedAt == null) {
          if (level == BackupHealthLevel.healthy) {
            recommendations.add('Recomendado: ejecuta una verificación de integridad.');
          }
        } else if (current.difference(plan.lastVerifiedAt!.toUtc()).inDays > 30) {
          raiseLevel(BackupHealthLevel.warning);
          issues.add('Última verificación de integridad hace más de 30 días.');
          recommendations.add('Lanza una verificación rápida o profunda de integridad.');
        }
      }

      final String planHeadline;
      switch (level) {
        case BackupHealthLevel.healthy:
          protectedCount++;
          planHeadline = 'Protegido y al día';
        case BackupHealthLevel.warning:
          warningCount++;
          planHeadline = issues.isNotEmpty ? issues.first : 'Requiere atención';
        case BackupHealthLevel.critical:
          criticalCount++;
          planHeadline = issues.isNotEmpty ? issues.first : 'Problema crítico detectado';
      }

      statuses.add(
        PlanHealthStatus(
          plan: plan,
          level: level,
          headline: planHeadline,
          issues: issues,
          recommendations: recommendations,
          snapshotsCount: snapCount,
          storedBytes: storedBytes,
          isOverdue: isOverdue,
          isLocked: isLocked,
          isPaused: isPaused,
          neverRun: neverRun,
          missingSources: missingSources,
        ),
      );
    }

    final BackupHealthLevel overall;
    final String headline;
    final String summary;
    if (criticalCount > 0) {
      overall = BackupHealthLevel.critical;
      headline = criticalCount == 1
          ? 'Atención urgente: 1 plan con problemas'
          : 'Atención urgente: $criticalCount planes con problemas';
      summary = '$protectedCount protegidos · $warningCount con avisos · $criticalCount en riesgo.';
    } else if (warningCount > 0) {
      overall = BackupHealthLevel.warning;
      headline = warningCount == 1
          ? 'Backup funcional · 1 aviso pendiente'
          : 'Backup funcional · $warningCount avisos pendientes';
      summary = '$protectedCount protegidos · $warningCount con avisos.';
    } else {
      overall = BackupHealthLevel.healthy;
      headline = 'Todos tus datos están protegidos';
      summary = '$protectedCount ${protectedCount == 1 ? 'plan al día' : 'planes al día'} sin errores ni alertas.';
    }

    return BackupGlobalHealth(
      overallLevel: overall,
      protectedPlansCount: protectedCount,
      warningPlansCount: warningCount,
      criticalPlansCount: criticalCount,
      planStatuses: statuses,
      headline: headline,
      summary: summary,
    );
  }

  // ---------------------------------------------------------------------------
  // Expiración Activo/Inactivo y Compactación controlada (Reclamation)
  // ---------------------------------------------------------------------------

  Future<RetentionRunResult> applyRetentionAndReclaim(
    String planId, {
    DateTime? nowOverride,
    String? password,
    double compactionDeadThreshold = defaultCompactionDeadThreshold,
    int? maxPacksToCompact,
  }) async {
    if (_isRunning) {
      throw StateError('Hay otra operación de backup en curso.');
    }
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado: $planId');
    final backend = backendProvider();
    if (backend == null) throw StateError('Google Drive no está conectado.');

    final secretKey = plan.enableEncryption
        ? await _resolveKeyForPlan(plan, password: password)
        : null;
    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();

    _isRunning = true;
    _activeRunOperationLabel = 'Retención';
    _progress = BackupProgress(planId: planId, phase: 'Evaluando versiones inactivas…');
    notifyListeners();
    var shouldAutoDeleteRetired = false;
    late RetentionRunResult res;
    try {
      final catalog = await _loadOrInitCatalog(plan, backend);
      final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);
      res = await _applyRetentionInternal(
        plan: plan,
        catalog: catalog,
        versionIndex: versionIndex,
        backend: backend,
        secretKey: secretKey,
        nowOverride: nowOverride,
        compactionDeadThreshold: compactionDeadThreshold,
        maxPacksToCompact: maxPacksToCompact,
      );

      final checkTime = (nowOverride ?? DateTime.now()).toUtc();
      final pIdx = _plans.indexWhere((p) => p.id == planId);
      if (pIdx >= 0) {
        _plans[pIdx] = _plans[pIdx].copyWith(lastRetentionCheckAt: checkTime);
        await _saveConfig();
      }

      shouldAutoDeleteRetired = plan.isRetired && res.keptVersionsCount == 0;
      final policy = policyById(plan.retentionPolicyId);
      final eventSummary = shouldAutoDeleteRetired
          ? 'Plan histórico «${plan.name}» expirado completamente según política «${policy.name}» (${res.expiredVersionsCount} versiones caducadas). Datos restantes enviados a la papelera de Drive y plan eliminado.'
          : (res.expiredVersionsCount == 0
              ? 'Sin versiones caducadas (${res.keptVersionsCount} vigentes).'
              : '${res.expiredVersionsCount} inactivas caducadas · ${res.removedPackIds.length + res.compactedPackIds.length} packs reclamados.');

      await _recordEvent(
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.retention,
        status: BackupEventStatus.success,
        startedAt: startedAt,
        stopwatch: sw,
        summary: eventSummary,
        filesCount: res.expiredVersionsCount,
        savedBytes: res.reclaimedBytes,
      );
    } catch (e) {
      await _recordEvent(
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.retention,
        status: BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Error aplicando retención y Reclamation.',
        errorDetail: '$e',
      );
      rethrow;
    } finally {
      _activeRunOperationLabel = null;
      _isRunning = false;
      _progress = null;
      notifyListeners();
    }

    if (shouldAutoDeleteRetired) {
      _log(
        '[BACKUP] Plan histórico «${plan.name}» sin versiones vigentes tras retención; '
        'enviando metadatos restantes a la papelera de Drive y eliminando plan.',
      );
      await deletePlan(planId, deleteRemoteData: true);
    }
    return res;
  }

  Future<RetentionRunResult> _applyRetentionInternal({
    required BackupPlan plan,
    required BackupCatalog catalog,
    required BackupVersionIndex versionIndex,
    required DriveBackend backend,
    required SecretKey? secretKey,
    DateTime? nowOverride,
    double compactionDeadThreshold = defaultCompactionDeadThreshold,
    int? maxPacksToCompact,
  }) async {
    final policy = policyById(plan.retentionPolicyId);
    final eval = RetentionEngine.evaluateFileVersions(
      index: versionIndex,
      policy: policy,
      now: nowOverride,
    );

    if (eval.expiredVersions.isEmpty) {
      return RetentionRunResult(
        expiredVersionsCount: 0,
        keptVersionsCount: eval.keptVersionsCount,
        expiredSnapshotIds: const [],
        keptSnapshotIds: catalog.snapshots.map((s) => s.id).toList(),
        removedPackIds: const [],
        compactedPackIds: const [],
        reclaimedBytes: 0,
      );
    }

    // 1. Actualizar el índice de versiones conservando únicamente las vigentes
    versionIndex.versionsByPath
      ..clear()
      ..addAll(eval.keptByPath);

    return _reclaimAndPersist(
      plan: plan,
      catalog: catalog,
      versionIndex: versionIndex,
      backend: backend,
      secretKey: secretKey,
      removedVersionsCount: eval.expiredVersions.length,
      keptVersionsCount: eval.keptVersionsCount,
      compactionDeadThreshold: compactionDeadThreshold,
      maxPacksToCompact: maxPacksToCompact,
    );
  }

  Future<RetentionRunResult> _reclaimAndPersist({
    required BackupPlan plan,
    required BackupCatalog catalog,
    required BackupVersionIndex versionIndex,
    required DriveBackend backend,
    required SecretKey? secretKey,
    required int removedVersionsCount,
    required int keptVersionsCount,
    double compactionDeadThreshold = defaultCompactionDeadThreshold,
    int? maxPacksToCompact,
  }) async {
    // 2. Recalcular todos los bloques SHA-256 vivos y los snapshots que todavía tienen versiones
    final liveChunkHashes = <String>{};
    final referencedSnapshotIds = <String>{};
    for (final list in versionIndex.versionsByPath.values) {
      for (final v in list) {
        referencedSnapshotIds.add(v.snapshotId);
        for (final c in v.chunks) {
          liveChunkHashes.add(c.sha256);
        }
      }
    }

    // Limpiar snapshots antiguos que ya no tengan ninguna versión viva (nunca el último)
    final expiredSnapIds = <String>[];
    final keptSnaps = <BackupSnapshotSummary>[];
    final pendingRemoteDeletes = <PendingRemoteDeleteItem>[];
    final latestSnapId = catalog.snapshots.isNotEmpty ? catalog.snapshots.last.id : null;
    for (final snap in catalog.snapshots) {
      await _yieldUiIfNeeded();
      final hasAnyVersionAtTime = (snap.id == latestSnapId && versionIndex.totalVersions > 0) ||
          referencedSnapshotIds.contains(snap.id) ||
          versionIndex.versionsByPath.values
              .any((list) => list.any((v) => v.existedAt(snap.createdAt)));
      if (hasAnyVersionAtTime) {
        keptSnaps.add(snap);
      } else {
        expiredSnapIds.add(snap.id);
        if (snap.driveFileId.isNotEmpty) {
          pendingRemoteDeletes.add(
            PendingRemoteDeleteItem(
              driveFileId: snap.driveFileId,
              planId: plan.id,
              planName: plan.name,
              label: '${snap.id}.snap',
            ),
          );
        }
        try {
          final f = _localSnapshotCacheFile(plan.id, snap.id);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
    catalog.snapshots
      ..clear()
      ..addAll(keptSnaps);

    // 3. Eliminar del índice los bloques huérfanos
    final deadHashes = catalog.chunkIndex.keys
        .where((h) => !liveChunkHashes.contains(h))
        .toList();
    for (final h in deadHashes) {
      catalog.chunkIndex.remove(h);
    }

    // 4. Evaluar utilización por contenedor (Reclamation controlado)
    final liveChunksByPack = <String, List<MapEntry<String, PackChunkLocation>>>{};
    for (final kv in catalog.chunkIndex.entries) {
      liveChunksByPack.putIfAbsent(kv.value.packId, () => []).add(kv);
    }

    final removedPackIds = <String>[];
    final compactedPackIds = <String>[];
    var reclaimedBytes = 0;

    final candidatePacks = <({PackInfo pack, double deadRatio})>[];
    for (final pack in List<PackInfo>.from(catalog.packs.values)) {
      await _yieldUiIfNeeded();
      final liveEntries = liveChunksByPack[pack.packId] ?? const [];
      if (liveEntries.isEmpty) {
        // Contenedor 100 % vacío -> sacarlo ya del catálogo y enviarlo a la cola silenciosa en 2º plano
        pendingRemoteDeletes.add(
          PendingRemoteDeleteItem(
            driveFileId: pack.driveFileId,
            planId: plan.id,
            planName: plan.name,
            label: '${pack.packId}.cucupack',
            sizeBytes: pack.sizeBytes,
          ),
        );
        catalog.packs.remove(pack.packId);
        removedPackIds.add(pack.packId);
        reclaimedBytes += pack.sizeBytes;
      } else {
        final liveBytes = liveEntries.fold<int>(0, (s, e) => s + e.value.storedSize);
        final deadRatio =
            pack.sizeBytes > 0 ? ((pack.sizeBytes - liveBytes) / pack.sizeBytes) : 0.0;
        if (deadRatio >= compactionDeadThreshold) {
          candidatePacks.add((pack: pack, deadRatio: deadRatio));
        }
      }
    }

    // Priorizar los contenedores con mayor espacio desperdiciado y aplicar el límite por ciclo
    candidatePacks.sort((a, b) => b.deadRatio.compareTo(a.deadRatio));
    final limit = maxPacksToCompact ?? candidatePacks.length;
    final packsToCompact = candidatePacks.take(limit).map((e) => e.pack).toList();
    final deferredCount = candidatePacks.length - packsToCompact.length;

    if (packsToCompact.isNotEmpty) {
      _progress = BackupProgress(
        planId: plan.id,
        phase: 'Compactando contenedores (${packsToCompact.length})…',
        processedFiles: 0,
        totalFiles: packsToCompact.length,
        isPaused: _isRunPaused,
      );
      notifyListeners();

      final reader = PackReader(
        backend: backend,
        packs: catalog.packs,
        cacheDir: Directory(p.join(_tempDir.path, 'reclaim_${plan.id}')),
      );
      final writer = PackWriter(
        backend: backend,
        remotePlanPrefix: _remotePlanPrefix(plan),
        tempDir: Directory(p.join(_tempDir.path, 'reclaim_out_${plan.id}')),
        maxPackBytes: maxPackBytes,
        beforeUploadPack: () => _waitIfPaused(null),
      );

      try {
        var oldBytes = 0;
        var compactIdx = 0;
        for (final pack in packsToCompact) {
          await _waitIfPaused(null);
          await _yieldUiIfNeeded();
          compactIdx++;
          _progress = BackupProgress(
            planId: plan.id,
            phase: 'Compactando contenedores ($compactIdx / ${packsToCompact.length})…',
            currentFile: '${pack.packId}.cucupack',
            processedFiles: compactIdx,
            totalFiles: packsToCompact.length,
            isPaused: _isRunPaused,
          );
          notifyListeners();
          final liveEntries = liveChunksByPack[pack.packId] ?? const [];
          for (final kv in liveEntries) {
            await _waitIfPaused(null);
            final rawStored = await reader.readRawStoredChunk(kv.value);
            await writer.appendChunk(
              sha256Hex: kv.key,
              storedPayload: rawStored,
              rawSize: kv.value.rawSize,
              compressed: kv.value.compressed,
              encrypted: kv.value.encrypted,
            );
          }
          await reader.evictPack(pack.packId);
          oldBytes += pack.sizeBytes;
        }
        await writer.flushCurrentPack();

        var newBytes = 0;
        for (final pInfo in writer.uploadedPacks) {
          catalog.packs[pInfo.packId] = pInfo;
          newBytes += pInfo.sizeBytes;
        }
        catalog.chunkIndex.addAll(writer.committedLocations);

        for (final pack in packsToCompact) {
          pendingRemoteDeletes.add(
            PendingRemoteDeleteItem(
              driveFileId: pack.driveFileId,
              planId: plan.id,
              planName: plan.name,
              label: '${pack.packId}.cucupack',
              sizeBytes: pack.sizeBytes,
            ),
          );
          catalog.packs.remove(pack.packId);
          compactedPackIds.add(pack.packId);
        }
        if (oldBytes > newBytes) {
          reclaimedBytes += (oldBytes - newBytes);
        }
      } finally {
        await reader.dispose();
      }
    }

    // 5. Persistir y subir índice y catálogo ANTES de encolar el borrado en segundo plano
    //    (garantiza consistencia atómica incluso si se apaga el equipo a mitad de la limpieza).
    await _saveAndUploadVersionIndex(plan, catalog, versionIndex, backend, secretKey);
    await _uploadCatalog(plan, catalog, backend);

    // 6. Encolar el borrado remoto silencioso en paralelo (no bloquea el resto de funciones).
    _enqueueBackgroundDeletes(pendingRemoteDeletes);

    return RetentionRunResult(
      expiredVersionsCount: removedVersionsCount,
      keptVersionsCount: keptVersionsCount,
      expiredSnapshotIds: expiredSnapIds,
      keptSnapshotIds: catalog.snapshots.map((s) => s.id).toList(),
      removedPackIds: removedPackIds,
      compactedPackIds: compactedPackIds,
      reclaimedBytes: reclaimedBytes,
      deferredCompactionPacks: deferredCount,
    );
  }

  // ---------------------------------------------------------------------------
  // Mantenimiento: listar más antiguos, desactivar por fecha y purga forzada
  // ---------------------------------------------------------------------------

  bool _matchesMaintenanceFilter(
    FileVersionRecord v, {
    String? query,
    DateTime? beforeDate,
    bool? onlyActive,
    Set<String>? versionIds,
  }) {
    if (versionIds != null && !versionIds.contains(v.versionId)) return false;
    if (onlyActive == true && !v.isActive) return false;
    if (onlyActive == false && v.isActive) return false;
    if (beforeDate != null && v.backedUpAt.toUtc().isAfter(beforeDate.toUtc())) {
      return false;
    }
    if (query != null && query.trim().isNotEmpty) {
      if (!v.relativePath.toLowerCase().contains(query.trim().toLowerCase())) {
        return false;
      }
    }
    return true;
  }

  /// Lista todas las versiones de un plan filtradas y ordenadas por **más antiguas primero**
  /// (o por tamaño descendente si [sortBySizeDesc] es true).
  Future<List<FileVersionRecord>> listVersionsForMaintenance(
    String planId, {
    String? query,
    DateTime? beforeDate,
    bool? onlyActive,
    bool sortBySizeDesc = false,
    String? password,
  }) async {
    final plan = planById(planId);
    if (plan == null) return const [];
    final backend = backendProvider();
    if (backend == null) return const [];
    final catalog = await _loadOrInitCatalog(plan, backend);
    final secretKey =
        plan.enableEncryption ? await _resolveKeyForPlan(plan, password: password) : null;
    final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);

    final result = <FileVersionRecord>[];
    for (final list in versionIndex.versionsByPath.values) {
      for (final v in list) {
        if (_matchesMaintenanceFilter(
          v,
          query: query,
          beforeDate: beforeDate,
          onlyActive: onlyActive,
        )) {
          result.add(v);
        }
      }
    }

    if (sortBySizeDesc) {
      result.sort((a, b) => b.size.compareTo(a.size));
    } else {
      result.sort((a, b) => a.backedUpAt.compareTo(b.backedUpAt));
    }
    return result;
  }

  /// Pasa a **INACTIVOS** las versiones activas anteriores a [beforeDate] (o seleccionadas por
  /// [versionIds] / [query]) para que empiece a correr el plazo de retención antes de borrarse.
  Future<int> deactivateVersions(
    String planId, {
    DateTime? beforeDate,
    Set<String>? versionIds,
    String? query,
    DateTime? nowOverride,
    String? password,
  }) async {
    if (_isRunning) {
      throw StateError('Hay otra operación de backup en curso.');
    }
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado: $planId');
    final backend = backendProvider();
    if (backend == null) throw StateError('Google Drive no está conectado.');
    final secretKey =
        plan.enableEncryption ? await _resolveKeyForPlan(plan, password: password) : null;
    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();

    _isRunning = true;
    _activeRunOperationLabel = 'Mantenimiento';
    _progress = BackupProgress(planId: planId, phase: 'Desactivando versiones antiguas…');
    notifyListeners();
    try {
      final catalog = await _loadOrInitCatalog(plan, backend);
      final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);
      final now = (nowOverride ?? DateTime.now()).toUtc();
      var count = 0;

      for (final list in versionIndex.versionsByPath.values) {
        for (var i = 0; i < list.length; i++) {
          final v = list[i];
          if (!v.isActive) continue;
          if (_matchesMaintenanceFilter(
            v,
            query: query,
            beforeDate: beforeDate,
            onlyActive: true,
            versionIds: versionIds,
          )) {
            list[i] = v.copyWith(deactivatedAt: now, deletedInSource: true);
            count++;
          }
        }
      }

      if (count > 0) {
        await _saveAndUploadVersionIndex(plan, catalog, versionIndex, backend, secretKey);
        await _uploadCatalog(plan, catalog, backend);
        await _recordEvent(
          planId: planId,
          planName: plan.name,
          kind: BackupEventKind.deactivate,
          status: BackupEventStatus.success,
          startedAt: startedAt,
          stopwatch: sw,
          summary: '$count versiones activas pasadas a INACTIVAS.',
          filesCount: count,
        );
      }
      return count;
    } catch (e) {
      await _recordEvent(
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.deactivate,
        status: BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Error desactivando versiones.',
        errorDetail: '$e',
      );
      rethrow;
    } finally {
      _activeRunOperationLabel = null;
      _isRunning = false;
      _progress = null;
      notifyListeners();
    }
  }

  /// Fuerza la **eliminación manual inmediata** de las versiones anteriores a [beforeDate]
  /// (o seleccionadas por [versionIds] / [query]) y ejecuta Reclamation inmediato en Drive.
  Future<RetentionRunResult> purgeVersionsNow(
    String planId, {
    DateTime? beforeDate,
    Set<String>? versionIds,
    String? query,
    bool includeActive = false,
    String? password,
  }) async {
    if (_isRunning) {
      throw StateError('Hay otra operación de backup en curso.');
    }
    final plan = planById(planId);
    if (plan == null) throw StateError('Plan no encontrado: $planId');
    final backend = backendProvider();
    if (backend == null) throw StateError('Google Drive no está conectado.');
    final secretKey =
        plan.enableEncryption ? await _resolveKeyForPlan(plan, password: password) : null;
    final startedAt = DateTime.now();
    final sw = Stopwatch()..start();

    _isRunning = true;
    _activeRunOperationLabel = 'Mantenimiento';
    _progress = BackupProgress(planId: planId, phase: 'Eliminando versiones y liberando espacio…');
    notifyListeners();
    try {
      final catalog = await _loadOrInitCatalog(plan, backend);
      final versionIndex = await _loadOrInitVersionIndex(plan, catalog, backend, secretKey);

      var removedCount = 0;
      var keptCount = 0;
      final emptyPaths = <String>[];

      for (final kv in versionIndex.versionsByPath.entries) {
        final list = kv.value;
        final surviving = <FileVersionRecord>[];
        for (final v in list) {
          final matches = _matchesMaintenanceFilter(
            v,
            query: query,
            beforeDate: beforeDate,
            onlyActive: includeActive ? null : false,
            versionIds: versionIds,
          );
          if (matches) {
            removedCount++;
          } else {
            surviving.add(v);
            keptCount++;
          }
        }
        if (surviving.isEmpty) {
          emptyPaths.add(kv.key);
        } else {
          versionIndex.versionsByPath[kv.key] = surviving;
        }
      }
      for (final path in emptyPaths) {
        versionIndex.versionsByPath.remove(path);
      }

      if (removedCount == 0) {
        return RetentionRunResult(
          expiredVersionsCount: 0,
          keptVersionsCount: keptCount,
          expiredSnapshotIds: const [],
          keptSnapshotIds: catalog.snapshots.map((s) => s.id).toList(),
          removedPackIds: const [],
          compactedPackIds: const [],
          reclaimedBytes: 0,
        );
      }

      final res = await _reclaimAndPersist(
        plan: plan,
        catalog: catalog,
        versionIndex: versionIndex,
        backend: backend,
        secretKey: secretKey,
        removedVersionsCount: removedCount,
        keptVersionsCount: keptCount,
        compactionDeadThreshold: 0.30,
        maxPacksToCompact: null,
      );
      await _recordEvent(
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.purge,
        status: BackupEventStatus.success,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Purgadas $removedCount versiones manualmente.',
        filesCount: removedCount,
        savedBytes: res.reclaimedBytes,
      );
      return res;
    } catch (e) {
      await _recordEvent(
        planId: planId,
        planName: plan.name,
        kind: BackupEventKind.purge,
        status: BackupEventStatus.failed,
        startedAt: startedAt,
        stopwatch: sw,
        summary: 'Error en la purga manual.',
        errorDetail: '$e',
      );
      rethrow;
    } finally {
      _activeRunOperationLabel = null;
      _isRunning = false;
      _progress = null;
      notifyListeners();
    }
  }
}

// =============================================================================
// Workers de Isolate para descifrado, descompresión y parseo sin bloquear la UI
// =============================================================================

Future<BackupVersionIndex> _decodeVersionIndexWorker(
  String filePath,
  Uint8List? keyBytes,
) async {
  var raw = await File(filePath).readAsBytes();
  if (keyBytes != null) {
    raw = await BackupCrypto.decryptBytes(raw, SecretKey(keyBytes));
  }
  final jsonStr = utf8.decode(gzip.decode(raw));
  return BackupVersionIndex.fromJson(jsonDecode(jsonStr) as Map<String, dynamic>);
}

Future<List<SnapshotFileEntry>> _extractFoldersFromSnapshotWorker(
  String filePath,
  Uint8List? keyBytes,
) async {
  var raw = await File(filePath).readAsBytes();
  if (keyBytes != null) {
    raw = await BackupCrypto.decryptBytes(raw, SecretKey(keyBytes));
  }
  final jsonStr = utf8.decode(gzip.decode(raw));
  final decoded = jsonDecode(jsonStr) as Map<String, dynamic>;
  final rawEntries = decoded['entries'] as List<dynamic>? ?? const [];
  final folders = <SnapshotFileEntry>[];
  for (final item in rawEntries) {
    final m = item as Map<String, dynamic>;
    if ((m['d'] as int? ?? 0) == 1) {
      folders.add(SnapshotFileEntry.fromJson(m));
    }
  }
  return folders;
}

Future<List<SnapshotFileEntry>> _decodeFullSnapshotEntriesWorker(
  String filePath,
  Uint8List? keyBytes,
) async {
  var raw = await File(filePath).readAsBytes();
  if (keyBytes != null) {
    raw = await BackupCrypto.decryptBytes(raw, SecretKey(keyBytes));
  }
  final jsonStr = utf8.decode(gzip.decode(raw));
  final parsed = BackupSnapshot.fromJson(jsonDecode(jsonStr) as Map<String, dynamic>);
  return parsed.entries;
}

Future<void> _runEncodeCatalogInIsolate(
  BackupCatalog catalog,
  String targetPath,
) =>
    Isolate.run(() => _encodeAndWriteCatalogWorker(catalog, targetPath));

Future<void> _runEncodeVersionIndexInIsolate(
  BackupVersionIndex versionIndex,
  Uint8List? keyBytes,
  String targetPath,
) =>
    Isolate.run(() => _encodeAndWriteVersionIndexWorker(versionIndex, keyBytes, targetPath));

Future<void> _runEncodeSnapshotInIsolate(
  BackupSnapshot snapshot,
  Uint8List? keyBytes,
  String targetPath,
) =>
    Isolate.run(() => _encodeAndWriteSnapshotWorker(snapshot, keyBytes, targetPath));

Future<BackupVersionIndex> _runDecodeVersionIndexInIsolate(
  String filePath,
  Uint8List? keyBytes,
) =>
    Isolate.run(() => _decodeVersionIndexWorker(filePath, keyBytes));

Future<List<SnapshotFileEntry>> _runExtractFoldersFromSnapshotInIsolate(
  String snapPath,
  Uint8List? keyBytes,
) =>
    Isolate.run(() => _extractFoldersFromSnapshotWorker(snapPath, keyBytes));

Future<List<SnapshotFileEntry>> _runDecodeFullSnapshotEntriesInIsolate(
  String snapPath,
  Uint8List? keyBytes,
) =>
    Isolate.run(() => _decodeFullSnapshotEntriesWorker(snapPath, keyBytes));

Future<void> _encodeAndWriteCatalogWorker(
  BackupCatalog catalog,
  String targetPath,
) async {
  final gz = gzip.encode(utf8.encode(catalog.encodeJson()));
  final tmp = File('$targetPath.tmp');
  await tmp.writeAsBytes(gz, flush: true);
  await tmp.rename(targetPath);
}

Future<void> _encodeAndWriteVersionIndexWorker(
  BackupVersionIndex versionIndex,
  Uint8List? keyBytes,
  String targetPath,
) async {
  final gz = Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(versionIndex.toJson()))));
  final payload = keyBytes != null ? await BackupCrypto.encryptBytes(gz, SecretKey(keyBytes)) : gz;
  final tmp = File('$targetPath.tmp');
  await tmp.writeAsBytes(payload, flush: true);
  await tmp.rename(targetPath);
}

Future<void> _encodeAndWriteSnapshotWorker(
  BackupSnapshot snapshot,
  Uint8List? keyBytes,
  String targetPath,
) async {
  final snapGz = Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(snapshot.toJson()))));
  final payload =
      keyBytes != null ? await BackupCrypto.encryptBytes(snapGz, SecretKey(keyBytes)) : snapGz;
  final tmp = File('$targetPath.tmp');
  await tmp.writeAsBytes(payload, flush: true);
  await tmp.rename(targetPath);
}
