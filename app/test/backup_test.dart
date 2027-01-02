import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cucu_drive/backup/backup_audit.dart';
import 'package:cucu_drive/backup/backup_crypto.dart';
import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/backup/backup_journal.dart';
import 'package:cucu_drive/backup/backup_key_store.dart';
import 'package:cucu_drive/backup/backup_models.dart';
import 'package:cucu_drive/backup/chunker.dart';
import 'package:cucu_drive/backup/posix_metadata.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/models.dart';
import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  test('FastCDC resincroniza cortes y deduplica extensiones tras insertar bytes al inicio', () {
    final rng = Random(42);
    final original = Uint8List.fromList(List<int>.generate(1200 * 1024, (_) => rng.nextInt(256)));
    final prefix = Uint8List.fromList(List<int>.generate(512, (i) => i & 0xFF));
    final shifted = Uint8List(prefix.length + original.length)
      ..setRange(0, prefix.length, prefix)
      ..setRange(prefix.length, prefix.length + original.length, original);

    final chunker = FastCdcChunker(
      minSize: 32 * 1024,
      avgSize: 128 * 1024,
      maxSize: 512 * 1024,
    );

    final origChunks = chunker.chunkBytes(original);
    final shiftedChunks = chunker.chunkBytes(shifted);

    expect(origChunks.length, greaterThanOrEqualTo(4));
    final origHashes = origChunks.map((c) => c.sha256Hex).toSet();
    final reused = shiftedChunks.where((c) => origHashes.contains(c.sha256Hex)).length;

    expect(reused, greaterThanOrEqualTo(origChunks.length - 2));
  });

  test('BackupCompression comprime texto eficientemente y omite formatos ya comprimidos', () {
    expect(BackupCompression.shouldAttemptCompression('informe.txt'), isTrue);
    expect(BackupCompression.shouldAttemptCompression('codigo.dart'), isTrue);
    expect(BackupCompression.shouldAttemptCompression('foto.jpg'), isFalse);
    expect(BackupCompression.shouldAttemptCompression('video.MP4'), isFalse);
    expect(BackupCompression.shouldAttemptCompression('archivo.zip'), isFalse);

    final textBytes = Uint8List.fromList(
      List<int>.generate(16384, (i) => 'Linea repetida de backup CucuDrive\n'.codeUnitAt(i % 35)),
    );
    final compText = BackupCompression.compressSmart(textBytes, allowCompression: true);
    expect(compText.compressed, isTrue);
    expect(compText.data.length, lessThan(textBytes.length ~/ 4));
    expect(BackupCompression.decompress(compText.data), equals(textBytes));

    final rng = Random(7);
    final randomBytes = Uint8List.fromList(List<int>.generate(4096, (_) => rng.nextInt(256)));
    final compRandom = BackupCompression.compressSmart(randomBytes, allowCompression: true);
    expect(compRandom.compressed, isFalse);
    expect(compRandom.data, equals(randomBytes));
  });

  test('BackupCrypto cifra y autentica con AES-256-GCM y rechaza contraseñas o bytes manipulados', () async {
    final salt = BackupCrypto.generateSaltBase64();
    final key = await BackupCrypto.deriveKey(
      password: 'mi-clave-segura-2026',
      saltBase64: salt,
      iterationsOverride: 1000,
    );
    final verifier = await BackupCrypto.createVerifier(key);

    final verifiedKey = await BackupCrypto.deriveAndVerifyKey(
      password: 'mi-clave-segura-2026',
      saltBase64: salt,
      verifierBase64: verifier,
      iterationsOverride: 1000,
    );

    final plain = Uint8List.fromList('Datos confidenciales del backup'.codeUnits);
    final cipher = await BackupCrypto.encryptBytes(plain, verifiedKey);
    expect(cipher, isNot(equals(plain)));

    final restored = await BackupCrypto.decryptBytes(cipher, verifiedKey);
    expect(restored, equals(plain));

    await expectLater(
      BackupCrypto.deriveAndVerifyKey(
        password: 'clave-equivocada',
        saltBase64: salt,
        verifierBase64: verifier,
        iterationsOverride: 1000,
      ),
      throwsA(isA<BackupDecryptionException>()),
    );

    final tampered = Uint8List.fromList(cipher);
    tampered[tampered.length ~/ 2] ^= 0xFF;
    await expectLater(
      BackupCrypto.decryptBytes(tampered, verifiedKey),
      throwsA(isA<BackupDecryptionException>()),
    );
  });

  test('Backup FULL inicial, incremental, cifrado AES-256, borrado protegido y restauración temporal', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_e2e_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudSyncDir = Directory(p.join(supportDir.path, 'nube_simulada'));
      final sourceDir = Directory(p.join(tempRoot.path, 'MisDocumentos'));
      await sourceDir.create(recursive: true);

      final docA = File(p.join(sourceDir.path, 'contrato.txt'));
      final docB = File(p.join(sourceDir.path, 'sub', 'borrable.txt'));
      await docB.parent.create(recursive: true);
      final ignoredTmp = File(p.join(sourceDir.path, 'basura.tmp'));

      await docA.writeAsString('Versión 1 del contrato importante ' * 200);
      await docB.writeAsString('Archivo que luego se borrará por accidente ' * 100);
      await ignoredTmp.writeAsString('temporal que debe excluirse');

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudSyncDir);
      final manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-test',
        kdfIterationsOverride: 1000,
      );
      await manager.init(enableScheduler: false);

      final plan = await manager.createPlan(
        name: 'Documentos cifrados',
        sourcePaths: [sourceDir.path],
        enableCompression: true,
        enableDeduplication: true,
        enableEncryption: true,
        encryptionPassword: 'secreto-backup-123',
      );

      // 1. Backup inicial (FULL)
      final snap1 = await manager.runBackup(
        plan.id,
        timestampOverride: DateTime.utc(2026, 11, 1, 10, 0),
      );
      expect(snap1.isFull, isTrue);
      expect(snap1.totalFiles, equals(2));
      expect(snap1.encrypted, isTrue);
      expect(snap1.newStoredBytes, greaterThan(0));
      expect(snap1.compressedSavedBytes, greaterThan(0));

      // Aislamiento: la nube de sincronización normal sigue vacía
      expect(await cloudSyncDir.exists(), isFalse);
      expect(await Directory(p.join(supportDir.path, 'nube_simulada_backups')).exists(), isTrue);

      // 2. Modificar contrato.txt, borrar borrable.txt y crear nuevo.txt
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await docA.writeAsString('Versión 2 actualizada del contrato importante ' * 200);
      await docB.delete();
      final docC = File(p.join(sourceDir.path, 'nuevo.txt'));
      await docC.writeAsString('Contenido nuevo añadido en el incremental');

      // Backup #2 (Incremental)
      final snap2 = await manager.runBackup(
        plan.id,
        timestampOverride: DateTime.utc(2026, 11, 2, 10, 0),
      );
      expect(snap2.isFull, isFalse);
      expect(snap2.totalFiles, equals(2));
      expect(snap2.deletedFilesSincePrev, equals(1));

      // 3. Bloquear el plan y comprobar que una contraseña errónea impide restaurar
      manager.lockPlan(plan.id);
      expect(manager.isPlanUnlocked(plan.id), isFalse);
      final restoreDir1 = Directory(p.join(tempRoot.path, 'restore_v1'));
      await expectLater(
        manager.restoreFromSnapshot(
          planId: plan.id,
          snapshotId: snap1.id,
          targetDirectory: restoreDir1.path,
          password: 'password-incorrecta',
        ),
        throwsA(isA<BackupDecryptionException>()),
      );

      // 4. Restaurar Snapshot #1 (punto temporal anterior) con contraseña correcta
      final res1 = await manager.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap1.id,
        targetDirectory: restoreDir1.path,
        password: 'secreto-backup-123',
      );
      expect(res1.restoredFiles, equals(2));
      final restoredDocA1 = File(p.join(restoreDir1.path, 'MisDocumentos', 'contrato.txt'));
      final restoredDocB1 = File(p.join(restoreDir1.path, 'MisDocumentos', 'sub', 'borrable.txt'));
      expect(await restoredDocA1.readAsString(), equals('Versión 1 del contrato importante ' * 200));
      expect(await restoredDocB1.readAsString(), equals('Archivo que luego se borrará por accidente ' * 100));

      // 5. Restaurar Snapshot #2
      final restoreDir2 = Directory(p.join(tempRoot.path, 'restore_v2'));
      final res2 = await manager.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap2.id,
        targetDirectory: restoreDir2.path,
      );
      expect(res2.restoredFiles, equals(2));
      expect(
        await File(p.join(restoreDir2.path, 'MisDocumentos', 'contrato.txt')).readAsString(),
        equals('Versión 2 actualizada del contrato importante ' * 200),
      );
      expect(
        await File(p.join(restoreDir2.path, 'MisDocumentos', 'nuevo.txt')).readAsString(),
        equals('Contenido nuevo añadido en el incremental'),
      );

      // 6. Catálogo Activo / Inactivo marca borrable.txt como inactivo y contrato.txt con 1 activa + 1 inactiva
      final hist = await manager.listAllHistoricalFiles(plan.id);
      final deletedEntry = hist.firstWhere((f) => f.relativePath.endsWith('borrable.txt'));
      expect(deletedEntry.deletedInLatest, isTrue);
      expect(deletedEntry.latestVersion.isActive, isFalse);
      expect(deletedEntry.latestVersion.deletedInSource, isTrue);

      final versionsA = await manager.listFileVersions(plan.id, 'MisDocumentos/contrato.txt');
      expect(versionsA.length, equals(2));
      expect(versionsA[0].isActive, isTrue);
      expect(versionsA[1].isActive, isFalse);
      expect(versionsA[1].version.deletedInSource, isFalse);

      manager.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Retención Activo/Inactivo: activos nunca caducan y reloj solo cuenta desde inactivación + Reclamation', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_active_inactive_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudSyncDir = Directory(p.join(supportDir.path, 'nube_simulada'));
      final sourceDir = Directory(p.join(tempRoot.path, 'Datos'));
      await sourceDir.create(recursive: true);

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudSyncDir);
      final manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-ret',
        maxPackBytes: 128 * 1024,
      );
      await manager.init(enableScheduler: false);

      // Política personalizada: inactivas 10 días desde inactivación, borrados 10 días desde borrado
      final customPolicy = await manager.createCustomPolicy(
        name: 'Personalizada 10d',
        maxVersionsExists: 5,
        retainExtraDays: 10,
        maxVersionsDeleted: 1,
        retainOnlyDays: 10,
      );

      final plan = await manager.createPlan(
        name: 'Plan Activo Inactivo',
        sourcePaths: [sourceDir.path],
        retentionPolicyId: customPolicy.id,
        enableCompression: false,
      );

      final rng = Random(99);
      final fixedFile = File(p.join(sourceDir.path, 'fijo_siempre_activo.bin'));
      final fixedBytes = List<int>.generate(60 * 1024, (_) => rng.nextInt(256));
      await fixedFile.writeAsBytes(fixedBytes);

      final deletedLater = File(p.join(sourceDir.path, 'se_borrara.bin'));
      await deletedLater.writeAsBytes(List<int>.generate(140 * 1024, (_) => rng.nextInt(256)));

      // Día 0 (1 agosto 2026): FULL inicial con ambos archivos
      await manager.runBackup(
        plan.id,
        timestampOverride: DateTime.utc(2026, 8, 1, 10),
        autoApplyRetention: false,
      );

      // Día +100 (9 noviembre 2026): se borra `se_borrara.bin`, pero `fijo_siempre_activo.bin` sigue en el PC
      await deletedLater.delete();
      await manager.runBackup(
        plan.id,
        timestampOverride: DateTime.utc(2026, 11, 9, 10),
        autoApplyRetention: false,
      );

      // Día +105 (14 noviembre 2026): solo han pasado 5 días desde que `se_borrara.bin` pasó a inactivo (< 10 d)
      // Ambos deben seguir existiendo: el activo nunca caduca y el borrado aún está dentro de sus 10 días
      final resDay5 = await manager.applyRetentionAndReclaim(
        plan.id,
        nowOverride: DateTime.utc(2026, 11, 14, 10),
      );
      expect(resDay5.expiredVersionsCount, equals(0));
      expect((await manager.listFileVersions(plan.id, 'Datos/se_borrara.bin')).length, equals(1));
      expect((await manager.listFileVersions(plan.id, 'Datos/fijo_siempre_activo.bin')).length, equals(1));

      // Día +112 (21 noviembre 2026): han pasado 12 días desde el borrado (> 10 d)
      // `se_borrara.bin` CADUCA y su pack se reclama; `fijo_siempre_activo.bin` (112 días sin tocar) SIGUE ACTIVO!
      final resDay12 = await manager.applyRetentionAndReclaim(
        plan.id,
        nowOverride: DateTime.utc(2026, 11, 21, 10),
      );
      expect(resDay12.expiredVersionsCount, equals(1));
      expect(resDay12.reclaimedBytes, greaterThan(0));
      expect((await manager.listFileVersions(plan.id, 'Datos/se_borrara.bin')), isEmpty);

      final fixedVersions = await manager.listFileVersions(plan.id, 'Datos/fijo_siempre_activo.bin');
      expect(fixedVersions.length, equals(1));
      expect(fixedVersions.first.isActive, isTrue);

      // Verificar que restaurar `fijo_siempre_activo.bin` tras Reclamation sigue 100 % íntegro
      final restoreDir = Directory(p.join(tempRoot.path, 'restore_active'));
      await manager.restoreFileVersion(
        planId: plan.id,
        version: fixedVersions.first.version,
        targetDirectory: restoreDir.path,
      );
      final restoredBytes =
          await File(p.join(restoreDir.path, 'fijo_siempre_activo.bin')).readAsBytes();
      expect(restoredBytes, equals(fixedBytes));

      manager.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Recuperación tras formateo o cambio de PC: descubre plan cifrado y política en Drive y restaura', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_disaster_recovery_');
    try {
      final sharedCloudSyncDir = Directory(p.join(tempRoot.path, 'nube_compartida', 'nube_simulada'));
      final backend = SimulatedDriveBackend(cloudStorageDir: sharedCloudSyncDir);

      // 1. PC VIEJO crea plan cifrado con política personalizada y sube backup
      final supportOld = Directory(p.join(tempRoot.path, 'pc_viejo_support'));
      final sourceOld = Directory(p.join(tempRoot.path, 'DocumentosOriginales'));
      await sourceOld.create(recursive: true);
      await File(p.join(sourceOld.path, 'tesoro.txt')).writeAsString('Datos vitales antes de formatear');

      final oldManager = BackupManager(
        supportDir: supportOld,
        backendProvider: () => backend,
        hostNameOverride: 'ubuntu-antiguo',
        kdfIterationsOverride: 1000,
      );
      await oldManager.init(enableScheduler: false);

      final pol = await oldManager.createCustomPolicy(
        name: 'Fiscal 365 días',
        maxVersionsExists: 30,
        retainExtraDays: 365,
        maxVersionsDeleted: 5,
        retainOnlyDays: 365,
      );
      final oldPlan = await oldManager.createPlan(
        name: 'Contabilidad Casa',
        sourcePaths: [sourceOld.path],
        retentionPolicyId: pol.id,
        enableEncryption: true,
        encryptionPassword: 'clave-maestra-formateo',
      );
      await oldManager.runBackup(oldPlan.id);
      oldManager.dispose();

      // 2. PC NUEVO (recién formateado: supportDir completamente vacío)
      final supportNew = Directory(p.join(tempRoot.path, 'pc_nuevo_support'));
      final newManager = BackupManager(
        supportDir: supportNew,
        backendProvider: () => backend,
        hostNameOverride: 'ubuntu-recien-formateado',
        kdfIterationsOverride: 1000,
      );
      await newManager.init(enableScheduler: false);
      expect(newManager.plans, isEmpty);

      // Descubrir backups existentes en Google Drive
      final found = await newManager.discoverRemotePlans();
      expect(found.length, equals(1));
      expect(found.first.remoteHost, equals('ubuntu-antiguo'));
      expect(found.first.plan.name, equals('Contabilidad Casa'));
      expect(found.first.plan.enableEncryption, isTrue);
      expect(found.first.policy.name, equals('Fiscal 365 días'));
      expect(found.first.alreadyImported, isFalse);

      // Importar al nuevo PC: por seguridad entra en frecuencia Manual
      final importedPlan = await newManager.importRemotePlan(found.first);
      expect(importedPlan.schedule, equals(BackupSchedule.manual));
      expect(newManager.plans.length, equals(1));
      expect(newManager.customPolicies.any((p) => p.name == 'Fiscal 365 días'), isTrue);

      // Si se intenta lanzar backup con carpeta nueva vacía -> lanza aviso BackupMissingFilesWarning
      final partialDir = Directory(p.join(tempRoot.path, 'pc_nuevo_docs_parcial'));
      await partialDir.create(recursive: true);
      await newManager.updatePlan(importedPlan.copyWith(sourcePaths: [partialDir.path]));
      await expectLater(
        newManager.runBackup(importedPlan.id, password: 'clave-maestra-formateo'),
        throwsA(isA<BackupMissingFilesWarning>()),
      );

      // Si el usuario añade un archivo nuevo y elige `keepMissingActive`,
      // sube el archivo nuevo y mantiene `tesoro.txt` como ACTIVO sin desactivarlo
      await File(p.join(partialDir.path, 'nuevo_pc.txt')).writeAsString('creado tras formatear');
      await newManager.runBackup(
        importedPlan.id,
        password: 'clave-maestra-formateo',
        missingFilesBehavior: MissingFilesBehavior.keepMissingActive,
      );
      final oldFileVersions =
          await newManager.listFileVersions(importedPlan.id, 'DocumentosOriginales/tesoro.txt');
      expect(oldFileVersions.length, equals(1));
      expect(oldFileVersions.first.isActive, isTrue);

      // Desbloquear con la contraseña y restaurar el archivo original en el PC nuevo
      final snapId = newManager.catalogForPlan(importedPlan.id)!.snapshots.first.id;
      final restoreDir = Directory(p.join(tempRoot.path, 'restaurado_en_pc_nuevo'));
      final res = await newManager.restoreFromSnapshot(
        planId: importedPlan.id,
        snapshotId: snapId,
        targetDirectory: restoreDir.path,
        password: 'clave-maestra-formateo',
      );
      expect(res.restoredFiles, equals(1));
      expect(
        await File(p.join(restoreDir.path, 'DocumentosOriginales', 'tesoro.txt')).readAsString(),
        equals('Datos vitales antes de formatear'),
      );

      newManager.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Mantenimiento: listar más antiguos, desactivar anteriores a una fecha y forzar purga inmediata', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_maintenance_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudSyncDir = Directory(p.join(supportDir.path, 'nube_simulada'));
      final sourceDir = Directory(p.join(tempRoot.path, 'ArchivoHistorico'));
      await sourceDir.create(recursive: true);

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudSyncDir);
      final manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-maint',
        maxPackBytes: 64 * 1024,
      );
      await manager.init(enableScheduler: false);

      final plan = await manager.createPlan(
        name: 'Archivo Histórico',
        sourcePaths: [sourceDir.path],
        retentionPolicyId: RetentionPolicy.preset7DaysId,
        enableCompression: false,
      );

      final rng = Random(123);
      final oldFile = File(p.join(sourceDir.path, 'viejo_enero.bin'));
      await oldFile.writeAsBytes(List<int>.generate(80 * 1024, (_) => rng.nextInt(256)));
      await manager.runBackup(
        plan.id,
        timestampOverride: DateTime.utc(2026, 1, 15, 10),
        autoApplyRetention: false,
      );

      final midFile = File(p.join(sourceDir.path, 'medio_junio.bin'));
      await midFile.writeAsBytes(List<int>.generate(80 * 1024, (_) => rng.nextInt(256)));
      await manager.runBackup(
        plan.id,
        timestampOverride: DateTime.utc(2026, 6, 15, 10),
        autoApplyRetention: false,
      );

      final recentFile = File(p.join(sourceDir.path, 'reciente_nov.bin'));
      final recentBytes = List<int>.generate(40 * 1024, (_) => rng.nextInt(256));
      await recentFile.writeAsBytes(recentBytes);
      await manager.runBackup(
        plan.id,
        timestampOverride: DateTime.utc(2026, 11, 20, 10),
        autoApplyRetention: false,
      );

      // 1. Listar ordenados por más antiguos primero
      final oldest = await manager.listVersionsForMaintenance(plan.id);
      expect(oldest.length, equals(3));
      expect(oldest[0].relativePath, endsWith('viejo_enero.bin'));
      expect(oldest[1].relativePath, endsWith('medio_junio.bin'));
      expect(oldest[2].relativePath, endsWith('reciente_nov.bin'));

      // 2. Desactivar todo lo anterior al 1 de julio de 2026 -> enero y junio pasan a INACTIVOS, nov sigue ACTIVO
      final deactCount = await manager.deactivateVersions(
        plan.id,
        beforeDate: DateTime.utc(2026, 7, 1),
        nowOverride: DateTime.utc(2026, 11, 25),
      );
      expect(deactCount, equals(2));

      final inactiveOnly = await manager.listVersionsForMaintenance(plan.id, onlyActive: false);
      expect(inactiveOnly.length, equals(2));
      final activeOnly = await manager.listVersionsForMaintenance(plan.id, onlyActive: true);
      expect(activeOnly.length, equals(1));
      expect(activeOnly.first.relativePath, endsWith('reciente_nov.bin'));

      // 3. Forzar eliminación inmediata de los inactivos anteriores al 1 de julio -> borra y reclama espacio en Drive
      final purgeRes = await manager.purgeVersionsNow(
        plan.id,
        beforeDate: DateTime.utc(2026, 7, 1),
        includeActive: false,
      );
      expect(purgeRes.expiredVersionsCount, equals(2));
      expect(purgeRes.reclaimedBytes, greaterThan(0));

      final remaining = await manager.listVersionsForMaintenance(plan.id);
      expect(remaining.length, equals(1));
      expect(remaining.first.relativePath, endsWith('reciente_nov.bin'));

      // Verificar que el archivo reciente sigue 100 % restaurable tras purgar los antiguos
      final restoreDir = Directory(p.join(tempRoot.path, 'restore_recent'));
      await manager.restoreFileVersion(
        planId: plan.id,
        version: remaining.first,
        targetDirectory: restoreDir.path,
      );
      expect(
        await File(p.join(restoreDir.path, 'reciente_nov.bin')).readAsBytes(),
        equals(recentBytes),
      );

      // 4. Verificar registro persistente de eventos (FULL, incrementales, desactivación, purga y restauración)
      expect(manager.events.length, greaterThanOrEqualTo(5));
      expect(manager.events.any((e) => e.kind == BackupEventKind.backupFull && e.status == BackupEventStatus.success), isTrue);
      expect(manager.events.any((e) => e.kind == BackupEventKind.deactivate && e.status == BackupEventStatus.success), isTrue);
      expect(manager.events.any((e) => e.kind == BackupEventKind.purge && e.status == BackupEventStatus.success), isTrue);
      expect(manager.events.any((e) => e.kind == BackupEventKind.restore && e.status == BackupEventStatus.success), isTrue);
      expect(manager.events.first.durationMs, greaterThanOrEqualTo(0));
      expect(manager.events.first.formattedDuration, isNotEmpty);

      // Comprobar persistencia en backups_config.json al reiniciar BackupManager
      final savedCount = manager.events.length;
      manager.dispose();

      final reloaded = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-maint',
      );
      await reloaded.init(enableScheduler: false);
      expect(reloaded.events.length, equals(savedCount));
      await reloaded.clearEvents();
      expect(reloaded.events, isEmpty);
      reloaded.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Nombre editable de equipo y agrupación por máquina separan planes locales e importados', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_devices_');
    try {
      final backend = SimulatedDriveBackend(
        cloudStorageDir: Directory(p.join(tempRoot.path, 'cloud')),
      );
      final supportA = Directory(p.join(tempRoot.path, 'support_a'));
      final supportB = Directory(p.join(tempRoot.path, 'support_b'));
      final dirCasa = Directory(p.join(tempRoot.path, 'DocsCasa'));
      final dirHija = Directory(p.join(tempRoot.path, 'EstudiosHija'));
      await dirCasa.create(recursive: true);
      await dirHija.create(recursive: true);
      await File(p.join(dirCasa.path, 'facturas.txt')).writeAsString('facturas casa');
      await File(p.join(dirHija.path, 'apuntes.txt')).writeAsString('apuntes instituto');

      // Equipo 2 (Portátil de mi hija) crea y sube su plan con nombre amigable
      final managerB = BackupManager(
        supportDir: supportB,
        backendProvider: () => backend,
        hostNameOverride: 'laptop-hija',
      );
      await managerB.init(enableScheduler: false);
      await managerB.setDeviceName('Portátil Hija');
      final planHija = await managerB.createPlan(
        name: 'Estudios',
        sourcePaths: [dirHija.path],
      );
      await managerB.runBackup(planHija.id);
      managerB.dispose();

      // Equipo 1 (PC Casa) configura su nombre, crea su plan e importa el del Portátil Hija
      final managerA = BackupManager(
        supportDir: supportA,
        backendProvider: () => backend,
        hostNameOverride: 'pc-casa-linux',
      );
      await managerA.init(enableScheduler: false);
      await managerA.setDeviceName('PC Casa');
      await managerA.createPlan(
        name: 'Documentos Casa',
        sourcePaths: [dirCasa.path],
      );

      final discovered = await managerA.discoverRemotePlans();
      expect(discovered.length, equals(1));
      expect(discovered.first.deviceName, equals('Portátil Hija'));

      await managerA.importRemotePlan(discovered.first);

      final groups = managerA.plansGroupedByDevice;
      expect(groups.length, equals(2));
      expect(groups[0].isThisDevice, isTrue);
      expect(groups[0].deviceLabel, equals('PC Casa'));
      expect(groups[0].plans.map((p) => p.name), equals(['Documentos Casa']));

      expect(groups[1].isThisDevice, isFalse);
      expect(groups[1].deviceLabel, equals('Portátil Hija'));
      expect(groups[1].plans.map((p) => p.name), equals(['Estudios']));

      // Renombrar equipo importado
      await managerA.setRemoteDeviceName('laptop-hija', 'Portátil Lucía');
      expect(managerA.plansGroupedByDevice[1].deviceLabel, equals('Portátil Lucía'));
      managerA.dispose();

      // Persistencia tras reiniciar
      final managerAReloaded = BackupManager(
        supportDir: supportA,
        backendProvider: () => backend,
        hostNameOverride: 'pc-casa-linux',
      );
      await managerAReloaded.init(enableScheduler: false);
      expect(managerAReloaded.deviceName, equals('PC Casa'));
      expect(managerAReloaded.plansGroupedByDevice.length, equals(2));
      expect(managerAReloaded.plansGroupedByDevice[1].deviceLabel, equals('Portátil Lucía'));
      managerAReloaded.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  testWidgets('Interfaz Backups en escritorio separa Planes, Eventos, Políticas y Antiguos con agrupación por equipo', (tester) async {
    late Directory tempRoot;
    late Directory sourceDir;
    late AppState state;
    late BackupManager backupManager;

    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_backup_ui_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      sourceDir = Directory(p.join(tempRoot.path, 'ProyectoUI'));
      await sourceDir.create(recursive: true);
      await File(p.join(sourceDir.path, 'hola.txt')).writeAsString('contenido backup UI');

      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      backupManager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => state.activeDriveBackend,
        hostNameOverride: 'pc-ui',
      );
      await backupManager.init(enableScheduler: false);
      await backupManager.setDeviceName('PC Salón');
    });

    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(state: state, backupManager: backupManager),
      ),
    );
    await tester.pumpAndSettle();

    // Verificar subtítulo de marca Sync & Backup en el menú izquierdo (sin número de versión)
    expect(find.text('Sync & Backup'), findsOneWidget);
    expect(find.textContaining('Sync & Backup · v'), findsNothing);

    // Ir a la pestaña Backups del menú lateral
    expect(find.text('Backups'), findsOneWidget);
    await tester.tap(find.text('Backups'));
    await tester.pumpAndSettle();

    // Pantalla exclusiva de Backups: no debe mostrar botones de sincronización arriba
    expect(find.text('Backups'), findsWidgets);
    expect(find.text('Backups Profesionales'), findsNothing);
    expect(find.text('Abrir ~/CucuDrive'), findsNothing);
    expect(find.text('Drive Web'), findsNothing);
    expect(find.text('PC Salón'), findsOneWidget);
    expect(find.text('Actividad de backups'), findsOneWidget);
    expect(find.text('Nuevo plan de backup'), findsOneWidget);
    expect(find.text('Descubrir backups en Drive'), findsOneWidget);

    // 1. Abrir la sub-pestaña Políticas y crear una política personalizada Activo/Inactivo
    await tester.tap(find.text('Políticas'));
    await tester.pumpAndSettle();
    expect(find.text('7 días'), findsOneWidget);
    expect(find.text('Ilimitada'), findsOneWidget);

    await tester.tap(find.text('Crear política personalizada'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Nombre de la política'),
      'Contabilidad 60 días',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Días inactivas'),
      '60',
    );
    await tester.tap(find.text('Guardar política'));
    await tester.pumpAndSettle();

    expect(find.text('Contabilidad 60 días'), findsOneWidget);

    // 2. Volver a la sub-pestaña Planes y crear un plan agrupado bajo PC Salón
    await tester.tap(find.text('Planes'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Nuevo plan de backup'));
    await tester.pumpAndSettle();
    // Debe abrirse como pantalla dedicada (Scaffold), no como diálogo modal
    expect(find.byKey(const Key('backup_plan_editor_screen')), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.text('Ignorar archivos desaparecidos o inexistentes durante el backup'),
      findsOneWidget,
    );
    expect(find.text('Comando o script previo al backup'), findsOneWidget);
    expect(find.text('Comando o script posterior al backup'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'Nombre del plan'),
      'Backup ProyectoUI',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Ruta de carpeta o archivo'),
      sourceDir.path,
    );
    await tester.tap(find.text('Añadir'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Crear plan'));
    await tester.pumpAndSettle();

    expect(find.text('ESTE EQUIPO · PC SALÓN'), findsOneWidget);
    expect(find.text('Backup ProyectoUI'), findsOneWidget);
    expect(find.text('Ejecutar FULL inicial'), findsOneWidget);

    // 3. Ejecutar el FULL inicial en zona asíncrona real y verificar reflejo en la UI
    await tester.runAsync(() => backupManager.runBackup(backupManager.plans.first.id));
    await tester.pumpAndSettle();

    expect(find.text('Backup incremental'), findsOneWidget);

    // 4. Abrir el diálogo de Restauración y comprobar navegación por carpetas + restauración de carpeta
    await tester.tap(find.text('Restaurar'));
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      if (find.text('ProyectoUI').evaluate().isNotEmpty &&
          find.text('Restaurar carpeta').evaluate().isNotEmpty) {
        break;
      }
    }

    expect(find.text('Restaurar · Backup ProyectoUI'), findsOneWidget);
    expect(find.text('ProyectoUI'), findsOneWidget);
    expect(find.text('Restaurar carpeta'), findsOneWidget);

    // Entrar en la carpeta ProyectoUI para ver el archivo y el botón «Restaurar esta carpeta»
    await tester.tap(find.text('ProyectoUI'));
    await tester.pumpAndSettle();
    expect(find.text('Restaurar esta carpeta'), findsOneWidget);
    expect(find.text('hola.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Volver'));
    await tester.pumpAndSettle();
    expect(find.text('Backup ProyectoUI'), findsOneWidget);

    // 5. Pulsar «Actividad de backups» en la cabecera -> abre Actividad filtrado en Backups
    await tester.tap(find.text('Actividad de backups'));
    await tester.pumpAndSettle();
    expect(find.text('EVENTOS Y EJECUCIONES DE BACKUP'), findsOneWidget);
    expect(find.text('Completado'), findsWidgets);

    // Comprobar también vista unificada «Todo» en Actividad
    await tester.tap(find.text('Todo'));
    await tester.pumpAndSettle();
    expect(find.text('ACTIVIDAD DE SINCRONIZACIÓN Y BACKUPS'), findsOneWidget);
    expect(find.text('Backup ProyectoUI'), findsWidgets);

    // 6. Probar pausa temporal (días) y reanudación desde la interfaz de Backups
    await tester.tap(find.text('Backups').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pausar'));
    await tester.pumpAndSettle();
    expect(find.text('Unas horas'), findsOneWidget);
    expect(find.text('Unos días'), findsOneWidget);
    expect(find.text('Sin límite de tiempo'), findsOneWidget);

    await tester.tap(find.text('Unos días'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('3 días'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pausar plan'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Pausado hasta'), findsOneWidget);
    expect(find.text('Reanudar plan'), findsOneWidget);

    await tester.tap(find.text('Reanudar plan'));
    await tester.pumpAndSettle();
    expect(find.text('Backup incremental'), findsOneWidget);

    // 6 bis. Comprobar gestión de errores y notificación roja en el panel lateral izquierdo
    await tester.runAsync(() async {
      final brokenPlan = await backupManager.createPlan(
        name: 'Plan SFTP Fallido',
        sourcePaths: ['/var/no-existe'],
        sftpSource: const SftpSourceConfig(
          host: '127.0.0.1',
          port: 1,
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/ruta/que/no/existe/id_rsa',
        ),
      );
      try {
        await backupManager.runBackup(brokenPlan.id);
      } catch (_) {}
    });
    await tester.pumpAndSettle();

    // Debe aparecer el indicador rojo en Actividad del menú lateral
    expect(find.byKey(const Key('sidebar_activity_alert_badge')), findsOneWidget);

    // Entrar en Actividad: muestra el banner de avisos pendientes y la opción «Marcar revisado»
    await tester.tap(find.text('Actividad').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('activity_unreviewed_alerts_banner')), findsOneWidget);
    expect(find.text('Marcar revisado'), findsWidgets);

    // Marcar el error como revisado -> desaparece automáticamente el indicador lateral y el banner
    await tester.tap(find.text('Marcar revisado').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sidebar_activity_alert_badge')), findsNothing);
    expect(find.byKey(const Key('activity_unreviewed_alerts_banner')), findsNothing);
    expect(find.text('Revisado'), findsWidgets);

    // Descartar la notificación revisada con el icono de cierre
    final dismissFinder = find.byTooltip('Descartar notificación');
    expect(dismissFinder, findsWidgets);
    await tester.tap(dismissFinder.first);
    await tester.pumpAndSettle();
    expect(backupManager.events.any((e) => e.planName == 'Plan SFTP Fallido'), isFalse);

    // Volver a Backups para continuar con el paso 7
    await tester.tap(find.text('Backups').first);
    await tester.pumpAndSettle();

    // 7. Cambiar a Antiguos y limpieza y comprobar listado de archivos
    await tester.tap(find.text('Antiguos y limpieza'));
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      if (find.text('ProyectoUI/hola.txt').evaluate().isNotEmpty) break;
    }
    expect(find.text('ANTIGUOS Y LIMPIEZA DEL BACKUP'), findsOneWidget);
    expect(find.text('ProyectoUI/hola.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.runAsync(() async {
      backupManager.dispose();
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  test('Pausar plan por horas, días o sin límite omite ejecuciones programadas y se reanuda al expirar', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_pause_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final sourceDir = Directory(p.join(tempRoot.path, 'Datos'));
      await sourceDir.create(recursive: true);
      await File(p.join(sourceDir.path, 'doc.txt')).writeAsString('hola pausa');
      final backend = SimulatedDriveBackend(
        cloudStorageDir: Directory(p.join(tempRoot.path, 'cloud')),
      );

      final bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-pause',
      );
      await bm.init(enableScheduler: false);
      final plan = await bm.createPlan(
        name: 'Plan Programado',
        sourcePaths: [sourceDir.path],
        schedule: BackupSchedule.every6Hours,
      );

      final t0 = DateTime.utc(2026, 11, 28, 10, 0);
      // 1. Pausar 4 horas -> durante esas 4 horas el scheduler NO debe ejecutar el plan
      await bm.pausePlan(plan.id, duration: const Duration(hours: 4), nowOverride: t0);
      expect(bm.planById(plan.id)!.isPausedAt(t0.add(const Duration(hours: 2))), isTrue);
      await bm.checkScheduledBackups(nowOverride: t0.add(const Duration(hours: 2)));
      expect(bm.catalogForPlan(plan.id), isNull);

      // Comprobar persistencia en disco tras reiniciar BackupManager
      bm.dispose();
      final bm2 = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-pause',
      );
      await bm2.init(enableScheduler: false);
      expect(bm2.planById(plan.id)!.paused, isTrue);
      expect(bm2.planById(plan.id)!.pausedUntil, equals(t0.add(const Duration(hours: 4))));

      // 2. Pasadas las 4 horas, el scheduler reanuda automáticamente el plan y ejecuta el FULL
      await bm2.checkScheduledBackups(nowOverride: t0.add(const Duration(hours: 5)));
      expect(bm2.planById(plan.id)!.paused, isFalse);
      expect(bm2.planById(plan.id)!.pausedUntil, isNull);
      expect(bm2.catalogForPlan(plan.id)?.snapshots.length, equals(1));

      // 3. Pausa indefinida (sin límite de tiempo) -> nunca expira sola aunque pasen 30 días
      await bm2.pausePlan(plan.id);
      expect(bm2.planById(plan.id)!.pausedUntil, isNull);
      expect(bm2.planById(plan.id)!.isPausedAt(t0.add(const Duration(days: 30))), isTrue);
      await bm2.checkScheduledBackups(nowOverride: t0.add(const Duration(days: 30)));
      expect(bm2.catalogForPlan(plan.id)?.snapshots.length, equals(1));

      // Reanudar manualmente
      await bm2.resumePlan(plan.id);
      expect(bm2.planById(plan.id)!.paused, isFalse);
      bm2.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('BackupCrypto AES-256-GCM nativo (OpenSSL) es 100 % interoperable byte a byte con Dart puro', () async {
    expect(BackupCrypto.isNativeAccelerated, isTrue);
    final salt = BackupCrypto.generateSaltBase64();
    final key = await BackupCrypto.deriveKey(
      password: 'clave-interop-aes-256',
      saltBase64: salt,
      iterationsOverride: 1000,
    );

    final rng = Random(99);
    final payloads = <Uint8List>[
      Uint8List(0),
      Uint8List.fromList('Hola CucuDrive AES-NI'.codeUnits),
      Uint8List.fromList(List<int>.generate(512 * 1024, (_) => rng.nextInt(256))),
    ];

    for (final plain in payloads) {
      // 1. Cifrado con OpenSSL nativo -> descifrado con Dart puro
      final nativeCipher = await BackupCrypto.encryptBytes(plain, key);
      final dartDecrypted = await BackupCrypto.decryptBytesPureDart(nativeCipher, key);
      expect(dartDecrypted, equals(plain));

      // 2. Cifrado con Dart puro -> descifrado con OpenSSL nativo
      final dartCipher = await BackupCrypto.encryptBytesPureDart(plain, key);
      final nativeDecrypted = await BackupCrypto.decryptBytes(dartCipher, key);
      expect(nativeDecrypted, equals(plain));

      // 3. Manipulación de un byte -> ambos rechazan con BackupDecryptionException
      final tampered = Uint8List.fromList(nativeCipher);
      tampered[tampered.length - 1] ^= 0x01;
      await expectLater(
        BackupCrypto.decryptBytes(tampered, key),
        throwsA(isA<BackupDecryptionException>()),
      );
      await expectLater(
        BackupCrypto.decryptBytesPureDart(tampered, key),
        throwsA(isA<BackupDecryptionException>()),
      );
    }
  });

  test('Backup FULL interrumpido a mitad guarda checkpoints y reanuda tras reinicio sin resubir packs ya en Drive', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_resume_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
      final sourceDir = Directory(p.join(tempRoot.path, 'DocsGrandes'));
      await sourceDir.create(recursive: true);

      // Crear 6 archivos incompresibles de ~180 KiB cada uno (forzará múltiples packs de 128 KiB)
      final rng = Random(12345);
      final expectedContents = <String, Uint8List>{};
      for (var i = 1; i <= 6; i++) {
        final name = 'archivo_$i.bin';
        final bytes = Uint8List.fromList(List<int>.generate(180 * 1024, (_) => rng.nextInt(256)));
        expectedContents[name] = bytes;
        await File(p.join(sourceDir.path, name)).writeAsBytes(bytes, flush: true);
      }

      // Backend que simula un corte de red/cierre en el 5.º pack subido durante el primer intento
      final backend = _FailingPackBackend(cloudStorageDir: cloudDir, failOnPackUploadNumber: 5);

      final bm1 = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-resume',
        maxPackBytes: 128 * 1024,
        checkpointEveryPacks: 2,
        kdfIterationsOverride: 1000,
      );
      await bm1.init(enableScheduler: false);

      final plan = await bm1.createPlan(
        name: 'DocsGrandes',
        sourcePaths: [sourceDir.path],
        enableCompression: false,
        enableDeduplication: true,
        enableEncryption: true,
        encryptionPassword: 'pass-resume-2026',
      );

      // Intento 1: se interrumpe a mitad tras haber guardado al menos un checkpoint
      await expectLater(
        bm1.runBackup(plan.id, timestampOverride: DateTime.utc(2026, 11, 28, 10, 0)),
        throwsA(isA<Exception>()),
      );
      final packsUploadedInAttempt1 = backend.packUploadCount;
      expect(packsUploadedInAttempt1, greaterThanOrEqualTo(3));
      bm1.dispose();

      // Simular reinicio completo de CucuDrive (nuevo BackupManager desde disco) y red restaurada
      backend.failOnPackUploadNumber = null;
      backend.packUploadCount = 0;

      // Dejar además un .cucupack huérfano para verificar que se limpia al arrancar el reintento
      final staleTmp = File(p.join(supportDir.path, 'backups_tmp', 'write_${plan.id}', 'stale.cucupack'));
      await staleTmp.parent.create(recursive: true);
      await staleTmp.writeAsString('temporal huerfano');

      final bm2 = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-resume',
        maxPackBytes: 128 * 1024,
        checkpointEveryPacks: 2,
        kdfIterationsOverride: 1000,
      );
      await bm2.init(enableScheduler: false);

      final snap = await bm2.runBackup(
        plan.id,
        password: 'pass-resume-2026',
        timestampOverride: DateTime.utc(2026, 11, 28, 11, 0),
      );

      expect(await staleTmp.exists(), isFalse);
      expect(snap.isFull, isTrue);
      expect(snap.totalFiles, equals(6));
      // Gracias a los checkpoints + catálogo preservado, en el reintento se suben MENOS packs
      // que en un FULL desde cero y los archivos previos se deduplicaron al instante.
      expect(snap.deduplicatedBytes, greaterThan(0));
      expect(backend.packUploadCount, lessThan(6));

      // Restaurar los 6 archivos y comprobar integridad byte a byte
      final restoreDir = Directory(p.join(tempRoot.path, 'restored'));
      final res = await bm2.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap.id,
        targetDirectory: restoreDir.path,
      );
      expect(res.restoredFiles, equals(6));
      for (final entry in expectedContents.entries) {
        final restoredBytes = await File(p.join(restoreDir.path, 'DocsGrandes', entry.key)).readAsBytes();
        expect(restoredBytes, equals(entry.value));
      }

      bm2.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Checkpoints por tiempo (10 min por defecto): no dispara por packs rápidos y sí al cumplirse el intervalo', () async {
    expect(BackupManager.defaultCheckpointEveryPacks, equals(0));
    expect(BackupManager.defaultCheckpointInterval, equals(const Duration(minutes: 10)));

    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_cp_time_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
      final sourceDir = Directory(p.join(tempRoot.path, 'MuchosPacks'))..createSync(recursive: true);

      final rng = Random(77);
      for (var i = 0; i < 10; i++) {
        final data = Uint8List.fromList(List<int>.generate(150 * 1024, (_) => rng.nextInt(256)));
        await File(p.join(sourceDir.path, 'f_$i.bin')).writeAsBytes(data, flush: true);
      }

      // 1. Con el valor por defecto (10 minutos), subir 10 packs seguidos en <1 s no genera checkpoints intermedios
      final backend1 = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final logsDefault = <String>[];
      final bmDefault = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend1,
        hostNameOverride: 'pc-time-default',
        maxPackBytes: 128 * 1024,
        kdfIterationsOverride: 1000,
        onLog: logsDefault.add,
      );
      await bmDefault.init(enableScheduler: false);
      final plan1 = await bmDefault.createPlan(
        name: 'MuchosPacks',
        sourcePaths: [sourceDir.path],
        enableCompression: false,
        enableEncryption: false,
      );
      await bmDefault.runBackup(plan1.id);
      expect(logsDefault.where((l) => l.contains('Checkpoint guardado')), isEmpty);
      bmDefault.dispose();

      // 2. Con un intervalo corto (1 ms), sí guarda checkpoints conforme transcurre el intervalo
      final supportDir2 = Directory(p.join(tempRoot.path, 'support2'));
      final cloudDir2 = Directory(p.join(tempRoot.path, 'cloud2'));
      final backend2 = SimulatedDriveBackend(cloudStorageDir: cloudDir2);
      final logsShort = <String>[];
      final bmShort = BackupManager(
        supportDir: supportDir2,
        backendProvider: () => backend2,
        hostNameOverride: 'pc-time-short',
        maxPackBytes: 128 * 1024,
        checkpointInterval: const Duration(milliseconds: 1),
        kdfIterationsOverride: 1000,
        onLog: logsShort.add,
      );
      await bmShort.init(enableScheduler: false);
      final plan2 = await bmShort.createPlan(
        name: 'MuchosPacksShort',
        sourcePaths: [sourceDir.path],
        enableCompression: false,
        enableEncryption: false,
      );
      await bmShort.runBackup(plan2.id);
      expect(logsShort.where((l) => l.contains('Checkpoint guardado')), isNotEmpty);
      bmShort.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Llavero del sistema: recuerda clave AES-256 tras reiniciar, ejecuta copias automáticas y permite olvidarla', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_keyring_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
      final sourceDir = Directory(p.join(tempRoot.path, 'Secreto'))..createSync(recursive: true);
      await File(p.join(sourceDir.path, 'notas.txt')).writeAsString('contenido confidencial 1');

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final keyStore = MemoryBackupKeyStore();

      // 1. Crear plan cifrado programado guardando clave derivada en el llavero
      final bm1 = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-keyring',
        kdfIterationsOverride: 1000,
        keyStore: keyStore,
      );
      await bm1.init(enableScheduler: false);
      expect(bm1.isKeyringAvailable, isTrue);

      final plan = await bm1.createPlan(
        name: 'SecretoDiario',
        sourcePaths: [sourceDir.path],
        schedule: BackupSchedule.daily,
        enableEncryption: true,
        encryptionPassword: 'mi-clave-super-segura',
        rememberInKeyring: true,
      );
      expect(bm1.isPlanUnlocked(plan.id), isTrue);
      expect(bm1.isKeyRememberedInKeyring(plan.id), isTrue);
      expect(keyStore.count, equals(1));
      // La contraseña nunca aparece en backups_config.json
      final cfgRaw = await File(p.join(supportDir.path, 'backups_config.json')).readAsString();
      expect(cfgRaw.contains('mi-clave-super-segura'), isFalse);
      bm1.dispose();

      // 2. Simular reinicio completo del PC: nueva instancia BackupManager con el mismo llavero
      final bm2 = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-keyring',
        kdfIterationsOverride: 1000,
        keyStore: keyStore,
      );
      await bm2.init(enableScheduler: false);
      expect(bm2.isPlanUnlocked(plan.id), isTrue);
      expect(bm2.isKeyRememberedInKeyring(plan.id), isTrue);
      expect(bm2.lockedDueScheduledPlans(), isEmpty);

      // 3. El planificador automático ejecuta la copia cifrada sin pedir contraseña
      await bm2.checkScheduledBackups();
      expect(bm2.catalogForPlan(plan.id)?.snapshots.length, equals(1));

      // 4. Olvidar la clave del llavero y bloquear: ahora el plan figura como pendiente de desbloqueo al vencer
      await bm2.forgetPlanKeyFromKeyring(plan.id, lockNow: true);
      expect(bm2.isPlanUnlocked(plan.id), isFalse);
      expect(bm2.isKeyRememberedInKeyring(plan.id), isFalse);
      expect(keyStore.count, equals(0));
      final futureDue = DateTime.now().add(const Duration(days: 2));
      expect(bm2.lockedDueScheduledPlans(nowOverride: futureDue).map((p) => p.id), contains(plan.id));

      // 5. Desbloquear de nuevo con rememberInKeyring: true vuelve a guardarla
      await bm2.unlockPlan(plan.id, 'mi-clave-super-segura', rememberInKeyring: true);
      expect(bm2.isKeyRememberedInKeyring(plan.id), isTrue);
      expect(keyStore.count, equals(1));

      // 6. Eliminar el plan limpia también el llavero
      await bm2.deletePlan(plan.id);
      expect(keyStore.count, equals(0));
      bm2.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Restaurar carpeta completa desde snapshot (destino nuevo y ubicación original) e historial Activo/Inactivo',
      () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_folder_restore_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync(recursive: true);
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync(recursive: true);
      final sourceDir = Directory(p.join(tempRoot.path, 'MisDatos'))..createSync(recursive: true);

      // Estructura:
      // MisDatos/raiz.txt
      // MisDatos/Proyectos/2026/memoria.txt
      // MisDatos/Proyectos/2026/anexos/tabla.csv
      // MisDatos/Proyectos/2026/vacia/ (carpeta vacía)
      // MisDatos/Otros/nota.txt
      final rootFile = File(p.join(sourceDir.path, 'raiz.txt'))..writeAsStringSync('archivo raiz');
      final sub2026 = Directory(p.join(sourceDir.path, 'Proyectos', '2026'))..createSync(recursive: true);
      final anexosDir = Directory(p.join(sub2026.path, 'anexos'))..createSync(recursive: true);
      Directory(p.join(sub2026.path, 'vacia')).createSync(recursive: true);
      final otrosDir = Directory(p.join(sourceDir.path, 'Otros'))..createSync(recursive: true);

      final memoria = File(p.join(sub2026.path, 'memoria.txt'))..writeAsStringSync('memoria 2026 v1');
      final tabla = File(p.join(anexosDir.path, 'tabla.csv'))..writeAsStringSync('col1,col2\n1,2');
      File(p.join(otrosDir.path, 'nota.txt')).writeAsStringSync('nota en otra carpeta');

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
      );
      await bm.init();

      final plan = await bm.createPlan(
        name: 'Plan Carpetas',
        sourcePaths: [sourceDir.path],
        enableEncryption: false,
      );

      final snap1 = await bm.runBackup(plan.id);
      expect(snap1.totalFiles, equals(4));

      // 1. Restaurar SOLO la subcarpeta MisDatos/Proyectos/2026 en un destino personalizado
      final restoreCustom = Directory(p.join(tempRoot.path, 'restaurado_carpeta'))..createSync(recursive: true);
      final resCustom = await bm.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap1.id,
        targetDirectory: restoreCustom.path,
        onlyRelativePath: 'MisDatos/Proyectos/2026',
      );
      expect(resCustom.restoredFiles, equals(2));
      // Se restaura directamente como <destino>/2026/... sin carpetas padre vacías ni archivos hermanos
      expect(await File(p.join(restoreCustom.path, '2026', 'memoria.txt')).readAsString(), equals('memoria 2026 v1'));
      expect(await File(p.join(restoreCustom.path, '2026', 'anexos', 'tabla.csv')).readAsString(),
          equals('col1,col2\n1,2'));
      expect(await Directory(p.join(restoreCustom.path, '2026', 'vacia')).exists(), isTrue);
      expect(await File(p.join(restoreCustom.path, 'raiz.txt')).exists(), isFalse);
      expect(await Directory(p.join(restoreCustom.path, 'Otros')).exists(), isFalse);

      // 2. Eliminar la carpeta 2026/anexos en origen, modificar memoria.txt y hacer un incremental
      await tabla.delete();
      await memoria.writeAsString('memoria 2026 v2 actualizada');
      await rootFile.writeAsString('archivo raiz');
      final snap2 = await bm.runBackup(plan.id);
      expect(snap2.totalFiles, equals(3));

      // 3. Restaurar carpeta 2026 desde snapshot 1 a su ubicación ORIGINAL -> recupera tabla.csv y memoria v1
      await sub2026.delete(recursive: true);
      expect(await sub2026.exists(), isFalse);
      final resOrig = await bm.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap1.id,
        onlyRelativePath: 'MisDatos/Proyectos/2026',
        restoreToOriginalPaths: true,
      );
      expect(resOrig.restoredFiles, equals(2));
      expect(await memoria.readAsString(), equals('memoria 2026 v1'));
      expect(await tabla.readAsString(), equals('col1,col2\n1,2'));
      expect(await Directory(p.join(sub2026.path, 'vacia')).exists(), isTrue);

      // 4. Restaurar carpeta desde el catálogo histórico Activo/Inactivo:
      // includeDeleted = true -> trae memoria v2 (activa) + tabla.csv (eliminada en último backup)
      final restoreHistAll = Directory(p.join(tempRoot.path, 'restaurado_hist_all'))..createSync(recursive: true);
      final resHistAll = await bm.restoreFolderFromHistory(
        planId: plan.id,
        folderRelativePath: 'MisDatos/Proyectos/2026',
        targetDirectory: restoreHistAll.path,
        includeDeleted: true,
      );
      expect(resHistAll.restoredFiles, equals(2));
      expect(await File(p.join(restoreHistAll.path, '2026', 'memoria.txt')).readAsString(),
          equals('memoria 2026 v2 actualizada'));
      expect(await File(p.join(restoreHistAll.path, '2026', 'anexos', 'tabla.csv')).readAsString(),
          equals('col1,col2\n1,2'));

      // includeDeleted = false -> trae solo el archivo activo (memoria v2), omite el borrado (tabla.csv)
      final restoreHistActive = Directory(p.join(tempRoot.path, 'restaurado_hist_active'))..createSync(recursive: true);
      final resHistActive = await bm.restoreFolderFromHistory(
        planId: plan.id,
        folderRelativePath: 'MisDatos/Proyectos/2026',
        targetDirectory: restoreHistActive.path,
        includeDeleted: false,
      );
      expect(resHistActive.restoredFiles, equals(1));
      expect(
        await File(p.join(restoreHistActive.path, '2026', 'memoria.txt')).readAsString(),
        equals('memoria 2026 v2 actualizada'),
      );
      expect(await File(p.join(restoreHistActive.path, '2026', 'anexos', 'tabla.csv')).exists(), isFalse);

      bm.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Backup con diario (Journal): acelera incrementales sin escanear todo el árbol y hace fallback seguro',
      () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_journal_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync(recursive: true);
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync(recursive: true);
      final sourceDir = Directory(p.join(tempRoot.path, 'DatosGrandes'))..createSync(recursive: true);

      // Crear 25 archivos en 5 subcarpetas
      for (var d = 0; d < 5; d++) {
        final sub = Directory(p.join(sourceDir.path, 'lote_$d'))..createSync(recursive: true);
        for (var f = 0; f < 5; f++) {
          File(p.join(sub.path, 'doc_${d}_$f.txt')).writeAsStringSync('contenido inicial $d-$f');
        }
      }

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        journalMaxConsecutiveRuns: 2,
      );
      await bm.init();

      final plan = await bm.createPlan(
        name: 'Plan Journal',
        sourcePaths: [sourceDir.path],
        enableEncryption: false,
        enableJournal: true,
      );

      expect(bm.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.pendingBaseline));

      // 1. FULL inicial -> escanea los 25 archivos y deja el Journal activo
      final snap1 = await bm.runBackup(plan.id);
      expect(snap1.totalFiles, equals(25));
      expect(bm.lastRunUsedJournal, isFalse);
      expect(bm.lastRunInspectedFiles, equals(25));
      final jState1 = bm.journalStateForPlan(plan.id);
      expect(jState1.status, equals(BackupJournalStatus.active));
      expect(jState1.watchedDirectories, greaterThanOrEqualTo(6));

      // 2. Modificar 1 archivo, borrar 1 archivo y crear 1 subcarpeta nueva con 1 archivo
      final modFile = File(p.join(sourceDir.path, 'lote_0', 'doc_0_0.txt'));
      await modFile.writeAsString('contenido modificado mediante journal con mas bytes');
      final delFile = File(p.join(sourceDir.path, 'lote_1', 'doc_1_1.txt'));
      await delFile.delete();
      final newSub = Directory(p.join(sourceDir.path, 'nueva_carpeta'))..createSync(recursive: true);
      final newFile = File(p.join(newSub.path, 'recien_creado.txt'))
        ..writeAsStringSync('archivo en subcarpeta nueva');

      // Esperar a que inotify entregue los eventos al diario
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (bm.journalStateForPlan(plan.id).pendingChanges >= 3) break;
      }

      // 3. Incremental #1 con Journal -> NO escanea los 25 archivos, solo los tocados!
      final snap2 = await bm.runBackup(plan.id);
      expect(bm.lastRunUsedJournal, isTrue);
      expect(bm.lastRunInspectedFiles, lessThanOrEqualTo(3));
      expect(snap2.totalFiles, equals(25));
      expect(snap2.changedFiles, equals(2));
      expect(snap2.deletedFilesSincePrev, equals(1));

      // Verificar restaurando el snapshot #2 byte a byte
      final restoreDir = Directory(p.join(tempRoot.path, 'restore_journal'))..createSync(recursive: true);
      final res = await bm.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap2.id,
        targetDirectory: restoreDir.path,
      );
      expect(res.restoredFiles, equals(25));
      expect(
        await File(p.join(restoreDir.path, 'DatosGrandes', 'lote_0', 'doc_0_0.txt')).readAsString(),
        equals('contenido modificado mediante journal con mas bytes'),
      );
      expect(
        await File(p.join(restoreDir.path, 'DatosGrandes', 'nueva_carpeta', 'recien_creado.txt')).readAsString(),
        equals('archivo en subcarpeta nueva'),
      );
      expect(
        await File(p.join(restoreDir.path, 'DatosGrandes', 'lote_1', 'doc_1_1.txt')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(restoreDir.path, 'DatosGrandes', 'lote_4', 'doc_4_4.txt')).readAsString(),
        equals('contenido inicial 4-4'),
      );

      // 4. Incremental #2 sin cambios locales -> 0 archivos inspeccionados en disco
      final snap3 = await bm.runBackup(plan.id);
      expect(bm.lastRunUsedJournal, isTrue);
      expect(bm.lastRunInspectedFiles, equals(0));
      expect(snap3.totalFiles, equals(25));
      expect(snap3.changedFiles, equals(0));

      // 5. Incremental #3 alcanza journalMaxConsecutiveRuns (2) -> verificación completa automática y re-ancla
      final snap4 = await bm.runBackup(plan.id);
      expect(bm.lastRunUsedJournal, isFalse);
      expect(bm.lastRunInspectedFiles, equals(25));
      expect(snap4.totalFiles, equals(25));
      expect(bm.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.active));
      bm.dispose();

      // 6. Simular reinicio de la app -> empieza en pendingBaseline y hace escaneo normal en la 1ª copia
      final bmRestarted = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
      );
      await bmRestarted.init();
      expect(bmRestarted.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.pendingBaseline));
      await newFile.writeAsString('cambiado mientras la app estaba cerrada');
      final snap5 = await bmRestarted.runBackup(plan.id);
      expect(bmRestarted.lastRunUsedJournal, isFalse);
      expect(bmRestarted.lastRunInspectedFiles, equals(25));
      expect(snap5.changedFiles, equals(1));
      expect(bmRestarted.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.active));
      bmRestarted.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Backup Journal: fallback limpio cuando el límite inotify del sistema es insuficiente', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_journal_limit_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync(recursive: true);
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync(recursive: true);
      final sourceDir = Directory(p.join(tempRoot.path, 'MuchasCarpetas'))..createSync(recursive: true);

      // Crear 70 subcarpetas (> mínimo de presupuesto 64 cuando maxWatchesOverride es bajo)
      for (var i = 0; i < 70; i++) {
        final d = Directory(p.join(sourceDir.path, 'dir_$i'))..createSync(recursive: true);
        File(p.join(d.path, 'f.txt')).writeAsStringSync('dato $i');
      }

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final logs = <String>[];
      final bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        journalMaxWatchesOverride: 100, // presupuesto seguro => 64 (< 71 carpetas)
        onLog: logs.add,
      );
      await bm.init();

      final plan = await bm.createPlan(
        name: 'Plan Límite inotify',
        sourcePaths: [sourceDir.path],
        enableEncryption: false,
        enableJournal: true,
      );

      // La copia NO debe fallar: simplemente invalida el diario y usa escaneo normal
      final snap1 = await bm.runBackup(plan.id);
      expect(snap1.totalFiles, equals(70));
      final jState = bm.journalStateForPlan(plan.id);
      expect(jState.status, equals(BackupJournalStatus.invalidated));
      expect(jState.watchLimitReached, isTrue);
      expect(jState.requiredDirectories, equals(71));
      expect(jState.safeWatchBudget, equals(64));
      expect(jState.reason, contains('inotify'));
      expect(jState.reason, contains('71'));
      expect(logs.any((l) => l.contains('[BACKUP JOURNAL]') && l.contains('71')), isTrue);

      final snap2 = await bm.runBackup(plan.id);
      expect(snap2.totalFiles, equals(70));
      expect(bm.lastRunUsedJournal, isFalse);
      bm.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Backup Journal persistente: mantiene el diario activo tras reiniciar el PC y soporta forceFullScan',
      () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_journal_persist_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync(recursive: true);
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync(recursive: true);
      final sourceDir = Directory(p.join(tempRoot.path, 'ArchivoEstable'))..createSync(recursive: true);

      for (var d = 0; d < 4; d++) {
        final sub = Directory(p.join(sourceDir.path, 'carpeta_$d'))..createSync(recursive: true);
        for (var f = 0; f < 5; f++) {
          File(p.join(sub.path, 'item_${d}_$f.txt')).writeAsStringSync('fijo $d-$f');
        }
      }

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final bm1 = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        journalMaxConsecutiveRuns: 1,
      );
      await bm1.init();

      final plan = await bm1.createPlan(
        name: 'Plan Journal Persistente',
        sourcePaths: [sourceDir.path],
        enableEncryption: false,
        enableJournal: true,
        journalPersistAcrossRestarts: true,
      );

      // 1. FULL inicial -> ancla y persiste el diario en disco
      final snap1 = await bm1.runBackup(plan.id);
      expect(snap1.totalFiles, equals(20));
      expect(bm1.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.active));
      expect(bm1.journalStateForPlan(plan.id).persistedAcrossRestarts, isTrue);

      // 2. Modificar 1 archivo y cerrar CucuDrive ANTES de hacer backup (simula reinicio)
      final targetFile = File(p.join(sourceDir.path, 'carpeta_0', 'item_0_0.txt'));
      await targetFile.writeAsString('editado antes de reiniciar el pc');
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (bm1.journalStateForPlan(plan.id).pendingChanges >= 1) break;
      }
      bm1.dispose();

      // 3. Nuevo arranque tras reinicio -> el diario sigue ACTIVO sin reescanear todo el disco
      final bm2 = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        journalMaxConsecutiveRuns: 1,
      );
      await bm2.init();
      final jAfterRestart = bm2.journalStateForPlan(plan.id);
      expect(jAfterRestart.status, equals(BackupJournalStatus.active));
      expect(jAfterRestart.pendingChanges, greaterThanOrEqualTo(1));

      // Incremental tras reinicio usa Journal y procesa solo el archivo editado
      final snap2 = await bm2.runBackup(plan.id);
      expect(bm2.lastRunUsedJournal, isTrue);
      expect(bm2.lastRunInspectedFiles, equals(1));
      expect(snap2.totalFiles, equals(20));
      expect(snap2.changedFiles, equals(1));

      // 4. Siguiente copia sin cambios (superando journalMaxConsecutiveRuns: 1) sigue usando Journal obligado
      final snap3 = await bm2.runBackup(plan.id);
      expect(bm2.lastRunUsedJournal, isTrue);
      expect(bm2.lastRunInspectedFiles, equals(0));
      expect(snap3.totalFiles, equals(20));

      // 5. Escaneo completo manual (forceFullScan: true) desde el menú ⋮ recorre los 20 archivos y re-ancla
      final snap4 = await bm2.runBackup(plan.id, forceFullScan: true);
      expect(bm2.lastRunUsedJournal, isFalse);
      expect(bm2.lastRunInspectedFiles, equals(20));
      expect(snap4.totalFiles, equals(20));
      expect(bm2.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.active));
      bm2.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Restauración con política skipExisting vs overwrite, estimación de recuperación y auditoría', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_restore_policy_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync();
      final srcDir = Directory(p.join(tempRoot.path, 'src'))..createSync();
      final restoreDir = Directory(p.join(tempRoot.path, 'restore'))..createSync();

      await File(p.join(srcDir.path, 'a.txt')).writeAsString('contenido-backup-A');
      await File(p.join(srcDir.path, 'b.txt')).writeAsString('contenido-backup-B');
      await File(p.join(srcDir.path, 'ignorar.tmp')).writeAsString('temporal');

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final bm = BackupManager(supportDir: supportDir, backendProvider: () => backend);
      await bm.init();

      final plan = await bm.createPlan(name: 'Politicas', sourcePaths: [srcDir.path]);
      final snap = await bm.runBackup(plan.id);

      // Verificar log de auditoría del backup (PC 3)
      final backupEv = bm.events.first;
      expect(backupEv.hasAuditLog, isTrue);
      final backupAudit = await bm.loadAuditEntries(backupEv.id);
      expect(backupAudit.any((e) => e.action == AuditEntryAction.uploaded), isTrue);
      expect(backupAudit.any((e) => e.action == AuditEntryAction.excluded), isTrue);
      final auditTxt = await bm.exportAuditLogText(backupEv);
      expect(auditTxt, contains('Registro de auditoría'));

      // Pre-crear a.txt en destino con contenido local modificado
      final existingA = File(p.join(restoreDir.path, 'src', 'a.txt'));
      await existingA.parent.create(recursive: true);
      await existingA.writeAsString('version-local-intacta');

      // Estimación con skipExisting (PC 10)
      final loadedSnap = await bm.loadSnapshot(plan.id, snap.id);
      final estSkip = await bm.estimateRestore(
        entries: loadedSnap.entries,
        onlyRelativePath: null,
        targetDirectory: restoreDir.path,
        restoreToOriginalPaths: false,
        conflictPolicy: RestoreConflictPolicy.skipExisting,
      );
      expect(estSkip.totalFiles, equals(2));
      expect(estSkip.filesToRestore, equals(1));
      expect(estSkip.skippedExistingFiles, equals(1));
      expect(estSkip.hasEnoughSpace, isTrue);
      if (Platform.isLinux) {
        expect(estSkip.availableDiskBytes, isNotNull);
        expect(estSkip.availableDiskBytes!, greaterThan(0));
      }

      // Restaurar con skipExisting (PC 1): conserva a.txt local y crea b.txt
      final resSkip = await bm.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap.id,
        targetDirectory: restoreDir.path,
        conflictPolicy: RestoreConflictPolicy.skipExisting,
      );
      expect(resSkip.restoredFiles, equals(1));
      expect(resSkip.skippedFiles, equals(1));
      expect(await existingA.readAsString(), equals('version-local-intacta'));
      expect(
        await File(p.join(restoreDir.path, 'src', 'b.txt')).readAsString(),
        equals('contenido-backup-B'),
      );

      // Restaurar con overwrite (PC 2): sobrescribe a.txt con la versión del backup
      final resOver = await bm.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap.id,
        targetDirectory: restoreDir.path,
        conflictPolicy: RestoreConflictPolicy.overwrite,
      );
      expect(resOver.restoredFiles, equals(2));
      expect(resOver.skippedFiles, equals(0));
      expect(await existingA.readAsString(), equals('contenido-backup-A'));

      bm.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Verificación de integridad rápida y profunda (SHA-256) detecta packs ausentes o corruptos', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_verify_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync();
      final srcDir = Directory(p.join(tempRoot.path, 'src'))..createSync();

      await File(p.join(srcDir.path, 'doc.txt')).writeAsString('datos criticos verificables ' * 200);

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final bm = BackupManager(supportDir: supportDir, backendProvider: () => backend);
      await bm.init();

      final plan = await bm.createPlan(name: 'Integridad', sourcePaths: [srcDir.path]);
      await bm.runBackup(plan.id);

      // Verificación rápida automática tras finalizar el backup (activada por defecto)
      expect(bm.planById(plan.id)!.lastVerifyOk, isTrue);
      expect(bm.planById(plan.id)!.lastVerifiedAt, isNotNull);

      // 1. Verificación rápida manual: OK
      final quickOk = await bm.verifyPlanIntegrity(plan.id, deepVerify: false);
      expect(quickOk.isHealthy, isTrue);
      expect(quickOk.packsPresent, greaterThanOrEqualTo(1));
      expect(bm.planById(plan.id)!.lastVerifyOk, isTrue);

      // 2. Verificación profunda SHA-256: OK
      final deepOk = await bm.verifyPlanIntegrity(plan.id, deepVerify: true);
      expect(deepOk.isHealthy, isTrue);
      expect(deepOk.verifiedChunksCount, greaterThanOrEqualTo(1));
      expect(deepOk.corruptedChunksCount, equals(0));

      // 3. Corromper un byte de un pack en la nube simulada y verificar que deepVerify lo detecta
      final backupsCloudDir = Directory(p.join(cloudDir.parent.path, 'nube_simulada_backups'));
      final packFiles = backupsCloudDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.cucupack'))
          .toList();
      expect(packFiles, isNotEmpty);
      final targetPack = packFiles.first;
      final bytes = Uint8List.fromList(await targetPack.readAsBytes());
      bytes[bytes.length - 1] ^= 0xFF;
      await targetPack.writeAsBytes(bytes, flush: true);

      final deepBad = await bm.verifyPlanIntegrity(plan.id, deepVerify: true);
      expect(deepBad.isHealthy, isFalse);
      expect(deepBad.corruptedChunksCount, greaterThanOrEqualTo(1));
      expect(bm.planById(plan.id)!.lastVerifyOk, isFalse);

      // 4. Eliminar el pack en la nube y comprobar que la verificación rápida lo detecta
      await targetPack.delete();
      final quickBad = await bm.verifyPlanIntegrity(plan.id, deepVerify: false);
      expect(quickBad.isHealthy, isFalse);
      expect(quickBad.missingPackIds, isNotEmpty);

      bm.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Preservación POSIX en Linux: permisos, xattrs, symlinks y hard links', () async {
    if (!Platform.isLinux || !PosixMetadataBridge.isSupported) return;
    final posix = PosixMetadataBridge.instance!;
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_posix_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync();
      final srcDir = Directory(p.join(tempRoot.path, 'src'))..createSync();
      final restoreDir = Directory(p.join(tempRoot.path, 'restore'))..createSync();

      final fileA = File(p.join(srcDir.path, 'script.sh'));
      await fileA.writeAsString('#!/bin/sh\necho hola\n');
      expect(posix.chmod(fileA.path, 0x1E8 /* 0750 */), isTrue);

      // Intentar establecer un xattr user.* (puede no estar soportado en tmpfs)
      final xattrSet = posix.setXattr(
        fileA.path,
        'user.cucu_test',
        Uint8List.fromList(utf8.encode('valor_xattr_ok')),
      );

      // Crear symlink y hard link
      final symLink = Link(p.join(srcDir.path, 'enlace_sym'));
      await symLink.create('script.sh');

      final hardPath = p.join(srcDir.path, 'copia_hard.sh');
      expect(posix.createHardLink(fileA.path, hardPath), isTrue);

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final bm = BackupManager(supportDir: supportDir, backendProvider: () => backend);
      await bm.init();

      final plan = await bm.createPlan(name: 'PosixTest', sourcePaths: [srcDir.path]);
      final snap = await bm.runBackup(plan.id);

      await bm.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap.id,
        targetDirectory: restoreDir.path,
      );

      final restoredA = p.join(restoreDir.path, 'src', 'script.sh');
      final restoredHard = p.join(restoreDir.path, 'src', 'copia_hard.sh');
      final restoredSym = Link(p.join(restoreDir.path, 'src', 'enlace_sym'));

      // Permisos 0750
      final statA = posix.lstat(restoredA);
      expect(statA, isNotNull);
      expect(statA!.permissionBits, equals(0x1E8 /* 0750 */));

      // xattr preservado si el FS origen/destino lo soporta
      if (xattrSet) {
        final restoredMeta = posix.readMetadata(restoredA);
        expect(restoredMeta.xattrs['user.cucu_test'], isNotNull);
        expect(utf8.decode(base64Decode(restoredMeta.xattrs['user.cucu_test']!)), equals('valor_xattr_ok'));
      }

      // Symlink preservado
      expect(await FileSystemEntity.type(restoredSym.path, followLinks: false), equals(FileSystemEntityType.link));
      expect(await restoredSym.target(), equals('script.sh'));

      // Hard link comparte el mismo inodo en el destino restaurado
      final statHard = posix.lstat(restoredHard);
      expect(statHard, isNotNull);
      expect(statHard!.inodeKey, equals(statA.inodeKey));
      expect(statHard.nlink, greaterThanOrEqualTo(2));

      bm.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Pausar y reanudar ejecución en curso y Panel de Salud del backup', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_health_pause_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'))..createSync();
      final srcDir = Directory(p.join(tempRoot.path, 'src'))..createSync();

      for (var i = 0; i < 6; i++) {
        await File(p.join(srcDir.path, 'f_$i.txt')).writeAsString('linea $i ' * 200);
      }

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final bm = BackupManager(supportDir: supportDir, backendProvider: () => backend);
      await bm.init();

      // Sin planes → aviso
      expect(bm.computeHealthReport().overallLevel, equals(BackupHealthLevel.warning));

      final plan = await bm.createPlan(name: 'Salud', sourcePaths: [srcDir.path]);
      // Nunca ejecutado → aviso
      expect(bm.computeHealthReport().overallLevel, equals(BackupHealthLevel.warning));

      // Pausar y reanudar ejecución en curso: mientras esté pausado NO debe terminar
      var finished = false;
      final runFuture = bm.runBackup(plan.id).then((s) {
        finished = true;
        return s;
      });
      await Future<void>.delayed(Duration.zero);
      bm.pauseCurrentRun();
      expect(bm.isRunPaused, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(finished, isFalse);
      expect(bm.isRunning, isTrue);
      bm.resumeCurrentRun();
      expect(bm.isRunPaused, isFalse);
      final snap = await runFuture;
      expect(finished, isTrue);
      expect(snap.totalFiles, equals(6));

      // Al día y sin errores → healthy
      final healthy = bm.computeHealthReport();
      expect(healthy.overallLevel, equals(BackupHealthLevel.healthy));
      expect(healthy.protectedPlansCount, equals(1));

      // Plan pausado → warning
      await bm.pausePlan(plan.id);
      expect(bm.computeHealthReport().overallLevel, equals(BackupHealthLevel.warning));
      await bm.resumePlan(plan.id);

      // Plan muy atrasado respecto a su programación diaria → critical
      final overdueHealth = bm.computeHealthReport(
        now: DateTime.now().add(const Duration(days: 4)),
      );
      expect(overdueHealth.overallLevel, equals(BackupHealthLevel.critical));
      expect(overdueHealth.criticalPlansCount, equals(1));

      // Carpeta origen eliminada → critical
      await srcDir.delete(recursive: true);
      final missingSrcHealth = bm.computeHealthReport();
      expect(missingSrcHealth.overallLevel, equals(BackupHealthLevel.critical));
      expect(missingSrcHealth.planStatuses.first.missingSources, isNotEmpty);

      bm.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Cola silenciosa GC en segundo plano, exclusiones con barra (/) y papelera de Google Drive', () async {
    // 1. Exclusiones con ruta anidada `/` (ej. Proyectos/cache)
    expect(
      matchesBackupExcludePattern(
        'Documentos/Proyectos/cache/data.db',
        'data.db',
        const ['Proyectos/cache', 'Proyectos/temp'],
      ),
      isTrue,
    );
    expect(
      matchesBackupExcludePattern(
        'Documentos/Proyectos/otros/nota.txt',
        'nota.txt',
        const ['Proyectos/cache', 'Proyectos/temp'],
      ),
      isFalse,
    );

    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_gc_trash_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
      final localSyncDir = Directory(p.join(tempRoot.path, 'sync'))..createSync();
      final srcDir = Directory(p.join(tempRoot.path, 'src'))..createSync();

      // Crear varios archivos grandes para generar múltiples packs
      final rng = Random(77);
      for (var i = 0; i < 4; i++) {
        final bytes = Uint8List.fromList(List<int>.generate(120 * 1024, (_) => rng.nextInt(256)));
        await File(p.join(srcDir.path, 'big_$i.bin')).writeAsBytes(bytes, flush: true);
      }

      final appState = AppState(
        supportDir: supportDir,
        defaultSyncDir: localSyncDir,
      );
      await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      var gcCompletedCallbacks = 0;
      final bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => appState.activeDriveBackend,
        maxPackBytes: 150 * 1024, // fuerza varios packs separados
        onBackgroundCleanupCompleted: () => gcCompletedCallbacks++,
      );
      await bm.init();

      final plan = await bm.createPlan(name: 'GC', sourcePaths: [srcDir.path]);
      await bm.runBackup(plan.id);
      expect(bm.catalogForPlan(plan.id)!.packs.length, greaterThanOrEqualTo(2));

      // Purgar todas las versiones activas -> libera _isRunning al instante y borra packs en segundo plano
      final purgeRes = await bm.purgeVersionsNow(plan.id, includeActive: true);
      expect(purgeRes.expiredVersionsCount, equals(4));
      expect(bm.isRunning, isFalse);

      // Esperar a que el trabajador silencioso termine
      await bm.waitForBackgroundCleanup();
      expect(bm.hasBackgroundCleanup, isFalse);
      expect(gcCompletedCallbacks, greaterThanOrEqualTo(1));

      // AppState lee el tamaño de la papelera y permite vaciarla con emptyDriveTrash()
      await appState.refreshDriveQuota();
      expect(appState.storageTrashBytes, greaterThan(0));

      final freed = await appState.emptyDriveTrash();
      expect(freed, greaterThan(0));
      expect(appState.storageTrashBytes, equals(0));

      bm.dispose();
      appState.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Planificador no repite notificaciones ni eventos cada 10 min tras BackupMissingFilesWarning al renombrar carpeta',
      () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_shield_no_spam_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final folderA = Directory(p.join(tempRoot.path, 'CarpetaA'));
      final folderB = Directory(p.join(tempRoot.path, 'CarpetaB'));
      await folderA.create(recursive: true);
      await folderB.create(recursive: true);
      for (var i = 0; i < 8; i++) {
        await File(p.join(folderA.path, 'doc_$i.txt')).writeAsString('contenido A $i');
      }
      await File(p.join(folderB.path, 'keep.txt')).writeAsString('contenido B');

      final backend = SimulatedDriveBackend(
        cloudStorageDir: Directory(p.join(tempRoot.path, 'cloud')),
      );

      final notifications = <(String planName, Object error)>[];
      final bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-shield-nospam',
        onScheduledBackupFailed: (plan, err) => notifications.add((plan.name, err)),
      );
      await bm.init(enableScheduler: false);

      final plan = await bm.createPlan(
        name: 'Documentos',
        sourcePaths: [folderA.path, folderB.path],
        schedule: BackupSchedule.hourly,
      );

      // 1. Copia inicial exitosa (9 archivos activos)
      final t0 = DateTime.utc(2027, 1, 2, 8, 0);
      await bm.runBackup(plan.id, timestampOverride: t0);
      expect(bm.catalogForPlan(plan.id)?.snapshots.length, equals(1));
      final eventsAfterFull = bm.events.length;

      // 2. El usuario renombra CarpetaA -> faltan 8 de 9 archivos activos
      final renamedA = await folderA.rename(p.join(tempRoot.path, 'CarpetaA_renombrada'));

      // 3. Primera comprobación vencida -> dispara escudo UNA sola vez
      final tDue = t0.add(const Duration(hours: 2));
      await bm.checkScheduledBackups(nowOverride: tDue);

      expect(notifications.length, equals(1));
      expect(notifications.single.$2, isA<BackupMissingFilesWarning>());
      final warn = notifications.single.$2 as BackupMissingFilesWarning;
      expect(warn.missingCount, equals(8));
      expect(warn.totalActiveCount, equals(9));
      expect(bm.pendingMissingFilesWarnings.length, equals(1));
      expect(bm.pendingMissingFilesWarningFor(plan.id), isNotNull);
      expect(bm.events.length, equals(eventsAfterFull + 1));
      expect(bm.unreviewedWarningCount, equals(1));

      // 4. Simular 6 ticks del temporizador (cada 10 minutos, durante 1 hora)
      //    NO debe volver a notificar, NO debe añadir más eventos ni re-ejecutar
      for (var tick = 1; tick <= 6; tick++) {
        await bm.checkScheduledBackups(nowOverride: tDue.add(Duration(minutes: 10 * tick)));
      }
      expect(notifications.length, equals(1));
      expect(bm.events.length, equals(eventsAfterFull + 1));
      expect(bm.unreviewedWarningCount, equals(1));

      // 5. Salud del plan refleja el aviso pendiente del escudo
      final health = bm.computeHealthReport(now: tDue.add(const Duration(minutes: 30)));
      expect(
        health.planStatuses.single.issues.any((i) => i.contains('Escudo de seguridad activado')),
        isTrue,
      );

      // 5b. Tras reiniciar BackupManager, el estado del escudo persiste y sigue sin spamear
      bm.dispose();
      final bmRestarted = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-shield-nospam',
        onScheduledBackupFailed: (plan, err) => notifications.add((plan.name, err)),
      );
      await bmRestarted.init(enableScheduler: false);
      expect(bmRestarted.pendingMissingFilesWarningFor(plan.id)?.missingCount, equals(8));
      await bmRestarted.checkScheduledBackups(nowOverride: tDue.add(const Duration(hours: 2)));
      expect(notifications.length, equals(1));
      bmRestarted.dispose();

      // 5c. Al actualizar desde un backups_config.json antiguo (sin campo pendingMissingFilesWarnings),
      //     reconstruye inmediatamente el aviso del escudo desde el último evento de seguridad
      final cfgFile = File(p.join(supportDir.path, 'backups_config.json'));
      final rawCfg = jsonDecode(await cfgFile.readAsString()) as Map<String, dynamic>;
      rawCfg.remove('pendingMissingFilesWarnings');
      await cfgFile.writeAsString(jsonEncode(rawCfg));

      final bmUpgraded = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-shield-nospam',
        onScheduledBackupFailed: (plan, err) => notifications.add((plan.name, err)),
      );
      await bmUpgraded.init(enableScheduler: false);
      expect(bmUpgraded.pendingMissingFilesWarningFor(plan.id)?.missingCount, equals(8));
      expect(bmUpgraded.pendingMissingFilesWarningFor(plan.id)?.totalActiveCount, equals(9));
      expect(
        bmUpgraded
            .computeHealthReport(now: tDue.add(const Duration(hours: 2)))
            .planStatuses
            .single
            .issues
            .any((i) => i.contains('Escudo de seguridad activado')),
        isTrue,
      );

      // 6. Al actualizar el plan con la carpeta renombrada y resolver manualmente,
      //    se limpia el estado pendiente y las copias vuelven a funcionar normalmente.
      await bmUpgraded.updatePlan(
        bmUpgraded.planById(plan.id)!.copyWith(sourcePaths: [renamedA.path, folderB.path]),
      );
      expect(bmUpgraded.pendingMissingFilesWarnings, isEmpty);

      await bmUpgraded.runBackup(
        plan.id,
        timestampOverride: tDue.add(const Duration(hours: 2)),
        missingFilesBehavior: MissingFilesBehavior.deactivateMissing,
      );
      expect(bmUpgraded.pendingMissingFilesWarnings, isEmpty);
      expect(bmUpgraded.catalogForPlan(plan.id)?.snapshots.length, equals(2));

      bmUpgraded.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Planificador aplica backoff y deduplica notificaciones ante errores persistentes', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_backup_sched_backoff_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final sourceDir = Directory(p.join(tempRoot.path, 'Datos'));
      await sourceDir.create(recursive: true);
      await File(p.join(sourceDir.path, 'a.txt')).writeAsString('contenido backoff');

      final backend = _FailingPackBackend(
        cloudStorageDir: Directory(p.join(tempRoot.path, 'cloud')),
        failOnPackUploadNumber: 1,
      );

      final notifications = <(String planName, Object error)>[];
      final bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
        hostNameOverride: 'pc-backoff',
        onScheduledBackupFailed: (plan, err) => notifications.add((plan.name, err)),
      );
      await bm.init(enableScheduler: false);

      await bm.createPlan(
        name: 'Plan Red',
        sourcePaths: [sourceDir.path],
        schedule: BackupSchedule.hourly,
      );

      final t0 = DateTime.utc(2027, 1, 2, 10, 0);
      // 1. Primer intento programado falla -> 1 notificación, 1 evento de error
      await bm.checkScheduledBackups(nowOverride: t0);
      expect(notifications.length, equals(1));
      expect(bm.events.length, equals(1));

      // 2. A los 10 y 20 minutos -> respetando backoff de 30 min, no reintenta ni notifica
      await bm.checkScheduledBackups(nowOverride: t0.add(const Duration(minutes: 10)));
      await bm.checkScheduledBackups(nowOverride: t0.add(const Duration(minutes: 20)));
      expect(notifications.length, equals(1));
      expect(bm.events.length, equals(1));

      // 3. A los 31 minutos -> reintenta una vez, vuelve a fallar con el mismo error:
      //    registra el reintento en eventos pero NO spamea otra notificación de escritorio
      await bm.checkScheduledBackups(nowOverride: t0.add(const Duration(minutes: 31)));
      expect(bm.events.length, equals(2));
      expect(notifications.length, equals(1));

      // 4. Si se resuelve el problema y pasa el siguiente backoff (1 h), se completa con éxito
      backend.failOnPackUploadNumber = null;
      await bm.checkScheduledBackups(nowOverride: t0.add(const Duration(hours: 2)));
      expect(bm.events.first.status, equals(BackupEventStatus.success));

      bm.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });
}

class _FailingPackBackend extends SimulatedDriveBackend {
  _FailingPackBackend({
    required super.cloudStorageDir,
    this.failOnPackUploadNumber,
  });

  int? failOnPackUploadNumber;
  int packUploadCount = 0;

  @override
  Future<RemoteDriveItem> uploadFile({
    required File localFile,
    required String relativePath,
    String? existingDriveId,
    String remoteRootFolderName = 'CucuDrive',
    bool skipRemoteExistenceCheck = false,
    void Function(int bytesSent, int totalBytes)? onProgress,
  }) async {
    if (relativePath.endsWith('.cucupack')) {
      final next = packUploadCount + 1;
      if (failOnPackUploadNumber != null && next == failOnPackUploadNumber) {
        throw Exception('Corte simulado en pack #$next');
      }
      final res = await super.uploadFile(
        localFile: localFile,
        relativePath: relativePath,
        existingDriveId: existingDriveId,
        remoteRootFolderName: remoteRootFolderName,
        skipRemoteExistenceCheck: skipRemoteExistenceCheck,
        onProgress: onProgress,
      );
      packUploadCount++;
      return res;
    }
    return super.uploadFile(
      localFile: localFile,
      relativePath: relativePath,
      existingDriveId: existingDriveId,
      remoteRootFolderName: remoteRootFolderName,
      skipRemoteExistenceCheck: skipRemoteExistenceCheck,
      onProgress: onProgress,
    );
  }
}
