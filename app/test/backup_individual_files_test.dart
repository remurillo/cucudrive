import 'dart:io';

import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/backup/backup_journal.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/screens/backups_screen.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'Plan local con ficheros individuales y carpetas mezcladas: respalda, ignora hermanos, verifica salud y restaura a ruta original y destino nuevo',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_single_files_');
      try {
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final dirA = Directory(p.join(tempRoot.path, 'dirA'));
        final dirB = Directory(p.join(tempRoot.path, 'dirB'));
        final folderDir = Directory(p.join(tempRoot.path, 'Carpeta'));
        final restoreDir = Directory(p.join(tempRoot.path, 'Restaurado'));
        await dirA.create(recursive: true);
        await dirB.create(recursive: true);
        await folderDir.create(recursive: true);

        final fileA = File(p.join(dirA.path, 'nota.txt'));
        final siblingIgnored = File(p.join(dirA.path, 'ignorado.txt'));
        final fileB = File(p.join(dirB.path, 'nota.txt'));
        final folderFile = File(p.join(folderDir.path, 'sub.txt'));

        await fileA.writeAsString('contenido A v1');
        await siblingIgnored.writeAsString('no debe entrar en el backup');
        await fileB.writeAsString('contenido B');
        await folderFile.writeAsString('contenido carpeta');

        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
        final bm = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-files',
        );
        await bm.init(enableScheduler: false);

        final plan = await bm.createPlan(
          name: 'Archivos clave',
          sourcePaths: [fileA.path, fileB.path, folderDir.path],
        );

        final snap1 = await bm.runBackup(plan.id);
        expect(snap1.totalFiles, equals(3));

        final loaded1 = await bm.loadSnapshot(plan.id, snap1.id);
        final rels1 = loaded1.entries.where((e) => !e.isFolder).map((e) => e.relativePath).toSet();
        expect(rels1, equals({'nota.txt', 'nota.txt_2', 'Carpeta/sub.txt'}));

        // Salud del plan: 0 problemas aunque 2 rutas origen sean ficheros individuales
        final healthOk = bm.computeHealthReport();
        expect(healthOk.criticalPlansCount, equals(0));
        expect(healthOk.planStatuses.single.missingSources, isEmpty);

        // Modificar fichero individual y hacer incremental
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await fileA.writeAsString('contenido A v2 actualizado');
        final snap2 = await bm.runBackup(plan.id);
        expect(snap2.totalFiles, equals(3));

        // Borrar fichero individual en origen -> salud detecta ruta ausente
        await fileA.delete();
        final healthMissing = bm.computeHealthReport();
        expect(healthMissing.criticalPlansCount, equals(1));
        expect(healthMissing.planStatuses.single.missingSources, equals([fileA.path]));

        // Restaurar fichero individual a su ubicación original
        final restoredOrig = await bm.restoreFromSnapshot(
          planId: plan.id,
          snapshotId: snap2.id,
          onlyRelativePath: 'nota.txt',
          restoreToOriginalPaths: true,
        );
        expect(restoredOrig.restoredFiles, equals(1));
        expect(await fileA.exists(), isTrue);
        expect(await fileA.readAsString(), equals('contenido A v2 actualizado'));

        // Restaurar todo el snapshot a una carpeta destino nueva
        final restoredAll = await bm.restoreFromSnapshot(
          planId: plan.id,
          snapshotId: snap2.id,
          targetDirectory: restoreDir.path,
        );
        expect(restoredAll.restoredFiles, equals(3));
        expect(
          await File(p.join(restoreDir.path, 'nota.txt')).readAsString(),
          equals('contenido A v2 actualizado'),
        );
        expect(
          await File(p.join(restoreDir.path, 'nota.txt_2')).readAsString(),
          equals('contenido B'),
        );
        expect(
          await File(p.join(restoreDir.path, 'Carpeta', 'sub.txt')).readAsString(),
          equals('contenido carpeta'),
        );

        bm.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  test(
    'Plan solo con fichero individual y Journal persistente acelera incrementales y sobrevive al reinicio',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_single_file_journal_');
      try {
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final parentDir = Directory(p.join(tempRoot.path, 'configs'));
        await parentDir.create(recursive: true);

        final targetFile = File(p.join(parentDir.path, 'app.conf'));
        final siblingFile = File(p.join(parentDir.path, 'otro.conf'));
        await targetFile.writeAsString('port=8080\n');
        await siblingFile.writeAsString('ignored=1\n');

        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
        final bm1 = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-jfile',
        );
        await bm1.init(enableScheduler: false);

        final plan = await bm1.createPlan(
          name: 'Solo Config',
          sourcePaths: [targetFile.path],
          enableJournal: true,
          journalPersistAcrossRestarts: true,
        );

        await bm1.runBackup(plan.id);
        expect(bm1.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.active));

        // Modificar fichero hermano (no incluido) y luego el fichero vigilado
        await siblingFile.writeAsString('ignored=2\n');
        await targetFile.writeAsString('port=9090\nmode=prod\n');
        await Future<void>.delayed(const Duration(milliseconds: 150));

        final snap2 = await bm1.runBackup(plan.id);
        expect(bm1.lastRunUsedJournal, isTrue);
        expect(snap2.totalFiles, equals(1));
        bm1.dispose();

        // Reiniciar BackupManager: debe restaurar el diario persistido aunque no haya carpetas raíz
        final bm2 = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-jfile',
        );
        await bm2.init(enableScheduler: false);
        expect(bm2.journalStateForPlan(plan.id).status, equals(BackupJournalStatus.active));

        final restoreDir = Directory(p.join(tempRoot.path, 'restored'));
        await bm2.restoreFromSnapshot(
          planId: plan.id,
          snapshotId: snap2.id,
          targetDirectory: restoreDir.path,
        );
        expect(
          await File(p.join(restoreDir.path, 'app.conf')).readAsString(),
          equals('port=9090\nmode=prod\n'),
        );

        bm2.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'Editor de plan local muestra botones Añadir carpeta y Añadir archivos y distingue icono de fichero',
    (tester) async {
      late Directory tempRoot;
      late File sampleFile;
      late AppState state;
      late BackupManager bm;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_single_file_ui_');
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
        sampleFile = File(p.join(tempRoot.path, 'informe.pdf'));
        await sampleFile.writeAsString('%PDF-1.7 ejemplo');

        state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        bm = BackupManager(
          supportDir: supportDir,
          backendProvider: () => state.activeDriveBackend,
          hostNameOverride: 'pc-file-ui',
        );
        await bm.init(enableScheduler: false);
      });

      addTearDown(() async {
        await tester.runAsync(() async {
          bm.dispose();
          state.dispose();
          if (await tempRoot.exists()) {
            await tempRoot.delete(recursive: true);
          }
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BackupsScreen(appState: state, backupManager: bm),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Nuevo plan de backup'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('btn_pick_backup_folder')), findsOneWidget);
      expect(find.byKey(const Key('btn_pick_backup_files')), findsOneWidget);
      expect(find.text('Añadir carpeta'), findsOneWidget);
      expect(find.text('Añadir archivos'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, 'Nombre del plan'),
        'Plan Fichero Único',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Ruta de carpeta o archivo'),
        sampleFile.path,
      );
      await tester.tap(find.text('Añadir'));
      await tester.pumpAndSettle();

      // El chip del fichero individual debe mostrar icono de documento
      expect(find.byIcon(Icons.insert_drive_file_outlined), findsOneWidget);

      await tester.tap(find.text('Crear plan'));
      await tester.pumpAndSettle();

      expect(bm.activePlans.length, equals(1));
      expect(bm.activePlans.first.sourcePaths, equals([sampleFile.path]));
    },
  );
}
