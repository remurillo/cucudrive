import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'backup_models.dart';

/// Estado operativo del diario de cambios (Journal) de un plan de backup.
enum BackupJournalStatus {
  /// El plan no tiene activado el modo Journal.
  disabled,

  /// Activado, esperando la próxima copia para anclar la línea base (ej. tras reiniciar el PC).
  pendingBaseline,

  /// Enganchando vigilancia `inotify` durante el escaneo base.
  arming,

  /// Activo y sano: la próxima copia incremental evitará recorrer todo el disco.
  active,

  /// Invalidado automáticamente (límite `inotify`, desbordamiento o error); la próxima copia hará escaneo normal.
  invalidated,
}

/// Instantánea inmutable del estado del Journal para mostrar en la interfaz o registros.
class BackupJournalState {
  const BackupJournalState({
    required this.status,
    this.watchedDirectories = 0,
    this.pendingChanges = 0,
    this.consecutiveJournalRuns = 0,
    this.lastBaselineAt,
    this.reason,
    this.systemMaxWatches,
    this.safeWatchBudget,
    this.watchLimitReached = false,
    this.requiredDirectories,
    this.persistedAcrossRestarts = false,
  });

  final BackupJournalStatus status;
  final int watchedDirectories;
  final int pendingChanges;
  final int consecutiveJournalRuns;
  final DateTime? lastBaselineAt;
  final String? reason;
  final int? systemMaxWatches;
  final int? safeWatchBudget;
  final bool watchLimitReached;
  final int? requiredDirectories;
  final bool persistedAcrossRestarts;

  bool get isReadyForFastRun => status == BackupJournalStatus.active;
}

/// Delta de rutas acumuladas por el Journal desde el último backup.
class BackupJournalDelta {
  const BackupJournalDelta({
    required this.dirtyPaths,
    required this.deletedPaths,
    required this.dirtyDirs,
    required this.knownFolders,
    required this.rootMappings,
  });

  final Set<String> dirtyPaths;
  final Set<String> deletedPaths;
  final Set<String> dirtyDirs;
  final Map<String, SnapshotFileEntry> knownFolders;
  final List<({String sourceRoot, String rootPrefix})> rootMappings;

  bool get isEmpty => dirtyPaths.isEmpty && deletedPaths.isEmpty && dirtyDirs.isEmpty;
}

/// Calcula el prefijo de raíz determinista para cada carpeta origen de un plan.
List<({String sourceRoot, String rootPrefix})> computeBackupRootMappings(
  List<String> sourcePaths,
) {
  final result = <({String sourceRoot, String rootPrefix})>[];
  final usedRootLabels = <String, int>{};
  for (final rawRoot in sourcePaths) {
    final normalized = p.posix.normalize(rawRoot.replaceAll(r'\', '/'));
    final rawBase = p.posix.basename(normalized);
    final baseLabel = (rawBase.isEmpty || rawBase == '/' || rawBase == '.') ? 'root' : rawBase;
    final count = (usedRootLabels[baseLabel] ?? 0) + 1;
    usedRootLabels[baseLabel] = count;
    final rootPrefix = count == 1 ? baseLabel : '${baseLabel}_$count';
    result.add((sourceRoot: rawRoot, rootPrefix: rootPrefix));
  }
  return result;
}

/// Comprueba si una ruta o nombre coincide con los patrones de exclusión del plan.
bool matchesBackupExcludePattern(String relativePath, String name, List<String> patterns) {
  final normRel = relativePath.replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
  final segments = normRel.split('/');
  for (final rawPat in patterns) {
    final pat = rawPat.trim().replaceAll(r'\', '/');
    if (pat.isEmpty) continue;
    if (pat.contains('/')) {
      final cleanPat = pat.replaceAll(RegExp(r'^/+|/+$'), '');
      if (cleanPat.isEmpty) continue;
      if (normRel == cleanPat ||
          normRel.startsWith('$cleanPat/') ||
          normRel.endsWith('/$cleanPat') ||
          normRel.contains('/$cleanPat/')) {
        return true;
      }
    } else if (pat.startsWith('*.')) {
      final suffix = pat.substring(1).toLowerCase();
      if (name.toLowerCase().endsWith(suffix)) return true;
    } else if (pat.endsWith('*')) {
      final prefix = pat.substring(0, pat.length - 1).toLowerCase();
      if (name.toLowerCase().startsWith(prefix)) return true;
    } else {
      if (name == pat || segments.contains(pat)) return true;
    }
  }
  return false;
}

/// Lee el límite `fs.inotify.max_user_watches` del kernel en Linux.
int? readLinuxInotifyMaxUserWatches() {
  if (!Platform.isLinux) return null;
  try {
    final raw = File('/proc/sys/fs/inotify/max_user_watches').readAsStringSync().trim();
    return int.tryParse(raw);
  } catch (_) {
    return null;
  }
}

/// Gestor de diarios de cambios en tiempo real (`inotify`) para acelerar copias incrementales.
///
/// Funciona 100 % en espacio de usuario (sin `root`) con *fallback* automático al escaneo
/// completo si se alcanza el límite `inotify` del kernel o ocurre un desbordamiento de eventos.
///
/// Opcionalmente (`journalPersistAcrossRestarts`), guarda el estado del diario en disco
/// (`<storageDir>/<planId>.json`) para conservar el Journal activo tras reiniciar el equipo
/// sin reescanear todo el árbol.
class BackupJournalManager {
  BackupJournalManager({
    this.storageDir,
    this.onStateChanged,
    this.onLog,
    this.maxWatchesOverride,
    this.reservedSystemWatches = 2048,
    this.maxConsecutiveJournalRuns = defaultMaxConsecutiveJournalRuns,
    this.maxJournalAge = defaultMaxJournalAge,
  }) : _systemMaxWatches = maxWatchesOverride ?? readLinuxInotifyMaxUserWatches();

  static const int defaultMaxConsecutiveJournalRuns = 25;
  static const Duration defaultMaxJournalAge = Duration(days: 7);

  final Directory? storageDir;
  final void Function()? onStateChanged;
  final void Function(String message)? onLog;
  final int? maxWatchesOverride;
  final int reservedSystemWatches;
  final int maxConsecutiveJournalRuns;
  final Duration maxJournalAge;

  final int? _systemMaxWatches;
  final Map<String, _PlanJournal> _journals = {};

  int? get systemMaxWatches => _systemMaxWatches;

  /// Presupuesto seguro de watches para CucuDrive Backups sin agotar el límite del escritorio.
  int? get safeWatchBudget {
    final maxW = _systemMaxWatches;
    if (maxW == null) return null;
    final budget = maxW - reservedSystemWatches;
    return budget < 64 ? 64 : budget;
  }

  int get totalWatchedDirectories =>
      _journals.values.fold<int>(0, (sum, j) => sum + j.watchedCount);

  File? _journalFileForPlan(String planId) {
    final dir = storageDir;
    if (dir == null) return null;
    return File(p.join(dir.path, '$planId.json'));
  }

  /// Restaura en el arranque los diarios persistentes de los planes con
  /// `enableJournal == true && journalPersistAcrossRestarts == true`.
  Future<void> restorePersistedPlans(List<BackupPlan> plans) async {
    var anyChanged = false;
    for (final plan in plans) {
      if (!plan.enableJournal || !plan.journalPersistAcrossRestarts) continue;
      if (plan.lastSnapshotId == null) continue;
      final file = _journalFileForPlan(plan.id);
      if (file == null || !await file.exists()) continue;

      try {
        final raw = await file.readAsString();
        final data = jsonDecode(raw) as Map<String, dynamic>;
        final savedMappings = (data['rootMappings'] as List<dynamic>? ?? const [])
            .map((e) {
              final m = e as Map<String, dynamic>;
              return (
                sourceRoot: m['sourceRoot'] as String? ?? '',
                rootPrefix: m['rootPrefix'] as String? ?? '',
              );
            })
            .toList();
        final expectedMappings = computeBackupRootMappings(plan.sourcePaths);
        if (!_sameMappings(savedMappings, expectedMappings)) {
          await _deleteJournalFile(plan.id);
          continue;
        }
        final savedExcludes = (data['excludePatterns'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList();
        if (!_sameStrings(savedExcludes, plan.excludePatterns)) {
          await _deleteJournalFile(plan.id);
          continue;
        }

        // Comprobar que todas las raíces (carpetas o archivos individuales) siguen disponibles en disco
        var allRootsExist = true;
        var hasFileRoots = false;
        for (final m in expectedMappings) {
          final t = FileSystemEntity.typeSync(m.sourceRoot, followLinks: false);
          if (t == FileSystemEntityType.notFound) {
            allRootsExist = false;
            break;
          }
          if (t != FileSystemEntityType.directory) {
            hasFileRoots = true;
          }
        }
        if (!allRootsExist) continue;

        final knownFolders = <String, SnapshotFileEntry>{};
        for (final rawEntry in (data['knownFolders'] as List<dynamic>? ?? const [])) {
          final entry = SnapshotFileEntry.fromJson(rawEntry as Map<String, dynamic>);
          knownFolders[entry.relativePath] = entry;
        }
        if (knownFolders.isEmpty && !hasFileRoots) continue;

        final j = _PlanJournal(
          planId: plan.id,
          planName: plan.name,
          excludePatterns: List<String>.from(plan.excludePatterns),
          rootMappings: expectedMappings,
          persistAcrossRestarts: true,
          canAllocateWatch: _canAllocateWatch,
          onDirty: () {
            _schedulePersist(plan.id);
            onStateChanged?.call();
          },
          onInvalidated: (reason) {
            onLog?.call('[BACKUP JOURNAL] Diario invalidado en «${plan.name}»: $reason');
            unawaited(_deleteJournalFile(plan.id));
            onStateChanged?.call();
          },
        );
        j.status = BackupJournalStatus.arming;
        j.knownFolders.addAll(knownFolders);
        j.consecutiveJournalRuns = data['consecutiveJournalRuns'] as int? ?? 0;
        j.lastBaselineAt = DateTime.tryParse(data['lastBaselineAt'] as String? ?? '');
        j._dirtyPaths.addAll((data['dirtyPaths'] as List<dynamic>? ?? const []).map((e) => e.toString()));
        j._deletedPaths.addAll((data['deletedPaths'] as List<dynamic>? ?? const []).map((e) => e.toString()));
        j._dirtyDirs.addAll((data['dirtyDirs'] as List<dynamic>? ?? const []).map((e) => e.toString()));

        _journals[plan.id]?.dispose();
        _journals[plan.id] = j;

        // Re-enganchar vigilancia inotify directamente sobre las carpetas conocidas (sin escanear archivos)
        for (final folder in knownFolders.values) {
          if (j.status == BackupJournalStatus.invalidated) break;
          final absDir = _resolveAbsPath(folder.relativePath, expectedMappings);
          if (absDir == null) continue;
          if (!Directory(absDir).existsSync()) {
            j._deletedPaths.add(folder.relativePath);
            continue;
          }
          j.watchSingleDirectory(absDir);
        }
        // También vigilar la carpeta padre de cada archivo/enlace individual raíz
        for (final m in expectedMappings) {
          if (j.status == BackupJournalStatus.invalidated) break;
          final t = FileSystemEntity.typeSync(m.sourceRoot, followLinks: false);
          if (t != FileSystemEntityType.directory && t != FileSystemEntityType.notFound) {
            j.watchSingleDirectory(p.dirname(m.sourceRoot));
          }
        }

        if (j.status == BackupJournalStatus.arming) {
          j.status = BackupJournalStatus.active;
          j.reason = null;
          anyChanged = true;
        }
      } catch (_) {
        await _deleteJournalFile(plan.id);
      }
    }
    if (anyChanged) {
      onStateChanged?.call();
    }
  }

  static String? _resolveAbsPath(
    String relPath,
    List<({String sourceRoot, String rootPrefix})> mappings,
  ) {
    for (final m in mappings) {
      if (relPath == m.rootPrefix) return m.sourceRoot;
      if (relPath.startsWith('${m.rootPrefix}/')) {
        final sub = relPath.substring(m.rootPrefix.length + 1);
        return p.joinAll([m.sourceRoot, ...sub.split('/')]);
      }
    }
    return null;
  }

  static bool _sameMappings(
    List<({String sourceRoot, String rootPrefix})> a,
    List<({String sourceRoot, String rootPrefix})> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].sourceRoot != b[i].sourceRoot || a[i].rootPrefix != b[i].rootPrefix) {
        return false;
      }
    }
    return true;
  }

  static bool _sameStrings(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  BackupJournalState stateForPlan(BackupPlan plan) {
    if (!plan.enableJournal) {
      return BackupJournalState(
        status: BackupJournalStatus.disabled,
        systemMaxWatches: _systemMaxWatches,
        safeWatchBudget: safeWatchBudget,
      );
    }
    final j = _journals[plan.id];
    if (j == null) {
      return BackupJournalState(
        status: BackupJournalStatus.pendingBaseline,
        reason: 'Pendiente de una copia base para anclar el diario.',
        systemMaxWatches: _systemMaxWatches,
        safeWatchBudget: safeWatchBudget,
        persistedAcrossRestarts: plan.journalPersistAcrossRestarts,
      );
    }
    return BackupJournalState(
      status: j.status,
      watchedDirectories: j.watchedCount,
      pendingChanges: j.pendingChangesCount,
      consecutiveJournalRuns: j.consecutiveJournalRuns,
      lastBaselineAt: j.lastBaselineAt,
      reason: j.reason,
      systemMaxWatches: _systemMaxWatches,
      safeWatchBudget: safeWatchBudget,
      watchLimitReached: j.watchLimitReached,
      requiredDirectories: j.requiredDirectories,
      persistedAcrossRestarts: plan.journalPersistAcrossRestarts,
    );
  }

  /// Indica si el plan puede ejecutar una copia incremental ultrarrápida desde el Journal.
  ({bool canUse, String? fallbackReason}) evaluateFastPath(
    BackupPlan plan, {
    DateTime? now,
    bool forceFullScan = false,
  }) {
    if (!plan.enableJournal) {
      return (canUse: false, fallbackReason: null);
    }
    if (forceFullScan) {
      return (
        canUse: false,
        fallbackReason: 'Escaneo completo solicitado manualmente para reconciliar el diario.',
      );
    }
    final j = _journals[plan.id];
    if (j == null || j.status != BackupJournalStatus.active) {
      return (
        canUse: false,
        fallbackReason: j?.reason ?? 'Primera copia de esta sesión (anclando diario).',
      );
    }
    // Si el usuario activó Journal persistente obligado, no imponemos reescaneo periódico automático
    if (!plan.journalPersistAcrossRestarts) {
      if (j.consecutiveJournalRuns >= maxConsecutiveJournalRuns) {
        return (
          canUse: false,
          fallbackReason:
              'Verificación periódica de seguridad tras $maxConsecutiveJournalRuns copias con diario.',
        );
      }
      final baseline = j.lastBaselineAt;
      final checkNow = now ?? DateTime.now();
      if (baseline != null && checkNow.difference(baseline) >= maxJournalAge) {
        return (
          canUse: false,
          fallbackReason:
              'Verificación periódica de seguridad (más de ${maxJournalAge.inDays} días desde el último escaneo completo).',
        );
      }
    }
    // Comprobar que todas las raíces (carpetas o ficheros individuales) siguen existiendo antes de confiar en el diario
    for (final m in j.rootMappings) {
      if (FileSystemEntity.typeSync(m.sourceRoot, followLinks: false) ==
          FileSystemEntityType.notFound) {
        invalidatePlan(plan.id, reason: 'Ruta origen no disponible: ${m.sourceRoot}');
        return (
          canUse: false,
          fallbackReason: 'Ruta origen no disponible: ${m.sourceRoot}',
        );
      }
    }
    return (canUse: true, fallbackReason: null);
  }

  /// Prepara y arma el Journal JUSTO ANTES de iniciar un escaneo base para evitar ventana de carrera.
  void beginBaseline(BackupPlan plan) {
    final existing = _journals.remove(plan.id);
    existing?.dispose();

    if (!plan.enableJournal) {
      unawaited(_deleteJournalFile(plan.id));
      onStateChanged?.call();
      return;
    }

    final mappings = computeBackupRootMappings(plan.sourcePaths);
    final j = _PlanJournal(
      planId: plan.id,
      planName: plan.name,
      excludePatterns: List<String>.from(plan.excludePatterns),
      rootMappings: mappings,
      persistAcrossRestarts: plan.journalPersistAcrossRestarts,
      canAllocateWatch: _canAllocateWatch,
      onDirty: () {
        _schedulePersist(plan.id);
        onStateChanged?.call();
      },
      onInvalidated: (reason) {
        onLog?.call('[BACKUP JOURNAL] Diario invalidado en «${plan.name}»: $reason');
        unawaited(_deleteJournalFile(plan.id));
        onStateChanged?.call();
      },
    );
    j.status = BackupJournalStatus.arming;
    j.reason = 'Anclando vigilancia de carpetas…';
    _journals[plan.id] = j;
    onStateChanged?.call();
  }

  bool _canAllocateWatch() {
    final budget = safeWatchBudget;
    if (budget == null) return true;
    return totalWatchedDirectories < budget;
  }

  /// Engancha `inotify` en un directorio justo antes de listar sus hijos durante el escaneo base.
  void watchDirectoryDuringScan(String planId, String dirPath) {
    final j = _journals[planId];
    if (j == null || j.status != BackupJournalStatus.arming) return;
    j.watchSingleDirectory(dirPath);
  }

  /// Confirma que el escaneo base terminó correctamente y activa el Journal.
  void commitBaseline(
    String planId, {
    required List<SnapshotFileEntry> scannedFolders,
  }) {
    final j = _journals[planId];
    if (j == null) return;
    if (j.status != BackupJournalStatus.arming) {
      // Si se invalidó durante el escaneo por límite inotify, registrar el total real de carpetas.
      if (j.status == BackupJournalStatus.invalidated && j.watchLimitReached) {
        j.requiredDirectories = scannedFolders.length;
        final budgetInfo = safeWatchBudget != null
            ? 'límite seguro: $safeWatchBudget de ${_systemMaxWatches ?? safeWatchBudget}'
            : 'límite del sistema alcanzado';
        j.reason =
            'Límite inotify del sistema alcanzado: el plan tiene ${scannedFolders.length} carpetas ($budgetInfo). Se usará escaneo incremental estándar.';
        onLog?.call('[BACKUP JOURNAL] «${j.planName}»: ${j.reason}');
        onStateChanged?.call();
      }
      return;
    }
    j.knownFolders
      ..clear()
      ..addEntries(scannedFolders.map((f) => MapEntry(f.relativePath, f)));
    j.status = BackupJournalStatus.active;
    j.consecutiveJournalRuns = 0;
    j.lastBaselineAt = DateTime.now();
    j.reason = null;
    if (j.persistAcrossRestarts) {
      _persistNowSync(j);
    }
    onStateChanged?.call();
  }

  /// Extrae atómicamente los cambios acumulados para ejecutar una copia incremental rápida.
  BackupJournalDelta? takeDelta(String planId) {
    final j = _journals[planId];
    if (j == null || j.status != BackupJournalStatus.active) return null;
    final delta = j.takeDelta();
    onStateChanged?.call();
    return delta;
  }

  /// Registra el cierre exitoso de una copia acelerada por Journal.
  void commitJournalRun(
    String planId, {
    required Map<String, SnapshotFileEntry> updatedFolders,
  }) {
    final j = _journals[planId];
    if (j == null || j.status != BackupJournalStatus.active) return;
    j.knownFolders
      ..clear()
      ..addAll(updatedFolders);
    j.consecutiveJournalRuns++;
    if (j.persistAcrossRestarts) {
      _persistNowSync(j);
    }
    onStateChanged?.call();
  }

  /// Invalida el Journal de un plan (libera todos sus watches y fuerza escaneo en la próxima copia).
  void invalidatePlan(String planId, {required String reason}) {
    final j = _journals[planId];
    if (j == null) {
      unawaited(_deleteJournalFile(planId));
      return;
    }
    j.invalidate(reason);
    unawaited(_deleteJournalFile(planId));
    onStateChanged?.call();
  }

  /// Sincroniza el Journal tras editar un plan (desactivado, persistencia o cambio de carpetas/exclusiones).
  void syncPlanConfig(BackupPlan plan) {
    final j = _journals[plan.id];
    if (!plan.enableJournal) {
      if (j != null) {
        j.dispose();
        _journals.remove(plan.id);
      }
      unawaited(_deleteJournalFile(plan.id));
      onStateChanged?.call();
      return;
    }
    if (j != null) {
      final newMappings = computeBackupRootMappings(plan.sourcePaths);
      final sameRoots = _sameMappings(newMappings, j.rootMappings);
      final sameExcludes = _sameStrings(plan.excludePatterns, j.excludePatterns);
      if (!sameRoots || !sameExcludes) {
        j.dispose();
        _journals.remove(plan.id);
        unawaited(_deleteJournalFile(plan.id));
        onStateChanged?.call();
        return;
      }
      if (j.persistAcrossRestarts != plan.journalPersistAcrossRestarts) {
        j.persistAcrossRestarts = plan.journalPersistAcrossRestarts;
        if (j.persistAcrossRestarts && j.status == BackupJournalStatus.active) {
          _persistNowSync(j);
        } else if (!j.persistAcrossRestarts) {
          unawaited(_deleteJournalFile(plan.id));
        }
        onStateChanged?.call();
      }
    } else if (!plan.journalPersistAcrossRestarts) {
      unawaited(_deleteJournalFile(plan.id));
    }
  }

  /// Libera todos los watches y borra el archivo persistido de un plan eliminado.
  void removePlan(String planId) {
    final j = _journals.remove(planId);
    j?.dispose();
    unawaited(_deleteJournalFile(planId));
    onStateChanged?.call();
  }

  void _schedulePersist(String planId) {
    final j = _journals[planId];
    if (j == null || !j.persistAcrossRestarts || j.status != BackupJournalStatus.active) return;
    j.persistTimer?.cancel();
    j.persistTimer = Timer(const Duration(milliseconds: 400), () {
      if (!j._disposed && j.persistAcrossRestarts && j.status == BackupJournalStatus.active) {
        _persistNowSync(j);
      }
    });
  }

  void _persistNowSync(_PlanJournal j) {
    final file = _journalFileForPlan(j.planId);
    if (file == null) return;
    try {
      j.persistTimer?.cancel();
      file.parent.createSync(recursive: true);
      final payload = jsonEncode({
        'version': 1,
        'planId': j.planId,
        'lastBaselineAt': j.lastBaselineAt?.toUtc().toIso8601String(),
        'consecutiveJournalRuns': j.consecutiveJournalRuns,
        'rootMappings': j.rootMappings
            .map((m) => {'sourceRoot': m.sourceRoot, 'rootPrefix': m.rootPrefix})
            .toList(),
        'excludePatterns': j.excludePatterns,
        'knownFolders': j.knownFolders.values.map((f) => f.toJson()).toList(),
        'dirtyPaths': j._dirtyPaths.toList(),
        'deletedPaths': j._deletedPaths.toList(),
        'dirtyDirs': j._dirtyDirs.toList(),
      });
      final tmp = File('${file.path}.tmp');
      tmp.writeAsStringSync(payload, flush: true);
      tmp.renameSync(file.path);
    } catch (_) {}
  }

  Future<void> _deleteJournalFile(String planId) async {
    final file = _journalFileForPlan(planId);
    if (file == null) return;
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// Libera todos los watchers y guarda los diarios persistentes pendientes al cerrar la app.
  void dispose() {
    for (final j in _journals.values) {
      if (j.persistAcrossRestarts && j.status == BackupJournalStatus.active) {
        _persistNowSync(j);
      }
      j.dispose();
    }
    _journals.clear();
  }
}

class _PlanJournal {
  _PlanJournal({
    required this.planId,
    required this.planName,
    required this.excludePatterns,
    required this.rootMappings,
    required this.persistAcrossRestarts,
    required this.canAllocateWatch,
    required this.onDirty,
    required this.onInvalidated,
  });

  final String planId;
  final String planName;
  final List<String> excludePatterns;
  final List<({String sourceRoot, String rootPrefix})> rootMappings;
  bool persistAcrossRestarts;
  final bool Function() canAllocateWatch;
  final void Function() onDirty;
  final void Function(String reason) onInvalidated;

  BackupJournalStatus status = BackupJournalStatus.pendingBaseline;
  String? reason;
  bool watchLimitReached = false;
  int? requiredDirectories;
  int consecutiveJournalRuns = 0;
  DateTime? lastBaselineAt;
  Timer? persistTimer;

  final Map<String, StreamSubscription<FileSystemEvent>> _subs = {};
  final Map<String, SnapshotFileEntry> knownFolders = {};
  Set<String> _dirtyPaths = <String>{};
  Set<String> _deletedPaths = <String>{};
  Set<String> _dirtyDirs = <String>{};
  bool _disposed = false;

  int get watchedCount => _subs.length;
  int get pendingChangesCount => _dirtyPaths.length + _deletedPaths.length + _dirtyDirs.length;

  void watchSingleDirectory(String dirPath) {
    if (_disposed || status == BackupJournalStatus.invalidated) return;
    final normPath = p.normalize(dirPath);
    if (_subs.containsKey(normPath)) return;

    if (!canAllocateWatch()) {
      watchLimitReached = true;
      invalidate(
        'Límite inotify del sistema alcanzado ($watchedCount carpetas vigiladas). Se usará escaneo incremental estándar.',
      );
      return;
    }

    try {
      final dir = Directory(normPath);
      if (!dir.existsSync()) return;
      final sub = dir.watch(recursive: false).listen(
        (event) => _handleEvent(event),
        onError: (Object err) {
          if (_disposed || status == BackupJournalStatus.invalidated) return;
          if (!Directory(normPath).existsSync()) {
            _unwatchDir(normPath);
            return;
          }
          invalidate('Error o desbordamiento en la vigilancia inotify ($err).');
        },
        cancelOnError: false,
      );
      _subs[normPath] = sub;
    } on FileSystemException catch (e) {
      final osCode = e.osError?.errorCode;
      // ENOSPC (28) = max_user_watches agotado; EMFILE (24) = límite de descriptores
      if (osCode == 28 || osCode == 24) {
        watchLimitReached = true;
        invalidate(
          'Límite del kernel para vigilancia de carpetas alcanzado (${e.osError?.message ?? e.message}).',
        );
      } else if (Directory(normPath).existsSync()) {
        invalidate('No se pudo vigilar la carpeta $normPath: ${e.message}');
      }
    } catch (e) {
      invalidate('Error vigilando carpetas: $e');
    }
  }

  void _watchSubtree(String dirPath) {
    if (_disposed || status == BackupJournalStatus.invalidated) return;
    watchSingleDirectory(dirPath);
    if (status == BackupJournalStatus.invalidated) return;
    try {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) return;
      for (final entity in dir.listSync(recursive: false, followLinks: false)) {
        if (_disposed || status == BackupJournalStatus.invalidated) return;
        if (entity is Directory) {
          final rel = _toRelativePath(entity.path);
          if (rel == null) continue;
          if (matchesBackupExcludePattern(rel, p.basename(entity.path), excludePatterns)) {
            continue;
          }
          _watchSubtree(entity.path);
        }
      }
    } catch (_) {}
  }

  void _unwatchDir(String dirPath) {
    final normPath = p.normalize(dirPath);
    _subs.remove(normPath)?.cancel();
    final prefix = '$normPath${Platform.pathSeparator}';
    final nested = _subs.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in nested) {
      _subs.remove(k)?.cancel();
    }
  }

  String? _toRelativePath(String absPath) {
    final norm = p.normalize(absPath);
    for (final m in rootMappings) {
      final rootNorm = p.normalize(m.sourceRoot);
      if (norm == rootNorm) return m.rootPrefix;
      final prefix = '$rootNorm${Platform.pathSeparator}';
      if (norm.startsWith(prefix)) {
        final subRel = p.posix.joinAll(p.split(p.relative(norm, from: rootNorm)));
        return '${m.rootPrefix}/$subRel';
      }
    }
    return null;
  }

  void _handleEvent(FileSystemEvent event) {
    if (_disposed || status == BackupJournalStatus.invalidated) return;
    var changed = false;

    if (event is FileSystemMoveEvent) {
      final srcRel = _toRelativePath(event.path);
      if (srcRel != null &&
          !matchesBackupExcludePattern(srcRel, p.basename(event.path), excludePatterns)) {
        _unwatchDir(event.path);
        _dirtyPaths.remove(srcRel);
        _dirtyDirs.remove(srcRel);
        _deletedPaths.add(srcRel);
        changed = true;
      }

      final dest = event.destination;
      if (dest != null) {
        final destRel = _toRelativePath(dest);
        if (destRel != null &&
            !matchesBackupExcludePattern(destRel, p.basename(dest), excludePatterns)) {
          _deletedPaths.remove(destRel);
          final isDir = event.isDirectory || Directory(dest).existsSync();
          if (isDir) {
            _dirtyDirs.add(destRel);
            _watchSubtree(dest);
          } else {
            _dirtyPaths.add(destRel);
          }
          changed = true;
        }
      }
    } else if (event is FileSystemDeleteEvent) {
      final rel = _toRelativePath(event.path);
      if (rel != null && !matchesBackupExcludePattern(rel, p.basename(event.path), excludePatterns)) {
        _unwatchDir(event.path);
        _dirtyPaths.remove(rel);
        _dirtyDirs.remove(rel);
        _deletedPaths.add(rel);
        changed = true;
      }
    } else if (event is FileSystemCreateEvent) {
      final rel = _toRelativePath(event.path);
      if (rel != null && !matchesBackupExcludePattern(rel, p.basename(event.path), excludePatterns)) {
        _deletedPaths.remove(rel);
        final isDir = event.isDirectory || Directory(event.path).existsSync();
        if (isDir) {
          _dirtyDirs.add(rel);
          _watchSubtree(event.path);
        } else {
          _dirtyPaths.add(rel);
        }
        changed = true;
      }
    } else if (event is FileSystemModifyEvent) {
      final rel = _toRelativePath(event.path);
      if (rel != null && !matchesBackupExcludePattern(rel, p.basename(event.path), excludePatterns)) {
        _deletedPaths.remove(rel);
        if (event.isDirectory) {
          _dirtyDirs.add(rel);
        } else {
          _dirtyPaths.add(rel);
        }
        changed = true;
      }
    }

    if (changed) {
      onDirty();
    }
  }

  BackupJournalDelta takeDelta() {
    final delta = BackupJournalDelta(
      dirtyPaths: _dirtyPaths,
      deletedPaths: _deletedPaths,
      dirtyDirs: _dirtyDirs,
      knownFolders: Map<String, SnapshotFileEntry>.from(knownFolders),
      rootMappings: List<({String sourceRoot, String rootPrefix})>.from(rootMappings),
    );
    _dirtyPaths = <String>{};
    _deletedPaths = <String>{};
    _dirtyDirs = <String>{};
    return delta;
  }

  void invalidate(String why) {
    if (_disposed) return;
    persistTimer?.cancel();
    status = BackupJournalStatus.invalidated;
    reason = why;
    _clearSubs();
    _dirtyPaths.clear();
    _deletedPaths.clear();
    _dirtyDirs.clear();
    onInvalidated(why);
  }

  void _clearSubs() {
    for (final sub in _subs.values) {
      unawaited(sub.cancel());
    }
    _subs.clear();
  }

  void dispose() {
    _disposed = true;
    persistTimer?.cancel();
    _clearSubs();
    knownFolders.clear();
    _dirtyPaths.clear();
    _deletedPaths.clear();
    _dirtyDirs.clear();
  }
}
