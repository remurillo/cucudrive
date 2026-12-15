import 'dart:convert';
import 'dart:io';

import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:cucu_drive/virtual_drive/webdav_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  test('syncEnabled persistente: desactivar al vincular evita descargas y persiste al reiniciar', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_sync_toggle_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      expect(state.syncEnabled, isTrue);

      // Desactivar sincronización local y comprobar persistencia tras reiniciar
      await state.setSyncEnabled(false);
      expect(state.syncEnabled, isFalse);
      expect(state.statusMessage, contains('desactivada'));
      state.dispose();

      final reloaded = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await reloaded.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      expect(reloaded.syncEnabled, isFalse);
      expect(reloaded.statusMessage, contains('desactivada'));

      // Activar de nuevo y verificar que sincroniza y persiste
      await reloaded.setSyncEnabled(true);
      expect(reloaded.syncEnabled, isTrue);
      reloaded.dispose();

      final reloaded2 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await reloaded2.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      expect(reloaded2.syncEnabled, isTrue);
      reloaded2.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Unidad virtual CucuDriveCloud WebDAV: PROPFIND, MKCOL, PUT, GET Range, MOVE, LOCK y DELETE + convivencia con carpetas omitidas', () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final tempRoot = await Directory.systemTemp.createTemp('cucu_webdav_');
    final client = HttpClient();
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      // Crear una carpeta pesada en la nube y omitirla en la sincronización local
      final backend = state.activeDriveBackend!;
      final heavyFile = File(p.join(tempRoot.path, 'pelicula.txt'))
        ..writeAsStringSync('0123456789ABCDEF-contenido-remoto');
      await backend.uploadFile(
        localFile: heavyFile,
        relativePath: 'VideosPesados/pelicula.txt',
        remoteRootFolderName: state.remoteRootFolderName,
      );
      await state.addOmittedFolder('VideosPesados');
      // Verificar que NO existe localmente en ~/CucuDrive
      expect(Directory(p.join(syncDir.path, 'VideosPesados')).existsSync(), isFalse);

      var notifiedWrites = 0;
      final vd = CucuVirtualDriveService(
        supportDir: supportDir,
        backendProvider: () => state.activeDriveBackend,
        remoteRootFolderProvider: () => state.remoteRootFolderName,
        preferredPort: 0,
        onCloudWrite: (_) => notifiedWrites++,
      );
      await vd.mount(integrateWithDesktop: false);
      expect(vd.isRunning, isTrue);
      expect(vd.port, isNotNull);
      final base = Uri.parse(vd.httpUrl!);

      // 1. OPTIONS
      final optReq = await client.openUrl('OPTIONS', base);
      final optRes = await optReq.close();
      await optRes.drain<void>();
      expect(optRes.statusCode, equals(200));
      expect(optRes.headers.value('dav'), contains('1'));

      // 2. PROPFIND en raíz -> muestra VideosPesados aunque esté omitida en ~/CucuDrive
      final pfReq = await client.openUrl('PROPFIND', base);
      pfReq.headers.set('Depth', '1');
      final pfRes = await pfReq.close();
      final pfBody = await utf8.decodeStream(pfRes);
      expect(pfRes.statusCode, equals(207));
      expect(pfBody, contains('VideosPesados'));

      // 3. GET parcial (Range) sobre el archivo omitido localmente
      final rangeUri = base.resolve('VideosPesados/pelicula.txt');
      final rangeReq = await client.getUrl(rangeUri);
      rangeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-9');
      final rangeRes = await rangeReq.close();
      final rangeBody = await utf8.decodeStream(rangeRes);
      expect(rangeRes.statusCode, equals(206));
      expect(rangeBody, equals('0123456789'));
      expect(vd.cacheUsedBytes, greaterThan(0));

      // 4. MKCOL + PUT + GET completo
      final mkReq = await client.openUrl('MKCOL', base.resolve('NuevaCarpetaDav'));
      final mkRes = await mkReq.close();
      await mkRes.drain<void>();
      expect(mkRes.statusCode, equals(201));

      final putUri = base.resolve('NuevaCarpetaDav/nota.txt');
      final putReq = await client.openUrl('PUT', putUri);
      putReq.write('Hola desde CucuDriveCloud');
      final putRes = await putReq.close();
      await putRes.drain<void>();
      expect(putRes.statusCode, equals(201));
      expect(notifiedWrites, greaterThanOrEqualTo(2));

      final getReq = await client.getUrl(putUri);
      final getRes = await getReq.close();
      expect(getRes.statusCode, equals(200));
      expect(await utf8.decodeStream(getRes), equals('Hola desde CucuDriveCloud'));

      // 5. LOCK + UNLOCK (edición en LibreOffice)
      final lockReq = await client.openUrl('LOCK', putUri);
      final lockRes = await lockReq.close();
      final lockXml = await utf8.decodeStream(lockRes);
      expect(lockRes.statusCode, equals(200));
      expect(lockXml, contains('opaquelocktoken:'));

      final unlockReq = await client.openUrl('UNLOCK', putUri);
      final unlockRes = await unlockReq.close();
      await unlockRes.drain<void>();
      expect(unlockRes.statusCode, equals(204));

      // 6. MOVE (renombrar)
      final renamedUri = base.resolve('NuevaCarpetaDav/nota_renombrada.txt');
      final moveReq = await client.openUrl('MOVE', putUri);
      moveReq.headers.set('Destination', renamedUri.toString());
      final moveRes = await moveReq.close();
      await moveRes.drain<void>();
      expect(moveRes.statusCode, equals(201));

      final getRenamed = await (await client.getUrl(renamedUri)).close();
      expect(getRenamed.statusCode, equals(200));
      expect(await utf8.decodeStream(getRenamed), equals('Hola desde CucuDriveCloud'));

      // 7. DELETE + vaciar caché
      final delReq = await client.openUrl('DELETE', renamedUri);
      final delRes = await delReq.close();
      await delRes.drain<void>();
      expect(delRes.statusCode, equals(204));

      await vd.clearCache();
      expect(vd.cacheUsedBytes, equals(0));

      await vd.unmount(integrateWithDesktop: false);
      expect(vd.isRunning, isFalse);
      vd.dispose();
      state.dispose();
    } finally {
      client.close(force: true);
      HttpOverrides.global = prevOverrides;
      await tempRoot.delete(recursive: true);
    }
  });

  testWidgets('Interfaz escritorio permite desactivar sync local y montar CucuDriveCloud a la vez', (tester) async {
    late Directory tempRoot;
    late AppState state;
    late CucuVirtualDriveService vd;

    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_vd_ui_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      vd = CucuVirtualDriveService(
        supportDir: supportDir,
        backendProvider: () => state.activeDriveBackend,
        remoteRootFolderProvider: () => state.remoteRootFolderName,
        preferredPort: 0,
      );
    });

    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(state: state, virtualDrive: vd),
      ),
    );
    await tester.pumpAndSettle();

    // Verificar tarjeta Unidad virtual CucuDriveCloud visible en Sincronización
    expect(find.text('Unidad virtual · CucuDriveCloud'), findsOneWidget);
    expect(find.text('Desactivar sync local'), findsOneWidget);

    // Montar CucuDriveCloud desde el interruptor
    await tester.runAsync(() => vd.mount(integrateWithDesktop: false));
    await tester.pumpAndSettle();
    expect(find.text('Montada'), findsOneWidget);
    expect(find.text('Abrir CucuDriveCloud'), findsOneWidget);
    expect(find.text('Vaciar caché'), findsOneWidget);

    // Desactivar sincronización local mientras CucuDriveCloud sigue montada
    await tester.tap(find.text('Desactivar sync local'));
    await tester.pumpAndSettle();
    expect(find.text('Sincronización local desactivada'), findsWidgets);
    expect(find.text('Activar sincronización'), findsOneWidget);
    expect(find.text('Montada'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.runAsync(() async {
      await vd.unmount(integrateWithDesktop: false);
      vd.dispose();
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });
}
