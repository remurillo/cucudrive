import 'dart:convert';
import 'dart:io';

import 'package:cucu_drive/backup/backup_crypto.dart';
import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/backup/backup_models.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/offline_recovery.dart';
import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:cucu_drive/vault/vault_crypto.dart';
import 'package:cucu_drive/vault/vault_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  group('OfflineVaultRecovery (sin Google Drive API)', () {
    test('descubre Bóveda anidada en Takeout y descifra bit a bit con contraseña y clave de recuperación',
        () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_offline_vault_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
      // Simulamos la ruta típica al descomprimir Google Takeout
      final takeoutDriveRoot = Directory(p.join(tmp.path, 'Takeout', 'Drive'))
        ..createSync(recursive: true);

      final backend = SimulatedDriveBackend(cloudStorageDir: takeoutDriveRoot);
      final vault = VaultEngine(
        supportDir: supportDir,
        backendProvider: () => backend,
        cloudOnly: true,
        enableBackgroundWatchers: false,
        integrateWithDesktop: false,
        kdfIterationsOverride: 1000,
      );

      await vault.init();
      final recoveryKey = await vault.createVault(
        password: 'clave-boveda-offline',
        mode: VaultAccessMode.cloudOnDemand,
      );

      // Subir estructura anidada con tildes y archivo binario grande
      await vault.createFolderInVault('Finanzas');
      await vault.createFolderInVault('Finanzas/2026');
      await vault.createFolderInVault('Carpeta Vacía');

      final staging = Directory(p.join(tmp.path, 'staging'))..createSync();
      final docBytes = List<int>.generate(95 * 1024, (i) => (i * 73 + 11) & 0xFF);
      final noteBytes = utf8.encode('Notas confidenciales: áéíóú ñ €');

      final f1 = File(p.join(staging.path, 'Declaración-2026.pdf'))..writeAsBytesSync(docBytes);
      final f2 = File(p.join(staging.path, 'clave_maestra.txt'))..writeAsBytesSync(noteBytes);

      await vault.uploadFilesToVault([f1], targetFolder: 'Finanzas/2026');
      await vault.uploadFilesToVault([f2]);

      await vault.lock();
      vault.dispose();

      // A partir de aquí NO existe VaultEngine ni DriveBackend: recuperación 100 % offline
      final info = await OfflineVaultRecovery.discoverAndInspect(
        Directory(p.join(tmp.path, 'Takeout')),
      );
      expect(info, isNotNull);
      expect(info!.encryptedFilesCount, 2);
      expect(info.encryptedFoldersCount, 3);

      // 1. Contraseña incorrecta debe rechazarse
      final badDest = Directory(p.join(tmp.path, 'out_bad'));
      await expectLater(
        () => OfflineVaultRecovery.recoverToDirectory(
          vaultInfo: info,
          destinationDir: badDest,
          password: 'password-equivocada',
        ),
        throwsA(isA<VaultCryptoException>()),
      );

      // 2. Recuperación offline con contraseña
      final outPw = Directory(p.join(tmp.path, 'out_password'));
      final resPw = await OfflineVaultRecovery.recoverToDirectory(
        vaultInfo: info,
        destinationDir: outPw,
        password: 'clave-boveda-offline',
      );
      expect(resPw.decryptedFiles, 2);
      expect(resPw.decryptedFolders, 3);
      expect(resPw.warnings, isEmpty);
      expect(
        File(p.join(outPw.path, 'Finanzas', '2026', 'Declaración-2026.pdf')).readAsBytesSync(),
        equals(docBytes),
      );
      expect(
        File(p.join(outPw.path, 'clave_maestra.txt')).readAsBytesSync(),
        equals(noteBytes),
      );
      expect(Directory(p.join(outPw.path, 'Carpeta Vacía')).existsSync(), isTrue);

      // 3. Recuperación offline con clave de recuperación
      final outRec = Directory(p.join(tmp.path, 'out_recovery'));
      final resRec = await OfflineVaultRecovery.recoverToDirectory(
        vaultInfo: info,
        destinationDir: outRec,
        recoveryKey: recoveryKey,
      );
      expect(resRec.decryptedFiles, 2);
      expect(
        File(p.join(outRec.path, 'Finanzas', '2026', 'Declaración-2026.pdf')).readAsBytesSync(),
        equals(docBytes),
      );
    });
  });

  group('OfflineBackupRecovery (sin Google Drive API)', () {
    test('descubre y restaura backups cifrados AES-256 y sin cifrar desde carpeta local (Takeout)',
        () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_offline_backup_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
      final takeoutDriveRoot = Directory(p.join(tmp.path, 'Takeout', 'Drive'))
        ..createSync(recursive: true);
      final srcEncrypted = Directory(p.join(tmp.path, 'src_encrypted'))..createSync();
      final srcPlain = Directory(p.join(tmp.path, 'src_plain'))..createSync();

      final bigPayload = List<int>.generate(140 * 1024, (i) => (i * 29 + 5) & 0xFF);
      final txtPayload = 'Documento importante de backup cifrado AES-256'.codeUnits;
      final plainPayload = 'Archivo sin cifrar en backup estándar'.codeUnits;

      File(p.join(srcEncrypted.path, 'sub', 'memoria.bin'))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(bigPayload);
      File(p.join(srcEncrypted.path, 'nota.txt')).writeAsBytesSync(txtPayload);
      File(p.join(srcPlain.path, 'guia.md')).writeAsBytesSync(plainPayload);

      final backend = SimulatedDriveBackend(cloudStorageDir: takeoutDriveRoot);
      final manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => backend,
      );
      await manager.init(enableScheduler: false);

      final encPlan = await manager.createPlan(
        name: 'Documentos Privados',
        sourcePaths: [srcEncrypted.path],
        schedule: BackupSchedule.manual,
        enableEncryption: true,
        encryptionPassword: 'mi-clave-backup-aes256',
        enableCompression: true,
        enableDeduplication: true,
      );
      await manager.runBackup(encPlan.id, password: 'mi-clave-backup-aes256');

      final plainPlan = await manager.createPlan(
        name: 'Notas Públicas',
        sourcePaths: [srcPlain.path],
        schedule: BackupSchedule.manual,
        enableEncryption: false,
        enableCompression: true,
        enableDeduplication: true,
      );
      await manager.runBackup(plainPlan.id);

      manager.dispose();

      // Recuperación 100 % offline desde la carpeta raíz de Takeout (sin BackupManager ni API)
      final discovered = await OfflineBackupRecovery.discoverPlans(
        Directory(p.join(tmp.path, 'Takeout')),
      );
      expect(discovered.length, 2);

      final foundEnc = discovered.firstWhere((p) => p.planName == 'Documentos Privados');
      final foundPlain = discovered.firstWhere((p) => p.planName == 'Notas Públicas');

      expect(foundEnc.encrypted, isTrue);
      expect(foundEnc.missingPackIds, isEmpty);
      expect(foundEnc.restorableSnapshots, isNotEmpty);

      expect(foundPlain.encrypted, isFalse);
      expect(foundPlain.missingPackIds, isEmpty);
      expect(foundPlain.restorableSnapshots, isNotEmpty);

      // 1. Contraseña incorrecta debe fallar en el plan cifrado
      await expectLater(
        () => OfflineBackupRecovery.restoreSnapshot(
          planInfo: foundEnc,
          snapshotId: foundEnc.restorableSnapshots.first.id,
          destinationDir: Directory(p.join(tmp.path, 'restore_bad')),
          password: 'clave-incorrecta',
        ),
        throwsA(isA<BackupDecryptionException>()),
      );

      // 2. Restauración offline del backup cifrado AES-256
      final outEnc = Directory(p.join(tmp.path, 'restore_enc'));
      final resEnc = await OfflineBackupRecovery.restoreSnapshot(
        planInfo: foundEnc,
        snapshotId: foundEnc.restorableSnapshots.first.id,
        destinationDir: outEnc,
        password: 'mi-clave-backup-aes256',
      );
      expect(resEnc.restoredFiles, 2);
      expect(resEnc.warnings, isEmpty);

      // Localizar los archivos restaurados (el plan guarda el nombre de carpeta raíz origen)
      final restoredEncFiles = outEnc
          .listSync(recursive: true)
          .whereType<File>()
          .toList();
      final restoredBin = restoredEncFiles.firstWhere((f) => f.path.endsWith('memoria.bin'));
      final restoredTxt = restoredEncFiles.firstWhere((f) => f.path.endsWith('nota.txt'));
      expect(restoredBin.readAsBytesSync(), equals(bigPayload));
      expect(restoredTxt.readAsBytesSync(), equals(txtPayload));

      // 3. Restauración offline del backup sin cifrar
      final outPlain = Directory(p.join(tmp.path, 'restore_plain'));
      final resPlain = await OfflineBackupRecovery.restoreSnapshot(
        planInfo: foundPlain,
        snapshotId: foundPlain.restorableSnapshots.first.id,
        destinationDir: outPlain,
      );
      expect(resPlain.restoredFiles, 1);
      final restoredGuia = outPlain
          .listSync(recursive: true)
          .whereType<File>()
          .firstWhere((f) => f.path.endsWith('guia.md'));
      expect(restoredGuia.readAsBytesSync(), equals(plainPayload));
    });
  });

  group('UI de recuperación offline sin cuenta de Google Drive', () {
    testWidgets('Permite abrir asistentes offline en Bóveda y Backups sin cuenta vinculada',
        (tester) async {
      final tmp = Directory.systemTemp.createTempSync('cucu_offline_ui_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
      final syncDir = Directory(p.join(tmp.path, 'sync'))..createSync();

      late AppState appState;
      late BackupManager backupManager;
      late VaultEngine vaultEngine;

      await tester.runAsync(() async {
        appState = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: false);
        backupManager = BackupManager(supportDir: supportDir, backendProvider: () => null);
        await backupManager.init(enableScheduler: false);
        vaultEngine = VaultEngine(
          supportDir: supportDir,
          backendProvider: () => null,
          enableBackgroundWatchers: false,
          integrateWithDesktop: false,
        );
        await vaultEngine.init();
      });

      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          vaultEngine.dispose();
          backupManager.dispose();
          appState.dispose();
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(
            state: appState,
            backupManager: backupManager,
            vaultEngine: vaultEngine,
            isAndroidOverride: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Abrir pestaña Bóveda sin cuenta vinculada -> botón de recuperación offline visible
      await tester.tap(find.text('Bóveda').first);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('btn_vault_offline_recovery')), findsOneWidget);

      await tester.tap(find.byKey(const Key('btn_vault_offline_recovery')));
      await tester.pumpAndSettle();
      expect(find.text('Recuperar Bóveda offline (sin Google API)'), findsOneWidget);
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();

      // 2. Abrir pestaña Backups sin cuenta vinculada -> botón de recuperación offline visible
      await tester.tap(find.text('Backups').first);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('btn_backup_offline_recovery')), findsOneWidget);

      await tester.tap(find.byKey(const Key('btn_backup_offline_recovery')));
      await tester.pumpAndSettle();
      expect(find.text('Restaurar backup offline (sin Google API)'), findsOneWidget);
      await tester.tap(find.text('Cancelar'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
    });
  });
}
