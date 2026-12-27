// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 Robert Eduardo Murillo Orellana

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;

import 'backup/backup_crypto.dart';
import 'backup/backup_models.dart';
import 'backup/chunker.dart';
import 'vault/vault_crypto.dart';

/// Progreso en vivo durante una recuperación offline (Bóveda o Backups).
class OfflineRecoveryProgress {
  const OfflineRecoveryProgress({
    required this.phase,
    required this.processedFiles,
    required this.totalFiles,
    required this.processedBytes,
    required this.totalBytes,
    this.currentItem,
  });

  final String phase;
  final int processedFiles;
  final int totalFiles;
  final int processedBytes;
  final int totalBytes;
  final String? currentItem;

  double get fraction {
    if (totalBytes > 0) return (processedBytes / totalBytes).clamp(0.0, 1.0);
    if (totalFiles > 0) return (processedFiles / totalFiles).clamp(0.0, 1.0);
    return 0;
  }
}

/// Sanitiza una ruta relativa para impedir path traversal (`..` o rutas absolutas).
String? _sanitizeRelativePath(String rawPath) {
  final normalized = rawPath.replaceAll(r'\', '/').trim();
  if (normalized.isEmpty) return null;
  final parts = normalized.split('/').where((s) => s.isNotEmpty && s != '.').toList();
  if (parts.isEmpty) return null;
  for (final seg in parts) {
    if (seg == '..' || seg.contains('\u0000')) return null;
  }
  return p.joinAll(parts);
}

String? _sanitizeSingleSegment(String segment) {
  final trimmed = segment.trim();
  if (trimmed.isEmpty ||
      trimmed == '.' ||
      trimmed == '..' ||
      trimmed.contains('/') ||
      trimmed.contains(r'\') ||
      trimmed.contains('\u0000')) {
    return null;
  }
  return trimmed;
}

/// Normaliza el nombre de carpeta eliminando el sufijo que añade Google Drive
/// al dividir descargas grandes en varios ZIP (ej. `Carpeta-20261227T230403Z-1-002` -> `Carpeta`).
final RegExp _kDriveSplitSuffix = RegExp(r'-\d{8}T\d{6}Z-\d+-\d+$');

String _stripDriveSplitSuffix(String folderName) {
  return folderName.replaceFirst(_kDriveSplitSuffix, '').trim();
}

// =============================================================================
// 1. RECUPERACIÓN OFFLINE DE BÓVEDA CIFRADA (sin Google Drive API)
// =============================================================================

/// Información detectada de una Bóveda descargada manualmente (Google Drive web / Takeout).
/// Soporta automáticamente descargas divididas en varios ZIP (`-001`, `-002`, …).
class OfflineVaultInfo {
  const OfflineVaultInfo({
    required this.vaultRootDir,
    required this.vaultRootDirs,
    required this.manifest,
    required this.encryptedFilesCount,
    required this.encryptedFoldersCount,
    required this.totalEncryptedBytes,
  });

  final Directory vaultRootDir;

  /// Todas las carpetas raíz de la Bóveda detectadas (1 en descargas simples, varias
  /// si Google Drive o Takeout dividió la descarga en múltiples ZIP).
  final List<Directory> vaultRootDirs;
  final VaultManifest manifest;
  final int encryptedFilesCount;
  final int encryptedFoldersCount;
  final int totalEncryptedBytes;

  int get mergedPartsCount => vaultRootDirs.length;
}

/// Resultado de descifrar una Bóveda localmente sin conexión a Google Drive API.
class OfflineVaultRecoveryResult {
  const OfflineVaultRecoveryResult({
    required this.destinationDir,
    required this.decryptedFiles,
    required this.decryptedFolders,
    required this.decryptedBytes,
    required this.warnings,
    required this.duration,
  });

  final Directory destinationDir;
  final int decryptedFiles;
  final int decryptedFolders;
  final int decryptedBytes;
  final List<String> warnings;
  final Duration duration;
}

/// Motor de recuperación 100 % offline para la **Bóveda cifrada** (`CucuDrive Bóveda`).
///
/// Funciona directamente sobre cualquier carpeta descargada manualmente desde
/// `drive.google.com` o **Google Takeout**, incluyendo descargas divididas en
/// múltiples ZIP (`-001`, `-002`, …), sin necesidad de credenciales OAuth ni
/// acceso a Google Drive API.
class OfflineVaultRecovery {
  OfflineVaultRecovery._();

  static const int _maxDiscoveryDepth = 6;

  /// Busca `cucuvault.json` en [selectedDir] o en sus subcarpetas y unifica automáticamente
  /// las partes divididas de la misma Bóveda (p. ej. `-001`, `-002`, … descomprimidos en la misma carpeta).
  static Future<OfflineVaultInfo?> discoverAndInspect(Directory selectedDir) async {
    if (!await selectedDir.exists()) return null;

    final vaultRoot = await _findVaultRootDir(selectedDir, depth: 0);
    if (vaultRoot == null) return null;

    final manifestFile = File(p.join(vaultRoot.path, VaultManifest.fileName));
    final raw = jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final manifest = VaultManifest.fromJson(raw);

    // Detectar partes hermanas de una descarga dividida en varios ZIP
    final baseNameKey = _stripDriveSplitSuffix(p.basename(vaultRoot.path)).toLowerCase();
    final allRoots = <Directory>[vaultRoot];
    final seenPaths = <String>{p.canonicalize(vaultRoot.path)};

    await _collectSiblingVaultRoots(
      selectedDir,
      targetBaseNameLower: baseNameKey,
      seenPaths: seenPaths,
      out: allRoots,
      depth: 0,
    );

    var filesCount = 0;
    final uniqueEncryptedFolders = <String>{};
    var totalBytes = 0;

    for (final root in allRoots) {
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        final base = p.basename(entity.path);
        if (base == VaultManifest.fileName || !base.endsWith(VaultCrypto.encryptedNameSuffix)) {
          continue;
        }
        if (entity is Directory) {
          uniqueEncryptedFolders.add(p.relative(entity.path, from: root.path));
        } else if (entity is File) {
          filesCount++;
          try {
            totalBytes += await entity.length();
          } catch (_) {}
        }
      }
    }

    return OfflineVaultInfo(
      vaultRootDir: vaultRoot,
      vaultRootDirs: allRoots,
      manifest: manifest,
      encryptedFilesCount: filesCount,
      encryptedFoldersCount: uniqueEncryptedFolders.length,
      totalEncryptedBytes: totalBytes,
    );
  }

  /// Comprueba si [selectedDir] contiene archivos `.cv` cifrados de la Bóveda pero falta
  /// `cucuvault.json` (típico cuando solo se descargó la parte `-002.zip` de Google Drive).
  static Future<bool> hasPartialVaultParts(Directory selectedDir) async {
    if (!await selectedDir.exists()) return false;
    try {
      await for (final entity in selectedDir.list(recursive: true, followLinks: false)) {
        final base = p.basename(entity.path);
        if (base.endsWith(VaultCrypto.encryptedNameSuffix)) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  static Future<Directory?> _findVaultRootDir(Directory dir, {required int depth}) async {
    final directManifest = File(p.join(dir.path, VaultManifest.fileName));
    if (await directManifest.exists()) return dir;
    if (depth >= _maxDiscoveryDepth) return null;

    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is Directory) {
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;
          final found = await _findVaultRootDir(entity, depth: depth + 1);
          if (found != null) return found;
        }
      }
    } catch (_) {}
    return null;
  }

  static Future<void> _collectSiblingVaultRoots(
    Directory dir, {
    required String targetBaseNameLower,
    required Set<String> seenPaths,
    required List<Directory> out,
    required int depth,
  }) async {
    final canonical = p.canonicalize(dir.path);
    final strippedLower = _stripDriveSplitSuffix(p.basename(dir.path)).toLowerCase();
    if (!seenPaths.contains(canonical) && strippedLower == targetBaseNameLower) {
      if (await _hasDirectVaultEntries(dir)) {
        seenPaths.add(canonical);
        out.add(dir);
        return;
      }
    }
    if (depth >= _maxDiscoveryDepth) return;

    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is Directory) {
          final name = p.basename(entity.path);
          if (name.startsWith('.') || name.endsWith(VaultCrypto.encryptedNameSuffix)) continue;
          await _collectSiblingVaultRoots(
            entity,
            targetBaseNameLower: targetBaseNameLower,
            seenPaths: seenPaths,
            out: out,
            depth: depth + 1,
          );
        }
      }
    } catch (_) {}
  }

  static Future<bool> _hasDirectVaultEntries(Directory dir) async {
    try {
      await for (final entity in dir.list(followLinks: false)) {
        final base = p.basename(entity.path);
        if (base == VaultManifest.fileName || base.endsWith(VaultCrypto.encryptedNameSuffix)) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// Descifra completamente [vaultInfo] (incluyendo todas las partes divididas unificadas)
  /// hacia [destinationDir] usando la [password] o la [recoveryKey] del usuario.
  static Future<OfflineVaultRecoveryResult> recoverToDirectory({
    required OfflineVaultInfo vaultInfo,
    required Directory destinationDir,
    String? password,
    String? recoveryKey,
    void Function(OfflineRecoveryProgress progress)? onProgress,
  }) async {
    final sw = Stopwatch()..start();

    onProgress?.call(
      OfflineRecoveryProgress(
        phase: 'Verificando clave de la Bóveda…',
        processedFiles: 0,
        totalFiles: vaultInfo.encryptedFilesCount,
        processedBytes: 0,
        totalBytes: vaultInfo.totalEncryptedBytes,
      ),
    );

    final VaultMasterKey masterKey;
    if (recoveryKey != null && recoveryKey.trim().isNotEmpty) {
      masterKey = await VaultCrypto.unlockWithRecoveryKey(
        manifest: vaultInfo.manifest,
        recoveryKey: recoveryKey.trim(),
      );
    } else if (password != null && password.isNotEmpty) {
      masterKey = await VaultCrypto.unlockWithPassword(
        manifest: vaultInfo.manifest,
        password: password,
      );
    } else {
      throw const VaultCryptoException(
        'Introduce la contraseña de la Bóveda o tu clave de recuperación.',
      );
    }

    try {
      await destinationDir.create(recursive: true);

      var decryptedFiles = 0;
      final createdFolders = <String>{};
      var decryptedBytes = 0;
      var processedEncryptedBytes = 0;
      final warnings = <String>[];

      Future<void> walkDir(Directory encDir, Directory plainDir) async {
        final children = await encDir.list(followLinks: false).toList();
        children.sort((a, b) => a.path.compareTo(b.path));

        for (final entity in children) {
          final encName = p.basename(entity.path);
          if (encName == VaultManifest.fileName || encName.startsWith('.')) {
            continue;
          }
          if (!encName.endsWith(VaultCrypto.encryptedNameSuffix)) {
            continue;
          }

          final plainNameRaw = await VaultCrypto.decryptSegment(
            masterKey: masterKey,
            encryptedName: encName,
          );
          final plainName = plainNameRaw != null ? _sanitizeSingleSegment(plainNameRaw) : null;
          if (plainName == null) {
            warnings.add('Nombre cifrado inválido o no perteneciente a esta bóveda: $encName');
            continue;
          }

          if (entity is Directory) {
            final targetSubDir = Directory(p.join(plainDir.path, plainName));
            await targetSubDir.create(recursive: true);
            createdFolders.add(p.relative(targetSubDir.path, from: destinationDir.path));
            await walkDir(entity, targetSubDir);
          } else if (entity is File) {
            final encSize = await entity.length();
            final targetFile = File(p.join(plainDir.path, plainName));
            final relDisplay = p.relative(targetFile.path, from: destinationDir.path);

            onProgress?.call(
              OfflineRecoveryProgress(
                phase: 'Descifrando archivos de la Bóveda…',
                processedFiles: decryptedFiles,
                totalFiles: vaultInfo.encryptedFilesCount,
                processedBytes: processedEncryptedBytes,
                totalBytes: vaultInfo.totalEncryptedBytes,
                currentItem: relDisplay,
              ),
            );

            final res = await VaultCrypto.decryptFile(
              sourceFile: entity,
              destFile: targetFile,
              masterKey: masterKey,
            );
            decryptedFiles++;
            decryptedBytes += res.plainSize;
            processedEncryptedBytes += encSize;

            onProgress?.call(
              OfflineRecoveryProgress(
                phase: 'Descifrando archivos de la Bóveda…',
                processedFiles: decryptedFiles,
                totalFiles: vaultInfo.encryptedFilesCount,
                processedBytes: processedEncryptedBytes,
                totalBytes: vaultInfo.totalEncryptedBytes,
                currentItem: relDisplay,
              ),
            );
          }
        }
      }

      for (final root in vaultInfo.vaultRootDirs) {
        await walkDir(root, destinationDir);
      }
      sw.stop();

      return OfflineVaultRecoveryResult(
        destinationDir: destinationDir,
        decryptedFiles: decryptedFiles,
        decryptedFolders: createdFolders.length,
        decryptedBytes: decryptedBytes,
        warnings: warnings,
        duration: sw.elapsed,
      );
    } finally {
      masterKey.zeroize();
    }
  }
}

// =============================================================================
// 2. RECUPERACIÓN OFFLINE DE BACKUPS VERSIONADOS (sin Google Drive API)
// =============================================================================

/// Plan de backup detectado en una carpeta local (descarga manual de Drive / Google Takeout).
/// Soporta automáticamente la fusión de partes divididas en varios ZIP (`-001`, `-002`, …).
class OfflineBackupPlanInfo {
  const OfflineBackupPlanInfo({
    required this.planDir,
    required this.sourceDirs,
    required this.planId,
    required this.planName,
    required this.deviceName,
    required this.encrypted,
    required this.catalog,
    required this.snapshotFiles,
    required this.packFiles,
    required this.missingPackIds,
    this.encryptionSaltBase64,
    this.encryptionVerifierBase64,
  });

  final Directory planDir;

  /// Todas las carpetas de este plan unificadas (1 en descargas simples, varias si
  /// Google Drive o Takeout dividió la descarga en múltiples archivos ZIP).
  final List<Directory> sourceDirs;
  final String planId;
  final String planName;
  final String deviceName;
  final bool encrypted;
  final BackupCatalog catalog;

  /// Mapa `snapshotId -> File (.snap)` reunido entre todas las partes unificadas.
  final Map<String, File> snapshotFiles;

  /// Mapa `packId -> File (.cucupack)` reunido entre todas las partes unificadas.
  final Map<String, File> packFiles;
  final List<String> missingPackIds;
  final String? encryptionSaltBase64;
  final String? encryptionVerifierBase64;

  Set<String> get availableSnapshotIds => snapshotFiles.keys.toSet();
  int get availablePackCount => packFiles.length;
  int get mergedPartsCount => sourceDirs.length;

  /// Snapshots ordenados del más reciente al más antiguo que tienen archivo `.snap` local.
  List<BackupSnapshotSummary> get restorableSnapshots {
    final list = catalog.snapshots
        .where((s) => snapshotFiles.containsKey(s.id))
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }
}

/// Resultado de restaurar un backup localmente sin conexión a Google Drive API.
class OfflineBackupRecoveryResult {
  const OfflineBackupRecoveryResult({
    required this.destinationDir,
    required this.planName,
    required this.snapshotId,
    required this.restoredFiles,
    required this.restoredFolders,
    required this.restoredBytes,
    required this.warnings,
    required this.duration,
  });

  final Directory destinationDir;
  final String planName;
  final String snapshotId;
  final int restoredFiles;
  final int restoredFolders;
  final int restoredBytes;
  final List<String> warnings;
  final Duration duration;
}

/// Motor de recuperación 100 % offline para **Backups de CucuDrive** (`CucuDrive Backups`).
///
/// Lee directamente `plan.json`, `catalog.json.gz`, `snapshots/<id>.snap` y
/// `packs/<packId>.cucupack` desde una carpeta local descargada de Google Drive o
/// Google Takeout (unificando automáticamente descargas divididas en `-001`, `-002`, …),
/// sin usar `driveFileId` ni la API de Google Drive.
class OfflineBackupRecovery {
  OfflineBackupRecovery._();

  static const int _maxDiscoveryDepth = 6;

  /// Descubre todos los planes de backup válidos dentro de [selectedDir] (ya sea la carpeta
  /// de un plan concreto, `CucuDrive Backups`, una carpeta con partes ZIP `-001`/`-002`
  /// descomprimidas juntas, o la raíz de un archivo de Google Takeout).
  static Future<List<OfflineBackupPlanInfo>> discoverPlans(Directory selectedDir) async {
    if (!await selectedDir.exists()) return const [];

    final candidateDirs = <Directory>[];
    await _collectCandidatePlanDirs(selectedDir, candidateDirs, depth: 0);

    // Agrupar fragmentos del mismo plan (p. ej. plan_xxx en -001 y -002) por nombre normalizado
    final groups = <String, List<Directory>>{};
    for (final dir in candidateDirs) {
      final key = _stripDriveSplitSuffix(p.basename(dir.path)).toLowerCase();
      groups.putIfAbsent(key, () => <Directory>[]).add(dir);
    }

    final results = <OfflineBackupPlanInfo>[];
    for (final dirs in groups.values) {
      final info = await _inspectMergedPlanDirs(dirs);
      if (info != null) results.add(info);
    }

    results.sort((a, b) => a.planName.toLowerCase().compareTo(b.planName.toLowerCase()));
    return results;
  }

  /// Comprueba si [selectedDir] contiene fragmentos de backup (`packs/*.cucupack`,
  /// `snapshots/*.snap`, `versions.idx` o `plan.json`) pero le falta `catalog.json.gz`
  /// (caso típico cuando solo se descargó una parte como `-002.zip` de Google Drive).
  static Future<bool> hasPartialBackupParts(Directory selectedDir) async {
    if (!await selectedDir.exists()) return false;
    final candidates = <Directory>[];
    await _collectCandidatePlanDirs(selectedDir, candidates, depth: 0);
    for (final dir in candidates) {
      if (!await File(p.join(dir.path, 'catalog.json.gz')).exists()) {
        return true;
      }
    }
    return false;
  }

  static Future<bool> _isCandidatePlanDir(Directory dir) async {
    if (await File(p.join(dir.path, 'catalog.json.gz')).exists()) return true;
    if (await File(p.join(dir.path, 'plan.json')).exists()) return true;
    if (await File(p.join(dir.path, 'versions.idx')).exists()) return true;

    final packsDir = Directory(p.join(dir.path, 'packs'));
    if (await packsDir.exists()) {
      try {
        await for (final e in packsDir.list(followLinks: false)) {
          if (e is File && e.path.endsWith('.cucupack')) return true;
        }
      } catch (_) {}
    }

    final snapsDir = Directory(p.join(dir.path, 'snapshots'));
    if (await snapsDir.exists()) {
      try {
        await for (final e in snapsDir.list(followLinks: false)) {
          if (e is File && e.path.endsWith('.snap')) return true;
        }
      } catch (_) {}
    }
    return false;
  }

  static Future<void> _collectCandidatePlanDirs(
    Directory dir,
    List<Directory> out, {
    required int depth,
  }) async {
    if (await _isCandidatePlanDir(dir)) {
      out.add(dir);
      return;
    }
    if (depth >= _maxDiscoveryDepth) return;

    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is Directory) {
          final name = p.basename(entity.path);
          if (name.startsWith('.')) continue;
          await _collectCandidatePlanDirs(entity, out, depth: depth + 1);
        }
      }
    } catch (_) {}
  }

  static Future<OfflineBackupPlanInfo?> _inspectMergedPlanDirs(List<Directory> dirs) async {
    Directory? primaryCatalogDir;
    File? catalogFile;
    File? planManifestFile;

    for (final dir in dirs) {
      final cf = File(p.join(dir.path, 'catalog.json.gz'));
      if (catalogFile == null && await cf.exists()) {
        catalogFile = cf;
        primaryCatalogDir = dir;
      }
      final pf = File(p.join(dir.path, 'plan.json'));
      if (planManifestFile == null && await pf.exists()) {
        planManifestFile = pf;
      }
    }

    if (catalogFile == null || primaryCatalogDir == null) {
      return null;
    }

    try {
      final catalogGz = await catalogFile.readAsBytes();
      final catalogJson =
          jsonDecode(utf8.decode(gzip.decode(catalogGz))) as Map<String, dynamic>;
      final catalog = BackupCatalog.fromJson(catalogJson);

      String planId = catalog.planId.isNotEmpty
          ? catalog.planId
          : _stripDriveSplitSuffix(p.basename(primaryCatalogDir.path));
      String planName = planId;
      String deviceName = _stripDriveSplitSuffix(p.basename(primaryCatalogDir.parent.path));
      bool encrypted = catalog.snapshots.any((s) => s.encrypted);
      String? salt;
      String? verifier;

      if (planManifestFile != null) {
        try {
          final manifestRaw =
              jsonDecode(await planManifestFile.readAsString()) as Map<String, dynamic>;
          final planMap = manifestRaw['plan'] is Map<String, dynamic>
              ? manifestRaw['plan'] as Map<String, dynamic>
              : manifestRaw;
          final parsedPlan = BackupPlan.fromJson(planMap);
          if (parsedPlan.id.isNotEmpty) planId = parsedPlan.id;
          if (parsedPlan.name.isNotEmpty) planName = parsedPlan.name;
          final rawDev =
              (manifestRaw['deviceName'] as String?) ?? parsedPlan.deviceName ?? deviceName;
          if (rawDev.trim().isNotEmpty) deviceName = rawDev.trim();
          encrypted = parsedPlan.enableEncryption || encrypted;
          salt = parsedPlan.encryptionSaltBase64;
          verifier = parsedPlan.encryptionVerifierBase64;
        } catch (_) {}
      }

      // Unificar todos los snapshots/*.snap y packs/*.cucupack de todas las partes ZIP
      final snapshotFiles = <String, File>{};
      final packFiles = <String, File>{};

      for (final dir in dirs) {
        final snapsDir = Directory(p.join(dir.path, 'snapshots'));
        if (await snapsDir.exists()) {
          await for (final entity in snapsDir.list(followLinks: false)) {
            if (entity is File && entity.path.endsWith('.snap')) {
              final base = p.basename(entity.path);
              final snapId = base.substring(0, base.length - '.snap'.length);
              snapshotFiles.putIfAbsent(snapId, () => entity);
            }
          }
        }

        final packsDir = Directory(p.join(dir.path, 'packs'));
        if (await packsDir.exists()) {
          await for (final entity in packsDir.list(followLinks: false)) {
            if (entity is File && entity.path.endsWith('.cucupack')) {
              final base = p.basename(entity.path);
              final packId = base.substring(0, base.length - '.cucupack'.length);
              packFiles.putIfAbsent(packId, () => entity);
            }
          }
        }
      }

      final missingPackIds = <String>[
        for (final packId in catalog.packs.keys)
          if (!packFiles.containsKey(packId)) packId,
      ];

      return OfflineBackupPlanInfo(
        planDir: primaryCatalogDir,
        sourceDirs: dirs,
        planId: planId,
        planName: planName,
        deviceName: deviceName,
        encrypted: encrypted,
        catalog: catalog,
        snapshotFiles: snapshotFiles,
        packFiles: packFiles,
        missingPackIds: missingPackIds,
        encryptionSaltBase64: salt,
        encryptionVerifierBase64: verifier,
      );
    } catch (_) {
      return null;
    }
  }

  /// Restaura un punto temporal ([snapshotId]) de [planInfo] hacia [destinationDir]
  /// leyendo directamente los `.cucupack` locales (incluyendo múltiples partes ZIP unificadas),
  /// verificando SHA-256 y descifrando con AES-256-GCM si el plan está cifrado.
  static Future<OfflineBackupRecoveryResult> restoreSnapshot({
    required OfflineBackupPlanInfo planInfo,
    required String snapshotId,
    required Directory destinationDir,
    String? password,
    void Function(OfflineRecoveryProgress progress)? onProgress,
  }) async {
    final sw = Stopwatch()..start();

    final summary =
        planInfo.catalog.snapshots.where((s) => s.id == snapshotId).firstOrNull;
    if (summary == null) {
      throw StateError('Punto temporal no encontrado en el catálogo: $snapshotId');
    }

    final needsPassword = planInfo.encrypted || summary.encrypted;
    SecretKey? secretKey;
    if (needsPassword) {
      if (password == null || password.isEmpty) {
        throw const BackupDecryptionException(
          'Este backup está cifrado con AES-256. Introduce la contraseña del plan.',
        );
      }
      final salt = planInfo.encryptionSaltBase64;
      if (salt == null || salt.isEmpty) {
        throw const BackupDecryptionException(
          'Falta plan.json (sal de cifrado) en la carpeta del backup para derivar la clave. '
          'Si Google Drive dividió la descarga en varios ZIP, asegúrate de descomprimir también la parte -001.',
        );
      }
      onProgress?.call(
        const OfflineRecoveryProgress(
          phase: 'Verificando contraseña AES-256…',
          processedFiles: 0,
          totalFiles: 0,
          processedBytes: 0,
          totalBytes: 0,
        ),
      );
      if (planInfo.encryptionVerifierBase64 != null &&
          planInfo.encryptionVerifierBase64!.isNotEmpty) {
        secretKey = await BackupCrypto.deriveAndVerifyKey(
          password: password,
          saltBase64: salt,
          verifierBase64: planInfo.encryptionVerifierBase64!,
        );
      } else {
        secretKey = await BackupCrypto.deriveKey(
          password: password,
          saltBase64: salt,
        );
      }
    }

    // 1. Leer y descifrar el archivo `.snap` local
    final snapFile = planInfo.snapshotFiles[snapshotId] ??
        File(p.join(planInfo.planDir.path, 'snapshots', '$snapshotId.snap'));
    if (!await snapFile.exists()) {
      throw StateError('Archivo de snapshot no encontrado en disco: ${snapFile.path}');
    }

    onProgress?.call(
      const OfflineRecoveryProgress(
        phase: 'Leyendo índice de archivos del punto temporal…',
        processedFiles: 0,
        totalFiles: 0,
        processedBytes: 0,
        totalBytes: 0,
      ),
    );

    final rawSnapBytes = await snapFile.readAsBytes();
    final Uint8List snapGzBytes;
    if (summary.encrypted) {
      snapGzBytes = await BackupCrypto.decryptBytes(
        Uint8List.fromList(rawSnapBytes),
        secretKey!,
      );
    } else {
      snapGzBytes = Uint8List.fromList(rawSnapBytes);
    }
    final snapshot = BackupSnapshot.fromJson(
      jsonDecode(utf8.decode(gzip.decode(snapGzBytes))) as Map<String, dynamic>,
    );

    await destinationDir.create(recursive: true);

    final fileEntries = snapshot.entries.where((e) => !e.isFolder && !e.isSymlink).toList();
    final totalFiles = fileEntries.length;
    final totalBytes = fileEntries.fold<int>(0, (sum, e) => sum + e.size);

    var restoredFiles = 0;
    var restoredFolders = 0;
    var restoredBytes = 0;
    final warnings = <String>[];

    final openPacks = <String, RandomAccessFile>{};

    Future<RandomAccessFile> openPack(String packId) async {
      final cached = openPacks[packId];
      if (cached != null) return cached;
      if (openPacks.length >= 16) {
        final oldestKey = openPacks.keys.first;
        final oldest = openPacks.remove(oldestKey);
        await oldest?.close();
      }
      final packFile = planInfo.packFiles[packId] ??
          File(p.join(planInfo.planDir.path, 'packs', '$packId.cucupack'));
      if (!await packFile.exists()) {
        throw StateError(
          'Contenedor de backup no encontrado en disco: packs/$packId.cucupack. '
          'Si Google Drive dividió la descarga en varios ZIP (-001, -002…), descomprime todas las partes en la misma carpeta.',
        );
      }
      final raf = await packFile.open(mode: FileMode.read);
      openPacks[packId] = raf;
      return raf;
    }

    Future<Uint8List> readVerifiedChunkOffline(String expectedSha256, PackChunkLocation loc) async {
      final raf = await openPack(loc.packId);
      await raf.setPosition(loc.offset);
      var data = await raf.read(loc.storedSize);
      if (data.length != loc.storedSize) {
        throw StateError(
          'Lectura truncada en pack ${loc.packId} (offset ${loc.offset}, esperados ${loc.storedSize} B).',
        );
      }
      if (loc.encrypted) {
        if (secretKey == null) {
          throw const BackupDecryptionException('Bloque cifrado pero sin contraseña.');
        }
        data = await BackupCrypto.decryptBytes(data, secretKey);
      }
      if (loc.compressed) {
        data = BackupCompression.decompress(data);
      }
      final actualSha = sha256.convert(data).toString();
      if (actualSha != expectedSha256) {
        throw StateError(
          'Fallo de integridad SHA-256 en bloque $expectedSha256 (obtenido: $actualSha).',
        );
      }
      return data;
    }

    try {
      // 2. Crear carpetas primero
      for (final entry in snapshot.entries) {
        if (!entry.isFolder) continue;
        final safeRel = _sanitizeRelativePath(entry.relativePath);
        if (safeRel == null) {
          warnings.add('Ruta de carpeta omitida por seguridad: ${entry.relativePath}');
          continue;
        }
        await Directory(p.join(destinationDir.path, safeRel)).create(recursive: true);
        restoredFolders++;
      }

      // 3. Restaurar archivos y enlaces simbólicos
      for (final entry in snapshot.entries) {
        if (entry.isFolder) continue;
        final safeRel = _sanitizeRelativePath(entry.relativePath);
        if (safeRel == null) {
          warnings.add('Ruta omitida por seguridad: ${entry.relativePath}');
          continue;
        }

        final targetPath = p.join(destinationDir.path, safeRel);
        if (entry.isSymlink && entry.symlinkTarget != null) {
          try {
            await Directory(p.dirname(targetPath)).create(recursive: true);
            final link = Link(targetPath);
            if (await link.exists()) await link.delete();
            await link.create(entry.symlinkTarget!);
          } catch (e) {
            warnings.add('No se pudo recrear enlace simbólico $safeRel: $e');
          }
          continue;
        }

        onProgress?.call(
          OfflineRecoveryProgress(
            phase: 'Restaurando archivos del backup…',
            processedFiles: restoredFiles,
            totalFiles: totalFiles,
            processedBytes: restoredBytes,
            totalBytes: totalBytes,
            currentItem: entry.relativePath,
          ),
        );

        final targetFile = File(targetPath);
        await targetFile.parent.create(recursive: true);
        final tmpFile = File('${targetFile.path}.cucurec.${DateTime.now().microsecondsSinceEpoch}');
        final sink = tmpFile.openWrite();

        try {
          for (final chunkRef in entry.chunks) {
            final loc = planInfo.catalog.chunkIndex[chunkRef.sha256];
            if (loc == null) {
              throw StateError(
                'Bloque ${chunkRef.sha256} no encontrado en el catálogo para ${entry.relativePath}.',
              );
            }
            final plainChunk = await readVerifiedChunkOffline(chunkRef.sha256, loc);
            sink.add(plainChunk);
          }
          await sink.flush();
          await sink.close();
          if (await targetFile.exists()) {
            await targetFile.delete();
          }
          await tmpFile.rename(targetFile.path);
          try {
            await targetFile.setLastModified(entry.modifiedAt.toLocal());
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

        restoredFiles++;
        restoredBytes += entry.size;

        onProgress?.call(
          OfflineRecoveryProgress(
            phase: 'Restaurando archivos del backup…',
            processedFiles: restoredFiles,
            totalFiles: totalFiles,
            processedBytes: restoredBytes,
            totalBytes: totalBytes,
            currentItem: entry.relativePath,
          ),
        );
      }

      sw.stop();
      return OfflineBackupRecoveryResult(
        destinationDir: destinationDir,
        planName: planInfo.planName,
        snapshotId: snapshotId,
        restoredFiles: restoredFiles,
        restoredFolders: restoredFolders,
        restoredBytes: restoredBytes,
        warnings: warnings,
        duration: sw.elapsed,
      );
    } finally {
      for (final raf in openPacks.values) {
        try {
          await raf.close();
        } catch (_) {}
      }
      openPacks.clear();
    }
  }
}
