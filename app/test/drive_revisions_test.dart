import 'dart:convert';
import 'dart:io';

import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/models.dart';
import 'package:cucu_drive/screens/drive_revisions_dialog.dart';
import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:cucu_drive/window_bar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'GoogleDriveApiClient: listFileRevisions pagina, ordena y downloadFileRevision descarga contenido',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_drive_rev_http_');
      try {
        final seenUris = <Uri>[];
        final mockHttp = MockClient((req) async {
          seenUris.add(req.url);
          if (req.url.path == '/drive/v3/files/file_abc/revisions' &&
              req.url.queryParameters['pageToken'] == null) {
            return http.Response(
              jsonEncode({
                'nextPageToken': 'page_2',
                'revisions': [
                  {
                    'id': '1',
                    'modifiedTime': '2026-12-01T10:00:00Z',
                    'size': '15',
                    'md5Checksum': 'aaaa',
                    'keepForever': true,
                    'lastModifyingUser': {
                      'displayName': 'Ana',
                      'emailAddress': 'ana@example.com',
                    },
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (req.url.path == '/drive/v3/files/file_abc/revisions' &&
              req.url.queryParameters['pageToken'] == 'page_2') {
            return http.Response(
              jsonEncode({
                'revisions': [
                  {
                    'id': '2',
                    'modifiedTime': '2026-12-10T18:30:00Z',
                    'size': '42',
                    'md5Checksum': 'bbbb',
                    'keepForever': false,
                    'lastModifyingUser': {
                      'displayName': 'Robert',
                      'emailAddress': 'robert@example.com',
                    },
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          if (req.url.path == '/drive/v3/files/file_abc/revisions/1' &&
              req.url.queryParameters['alt'] == 'media') {
            return http.Response('contenido_rev_1', 200);
          }
          if (req.url.path == '/drive/v3/files/missing_id/revisions') {
            return http.Response('Not Found', 404);
          }
          return http.Response('Unexpected ${req.url}', 500);
        });

        final client = GoogleDriveApiClient(
          clientConfig: const OAuthClientConfig(
            clientId: 'cid',
            clientSecret: 'csec',
          ),
          tokens: OAuthTokens(
            accessToken: 'tok_valid',
            refreshToken: 'ref_tok',
            expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
          ),
          onTokensUpdated: (_) {},
          httpClient: mockHttp,
        );

        final revs = await client.listFileRevisions('file_abc');
        expect(revs.length, equals(2));
        // Más reciente primero
        expect(revs[0].id, equals('2'));
        expect(revs[0].size, equals(42));
        expect(revs[0].lastModifyingUserName, equals('Robert'));
        expect(revs[1].id, equals('1'));
        expect(revs[1].size, equals(15));
        expect(revs[1].keepForever, isTrue);
        expect(revs[1].lastModifyingUserName, equals('Ana'));

        final target = File(p.join(tempRoot.path, 'rev1.txt'));
        await client.downloadFileRevision(
          driveFileId: 'file_abc',
          revisionId: '1',
          targetFile: target,
          expectedSize: 15,
        );
        expect(await target.readAsString(), equals('contenido_rev_1'));

        expect(
          () => client.listFileRevisions('missing_id'),
          throwsA(isA<DriveItemNotFoundException>()),
        );
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  test(
    'AppState: lista versiones de Google Drive, descarga copia y restaura versión anterior tras sobrescritura accidental',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('cucu_drive_rev_sync_');
      try {
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
        final exportDir = Directory(p.join(tempRoot.path, 'Descargas'));
        await exportDir.create(recursive: true);

        final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        final localFile = File(p.join(syncDir.path, 'presupuesto.txt'));
        await localFile.writeAsString('Presupuesto original 1.500 EUR');
        await state.synchronizeNow(reason: 'Test subida v1');

        // Sobrescritura accidental y nueva sincronización
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await localFile.writeAsString('BORRADO ACCIDENTAL');
        await state.synchronizeNow(reason: 'Test sobrescritura v2');

        final entry = state.entries.firstWhere((e) => e.relativePath == 'presupuesto.txt');
        final revisions = await state.listDriveFileRevisions(entry);
        expect(revisions.length, equals(2));
        // Más reciente primero (sobrescrita) y luego original
        final latestRev = revisions[0];
        final olderRev = revisions[1];
        expect(latestRev.size, equals('BORRADO ACCIDENTAL'.length));
        expect(olderRev.size, equals('Presupuesto original 1.500 EUR'.length));

        // 1. Descargar versión anterior en otra ruta sin modificar el archivo actual
        final copyFile = File(p.join(exportDir.path, 'presupuesto_v1.txt'));
        await state.downloadDriveFileRevision(
          entry: entry,
          revision: olderRev,
          targetFile: copyFile,
        );
        expect(await copyFile.readAsString(), equals('Presupuesto original 1.500 EUR'));
        expect(await localFile.readAsString(), equals('BORRADO ACCIDENTAL'));

        // 2. Restaurar versión anterior como versión actual (local + Drive)
        final restoredEntry = await state.restoreDriveFileRevision(
          entry: entry,
          revision: olderRev,
        );
        expect(restoredEntry.size, equals('Presupuesto original 1.500 EUR'.length));
        expect(await localFile.readAsString(), equals('Presupuesto original 1.500 EUR'));

        // Drive también tiene el archivo restaurado y conserva 3 revisiones en total
        final remoteVerify = File(p.join(exportDir.path, 'verify_remote.txt'));
        await state.activeDriveBackend!.downloadFile(
          driveFileId: restoredEntry.driveFileId!,
          targetFile: remoteVerify,
        );
        expect(await remoteVerify.readAsString(), equals('Presupuesto original 1.500 EUR'));

        final revisionsAfter = await state.listDriveFileRevisions(restoredEntry);
        expect(revisionsAfter.length, equals(3));

        state.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'UI DriveRevisionsDialog: muestra versiones con fecha y tamaño, permite descargar y restaurar',
    (tester) async {
      late Directory tempRoot;
      late Directory exportDir;
      late File localFile;
      late AppState state;
      late SyncEntry entry;
      late List<DriveFileRevision> revs;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_drive_rev_ui_');
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
        exportDir = Directory(p.join(tempRoot.path, 'Export'));
        await exportDir.create(recursive: true);

        state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        localFile = File(p.join(syncDir.path, 'contrato.txt'));
        await localFile.writeAsString('Contrato bueno v1');
        await state.synchronizeNow(reason: 'UI test v1');

        await Future<void>.delayed(const Duration(milliseconds: 20));
        await localFile.writeAsString('Sobrescrito mal v2');
        await state.synchronizeNow(reason: 'UI test v2');

        entry = state.entries.firstWhere((e) => e.relativePath == 'contrato.txt');
        revs = await state.listDriveFileRevisions(entry);
      });

      addTearDown(() async {
        await tester.runAsync(() async {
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
            body: DriveRevisionsDialog(
              state: state,
              entry: entry,
              pickDownloadDirOverride: () async => exportDir.path,
            ),
          ),
        ),
      );

      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump();
        if (find.byKey(Key('rev_row_${revs.last.id}')).evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();

      // Deben listarse ambas revisiones: la más reciente con "Actual" y sin botón Restaurar
      expect(find.byKey(Key('rev_row_${revs[0].id}')), findsOneWidget);
      expect(find.byKey(Key('rev_row_${revs[1].id}')), findsOneWidget);
      expect(find.text('Actual'), findsOneWidget);
      expect(find.byKey(Key('rev_restore_${revs[0].id}')), findsNothing);
      expect(find.byKey(Key('rev_restore_${revs[1].id}')), findsOneWidget);

      // Descargar la revisión anterior
      await tester.tap(find.byKey(Key('rev_download_${revs[1].id}')));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
        if (find.textContaining('Versión guardada en:').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(find.textContaining('Versión guardada en:'), findsOneWidget);
      final downloadedFiles = exportDir.listSync().whereType<File>().toList();
      expect(downloadedFiles.length, equals(1));
      expect(downloadedFiles.single.readAsStringSync(), equals('Contrato bueno v1'));

      // Restaurar la revisión anterior
      await tester.tap(find.byKey(Key('rev_restore_${revs[1].id}')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rev_restore_confirm_btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('rev_restore_confirm_btn')));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump();
        if (find.textContaining('restaurada correctamente').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();

      expect(find.textContaining('restaurada correctamente'), findsOneWidget);
      expect(localFile.readAsStringSync(), equals('Contrato bueno v1'));
    },
  );

  testWidgets(
    'UI HomeScreen escritorio: muestra acceso rápido Explorar archivos y versiones y botón de reloj en cada fila',
    (tester) async {
      late Directory tempRoot;
      late AppState state;

      await tester.runAsync(() async {
        tempRoot = await Directory.systemTemp.createTemp('cucu_drive_rev_home_');
        final supportDir = Directory(p.join(tempRoot.path, 'support'));
        final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));

        state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        final f = File(p.join(syncDir.path, 'memoria.txt'));
        await f.writeAsString('v1');
        await state.synchronizeNow(reason: 'Home UI test v1');
      });

      addTearDown(() async {
        await tester.runAsync(() async {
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
          home: HomeScreen(state: state),
        ),
      );
      await tester.pumpAndSettle();

      // Botón visible en la tarjeta principal de Sincronización
      expect(find.byKey(const Key('btn_open_explorer_revisions')), findsOneWidget);
      await tester.tap(find.byKey(const Key('btn_open_explorer_revisions')));
      await tester.pumpAndSettle();

      // En el explorador integrado aparece el botón directo de reloj en la fila del archivo
      expect(find.byKey(const Key('row_revisions_memoria.txt')), findsOneWidget);
    },
  );

  test(
    'GoogleDriveApiClient.createOrGetShareLink, driveWebUriForEntry y parseDesktopActionSpec',
    () async {
      final mockHttp = MockClient((req) async {
        if (req.method == 'POST' && req.url.path == '/drive/v3/files/file_ok/permissions') {
          return http.Response(jsonEncode({'id': 'anyoneWithLink'}), 200);
        }
        if (req.method == 'GET' && req.url.path == '/drive/v3/files/file_ok') {
          return http.Response(
            jsonEncode({'webViewLink': 'https://drive.google.com/file/d/file_ok/view?usp=drivesdk'}),
            200,
          );
        }
        if (req.method == 'POST' && req.url.path == '/drive/v3/files/folder_restricted/permissions') {
          return http.Response('Forbidden by domain policy', 403);
        }
        if (req.method == 'GET' && req.url.path == '/drive/v3/files/folder_restricted') {
          return http.Response(
            jsonEncode({'webViewLink': 'https://drive.google.com/drive/folders/folder_restricted'}),
            200,
          );
        }
        return http.Response('Unexpected ${req.method} ${req.url}', 500);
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

      final okShare = await client.createOrGetShareLink('file_ok');
      expect(okShare.publicShared, isTrue);
      expect(okShare.url, equals('https://drive.google.com/file/d/file_ok/view?usp=drivesdk'));

      final restrictedShare =
          await client.createOrGetShareLink('folder_restricted', isFolder: true);
      expect(restrictedShare.publicShared, isFalse);
      expect(
        restrictedShare.url,
        equals('https://drive.google.com/drive/folders/folder_restricted'),
      );

      expect(
        parseDesktopActionSpec('versions:docs/a.pdf'),
        equals((action: 'versions', payload: 'docs/a.pdf')),
      );
      expect(
        parseDesktopActionSpec('open-web:'),
        equals((action: 'open-web', payload: '')),
      );
      expect(
        parseDesktopActionSpec('copy-link:foto.png'),
        equals((action: 'copy-link', payload: 'foto.png')),
      );
      expect(
        parseDesktopActionSpec('exclude-folder:Proyectos/Grandes'),
        equals((action: 'exclude-folder', payload: 'Proyectos/Grandes')),
      );
      expect(
        parseDesktopActionSpec('sync-now:'),
        equals((action: 'sync-now', payload: '')),
      );

      // Comprobar driveWebUriForEntry en AppState simulado
      final tempRoot = await Directory.systemTemp.createTemp('cucu_web_uri_');
      try {
        final state = AppState(
          supportDir: Directory(p.join(tempRoot.path, 'support')),
          defaultSyncDir: Directory(p.join(tempRoot.path, 'CucuDrive')),
        );
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        final f = File(p.join(tempRoot.path, 'CucuDrive', 'Carpeta', 'guia.txt'));
        await f.parent.create(recursive: true);
        await f.writeAsString('guia');
        await state.synchronizeNow(reason: 'Test web uri');

        final fileEntry = state.entryByPath('Carpeta/guia.txt')!;
        expect(
          state.driveWebUriForEntry(fileEntry).toString(),
          contains('/file/d/${fileEntry.driveFileId}/view'),
        );
        final shareRes = await state.createOrGetShareLinkForEntry(fileEntry);
        expect(shareRes.publicShared, isTrue);
        expect(shareRes.url, contains(fileEntry.driveFileId!));

        state.dispose();
      } finally {
        await tempRoot.delete(recursive: true);
      }
    },
  );
}
