import 'dart:convert';
import 'dart:io';

import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/backup/backup_models.dart';
import 'package:cucu_drive/backup/snapshot_diff.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/models.dart';
import 'package:cucu_drive/screens/backup_snapshot_diff_dialog.dart';
import 'package:cucu_drive/screens/drive_share_dialog.dart';
import 'package:cucu_drive/screens/storage_analyzer_dialog.dart';
import 'package:cucu_drive/storage_analyzer.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    '#8 Notificaciones de escritorio: persiste toggles en ajustes.json y filtra eventos relevantes',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_notify_test_');
      try {
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));

        final state1 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state1.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        final sent = <({String title, String body, String urgency})>[];
        state1.desktopNotificationSender = (title, body, {urgency = 'normal'}) async {
          sent.add((title: title, body: body, urgency: urgency));
        };

        // Por defecto están activadas -> fallo de backup notifica en urgencia critical
        await state1.notifyBackupFailure('Plan Web', 'Timeout SSH');
        expect(sent.length, equals(1));
        expect(sent.single.urgency, equals('critical'));
        expect(sent.single.title, contains('Plan Web'));

        // Silenciar fallos de backup -> no debe volver a notificar
        state1.setDesktopNotifications(backupFailures: false, conflicts: false);
        await state1.notifyBackupFailure('Plan Web', 'Segundo fallo');
        expect(sent.length, equals(1));

        // Notificación de prueba siempre funciona
        await state1.sendTestDesktopNotification();
        expect(sent.length, equals(2));

        state1.dispose();

        // Verificar persistencia en ajustes.json tras reiniciar
        final state2 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state2.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        expect(state2.notifyDesktopEnabled, isTrue);
        expect(state2.notifyBackupFailures, isFalse);
        expect(state2.notifyConflicts, isFalse);
        expect(state2.notifyMassDeleteShield, isTrue);
        expect(state2.notifyQuotaHigh, isTrue);

        // Excluir carpeta sincronizada del indexador de GNOME (.trackerignore)
        final marker = File(p.join(syncDir.path, '.trackerignore'));
        expect(state2.excludeFromGnomeIndexer, isFalse);
        expect(marker.existsSync(), isFalse);

        await state2.setExcludeFromGnomeIndexer(true);
        expect(state2.excludeFromGnomeIndexer, isTrue);
        expect(marker.existsSync(), isTrue);

        // Nunca se sube ni entra en el índice sincronizado
        await state2.synchronizeNow(reason: 'Comprobar que .trackerignore se ignora');
        expect(state2.entryByPath('.trackerignore'), isNull);

        await state2.setExcludeFromGnomeIndexer(false);
        expect(state2.excludeFromGnomeIndexer, isFalse);
        expect(marker.existsSync(), isFalse);
        state2.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  test(
    '#9 StorageAnalyzer: calcula desglose de carpetas y detecta duplicados exactos por MD5',
    () {
      final now = DateTime.utc(2026, 12, 1);
      final entries = <SyncEntry>[
        SyncEntry(
          relativePath: 'Fotos/2026/playa.jpg',
          name: 'playa.jpg',
          isFolder: false,
          size: 5000,
          modifiedAt: now,
          status: SyncItemStatus.synced,
          remoteMd5: 'aaa111',
        ),
        SyncEntry(
          relativePath: 'Copias/playa_copia.jpg',
          name: 'playa_copia.jpg',
          isFolder: false,
          size: 5000,
          modifiedAt: now.add(const Duration(hours: 2)),
          status: SyncItemStatus.synced,
          remoteMd5: 'AAA111',
        ),
        SyncEntry(
          relativePath: 'Videos/pelicula.mp4',
          name: 'pelicula.mp4',
          isFolder: false,
          size: 20000,
          modifiedAt: now,
          status: SyncItemStatus.synced,
          remoteMd5: 'bbb222',
        ),
        SyncEntry(
          relativePath: 'Videos',
          name: 'Videos',
          isFolder: true,
          size: 0,
          modifiedAt: now,
          status: SyncItemStatus.synced,
        ),
      ];

      final report = StorageAnalyzer.analyze(entries);
      expect(report.totalFiles, equals(3));
      expect(report.totalBytes, equals(30000));
      expect(report.topFolders.first.folderPath, equals('Videos'));
      expect(report.topFolders.first.totalBytes, equals(20000));
      expect(report.largestFiles.first.name, equals('pelicula.mp4'));
      expect(report.duplicateGroups.length, equals(1));
      expect(report.duplicateGroups.single.wastedBytes, equals(5000));
      expect(report.totalWastedBytes, equals(5000));
      expect(report.totalRedundantCopies, equals(1));
    },
  );

  testWidgets(
    '#9 UI StorageAnalyzerDialog: protege última copia y permite eliminar duplicados redundantes',
    (tester) async {
      late Directory tempRoot;
      late AppState state;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_analyzer_ui_');
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
        state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        final f1 = File(p.join(syncDir.path, 'CarpetaA', 'informe.txt'));
        final f2 = File(p.join(syncDir.path, 'CarpetaB', 'informe_duplicado.txt'));
        await f1.parent.create(recursive: true);
        await f2.parent.create(recursive: true);
        const sameContent = 'Contenido exactamente igual para detectar duplicado MD5';
        await f1.writeAsString(sameContent);
        await f2.writeAsString(sameContent);
        await state.synchronizeNow(reason: 'Seed duplicados');
      });

      addTearDown(() async {
        await tester.runAsync(() async {
          state.dispose();
          if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final openedPaths = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: StorageAnalyzerDialog(
            state: state,
            onOpenEntryOverride: (entry) async {
              openedPaths.add(entry.relativePath);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('storage_analyzer_screen')), findsOneWidget);

      // Cambiar a la pestaña Duplicados MD5
      await tester.tap(find.textContaining('Duplicados MD5 (1)'));
      await tester.pumpAndSettle();

      // Verificar que se puede abrir/previsualizar cada copia antes de decidir si eliminarla
      await tester.tap(find.byKey(const Key('dup_open_CarpetaA/informe.txt')));
      await tester.pumpAndSettle();
      expect(openedPaths, equals(['CarpetaA/informe.txt']));

      await tester.tap(find.byKey(const Key('btn_select_redundant_duplicates')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('btn_delete_selected_duplicates')), findsOneWidget);

      await tester.tap(find.byKey(const Key('btn_delete_selected_duplicates')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm_delete_duplicates_btn')));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
        if (StorageAnalyzer.analyze(state.entries).duplicateGroups.isEmpty) break;
      }
      await tester.pumpAndSettle();

      expect(StorageAnalyzer.analyze(state.entries).duplicateGroups, isEmpty);
      // Debe quedar exactamente 1 copia intacta del informe
      expect(
        state.entries.where((e) => !e.isFolder && e.relativePath.contains('informe')).length,
        equals(1),
      );
    },
  );

  test(
    '#13 GoogleDriveApiClient: crea enlace con edición, lista permisos y revoca acceso',
    () async {
      final seenRequests = <String>[];
      final mockHttp = MockClient((req) async {
        seenRequests.add('${req.method} ${req.url.path}');
        if (req.method == 'POST' && req.url.path == '/drive/v3/files/f1/permissions') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          expect(body['role'], equals('writer'));
          expect(body['type'], equals('anyone'));
          return http.Response(jsonEncode({'id': 'anyoneWithLink'}), 200);
        }
        if (req.method == 'GET' && req.url.path == '/drive/v3/files/f1') {
          return http.Response(
            jsonEncode({'webViewLink': 'https://drive.google.com/file/d/f1/view?usp=sharing'}),
            200,
          );
        }
        if (req.method == 'GET' && req.url.path == '/drive/v3/files/f1/permissions') {
          return http.Response(
            jsonEncode({
              'permissions': [
                {'id': 'owner_1', 'type': 'user', 'role': 'owner', 'emailAddress': 'yo@test.com'},
                {'id': 'anyoneWithLink', 'type': 'anyone', 'role': 'writer'},
              ],
            }),
            200,
          );
        }
        if (req.method == 'DELETE' &&
            req.url.path == '/drive/v3/files/f1/permissions/anyoneWithLink') {
          return http.Response('', 204);
        }
        return http.Response('Unexpected', 500);
      });

      final client = GoogleDriveApiClient(
        clientConfig: const OAuthClientConfig(clientId: 'cid', clientSecret: 'csec'),
        tokens: OAuthTokens(
          accessToken: 'tok',
          refreshToken: 'ref',
          expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        ),
        onTokensUpdated: (_) {},
        httpClient: mockHttp,
      );

      final link = await client.createOrGetShareLink('f1', allowEdit: true);
      expect(link.publicShared, isTrue);

      final perms = await client.listFilePermissions('f1');
      expect(perms.length, equals(2));
      expect(perms.first.isAnyoneLink, isTrue);
      expect(perms.first.canEdit, isTrue);
      expect(perms.last.isOwner, isTrue);

      await client.deleteFilePermission(driveFileId: 'f1', permissionId: 'anyoneWithLink');
      expect(seenRequests, contains('DELETE /drive/v3/files/f1/permissions/anyoneWithLink'));
    },
  );

  testWidgets(
    '#13 UI DriveShareDialog: crea enlace compartido, muestra permiso y permite revocarlo',
    (tester) async {
      late Directory tempRoot;
      late AppState state;
      late SyncEntry entry;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_share_ui_');
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
        state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        final f = File(p.join(syncDir.path, 'propuesta.pdf'));
        await f.writeAsString('%PDF-1.7 propuesta');
        await state.synchronizeNow(reason: 'Seed compartir');
        entry = state.entryByPath('propuesta.pdf')!;
      });

      addTearDown(() async {
        await tester.runAsync(() async {
          state.dispose();
          if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: DriveShareDialog(state: state, entry: entry)),
        ),
      );
      for (var i = 0; i < 15; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump();
        if (find.byKey(const Key('perm_row_owner_sim')).evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();

      // Crear enlace con edición
      await tester.tap(find.text('Edición'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('btn_create_share_link')));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
        if (find.byKey(const Key('btn_revoke_perm_anyoneWithLink')).evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('btn_revoke_perm_anyoneWithLink')), findsOneWidget);

      // Revocar permiso
      await tester.tap(find.byKey(const Key('btn_revoke_perm_anyoneWithLink')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm_revoke_perm_btn')));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
        if (find.byKey(const Key('btn_revoke_perm_anyoneWithLink')).evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('btn_revoke_perm_anyoneWithLink')), findsNothing);
    },
  );

  testWidgets(
    '#15 Comparador (diff) entre snapshots: detecta añadidos, modificados y borrados y restaura selectivamente',
    (tester) async {
      late Directory tempRoot;
      late Directory restoreDir;
      late BackupManager bm;
      late BackupPlan plan;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_diff_test_');
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
        final srcDir = Directory(p.join(tempRoot.path, 'Docs'));
        restoreDir = Directory(p.join(tempRoot.path, 'Restored'));
        await srcDir.create(recursive: true);
        await restoreDir.create(recursive: true);

        await File(p.join(srcDir.path, 'a.txt')).writeAsString('A v1');
        await File(p.join(srcDir.path, 'b.txt')).writeAsString('B original para recuperar');

        final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
        bm = BackupManager(
          supportDir: supportDir,
          backendProvider: () => backend,
          hostNameOverride: 'pc-diff',
        );
        await bm.init(enableScheduler: false);
        plan = await bm.createPlan(name: 'Docs Diff', sourcePaths: [srcDir.path]);

        final s1 = await bm.runBackup(plan.id, timestampOverride: DateTime.utc(2026, 3, 1, 10));

        // Modificar a.txt, borrar b.txt, añadir c.txt
        await File(p.join(srcDir.path, 'a.txt')).writeAsString('A v2 mucho mas largo');
        await File(p.join(srcDir.path, 'b.txt')).delete();
        await File(p.join(srcDir.path, 'c.txt')).writeAsString('C nuevo archivo');

        final s2 = await bm.runBackup(plan.id, timestampOverride: DateTime.utc(2026, 3, 2, 10));

        // Comprobar motor puro SnapshotDiffEngine
        final e1 = (await bm.loadSnapshot(plan.id, s1.id)).entries;
        final e2 = (await bm.loadSnapshot(plan.id, s2.id)).entries;
        final diff = SnapshotDiffEngine.compare(
          olderSnapshot: s1,
          newerSnapshot: s2,
          olderEntries: e1,
          newerEntries: e2,
        );
        expect(diff.added.map((e) => e.relativePath), equals(['Docs/c.txt']));
        expect(diff.modified.map((e) => e.relativePath), equals(['Docs/a.txt']));
        expect(diff.deleted.map((e) => e.relativePath), equals(['Docs/b.txt']));
      });

      addTearDown(() async {
        await tester.runAsync(() async {
          bm.dispose();
          if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
        });
      });

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BackupSnapshotDiffDialog(
              backupManager: bm,
              plan: plan,
              pickTargetDirOverride: () async => restoreDir.path,
            ),
          ),
        ),
      );
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
        if (find.byKey(const Key('diff_row_Docs/b.txt')).evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('diff_row_Docs/a.txt')), findsOneWidget);
      expect(find.byKey(const Key('diff_row_Docs/b.txt')), findsOneWidget);
      expect(find.byKey(const Key('diff_row_Docs/c.txt')), findsOneWidget);

      // Restaurar el archivo borrado b.txt directamente desde el comparador
      await tester.tap(find.byKey(const Key('diff_restore_Docs/b.txt')));
      await tester.pump();
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 16));
        if (find.textContaining('Restaurado «Docs/b.txt»').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();

      expect(find.textContaining('Restaurado «Docs/b.txt»'), findsOneWidget);
      final restoredFile = File(p.join(restoreDir.path, 'b.txt'));
      expect(restoredFile.existsSync(), isTrue);
      expect(restoredFile.readAsStringSync(), equals('B original para recuperar'));
    },
  );
}
