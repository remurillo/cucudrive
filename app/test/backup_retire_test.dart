import 'dart:io';

import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/backup/backup_models.dart';
import 'package:cucu_drive/backup/pack_store.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/screens/backups_screen.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'Retirar plan a histórico pasa versiones a inactivas, oculta de activos, permite restaurar y se auto-elimina al expirar',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_retire_test_');
      try {
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final srcDir = Directory(p.join(tempRoot.path, 'Documentos'));
        final restoreDir = Directory(p.join(tempRoot.path, 'Restaurado'));
        await srcDir.create(recursive: true);

        await File(p.join(srcDir.path, 'contrato.txt')).writeAsString('contrato confidencial v1');
        await File(p.join(srcDir.path, 'notas.txt')).writeAsString('notas del proyecto');

        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
        final bm = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-retire',
        );
        await bm.init(enableScheduler: false);

        final plan = await bm.createPlan(
          name: 'Proyecto Antiguo',
          sourcePaths: [srcDir.path],
          retentionPolicyId: RetentionPolicy.preset7DaysId,
          schedule: BackupSchedule.daily,
        );

        final t0 = DateTime.utc(2026, 1, 1, 10, 0);
        final snap = await bm.runBackup(plan.id, timestampOverride: t0);
        expect(bm.activePlans.length, equals(1));
        expect(bm.retiredPlans, isEmpty);
        expect(bm.catalogForPlan(plan.id)!.activeFilesCount, equals(2));

        // Retirar el plan al histórico en t1
        final t1 = DateTime.utc(2026, 1, 10, 12, 0);
        final deactivated = await bm.retirePlan(plan.id, nowOverride: t1);
        expect(deactivated, equals(2));

        final retiredPlan = bm.planById(plan.id)!;
        expect(retiredPlan.isRetired, isTrue);
        expect(retiredPlan.enabled, isFalse);
        expect(retiredPlan.schedule, equals(BackupSchedule.manual));
        expect(retiredPlan.retiredAt, equals(t1));

        // Oculto de planes activos y agrupaciones por dispositivo, visible en retiredPlans
        expect(bm.activePlans, isEmpty);
        expect(bm.plansGroupedByDevice, isEmpty);
        expect(bm.retiredPlans.map((e) => e.id), equals([plan.id]));

        // Incluso si se borra la carpeta origen local, no genera alertas críticas de salud
        await srcDir.delete(recursive: true);
        final health = bm.computeHealthReport(now: t1.add(const Duration(days: 3)));
        expect(health.criticalPlansCount, equals(0));
        expect(health.planStatuses, isEmpty);

        // No se puede lanzar un nuevo backup en un plan retirado
        expect(() => bm.runBackup(plan.id), throwsStateError);

        // Pero sí se puede restaurar mientras esté dentro de la retención
        final restored = await bm.restoreFromSnapshot(
          planId: plan.id,
          snapshotId: snap.id,
          targetDirectory: restoreDir.path,
        );
        expect(restored.restoredFiles, equals(2));
        expect(
          await File(p.join(restoreDir.path, 'Documentos', 'contrato.txt')).readAsString(),
          equals('contrato confidencial v1'),
        );

        // A los 3 días (política 7 días), el planificador evalúa retención pero conserva el plan
        await bm.checkScheduledBackups(nowOverride: t1.add(const Duration(days: 3)));
        expect(bm.planById(plan.id), isNotNull);
        expect(bm.retiredPlans.length, equals(1));

        // A los 8 días (superados los 7 días desde t1), caduca todo y se auto-elimina
        await bm.checkScheduledBackups(nowOverride: t1.add(const Duration(days: 8)));
        await bm.waitForBackgroundCleanup();

        expect(bm.planById(plan.id), isNull);
        expect(bm.retiredPlans, isEmpty);
        expect(bm.plans, isEmpty);

        // Debe existir evento de retención con aviso de expiración completa y nada activo en Drive
        expect(
          bm.events.any(
            (e) =>
                e.planId == plan.id &&
                e.kind == BackupEventKind.retention &&
                e.summary.contains('expirado completamente'),
          ),
          isTrue,
        );
        final remoteRemaining = await backend.listFolderChildren(
          'pc-retire/${plan.id}',
          remoteRootFolderName: kBackupDriveRootFolder,
        );
        final remainingFiles = remoteRemaining.where((e) => !e.isFolder).toList();
        expect(remainingFiles, isEmpty);

        bm.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  test(
    'Plan retirado persiste en disco y Drive (plan.json) y se puede reactivar a modo Manual',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_reactivate_test_');
      try {
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final srcDir = Directory(p.join(tempRoot.path, 'Fotos'));
        await srcDir.create(recursive: true);
        await File(p.join(srcDir.path, 'foto1.jpg')).writeAsString('bytes_jpg_1');

        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
        final bm1 = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-casa',
        );
        await bm1.init(enableScheduler: false);

        final plan = await bm1.createPlan(
          name: 'Fotos Familia',
          sourcePaths: [srcDir.path],
          retentionPolicyId: RetentionPolicy.preset30DaysId,
        );
        await bm1.runBackup(plan.id);
        final retiredAt = DateTime.utc(2026, 2, 1, 9, 0);
        await bm1.retirePlan(plan.id, nowOverride: retiredAt);
        bm1.dispose();

        // Reiniciar BackupManager: debe seguir retirado y descubrirse como retirado en Drive
        final bm2 = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-casa',
        );
        await bm2.init(enableScheduler: false);
        expect(bm2.activePlans, isEmpty);
        expect(bm2.retiredPlans.length, equals(1));
        expect(bm2.retiredPlans.first.retiredAt, equals(retiredAt));

        final discovered = await bm2.discoverRemotePlans();
        expect(discovered.length, equals(1));
        expect(discovered.first.plan.isRetired, isTrue);

        // Reactivar el plan -> vuelve a activos en modo Manual y permite nuevo backup
        final reactivated = await bm2.reactivatePlan(plan.id);
        expect(reactivated.isRetired, isFalse);
        expect(reactivated.enabled, isTrue);
        expect(reactivated.schedule, equals(BackupSchedule.manual));
        expect(bm2.activePlans.length, equals(1));
        expect(bm2.retiredPlans, isEmpty);

        await File(p.join(srcDir.path, 'foto2.jpg')).writeAsString('bytes_jpg_2');
        final snap2 = await bm2.runBackup(plan.id);
        expect(snap2.totalFiles, equals(2));

        bm2.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  test(
    'deletePlan con deleteRemoteData=true limpia packs en Drive aunque el catálogo local no esté en caché',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_delete_no_cache_');
      try {
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final srcDir = Directory(p.join(tempRoot.path, 'Datos'));
        await srcDir.create(recursive: true);
        await File(p.join(srcDir.path, 'doc.txt')).writeAsString('contenido importante para borrar');

        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
        final bm1 = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-del',
        );
        await bm1.init(enableScheduler: false);
        final plan = await bm1.createPlan(name: 'Temporal', sourcePaths: [srcDir.path]);
        await bm1.runBackup(plan.id);
        bm1.dispose();

        // Borrar la caché de catálogos locales para simular catálogo ausente en memoria/disco
        final catalogsDir = Directory(p.join(supportDir.path, 'backups_catalogs'));
        if (await catalogsDir.exists()) {
          await catalogsDir.delete(recursive: true);
        }

        final bm2 = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-del',
        );
        await bm2.init(enableScheduler: false);
        expect(bm2.catalogForPlan(plan.id), isNull);

        await bm2.deletePlan(plan.id, deleteRemoteData: true);
        await bm2.waitForBackgroundCleanup();

        final packsLeft = await backend.listFolderChildren(
          'pc-del/${plan.id}/packs',
          remoteRootFolderName: kBackupDriveRootFolder,
        );
        expect(packsLeft.where((e) => !e.isFolder), isEmpty);

        bm2.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'UI Backups: diálogo Eliminar plan ofrece 3 opciones y retira el plan a la sección plegable Histórico',
    (tester) async {
      late Directory tempRoot;
      late Directory srcDir;
      late AppState state;
      late BackupManager bm;
      late BackupPlan createdPlan;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_retire_ui_');
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
        srcDir = Directory(p.join(tempRoot.path, 'Trabajo'));
        await srcDir.create(recursive: true);
        await File(p.join(srcDir.path, 'presupuesto.txt')).writeAsString('presupuesto 2026');

        state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        bm = BackupManager(
          supportDir: supportDir,
          backendProvider: () => state.activeDriveBackend,
          hostNameOverride: 'pc-ui-retire',
        );
        await bm.init(enableScheduler: false);
        createdPlan = await bm.createPlan(
          name: 'Trabajo 2026',
          sourcePaths: [srcDir.path],
          retentionPolicyId: RetentionPolicy.preset30DaysId,
        );
        await bm.runBackup(createdPlan.id);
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

      // El plan aparece activo y la pestaña Histórico está visible arriba sin planes retirados todavía
      expect(find.text('Trabajo 2026'), findsOneWidget);
      expect(find.byKey(const Key('backup_tab_history')), findsOneWidget);

      // Abrir el menú de opciones del plan y pulsar "Eliminar plan"
      await tester.tap(find.byIcon(Icons.more_vert_rounded).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Eliminar plan'));
      await tester.pumpAndSettle();

      // Verificar las 3 opciones en el diálogo
      expect(find.byKey(const Key('delete_plan_option_retire')), findsOneWidget);
      expect(find.byKey(const Key('delete_plan_option_unlink')), findsOneWidget);
      expect(find.byKey(const Key('delete_plan_option_trash')), findsOneWidget);
      expect(find.text('Recomendado'), findsOneWidget);

      // Confirmar la opción por defecto ("Retirar a histórico")
      await tester.tap(find.byKey(const Key('delete_plan_confirm_btn')));
      await tester.pump();
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        if (bm.retiredPlans.isNotEmpty && !bm.isRunning) break;
      }
      await tester.pumpAndSettle();

      // El plan ya no aparece en la pestaña Planes
      expect(bm.activePlans, isEmpty);
      expect(bm.retiredPlans.length, equals(1));
      expect(find.byKey(Key('retired_plan_tile_${createdPlan.id}')), findsNothing);

      // Al pulsar la pestaña dedicada Histórico, aparece el plan con botón Restaurar
      await tester.tap(find.byKey(const Key('backup_tab_history')));
      await tester.pumpAndSettle();
      expect(find.byKey(Key('retired_plan_tile_${createdPlan.id}')), findsOneWidget);
      expect(find.byKey(Key('retired_plan_restore_${createdPlan.id}')), findsOneWidget);
      expect(find.text('Planes retirados (Histórico)'), findsOneWidget);
    },
  );
}
