import 'dart:io';

import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/backup/backup_models.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/screens/backup_config_transfer_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'Exportar e importar planes de backup preserva rutas, exclusiones, políticas, hooks y SFTP sin contraseñas en claro',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_cfg_transfer_');
      try {
        final supportSrc = Directory(p.join(tempRoot.path, 'support_pc1'));
        final supportDst = Directory(p.join(tempRoot.path, 'support_pc2'));
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final exportFile = File(p.join(tempRoot.path, 'export', 'planes.json'));

        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
        final bmSrc = BackupManager(
          supportDir: supportSrc,
          backendProvider: () => backend,
          hostNameOverride: 'pc-origen',
        );
        await bmSrc.init(enableScheduler: false);
        await bmSrc.setDeviceName('PC Oficina');

        final customPol = await bmSrc.createCustomPolicy(
          name: 'Fiscal 180 días',
          description: 'Retención fiscal',
          maxVersionsExists: 15,
          retainExtraDays: 180,
          maxVersionsDeleted: 2,
          retainOnlyDays: 180,
        );

        final localPlan = await bmSrc.createPlan(
          name: 'Contabilidad Cifrada',
          sourcePaths: ['/home/robert/Contabilidad', '/home/robert/clave.kdbx'],
          excludePatterns: const ['*.tmp', 'cache/'],
          retentionPolicyId: customPol.id,
          schedule: BackupSchedule.daily,
          enableEncryption: true,
          encryptionPassword: 'SUPER_SECRET_AES_888',
          preBackupCommand: 'echo pre-check',
          postBackupCommand: '/usr/local/bin/notify.sh',
        );

        final sftpPlan = await bmSrc.createPlan(
          name: 'Servidor Web Producción',
          sourcePaths: const ['/var/www', '/etc/nginx/nginx.conf'],
          sftpSource: const SftpSourceConfig(
            host: 'prod.ejemplo.com',
            port: 2222,
            username: 'deploy',
            authType: SftpAuthType.password,
            hostKeyFingerprint: 'ssh-ed25519 SHA256:abcdef123456',
          ),
          sftpPassword: 'SUPER_SECRET_SFTP_999',
          retentionPolicyId: RetentionPolicy.preset90DaysId,
          schedule: BackupSchedule.weekly,
          preBackupCommand: 'mysqldump app > /var/www/dump.sql',
          runHooksLocallyOnSftp: false,
        );

        final exported = await bmSrc.exportPlansConfigToFile(exportFile);
        expect(exported.plansCount, equals(2));
        expect(exported.customPoliciesCount, equals(1));

        // Verificar que NINGUNA contraseña en claro quedó escrita en el archivo
        final rawText = await exportFile.readAsString();
        expect(rawText, isNot(contains('SUPER_SECRET_AES_888')));
        expect(rawText, isNot(contains('SUPER_SECRET_SFTP_999')));
        expect(rawText, contains('Contabilidad Cifrada'));
        expect(rawText, contains('prod.ejemplo.com'));
        expect(rawText, contains('Fiscal 180 días'));
        expect(rawText, contains('mysqldump app > /var/www/dump.sql'));

        // Importar en una instalación limpia (segundo equipo)
        final bmDst = BackupManager(
          supportDir: supportDst,
          backendProvider: () => backend,
          hostNameOverride: 'pc-nuevo',
        );
        await bmDst.init(enableScheduler: false);
        await bmDst.setDeviceName('Portátil Nuevo');
        expect(bmDst.plans, isEmpty);

        final bundle = await BackupManager.parsePlansConfigFile(exportFile);
        expect(bundle.sourceDeviceName, equals('PC Oficina'));
        expect(bundle.plans.length, equals(2));
        expect(bundle.customPolicies.length, equals(1));

        final importRes = await bmDst.importPlansConfig(
          bundle,
          forceManualSchedule: true,
        );
        expect(importRes.importedCount, equals(2));
        expect(importRes.updatedCount, equals(0));
        expect(importRes.skippedCount, equals(0));
        expect(importRes.importedPoliciesCount, equals(1));

        final importedLocal = bmDst.planById(localPlan.id)!;
        expect(importedLocal.name, equals('Contabilidad Cifrada'));
        expect(importedLocal.sourcePaths, equals(['/home/robert/Contabilidad', '/home/robert/clave.kdbx']));
        expect(importedLocal.excludePatterns, equals(['*.tmp', 'cache/']));
        expect(importedLocal.retentionPolicyId, equals(customPol.id));
        expect(importedLocal.enableEncryption, isTrue);
        expect(importedLocal.preBackupCommand, equals('echo pre-check'));
        expect(importedLocal.postBackupCommand, equals('/usr/local/bin/notify.sh'));
        expect(importedLocal.schedule, equals(BackupSchedule.manual));
        expect(bmDst.policyById(customPol.id).retainOnlyDays, equals(180));

        final importedSftp = bmDst.planById(sftpPlan.id)!;
        expect(importedSftp.isSftpPlan, isTrue);
        expect(importedSftp.sftpSource!.host, equals('prod.ejemplo.com'));
        expect(importedSftp.sftpSource!.port, equals(2222));
        expect(importedSftp.sftpSource!.username, equals('deploy'));
        expect(importedSftp.sftpSource!.hostKeyFingerprint, equals('ssh-ed25519 SHA256:abcdef123456'));
        expect(importedSftp.sourcePaths, equals(['/var/www', '/etc/nginx/nginx.conf']));
        expect(importedSftp.preBackupCommand, equals('mysqldump app > /var/www/dump.sql'));

        // Reimportar sin sobrescribir -> omite ambos
        final resSkip = await bmDst.importPlansConfig(bundle, overwriteExisting: false);
        expect(resSkip.importedCount, equals(0));
        expect(resSkip.skippedCount, equals(2));

        // Reimportar con sobrescritura y conservando programación original
        final resUpdate = await bmDst.importPlansConfig(
          bundle,
          overwriteExisting: true,
          forceManualSchedule: false,
        );
        expect(resUpdate.updatedCount, equals(2));
        expect(bmDst.planById(localPlan.id)!.schedule, equals(BackupSchedule.daily));
        expect(bmDst.planById(sftpPlan.id)!.schedule, equals(BackupSchedule.weekly));

        // Formato inválido lanza FormatException
        expect(() => BackupManager.parsePlansConfigJson('{"format":"otro"}'), throwsFormatException);
        expect(() => BackupManager.parsePlansConfigJson('no-es-json'), throwsFormatException);

        bmSrc.dispose();
        bmDst.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'UI Exportar e Importar planes de backup muestra vista previa, advertencias y transfiere la configuración',
    (tester) async {
      late Directory tempRoot;
      late Directory exportDir;
      late BackupManager bmSrc;
      late BackupManager bmDst;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_cfg_ui_');
        exportDir = Directory(p.join(tempRoot.path, 'exports'));
        await exportDir.create(recursive: true);
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);

        bmSrc = BackupManager(
          supportDir: Directory(p.join(tempRoot.path, 's1')),
          backendProvider: () => backend,
          hostNameOverride: 'pc-1',
        );
        await bmSrc.init(enableScheduler: false);
        await bmSrc.createPlan(
          name: 'Documentos UI',
          sourcePaths: const ['/home/user/Docs'],
          enableEncryption: true,
          encryptionPassword: 'clave_ui_segura',
          preBackupCommand: 'echo hola',
        );

        bmDst = BackupManager(
          supportDir: Directory(p.join(tempRoot.path, 's2')),
          backendProvider: () => backend,
          hostNameOverride: 'pc-2',
        );
        await bmDst.init(enableScheduler: false);
      });

      addTearDown(() async {
        await tester.runAsync(() async {
          bmSrc.dispose();
          bmDst.dispose();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      ({File file, int plansCount, int customPoliciesCount})? exportResult;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () async {
                    exportResult = await showExportBackupPlansDialog(
                      ctx,
                      backupManager: bmSrc,
                      pickDirectoryOverride: () async => exportDir.path,
                    );
                  },
                  child: const Text('Abrir Exportar'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Abrir Exportar'));
      await tester.pumpAndSettle();
      expect(find.text('Exportar planes de backup'), findsOneWidget);
      expect(find.text('Documentos UI'), findsOneWidget);

      await tester.tap(find.byKey(const Key('export_plans_confirm_btn')));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump();
        if (exportResult != null) break;
      }
      await tester.pumpAndSettle();
      expect(exportResult, isNotNull);
      expect(exportResult!.plansCount, equals(1));
      expect(exportResult!.file.existsSync(), isTrue);

      // Ahora probar el diálogo de Importación en bmDst
      final bundle = BackupManager.parsePlansConfigJson(exportResult!.file.readAsStringSync());
      BackupConfigImportResult? importResult;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () async {
                    importResult = await showImportBackupPlansDialog(
                      ctx,
                      backupManager: bmDst,
                      bundle: bundle,
                    );
                  },
                  child: const Text('Abrir Importar'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Abrir Importar'));
      await tester.pumpAndSettle();
      expect(find.text('Importar planes de backup'), findsOneWidget);
      expect(find.text('Documentos UI'), findsOneWidget);
      expect(find.textContaining('contraseñas de cifrado'), findsOneWidget);

      await tester.tap(find.byKey(const Key('import_plans_confirm_btn')));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump();
        if (importResult != null) break;
      }
      await tester.pumpAndSettle();

      expect(importResult, isNotNull);
      expect(importResult!.importedCount, equals(1));
      expect(bmDst.plans.length, equals(1));
      expect(bmDst.plans.first.name, equals('Documentos UI'));
      expect(bmDst.plans.first.preBackupCommand, equals('echo hola'));
    },
  );
}
