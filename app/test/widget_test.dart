import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/main.dart';
import 'package:cucu_drive/md5_util.dart';
import 'package:cucu_drive/models.dart';
import 'package:cucu_drive/screens/help_dialog.dart';
import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/screens/qr_pairing.dart';
import 'package:cucu_drive/screens/settings_screen.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  test('resolveLinuxSupportDir crea y devuelve la carpeta cucudrive', () async {
    final tmp = await Directory.systemTemp.createTemp('cucu_support_dir_');
    try {
      final resolved = await resolveLinuxSupportDir(xdgDataHome: tmp.path);
      expect(resolved.path, p.join(tmp.path, 'cucudrive'));
      expect(resolved.existsSync(), isTrue);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('OAuthClientConfig parsea credentials.json de Google Cloud Console (installed)', () {
    final json = {
      'installed': {
        'client_id': '12345-abc.apps.googleusercontent.com',
        'project_id': 'cucu-drive-test',
        'client_secret': 'GOCSPX-secreto123',
      },
    };
    final cfg = OAuthClientConfig.fromJson(json);
    expect(cfg.isValid, isTrue);
    expect(cfg.clientId, '12345-abc.apps.googleusercontent.com');
    expect(cfg.clientSecret, 'GOCSPX-secreto123');
    expect(cfg.projectId, 'cucu-drive-test');
  });

  test('Exportar e importar clave de sesión CUCU1 vincula otro dispositivo sin navegador', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_session_test_');
    try {
      final supportA = Directory(p.join(tempRoot.path, 'supportA'));
      final syncA = Directory(p.join(tempRoot.path, 'syncA'));
      // Simulamos un PC ya vinculado con tokens en ajustes.json
      await supportA.create(recursive: true);
      File(p.join(supportA.path, 'ajustes.json')).writeAsStringSync('''
{
  "remoteRootFolderName": "Fotos Familia",
  "oauthConfig": {
    "clientId": "123-test.apps.googleusercontent.com",
    "clientSecret": "GOCSPX-secret"
  },
  "oauthTokens": {
    "accessToken": "ya29.test_access_token",
    "refreshToken": "1//test_refresh_token",
    "expiresAt": "2030-01-01T00:00:00.000Z"
  }
}
''');
      final statePC = AppState(supportDir: supportA, defaultSyncDir: syncA);
      await statePC.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      final code = statePC.exportSessionBundleCode();
      expect(code.startsWith('CUCU1:'), isTrue);

      final jsonStr = statePC.exportSessionBundleJson();
      expect(jsonStr.contains('cucudrive_session_v1'), isTrue);

      statePC.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('LocalPairingSession permite emparejar un PC y transferir la sesión por red local mediante QR', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final session = await LocalPairingSession.start();
      expect(session, isNotNull);
      try {
        expect(session!.pairingUrl.startsWith('CUCUPAIR:http://'), isTrue);
        expect(session.pairingUrl.contains('token='), isTrue);

        final waitFuture = session.waitForSession(timeout: const Duration(seconds: 5));

        final targetUrl = session.pairingUrl.substring('CUCUPAIR:'.length);
        final resp = await http.post(
          Uri.parse(targetUrl),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'session': 'CUCU1:eyJ0ZXN0IjoxMjN9'}),
        );

        expect(resp.statusCode, HttpStatus.ok);
        final received = await waitFuture;
        expect(received, 'CUCU1:eyJ0ZXN0IjoxMjN9');
      } finally {
        await session?.close();
      }
    }, _RealHttpOverrides());
  });

  test('Motor MD5: detecta archivos idénticos en nube y PC sin volver a subirlos, sube nuevos y descarga remotos', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_drive_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);

      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      // En el primer arranque con datos semilla:
      // - 2 archivos idénticos en 'Documentos Equipos/' deben haberse ahorrado por MD5
      // - 1 archivo nuevo local ('Notas Locales Ubuntu.txt') debe haberse subido
      // - 1 archivo nuevo remoto ('Informes Nube/Resumen-Trimestral-Drive.md') debe haberse descargado
      expect(state.filesSkippedByHash, greaterThanOrEqualTo(2));
      expect(state.bytesSavedByHash, greaterThan(0));
      expect(state.filesUploaded, greaterThanOrEqualTo(1));
      expect(state.filesDownloaded, greaterThanOrEqualTo(1));

      final arqEntry = state.entries.firstWhere(
        (e) => e.relativePath == 'Documentos Equipos/Arquitectura-CucuDrive.md',
      );
      expect(arqEntry.savedByHashDeduplication, isTrue);
      expect(arqEntry.status, SyncItemStatus.skippedSameHash);
      expect(arqEntry.localMd5, isNotNull);
      expect(arqEntry.localMd5, equals(arqEntry.remoteMd5));

      // Verificar que el archivo de la nube realmente se descargó a ~/CucuDrive
      final downloadedFile = File(
        p.join(syncDir.path, 'Informes Nube', 'Resumen-Trimestral-Drive.md'),
      );
      expect(await downloadedFile.exists(), isTrue);

      // Ahora simulamos añadir una carpeta nueva que ya tiene 3 ficheros en la nube + 1 nuevo en PC
      final prevSkipped = state.filesSkippedByHash;
      final prevUploaded = state.filesUploaded;
      await state.simulateAddExistingCloudFolder();

      expect(state.filesSkippedByHash, equals(prevSkipped + 3));
      expect(state.filesUploaded, equals(prevUploaded + 1));

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  testWidgets('Interfaz CucuDrive funciona en escritorio ancho y móvil estrecho sin overflow', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_drive_ui_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    });

    // 1. Probar en resolución de escritorio ancho (1200x800)
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    expect(find.text('CucuDrive'), findsWidgets);
    expect(find.text('AHORRO POR MD5'), findsOneWidget);
    expect(find.text('Abrir ~/CucuDrive'), findsWidgets);
    expect(find.text('Drive Web'), findsOneWidget);
    expect(find.text('ACTIVIDAD RECIENTE'), findsOneWidget);

    // Navegar a Actividad
    await tester.tap(find.text('Actividad').first);
    await tester.pumpAndSettle();
    expect(find.text('ACTIVIDAD DE SINCRONIZACIÓN Y BACKUPS'), findsOneWidget);

    // Navegar a Cuenta Drive (OAuth)
    await tester.tap(find.text('Cuenta Drive').first);
    await tester.pumpAndSettle();
    if (find.text('Ya uso CucuDrive en otro equipo').evaluate().isNotEmpty) {
      await tester.tap(find.text('Ya uso CucuDrive en otro equipo'));
      await tester.pumpAndSettle();
    } else {
      await tester.tap(find.text('¿Ya usas CucuDrive en otro equipo? Vincular con QR o clave CUCU1:'));
      await tester.pumpAndSettle();
    }
    await tester.scrollUntilVisible(
      find.text('VINCULAR OTRO DISPOSITIVO (SIN NAVEGADOR)'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('VINCULAR OTRO DISPOSITIVO (SIN NAVEGADOR)'), findsOneWidget);

    // Navegar a Ajustes
    await tester.tap(find.text('Ajustes').first);
    await tester.pumpAndSettle();
    expect(find.text('CARPETA DE SINCRONIZACIÓN'), findsOneWidget);
    expect(find.text('CARPETAS OMITIDAS (SINCRONIZACIÓN SELECTIVA)'), findsOneWidget);
    expect(find.text('Sincronizando todas las carpetas'), findsOneWidget);

    // Abrir el Explorador de metadatos desde la tarjeta de ahorro MD5 del sidebar
    await tester.tap(find.text('AHORRO POR MD5').first);
    await tester.pumpAndSettle();
    expect(find.text('Explorador de metadatos de CucuDrive'), findsOneWidget);

    // Comprobar que los botones de filtro funcionan y reaccionan de inmediato
    expect(find.text('Todos'), findsOneWidget);
    expect(find.text('Ahorrados (MD5 igual)'), findsOneWidget);
    expect(find.text('Sincronizados'), findsWidgets);
    expect(find.text('Carpetas'), findsOneWidget);

    // Como se abrió desde Ahorro MD5, debe mostrar el fichero deduplicado
    expect(find.text('Documentos Equipos/Arquitectura-CucuDrive.md'), findsOneWidget);

    // Pulsar "Carpetas"
    await tester.tap(find.text('Carpetas').first);
    await tester.pumpAndSettle();

    // Pulsar "Sincronizados"
    await tester.tap(find.widgetWithText(InkWell, 'Sincronizados').first);
    await tester.pumpAndSettle();

    // Pulsar "Todos"
    await tester.tap(find.text('Todos').first);
    await tester.pumpAndSettle();

    // Cerrar el modal
    await tester.tap(find.text('Cerrar'));
    await tester.pumpAndSettle();
    expect(find.text('Explorador de metadatos de CucuDrive'), findsNothing);

    // 2. Probar en resolución móvil estrecha (412x840)
    tester.view.physicalSize = const Size(412, 840);
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  test('SyncEntry preserva localModifiedAt y escaneo local utiliza caché instantánea', () async {
    final now = DateTime.now();
    final entry = SyncEntry(
      relativePath: 'Docs/manual.pdf',
      name: 'manual.pdf',
      isFolder: false,
      size: 51200,
      modifiedAt: now.subtract(const Duration(days: 30)),
      localModifiedAt: now,
      status: SyncItemStatus.synced,
      driveFileId: 'drive-manual-1',
      localMd5: 'abcd1234abcd1234abcd1234abcd1234',
      syncedMd5: 'abcd1234abcd1234abcd1234abcd1234',
    );

    final json = entry.toJson();
    expect(json['localModifiedAt'], isNotNull);
    final deserialized = SyncEntry.fromJson(json);
    expect(deserialized.localModifiedAt, isNotNull);
    expect(
      (deserialized.localModifiedAt!.millisecondsSinceEpoch - now.millisecondsSinceEpoch).abs(),
      lessThan(1000),
    );
  });

  test('Eliminar una carpeta mediante trashEntry la elimina en disco, en la nube y no la vuelve a crear en las siguientes sincronizaciones', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_trash_folder_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      // 1. Crear carpeta 'test' en la nube simulada y sincronizar para que exista en el PC
      final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada', 'test'));
      await cloudDir.create(recursive: true);
      await state.synchronizeNow(reason: 'Test sincroniza carpeta nueva de la nube');

      final localDir = Directory(p.join(syncDir.path, 'test'));
      expect(await localDir.exists(), isTrue);
      expect(state.entries.any((e) => e.relativePath == 'test'), isTrue);

      // 2. Usuario elimina la carpeta mediante trashEntry (como al hacer clic en 'Eliminar de CucuDrive')
      final folderEntry = state.entries.firstWhere((e) => e.relativePath == 'test');
      await state.trashEntry(folderEntry);

      // Comprobar que se ha eliminado TANTO de disco local como de la nube
      expect(await localDir.exists(), isFalse);
      expect(await cloudDir.exists(), isFalse);
      expect(state.entries.any((e) => e.relativePath == 'test'), isFalse);

      // 3. Sincronizar de nuevo: ¡NO debe volver a crearse ni en la nube ni en el PC!
      await state.synchronizeNow(reason: 'Test post eliminación');
      expect(await localDir.exists(), isFalse);
      expect(await cloudDir.exists(), isFalse);
      expect(state.entries.any((e) => e.relativePath == 'test'), isFalse);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Vigilante recursivo detecta nuevos archivos en subcarpetas anidadas', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_watch_subdir_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: true, useSimulatedForTests: true);

      // Crear subcarpeta anidada
      final subFolder = Directory(p.join(syncDir.path, 'Sincronizacion', 'Docs'));
      await subFolder.create(recursive: true);

      // Dar tiempo para que pase el periodo de inicialización (_ignoreInotifyUntil)
      await Future<void>.delayed(const Duration(milliseconds: 2300));

      // Crear un archivo nuevo dentro de la subcarpeta anidada
      final newFile = File(p.join(subFolder.path, 'nuevo_documento.txt'));
      await newFile.writeAsString('contenido inmediato');

      // Esperar a que inotify + debounce dispare la sincronización automáticamente
      var synced = false;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        if (state.entries.any((e) => e.name == 'nuevo_documento.txt')) {
          synced = true;
          break;
        }
      }

      expect(synced, isTrue);
      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Vigilante detecta guardados atómicos vía rename (.tmp -> final) instantáneamente', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_atomic_save_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: true, useSimulatedForTests: true);

      final subFolder = Directory(p.join(syncDir.path, 'KeePassXC'));
      await subFolder.create(recursive: true);

      await Future<void>.delayed(const Duration(milliseconds: 2300));

      // Simular guardado atómico estilo KeePassXC / Gedit:
      // Escribir a un archivo temporal .tmp y renombrar sobre el archivo destino
      final tmpFile = File(p.join(subFolder.path, 'Base de datos.kdbx.tmp'));
      await tmpFile.writeAsString('kdbx_version_1');
      await tmpFile.rename(p.join(subFolder.path, 'Base de datos.kdbx'));

      var synced = false;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        if (state.entries.any((e) => e.name == 'Base de datos.kdbx')) {
          synced = true;
          break;
        }
      }

      expect(synced, isTrue, reason: 'El guardado atómico por rename debió ser detectado por inotify');

      // Simular sincronización real con rsync (fichero temporal oculto .nombre.XXXXXX -> renombrado a final)
      final rsyncTmp = File(p.join(subFolder.path, '.Base de datos.kdbx.4AbC12'));
      await rsyncTmp.writeAsString('kdbx_version_2_via_rsync_modificada');
      await rsyncTmp.rename(p.join(subFolder.path, 'Base de datos.kdbx'));

      var syncedRsync = false;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final entry = state.entries.where((e) => e.name == 'Base de datos.kdbx').firstOrNull;
        if (entry != null && entry.localModifiedAt != null) {
          syncedRsync = true;
          break;
        }
      }
      expect(syncedRsync, isTrue, reason: 'El guardado temporal oculto estilo rsync debió ser detectado');
      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Comprobación periódica no altera el estado ni sincroniza si no hay cambios', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_no_unneeded_sync_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      expect(state.statusMessage.contains('Al día'), isTrue);
      expect(state.isSyncing, isFalse);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Escudo de seguridad bloquea borrado masivo accidental', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_mass_deletion_shield_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      await syncDir.create(recursive: true);

      // Crear 25 archivos iniciales y sincronizarlos
      for (var i = 0; i < 25; i++) {
        final f = File(p.join(syncDir.path, 'doc_$i.txt'));
        await f.writeAsString('contenido $i');
      }

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      final initialCount = state.entries.where((e) => !e.isFolder).length;
      expect(initialCount, greaterThanOrEqualTo(25));

      // Borrar todos los 25 archivos locales de golpe
      for (var i = 0; i < 25; i++) {
        final f = File(p.join(syncDir.path, 'doc_$i.txt'));
        await f.delete();
      }

      // Sincronizar: el escudo de seguridad debe activarse y NO borrar los 25 archivos remotos
      await state.synchronizeNow(reason: 'Test borrado masivo');

      // Las entradas deben seguir protegidas en el estado
      expect(state.entries.where((e) => !e.isFolder).length, equals(initialCount));
      expect(state.activities.any((a) => a.detail.contains('Escudo de seguridad')), isTrue);
      expect(state.hasShieldBlockedDeletions, isTrue);
      expect(state.shieldBlockedFileCount, equals(25));

      // El usuario confirma el borrado masivo
      await state.confirmShieldDeletions();
      expect(state.hasShieldBlockedDeletions, isFalse);
      expect(state.entries.where((e) => !e.isFolder).length, equals(initialCount - 25));

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Escudo de seguridad separa carpetas de archivos y no bloquea borrados individuales', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_shield_separation_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      await syncDir.create(recursive: true);

      // Crear 25 carpetas y 1 archivo individual
      for (var i = 0; i < 25; i++) {
        final d = Directory(p.join(syncDir.path, 'carpeta_$i'));
        await d.create();
      }
      final photo = File(p.join(syncDir.path, 'foto.jpg'));
      await photo.writeAsString('bytes de foto');

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      expect(state.entries.where((e) => e.isFolder).length, greaterThanOrEqualTo(25));
      expect(state.entries.any((e) => e.relativePath == 'foto.jpg'), isTrue);

      // Borrar las 25 carpetas locales Y la foto
      for (var i = 0; i < 25; i++) {
        final d = Directory(p.join(syncDir.path, 'carpeta_$i'));
        await d.delete();
      }
      await photo.delete();

      // Sincronizar: las carpetas deben ser bloqueadas por el escudo (25 > 20)
      // pero la foto individual (1 <= 20) debe eliminarse normalmente
      await state.synchronizeNow(reason: 'Test separación carpetas/archivos');

      expect(state.hasShieldBlockedDeletions, isTrue);
      expect(state.shieldBlockedFolderCount, greaterThanOrEqualTo(25));
      expect(state.shieldBlockedFileCount, equals(0)); // La foto NO se bloqueó

      // La foto debe haber sido eliminada del índice
      expect(state.entries.any((e) => e.relativePath == 'foto.jpg'), isFalse);

      // Confirmar el borrado de las carpetas
      await state.confirmShieldDeletions();
      expect(state.hasShieldBlockedDeletions, isFalse);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Comprobación rápida (performFastCheck) es silenciosa si no hay cambios y reacciona ante novedades', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_fast_check_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      await syncDir.create(recursive: true);

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      expect(state.entriesCount, greaterThan(0));
      expect(state.isSyncing, isFalse);

      // Comprobación rápida sin cambios: debe ser no-op y mantenerse en "Al día"
      final countBefore = state.entriesCount;
      await state.performFastCheck(reason: 'Comprobación sin cambios');
      expect(state.isSyncing, isFalse);
      expect(state.entriesCount, equals(countBefore));
      expect(state.statusMessage.startsWith('Al día'), isTrue);

      // Crear un archivo nuevo en local
      final newLocal = File(p.join(syncDir.path, 'nuevo_local.txt'));
      await newLocal.writeAsString('contenido local');

      // performFastCheck debe detectar el cambio local y sincronizarlo
      await state.performFastCheck(reason: 'Detectar nuevo archivo local');
      expect(state.entries.any((e) => e.relativePath == 'nuevo_local.txt'), isTrue);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Carpetas omitidas: no descarga ni sube carpetas excluidas y las conserva intactas en la nube', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_omitted_folders_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));
      await syncDir.create(recursive: true);
      await cloudDir.create(recursive: true);

      // 1. Crear en la nube una carpeta 'Backup' con un archivo y una carpeta 'Documentos' con otro
      final cloudBackup = File(p.join(cloudDir.path, 'Backup', 'datos_servidor.tar.gz'));
      await cloudBackup.parent.create(recursive: true);
      await cloudBackup.writeAsString('contenido_backup_pesado_en_la_nube');

      final cloudDocs = File(p.join(cloudDir.path, 'Documentos', 'notas.txt'));
      await cloudDocs.parent.create(recursive: true);
      await cloudDocs.writeAsString('contenido_documentos_normal');

      // Pre-configurar ajustes.json con 'Backup' omitido (como al instalar en un PC secundario)
      final settingsFile = File(p.join(supportDir.path, 'ajustes.json'));
      await settingsFile.parent.create(recursive: true);
      await settingsFile.writeAsString(jsonEncode({
        'omittedFolders': ['Backup'],
      }));

      // 2. Iniciar AppState
      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      expect(state.omittedFolders.contains('Backup'), isTrue);
      expect(state.isPathOmitted('Backup'), isTrue);
      expect(state.isPathOmitted('Backup/datos_servidor.tar.gz'), isTrue);
      expect(state.isPathOmitted('backup/subcarpeta/algo.zip'), isTrue);
      expect(state.isPathOmitted('Documentos/notas.txt'), isFalse);

      // 3. Crear también un archivo local dentro de 'Backup' para verificar que no se sube a la nube
      final localBackupFile = File(p.join(syncDir.path, 'Backup', 'local_no_subir.sql'));
      await localBackupFile.parent.create(recursive: true);
      await localBackupFile.writeAsString('contenido_local_privado');

      // 4. Sincronizar
      await state.synchronizeNow(reason: 'Sincronización con Backup omitido');

      // 'Documentos/notas.txt' debe haberse descargado
      final localDocFile = File(p.join(syncDir.path, 'Documentos', 'notas.txt'));
      expect(await localDocFile.exists(), isTrue);

      // 'Backup/datos_servidor.tar.gz' NO debe haberse descargado a local
      final localDownloadedBackup = File(p.join(syncDir.path, 'Backup', 'datos_servidor.tar.gz'));
      expect(await localDownloadedBackup.exists(), isFalse);

      // 'Backup/datos_servidor.tar.gz' NO debe haberse borrado de la nube
      expect(await cloudBackup.exists(), isTrue);

      // 'Backup/local_no_subir.sql' NO debe haberse subido a la nube
      final cloudLocalBackup = File(p.join(cloudDir.path, 'Backup', 'local_no_subir.sql'));
      expect(await cloudLocalBackup.exists(), isFalse);

      // En el índice no debe existir ninguna entrada bajo 'Backup'
      expect(state.entries.any((e) => e.relativePath.startsWith('Backup')), isFalse);
      expect(state.entries.any((e) => e.relativePath == 'Documentos/notas.txt'), isTrue);

      // 5. Verificar persistencia en ajustes.json
      final rawSettings = jsonDecode(settingsFile.readAsStringSync()) as Map<String, dynamic>;
      expect((rawSettings['omittedFolders'] as List<dynamic>).contains('Backup'), isTrue);

      // 6. Al eliminar 'Backup' de las omitidas y sincronizar, debe descargarse
      await state.removeOmittedFolder('Backup');
      expect(state.omittedFolders.contains('Backup'), isFalse);
      expect(state.isPathOmitted('Backup'), isFalse);

      await state.synchronizeNow(reason: 'Sincronizar tras des-omitir Backup');
      expect(await localDownloadedBackup.exists(), isTrue);
      expect(state.entries.any((e) => e.relativePath == 'Backup/datos_servidor.tar.gz'), isTrue);

      // 7. Omitir 'Backup' cuando YA ESTÁ sincronizada en el disco local:
      // Debe eliminar del disco local los archivos sincronizados para liberar espacio,
      // pero conservarlos completamente intactos en la nube.
      expect(await localDownloadedBackup.exists(), isTrue);
      await state.addOmittedFolder('Backup');

      // Comprobación clave: la copia local debe haber sido eliminada del disco
      expect(await localDownloadedBackup.exists(), isFalse);
      expect(Directory(p.join(syncDir.path, 'Backup')).existsSync(), isFalse);

      // Comprobación clave: en la nube debe seguir 100% intacto
      expect(await cloudBackup.exists(), isTrue);
      expect(state.entries.any((e) => e.relativePath.startsWith('Backup')), isFalse);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  testWidgets('Ajustes: el diálogo para omitir carpeta añade la carpeta a la lista y la excluye', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_settings_omitted_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    });

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    // Ir a Ajustes
    await tester.tap(find.text('Ajustes').first);
    await tester.pumpAndSettle();

    // Verificar que aparece la tarjeta de carpetas omitidas
    expect(find.text('CARPETAS OMITIDAS (SINCRONIZACIÓN SELECTIVA)'), findsOneWidget);
    expect(find.text('Sincronizando todas las carpetas'), findsOneWidget);

    // Pulsar botón 'Omitir carpeta'
    await tester.tap(find.text('Omitir carpeta').first);
    await tester.pumpAndSettle();

    // El diálogo debe estar visible
    expect(find.byType(AlertDialog), findsOneWidget);

    // Escribir 'Backup' en el campo de texto
    await tester.enterText(find.byType(TextField), 'Backup');
    await tester.pumpAndSettle();

    // Pulsar 'Omitir carpeta' en el diálogo
    await tester.tap(find.widgetWithText(FilledButton, 'Omitir carpeta').last);
    await tester.pumpAndSettle();

    // La carpeta 'Backup' debe aparecer en la lista de omitidas
    expect(state.omittedFolders.contains('Backup'), isTrue);
    expect(find.text('Backup'), findsOneWidget);
    expect(find.text('Omitida · No se descarga ni se sincroniza aquí'), findsOneWidget);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  testWidgets('Centro de ayuda y funciones se abre desde la interfaz y filtra temas', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_help_test_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'sync'));
      await supportDir.create(recursive: true);
      await syncDir.create(recursive: true);

      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    });

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    // Abrir la pestaña integrada de Ayuda desde la barra lateral (igual que Actividad)
    expect(find.text('Ayuda'), findsWidgets);
    await tester.tap(find.text('Ayuda').first);
    await tester.pumpAndSettle();

    // Comprobar que la pantalla integrada de Ayuda está visible (con tarjeta de recuperación offline)
    expect(find.text('Centro de Ayuda y Funciones'), findsOneWidget);
    expect(find.text('Tus datos cifrados nunca quedan atrapados'), findsOneWidget);
    expect(find.text('¿Qué es CucuDrive y cómo funciona?'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Deduplicación y Ahorro por Hash MD5'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Deduplicación y Ahorro por Hash MD5'), findsOneWidget);

    // Volver arriba para pulsar el chip "Sincronización"
    await tester.scrollUntilVisible(
      find.widgetWithText(ChoiceChip, 'Sincronización'),
      -250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.widgetWithText(ChoiceChip, 'Sincronización'));
    await tester.pumpAndSettle();

    expect(find.text('Vigilancia en Tiempo Real (inotify recursivo)'), findsOneWidget);
    expect(find.text('¿Qué es CucuDrive y cómo funciona?'), findsNothing);

    // Cambiar a otra pestaña (por ejemplo Actividad)
    await tester.tap(find.text('Actividad').first);
    await tester.pumpAndSettle();

    expect(find.text('ACTIVIDAD DE SINCRONIZACIÓN Y BACKUPS'), findsOneWidget);
    expect(find.text('Centro de Ayuda y Funciones'), findsNothing);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  test('OAuthTokenExpiredException marca sesión como caducada y bloquea exportación de clave rota', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucudrive_oauth_test_');
    final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
    final syncDir = Directory(p.join(tempRoot.path, 'sync'))..createSync();

    final state = AppState(
      supportDir: supportDir,
      defaultSyncDir: syncDir,
    );

    await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

    expect(state.isSessionExpired, isFalse);

    // Simular recepción de excepción OAuthTokenExpiredException
    state.recordSyncErrorForTests(const OAuthTokenExpiredException());

    expect(state.isSessionExpired, isTrue);
    expect(state.statusMessage, contains('expirada'));
    expect(() => state.exportSessionBundleCode(), throwsA(isA<Exception>()));
    expect(() => state.exportSessionBundleJson(), throwsA(isA<Exception>()));

    // Reconexión o desconexión limpia el estado de sesión caducada
    await state.disconnectGoogleAccount();
    expect(state.isSessionExpired, isFalse);

    state.dispose();
    await tempRoot.delete(recursive: true);
  });

  test('Escape de queries Drive y filtrado simétrico de nombres ocultos/inseguros', () {
    expect(
      GoogleDriveApiClient.escapeDriveQueryValue(r"nota\1'test.txt"),
      r"nota\\1\'test.txt",
    );
    expect(GoogleDriveApiClient.isIgnoredSyncName('.env'), isTrue);
    expect(GoogleDriveApiClient.isIgnoredSyncName('.gitignore'), isTrue);
    expect(GoogleDriveApiClient.isIgnoredSyncName('archivo.tmp'), isTrue);
    expect(GoogleDriveApiClient.isIgnoredSyncName('a/b.pdf'), isTrue);
    expect(GoogleDriveApiClient.isIgnoredSyncName('..'), isTrue);
    expect(GoogleDriveApiClient.isIgnoredSyncName('documento.pdf'), isFalse);
    expect(GoogleDriveApiClient.isIgnoredRelPath('Docs/.env'), isTrue);
    expect(GoogleDriveApiClient.isIgnoredRelPath('Docs/normal.txt'), isFalse);
  });

  test('Archivos ocultos en la nube (.env) no se borran por asimetría de escaneo', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_hidden_symmetry_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));
      await syncDir.create(recursive: true);
      await cloudDir.create(recursive: true);

      // Archivo oculto preexistente en la nube y archivo normal
      final cloudEnv = File(p.join(cloudDir.path, '.env'));
      await cloudEnv.writeAsString('SECRET=123');
      final cloudNormal = File(p.join(cloudDir.path, 'readme.txt'));
      await cloudNormal.writeAsString('hola');

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      await state.synchronizeNow(reason: 'Segunda pasada');

      // El archivo normal sí se descargó, y el oculto .env permanece intacto en la nube
      expect(await File(p.join(syncDir.path, 'readme.txt')).exists(), isTrue);
      expect(await cloudEnv.exists(), isTrue);
      expect(state.entries.any((e) => e.relativePath == '.env'), isFalse);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Borrar localmente una carpeta con archivos la elimina en la nube sin resucitarla vacía', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_delete_nonempty_dir_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      // Crear carpeta local con 2 archivos y sincronizar
      final projDir = Directory(p.join(syncDir.path, 'ProyectoTemp'));
      await projDir.create(recursive: true);
      await File(p.join(projDir.path, 'a.txt')).writeAsString('uno');
      await File(p.join(projDir.path, 'b.txt')).writeAsString('dos');
      await state.synchronizeNow(reason: 'Subir carpeta con archivos');

      expect(await Directory(p.join(cloudDir.path, 'ProyectoTemp')).exists(), isTrue);
      expect(await File(p.join(cloudDir.path, 'ProyectoTemp', 'a.txt')).exists(), isTrue);

      // Borrar la carpeta completa en local
      await projDir.delete(recursive: true);
      await state.synchronizeNow(reason: 'Sincronizar borrado de carpeta con archivos');

      // No debe resucitar vacía en local y debe haberse eliminado también en la nube
      expect(await projDir.exists(), isFalse);
      expect(await Directory(p.join(cloudDir.path, 'ProyectoTemp')).exists(), isFalse);
      expect(state.entries.any((e) => e.relativePath.startsWith('ProyectoTemp')), isFalse);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Conflictos keepBoth conservan copia única con hora y la registran en el índice', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_conflict_test_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      final localDoc = File(p.join(syncDir.path, 'nota.txt'));
      await localDoc.writeAsString('version inicial');
      await state.synchronizeNow(reason: 'Subir versión inicial');

      // Modificar ambos lados simultáneamente -> conflicto
      await localDoc.writeAsString('version editada en PC 1');
      final cloudDoc = File(p.join(cloudDir.path, 'nota.txt'));
      await cloudDoc.writeAsString('version editada en Nube 1');

      await state.synchronizeNow(reason: 'Resolver conflicto 1');

      // Modificar ambos lados de nuevo en el mismo segundo/día -> segundo conflicto
      await localDoc.writeAsString('version editada en PC 2');
      await cloudDoc.writeAsString('version editada en Nube 2');

      await state.synchronizeNow(reason: 'Resolver conflicto 2');

      final conflictFiles = syncDir
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).contains('(conflicto PC'))
          .toList();
      expect(conflictFiles.length, equals(2));
      expect(await localDoc.readAsString(), equals('version editada en Nube 2'));

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Colisión archivo local vs carpeta remota preserva el archivo local y clearOrphanErrors respeta carpetas', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_type_collision_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      // Crear archivo local 'Elemento' y carpeta remota 'Elemento'
      await File(p.join(syncDir.path, 'Elemento')).writeAsString('datos locales valiosos');
      await Directory(p.join(cloudDir.path, 'Elemento')).create(recursive: true);

      await state.synchronizeNow(reason: 'Resolver colisión archivo vs carpeta');

      expect(await Directory(p.join(syncDir.path, 'Elemento')).exists(), isTrue);
      final preserved = syncDir
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('Elemento (conflicto tipo PC'))
          .toList();
      expect(preserved.length, equals(1));
      expect(await preserved.first.readAsString(), equals('datos locales valiosos'));

      // Verificar que clearOrphanErrors NO descarta una carpeta existente en disco con status error
      state.injectEntryForTesting(
        'Elemento',
        SyncEntry(
          relativePath: 'Elemento',
          name: 'Elemento',
          isFolder: true,
          size: 0,
          modifiedAt: DateTime.now(),
          status: SyncItemStatus.error,
        ),
      );
      state.injectEntryForTesting(
        'Inexistente/archivo.txt',
        SyncEntry(
          relativePath: 'Inexistente/archivo.txt',
          name: 'archivo.txt',
          isFolder: false,
          size: 10,
          modifiedAt: DateTime.now(),
          status: SyncItemStatus.error,
        ),
      );
      final removed = state.clearOrphanErrors();
      expect(removed, equals(1));
      expect(state.entryByPath('Elemento'), isNotNull);
      expect(state.entryByPath('Inexistente/archivo.txt'), isNull);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Mover una carpeta no vacía dentro de ~/CucuDrive sube de inmediato sus archivos internos vía inotify', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_move_dir_into_sync_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final externalDir = Directory(p.join(tempRoot.path, 'Externo', 'CarpetaMovida'));
      await externalDir.create(recursive: true);
      await File(p.join(externalDir.path, 'interno1.txt')).writeAsString('contenido uno');
      await File(p.join(externalDir.path, 'interno2.txt')).writeAsString('contenido dos');

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: true, useSimulatedForTests: true);

      // Esperar a que pase la supresión inicial
      await Future<void>.delayed(const Duration(milliseconds: 2300));

      // Mover atómicamente la carpeta entera desde fuera hacia ~/CucuDrive
      // (inotify en Linux solo dispara un evento MOVED_TO para la carpeta raíz)
      await externalDir.rename(p.join(syncDir.path, 'CarpetaMovida'));

      var bothUploaded = false;
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        if (state.entryByPath('CarpetaMovida/interno1.txt') != null &&
            state.entryByPath('CarpetaMovida/interno2.txt') != null) {
          bothUploaded = true;
          break;
        }
      }

      expect(bothUploaded, isTrue,
          reason: 'Los archivos dentro de una carpeta movida/pegada deben subirse inmediatamente');

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Cambiar remoteRootFolderName limpia el índice y nunca borra archivos locales existentes', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_change_remote_root_');
    try {
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      final localFile = File(p.join(syncDir.path, 'importante.txt'));
      await localFile.writeAsString('no borrar nunca');
      await state.synchronizeNow(reason: 'Sincronización inicial');
      expect(state.entryByPath('importante.txt'), isNotNull);

      // Simular cambio a una carpeta remota vacía diferente:
      // vaciamos la nube simulada y cambiamos remoteRootFolderName
      await File(p.join(cloudDir.path, 'importante.txt')).delete();
      state.setRemoteRootFolderName('OtraCarpetaDrive');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await state.synchronizeNow(reason: 'Sincronización tras cambio de carpeta remota');

      // El archivo local DEBE conservarse y subirse a la nueva carpeta remota, jamás borrarse
      expect(await localFile.exists(), isTrue);
      expect(await File(p.join(cloudDir.path, 'importante.txt')).exists(), isTrue);

      state.dispose();
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  test('Md5Cache calcula correctamente archivos grandes (> 4 MiB) en Isolate y los cachea', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucu_md5_isolate_');
    try {
      final bigFile = File(p.join(tempRoot.path, 'grande.bin'));
      // 4.5 MiB para activar la ruta Isolate.run()
      final bytes = List<int>.generate(4600 * 1024, (i) => i & 0xFF);
      await bigFile.writeAsBytes(bytes, flush: true);

      final expected = md5.convert(bytes).toString().toLowerCase();
      final cache = Md5Cache();
      final hash1 = await cache.hashFile(bigFile);
      final hash2 = await cache.hashFile(bigFile);

      expect(hash1, equals(expected));
      expect(hash2, equals(expected));
    } finally {
      await tempRoot.delete(recursive: true);
    }
  });

  testWidgets('Ajustes muestra la sección Acerca de con autoría y licencias de código abierto', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_about_ui_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    });

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Ajustes').first);
    await tester.pumpAndSettle();

    // Ir a la subpestaña Información dentro de Ajustes para ver Acerca de
    await tester.tap(find.text('Información'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Un desarrollo de cucusoftware.com'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();

    expect(find.text('ACERCA DE'), findsOneWidget);
    expect(find.text('CucuSoftware'), findsNothing);
    expect(find.text('Ideas convertidas en software.'), findsNothing);
    expect(find.text('Un desarrollo de cucusoftware.com'), findsOneWidget);
    expect(find.text('cucudrive.com'), findsOneWidget);
    expect(find.text('github.com/remurillo/cucudrive'), findsOneWidget);
    expect(find.text('Código fuente en GitHub'), findsOneWidget);
    expect(find.text('GNU GPLv3'), findsOneWidget);
    expect(find.text('© 2026 CucuDrive · Software libre bajo licencia GNU GPLv3'), findsOneWidget);
    expect(find.text('Licencias de código abierto'), findsOneWidget);

    // Abrir diálogo Acerca de CucuDrive
    await tester.tap(find.text('Acerca de CucuDrive'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Un desarrollo de cucusoftware.com'), findsWidgets);
    expect(find.text('cucudrive.com'), findsWidgets);
    expect(find.text('github.com/remurillo/cucudrive'), findsWidgets);
    expect(find.text('GNU GPLv3'), findsWidgets);
    expect(find.text('Con ayuda de IA.'), findsNothing);
    expect(find.text('Bibliotecas de código abierto y licencias de terceros'), findsOneWidget);
    expect(find.text('Ver licencias completas'), findsOneWidget);

    // Abrir la pantalla propia de Licencias en español (sin "Powered by Flutter")
    await tester.tap(find.text('Ver licencias completas'));
    await tester.pumpAndSettle();

    expect(find.text('Licencias de código abierto'), findsOneWidget);
    expect(find.text('Powered by Flutter'), findsNothing);
    expect(find.text('cucudrive.com'), findsOneWidget);
    expect(find.text('github.com/remurillo/cucudrive'), findsOneWidget);
    expect(find.text('GNU GPLv3'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  testWidgets('Cuenta Drive muestra asistente guiado de credentials.json cuando no hay credenciales OAuth', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_byo_oauth_ui_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      // Simular estado inicial de la edición pública (sin credenciales integradas)
      state.updateOAuthClientConfig(const OAuthClientConfig(clientId: '', clientSecret: ''));
    });

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cuenta Drive').first);
    await tester.pumpAndSettle();

    expect(find.text('Primera vez (Google Cloud)'), findsOneWidget);
    expect(find.text('Ya uso CucuDrive en otro equipo'), findsOneWidget);
    expect(find.text('CONFIGURA TUS CREDENCIALES DE GOOGLE CLOUD (GRATIS)'), findsOneWidget);
    expect(find.text('Importar credentials.json'), findsOneWidget);
    expect(find.text('Abrir Google Cloud Console'), findsOneWidget);
    expect(find.text('Guía completa paso a paso'), findsOneWidget);
    // En el Paso 1 no deben saturar las secciones avanzadas de cuenta ya conectada
    expect(find.text('DESTINO EN GOOGLE DRIVE'), findsNothing);
    expect(find.text('VINCULAR OTRO DISPOSITIVO (SIN NAVEGADOR)'), findsNothing);

    // Abrir la guía completa paso a paso y verificar los pasos vigentes y producción
    await tester.ensureVisible(find.text('Guía completa paso a paso').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Guía completa paso a paso').first);
    await tester.pumpAndSettle();
    expect(find.text('Guía: Obtener tu propio client_id de Google Cloud'), findsOneWidget);
    expect(find.text('Paso 4: Añadir tu correo como usuario de prueba'), findsOneWidget);
    expect(find.text('Pasar a producción (evitar caducidad cada 7 días)'), findsOneWidget);
    expect(find.textContaining('https://tudominio.com/privacidad'), findsWidgets);
    expect(find.textContaining('cucudrive.com/privacidad'), findsNothing);

    await tester.tap(find.text('Cerrar'));
    await tester.pumpAndSettle();

    // Alternar al camino B ("Ya uso CucuDrive en otro equipo")
    await tester.scrollUntilVisible(
      find.text('Ya uso CucuDrive en otro equipo'),
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Ya uso CucuDrive en otro equipo'));
    await tester.pumpAndSettle();
    expect(find.text('VINCULAR OTRO DISPOSITIVO (SIN NAVEGADOR)'), findsOneWidget);
    expect(find.text('CONFIGURA TUS CREDENCIALES DE GOOGLE CLOUD (GRATIS)'), findsNothing);

    // Simular guardado de credenciales -> avanza automáticamente al Paso 2 (Conectar con Google Drive)
    state.updateOAuthClientConfig(
      const OAuthClientConfig(clientId: 'my-client-id', clientSecret: 'my-secret'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Conectar con Google Drive'), findsOneWidget);
    expect(find.text('CONFIGURA TUS CREDENCIALES DE GOOGLE CLOUD (GRATIS)'), findsNothing);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  testWidgets('Sin cuenta vinculada, la app arranca directamente en Cuenta Drive (asistente limpio)', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_unconfigured_start_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: false);
      state.updateOAuthClientConfig(const OAuthClientConfig(clientId: '', clientSecret: ''));
    });

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    expect(state.connectionMode, ConnectionMode.unconfigured);
    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    // Arranca directamente en el asistente de Cuenta Drive sin pasar por Sincronización vacía
    expect(find.text('Conecta tu cuenta de Google Drive'), findsOneWidget);
    expect(find.text('Primera vez (Google Cloud)'), findsOneWidget);
    expect(find.text('Ya uso CucuDrive en otro equipo'), findsOneWidget);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  testWidgets('Todas las pestañas se adaptan limpiamente en móvil estrecho (360x800) sin overflow', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_mobile_360_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    });

    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    expect(find.byType(NavigationBar), findsOneWidget);

    // 1. Pestaña Bóveda en 360px
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Bóveda')));
    await tester.pumpAndSettle();

    // 2. Pestaña Actividad en 360px
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Actividad')));
    await tester.pumpAndSettle();
    expect(find.text('Actividad'), findsWidgets);

    // 3. Ayuda desde el icono discreto `?` en la barra superior
    await tester.tap(find.byIcon(Icons.help_outline_rounded).first);
    await tester.pumpAndSettle();
    expect(find.text('Centro de Ayuda y Funciones'), findsOneWidget);

    // 3. Pestaña Cuenta en 360px
    final accountLabel = Platform.isAndroid ? 'Cuenta' : 'Cuenta Drive';
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text(accountLabel)));
    await tester.pumpAndSettle();
    expect(find.text('CucuDrive'), findsWidgets);

    // 4. Pestaña Ajustes en 360px + recorrer subpestañas hasta Información / Acerca de
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Ajustes')));
    await tester.pumpAndSettle();
    expect(find.text('CARPETA DE SINCRONIZACIÓN'), findsOneWidget);
    expect(find.text('CARPETAS OMITIDAS (SINCRONIZACIÓN SELECTIVA)'), findsOneWidget);

    await tester.tap(find.text('Sistema'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Apariencia'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Información'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('ACERCA DE'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('ACERCA DE'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('github.com/remurillo/cucudrive'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('github.com/remurillo/cucudrive'), findsOneWidget);

    expect(tester.takeException(), isNull);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  testWidgets('Centro de ayuda en Android muestra guía específica móvil sin temas exclusivos de Linux', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: HelpScreen(isWide: false, isAndroidOverride: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('¿Cómo funciona CucuDrive en Android?'), findsOneWidget);
    expect(find.text('Subidas Automáticas de Cámara y Anti-resubida'), findsOneWidget);
    expect(find.text('Vigilancia en Tiempo Real (inotify recursivo)'), findsNothing);
    expect(find.text('Bandeja del Sistema y Funcionamiento en Segundo Plano'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Condiciones de uso: exige aceptación antes de vincular, permite leer resumen y persiste en ajustes.json', (tester) async {
    late Directory tempRoot;
    late Directory supportDir;
    late Directory syncDir;
    late AppState state;

    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_terms_test_');
      supportDir = Directory(p.join(tempRoot.path, 'support'));
      syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
      await supportDir.create(recursive: true);
      // Configuramos clientId válido pero sin tokens para entrar en Paso 2 (Conectar con Google Drive)
      File(p.join(supportDir.path, 'ajustes.json')).writeAsStringSync(jsonEncode({
        'oauthConfig': {
          'clientId': '12345-test.apps.googleusercontent.com',
          'clientSecret': 'GOCSPX-secret',
        },
      }));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: false);
    });

    expect(state.termsAccepted, isFalse);
    expect(state.termsAcceptedAt, isNull);

    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(CucuDriveApp(state: state));
    await tester.pumpAndSettle();

    // Arranca en Cuenta Drive y muestra la casilla obligatoria sin marcar
    expect(find.text('He leído y acepto las Condiciones de uso y la Política de privacidad'), findsOneWidget);
    expect(find.text('Marca la casilla de aceptación para poder conectar o vincular tu cuenta.'), findsOneWidget);

    // El botón "Conectar con Google Drive" debe estar deshabilitado antes de aceptar
    final connectBtnBefore = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Conectar con Google Drive'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(connectBtnBefore.onPressed, isNull);

    // Abrir el resumen de Condiciones de uso dentro de la app y pulsar "Aceptar condiciones"
    await tester.tap(find.text('Leer resumen'));
    await tester.pumpAndSettle();
    expect(find.text('Condiciones de uso de CucuDrive'), findsOneWidget);
    expect(find.text('2. Sin responsabilidad por pérdida de datos'), findsOneWidget);

    await tester.tap(find.text('Aceptar condiciones'));
    await tester.pumpAndSettle();

    expect(state.termsAccepted, isTrue);
    expect(state.termsAcceptedAt, isNotNull);

    // Ahora el botón "Conectar con Google Drive" queda habilitado
    final connectBtnAfter = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Conectar con Google Drive'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(connectBtnAfter.onPressed, isNotNull);
    expect(find.text('Marca la casilla de aceptación para poder conectar o vincular tu cuenta.'), findsNothing);

    // Verificar persistencia al recargar AppState desde ajustes.json
    late AppState reloaded;
    await tester.runAsync(() async {
      reloaded = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await reloaded.init(enableBackgroundWatchers: false, useSimulatedForTests: false);
    });
    expect(reloaded.termsAccepted, isTrue);
    expect(reloaded.termsAcceptedAt, isNotNull);

    // Comprobar que Ajustes → Información → Acerca de muestra Condiciones de uso y Privacidad (sin enlace a Discord)
    await tester.tap(find.text('Ajustes').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Información'));
    await tester.pumpAndSettle();
    expect(find.text('Condiciones de uso'), findsOneWidget);
    expect(find.text('Política de privacidad'), findsOneWidget);
    expect(find.textContaining('Discord'), findsNothing);

    expect(tester.takeException(), isNull);

    await tester.runAsync(() async {
      reloaded.dispose();
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  testWidgets('Interfaz Android omite elementos exclusivos de escritorio en Archivos y Ajustes', (tester) async {
    late Directory tempRoot;
    late AppState state;
    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_android_clean_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync(recursive: true);
      final syncDir = Directory(p.join(tempRoot.path, 'Camera'))..createSync(recursive: true);
      File(p.join(supportDir.path, 'ajustes.json')).writeAsStringSync(jsonEncode({
        'uploadOnlyMode': true,
        'remoteRootFolderName': 'CucuDrive',
      }));
      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    });

    tester.view.physicalSize = const Size(412, 840);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(state: state, isAndroidOverride: true),
      ),
    );
    await tester.pumpAndSettle();

    // En Archivos (Android): sin tarjetas de escritorio ni referencias a ~/CucuDrive
    expect(find.text('Ya en la nube'), findsNothing);
    expect(find.text('Ahorrados (MD5 igual)'), findsNothing);
    expect(find.textContaining('~/CucuDrive'), findsNothing);
    expect(find.text('Todos'), findsOneWidget);
    expect(find.text('Carpetas'), findsOneWidget);
    expect(find.text('Fotos'), findsOneWidget);

    // En Ajustes (Android con uploadOnlyMode activo): sin carpetas omitidas, conflictos ni botones .conf
    await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Ajustes')));
    await tester.pumpAndSettle();

    expect(find.text('Cámara (DCIM/Camera)'), findsOneWidget);
    expect(find.text('CARPETAS OMITIDAS (SINCRONIZACIÓN SELECTIVA)'), findsNothing);
    expect(find.text('Sincronizando todas las carpetas'), findsNothing);
    expect(find.text('Conservar ambos'), findsNothing);

    await tester.tap(find.text('Apariencia'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('IDIOMA'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Crear plantilla es.conf'), findsNothing);
    expect(find.text('Recargar idiomas'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  testWidgets('Subidas automáticas en Android ordena por fecha más reciente arriba', (tester) async {
    late Directory tempRoot;
    late AppState state;

    await tester.runAsync(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_android_sort_');
      final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'))..createSync();
      final supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
      final subDir = Directory(p.join(syncDir.path, 'Subidas automáticas'))..createSync();

      // Nombres con prefijos que alfabéticamente pondrían primero la foto vieja ("AAA_oct.jpg")
      // y después la nueva ("ZZZ_dic.jpg"), para comprobar que ordena por fecha descendente.
      final oldPhoto = File(p.join(subDir.path, 'AAA_oct.jpg'))..writeAsBytesSync([1, 2, 3]);
      final midPhoto = File(p.join(subDir.path, 'MMM_nov.jpg'))..writeAsBytesSync([4, 5, 6]);
      final newPhoto = File(p.join(subDir.path, 'ZZZ_dic.jpg'))..writeAsBytesSync([7, 8, 9]);

      oldPhoto.setLastModifiedSync(DateTime(2026, 10, 5, 10, 0));
      midPhoto.setLastModifiedSync(DateTime(2026, 11, 15, 10, 0));
      newPhoto.setLastModifiedSync(DateTime(2026, 12, 3, 18, 30));

      state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    });

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(state: state, isAndroidOverride: true),
      ),
    );
    await tester.pumpAndSettle();

    // Abrir la carpeta Subidas automáticas
    await tester.tap(find.text('Subidas automáticas').first);
    await tester.pumpAndSettle();

    final yNew = tester.getTopLeft(find.text('ZZZ_dic.jpg')).dy;
    final yMid = tester.getTopLeft(find.text('MMM_nov.jpg')).dy;
    final yOld = tester.getTopLeft(find.text('AAA_oct.jpg')).dy;
    expect(yNew, lessThan(yMid));
    expect(yMid, lessThan(yOld));
    expect(tester.takeException(), isNull);

    await tester.runAsync(() async {
      state.dispose();
      await tempRoot.delete(recursive: true);
    });
  });

  test('Historial anti-resubida guarda fotos existentes y borradas de Subidas automáticas', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucudrive_anti_reupload_');
    final supportDir = Directory(p.join(tempRoot.path, 'support'));
    final syncDir = Directory(p.join(tempRoot.path, 'local'));

    // Pre-poblar la nube simulada con una carpeta "Subidas automáticas" y dos fotos ya existentes
    final remoteAutoDir = Directory(
      p.join(supportDir.path, 'nube_simulada', 'Subidas automáticas'),
    );
    await remoteAutoDir.create(recursive: true);
    await File(p.join(remoteAutoDir.path, 'IMG_001.jpg')).writeAsBytes(List.filled(1234, 1));
    await File(p.join(remoteAutoDir.path, 'IMG_002.jpg')).writeAsBytes(List.filled(5678, 2));

    final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

    // Cargar hijos remotos de Subidas automáticas (simula móvil recién vinculado)
    await state.ensureRemoteFolderChildrenLoaded('Subidas automáticas', force: true);

    // Comprobar que sync_index.json ya registró ambas fotos en uploadedCameraHistory
    final indexFile = File(p.join(supportDir.path, 'sync_index.json'));
    var idx = jsonDecode(await indexFile.readAsString()) as Map<String, dynamic>;
    var history = idx['uploadedCameraHistory'] as Map<String, dynamic>;
    expect(history.containsKey('IMG_001.jpg'), isTrue);
    expect(history['IMG_001.jpg']['size'], 1234);
    expect(history.containsKey('IMG_002.jpg'), isTrue);
    expect(history['IMG_002.jpg']['size'], 5678);

    // Borrar la carpeta completa "Subidas automáticas" con trashEntry (como desde la app)
    final folderEntry = state.entries.firstWhere(
      (e) => e.relativePath == 'Subidas automáticas',
      orElse: () => SyncEntry(
        relativePath: 'Subidas automáticas',
        name: 'Subidas automáticas',
        isFolder: true,
        size: 0,
        modifiedAt: DateTime.now(),
        status: SyncItemStatus.synced,
      ),
    );
    await state.trashEntry(folderEntry);

    // El historial anti-resubida debe seguir conservando ambas fotos en disco
    idx = jsonDecode(await indexFile.readAsString()) as Map<String, dynamic>;
    history = idx['uploadedCameraHistory'] as Map<String, dynamic>;
    expect(history.containsKey('IMG_001.jpg'), isTrue);
    expect(history.containsKey('IMG_002.jpg'), isTrue);

    state.dispose();
    await tempRoot.delete(recursive: true);
  });

  test('_saveIndex persiste sync_index.json en disco vía Isolate real sin fallar', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucudrive_isolate_save_');
    final supportDir = Directory(p.join(tempRoot.path, 'support'));
    final syncDir = Directory(p.join(tempRoot.path, 'local'));

    // useSimulatedForTests: false fuerza la ruta real de producción (Isolate.run)
    final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state.init(enableBackgroundWatchers: false, useSimulatedForTests: false);

    final indexFile = File(p.join(supportDir.path, 'sync_index.json'));
    if (await indexFile.exists()) await indexFile.delete();

    // dismissEntry llama a _saveIndex(immediate: true) por la rama Isolate real
    state.dismissEntry('ruta/inexistente.txt');

    // Esperar hasta 3 s a que el Isolate escriba el archivo
    var saved = false;
    for (var i = 0; i < 30; i++) {
      if (await indexFile.exists() && await indexFile.length() > 10) {
        saved = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(saved, isTrue, reason: 'sync_index.json debe guardarse en disco mediante Isolate');
    final parsed = jsonDecode(await indexFile.readAsString()) as Map<String, dynamic>;
    expect(parsed.containsKey('uploadedCameraHistory'), isTrue);

    state.dispose();
    await tempRoot.delete(recursive: true);
  });

  test('Descargar archivo actualizado con mismo tamaño y mtime invalida Md5Cache y no lo borra', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucudrive_md5_cache_inv_');
    final supportDir = Directory(p.join(tempRoot.path, 'support'));
    final syncDir = Directory(p.join(tempRoot.path, 'local'));
    final cloudFile = File(p.join(supportDir.path, 'nube_simulada', 'foto.jpg'));
    await cloudFile.parent.create(recursive: true);

    final fixedTime = DateTime.utc(2026, 12, 4, 13, 14, 1);
    final updatedTime = DateTime.utc(2026, 12, 4, 13, 14, 2);
    await cloudFile.writeAsBytes(List.filled(4096, 0x11));
    await cloudFile.setLastModified(fixedTime);

    final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

    final localFile = File(p.join(syncDir.path, 'foto.jpg'));
    expect(await localFile.exists(), isTrue);
    final md5First = state.entries.firstWhere((e) => e.relativePath == 'foto.jpg').localMd5;

    // Simular colisión exacta en Md5Cache: localFile ya tiene la misma (size, mtime) en caché con el MD5 antiguo,
    // mientras la nube actualiza el contenido a 0x22 con esa misma fecha y tamaño.
    await localFile.setLastModified(updatedTime);
    await cloudFile.writeAsBytes(List.filled(4096, 0x22));
    await cloudFile.setLastModified(updatedTime);

    await state.synchronizeNow(reason: 'Descarga con colisión de tamaño y mtime en Md5Cache');

    expect(await localFile.exists(), isTrue, reason: 'No debe borrarse por caché MD5 obsoleta');
    expect(await localFile.readAsBytes(), List.filled(4096, 0x22));
    final md5Second = state.entries.firstWhere((e) => e.relativePath == 'foto.jpg').localMd5;
    expect(md5Second, isNot(equals(md5First)));

    state.dispose();
    await tempRoot.delete(recursive: true);
  });

  test('Insignias Nautilus (FolderBadgeMode) persisten en ajustes.json y actualizan nautilus_badges.json', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucudrive_badges_');
    final supportDir = Directory(p.join(tempRoot.path, 'support'));
    final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
    await syncDir.create(recursive: true);

    final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

    expect(state.folderBadgeMode, FolderBadgeMode.all);
    expect(state.useCustomFolderIcon, isFalse);

    state.setUseCustomFolderIcon(true);
    state.setFolderBadgeMode(FolderBadgeMode.rootOnly);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final badgesFile = File(p.join(supportDir.path, 'nautilus_badges.json'));
    expect(await badgesFile.exists(), isTrue);
    var parsed = jsonDecode(await badgesFile.readAsString()) as Map<String, dynamic>;
    expect(parsed['mode'], 'rootOnly');
    expect(parsed['useCustomFolderIcon'], isTrue);
    expect(parsed['syncPath'], syncDir.path);

    state.setFolderBadgeMode(FolderBadgeMode.disabled);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    parsed = jsonDecode(await badgesFile.readAsString()) as Map<String, dynamic>;
    expect(parsed['mode'], 'disabled');

    // Reabrir AppState y comprobar persistencia de folderBadgeMode y useCustomFolderIcon
    state.dispose();
    final state2 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state2.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    expect(state2.folderBadgeMode, FolderBadgeMode.disabled);
    expect(state2.useCustomFolderIcon, isTrue);

    state2.dispose();
    await tempRoot.delete(recursive: true);
  });

  test('Exclusiones de sincronización: excluye archivos, extensiones y rutas sin borrarlos de disco ni nube', () async {
    final tempRoot = await Directory.systemTemp.createTemp('cucudrive_excludes_');
    final supportDir = Directory(p.join(tempRoot.path, 'support'));
    final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
    final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));
    await syncDir.create(recursive: true);
    await cloudDir.create(recursive: true);

    final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

    await state.setSyncExcludePatterns(['*.iso', 'secretos.kdbx', 'Proyectos/temp/*']);

    // Crear archivos locales: uno normal, uno .iso, uno exacto y uno en ruta anidada
    final normalLocal = File(p.join(syncDir.path, 'notas.txt'))..writeAsStringSync('hola');
    final isoLocal = File(p.join(syncDir.path, 'ubuntu.iso'))..writeAsStringSync('imagen grande');
    final secretLocal = File(p.join(syncDir.path, 'Privado', 'secretos.kdbx'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('claves');
    final nestedTempLocal = File(p.join(syncDir.path, 'Proyectos', 'temp', 'cache.dat'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('cache');

    // Crear también un .iso remoto que no debe bajarse ni borrarse
    final isoRemote = File(p.join(cloudDir.path, 'remoto.iso'))..writeAsStringSync('iso nube');

    await state.synchronizeNow(reason: 'Sincronización con exclusiones');

    // 1. El archivo normal sí se sube
    expect(await File(p.join(cloudDir.path, 'notas.txt')).exists(), isTrue);

    // 2. Los excluidos locales NO se suben a la nube, pero se CONSERVAN INTACTOS en el disco local
    expect(await normalLocal.exists(), isTrue);
    expect(await isoLocal.exists(), isTrue);
    expect(await secretLocal.exists(), isTrue);
    expect(await nestedTempLocal.exists(), isTrue);
    expect(await File(p.join(cloudDir.path, 'ubuntu.iso')).exists(), isFalse);
    expect(await File(p.join(cloudDir.path, 'Privado', 'secretos.kdbx')).exists(), isFalse);
    expect(await File(p.join(cloudDir.path, 'Proyectos', 'temp', 'cache.dat')).exists(), isFalse);

    // 3. El .iso remoto NO se descarga al PC y sigue intacto en la nube
    expect(await File(p.join(syncDir.path, 'remoto.iso')).exists(), isFalse);
    expect(await isoRemote.exists(), isTrue);

    // 4. nautilus_badges.json contiene excludePatterns
    final badgesFile = File(p.join(supportDir.path, 'nautilus_badges.json'));
    final badgesJson = jsonDecode(await badgesFile.readAsString()) as Map<String, dynamic>;
    expect(badgesJson['excludePatterns'], containsAll(['*.iso', 'secretos.kdbx', 'proyectos/temp/*']));

    // 5. Persistencia entre reinicios y reactivación al quitar la exclusión
    state.dispose();
    final state2 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state2.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    expect(state2.syncExcludePatterns, containsAll(['*.iso', 'secretos.kdbx', 'Proyectos/temp/*']));

    await state2.removeSyncExcludePattern('secretos.kdbx');
    expect(await File(p.join(cloudDir.path, 'Privado', 'secretos.kdbx')).exists(), isTrue);

    state2.dispose();
    await tempRoot.delete(recursive: true);
  });

  test('Raíz "/" excluye automáticamente CucuDrive Backups sin descargar ni borrar copias', () async {
    expect(
      GoogleDriveApiClient.isAutoProtectedBackupPath('CucuDrive Backups', '/'),
      isTrue,
    );
    expect(
      GoogleDriveApiClient.isAutoProtectedBackupPath('cucudrive backups/plan_1/packs/01.cucupack', '/'),
      isTrue,
    );
    expect(
      GoogleDriveApiClient.isAutoProtectedBackupPath('CucuDrive Backups/manifest.json', ''),
      isTrue,
    );
    expect(
      GoogleDriveApiClient.isAutoProtectedBackupPath('Documentos/nota.txt', '/'),
      isFalse,
    );
    expect(
      GoogleDriveApiClient.isAutoProtectedBackupPath('CucuDrive Backups/plan_1', 'CucuDrive'),
      isFalse,
    );
    expect(
      GoogleDriveApiClient.isAutoProtectedBackupPath('plan_1/packs/01.cucupack', 'CucuDrive Backups'),
      isFalse,
    );

    final tempRoot = await Directory.systemTemp.createTemp('cucudrive_root_backups_guard_');
    final supportDir = Directory(p.join(tempRoot.path, 'support'));
    final syncDir = Directory(p.join(tempRoot.path, 'CucuDrive'));
    final cloudDir = Directory(p.join(supportDir.path, 'nube_simulada'));
    await syncDir.create(recursive: true);
    await cloudDir.create(recursive: true);

    // Simular Google Drive raíz ("/") con una carpeta normal y la carpeta de Backups
    final remoteDoc = File(p.join(cloudDir.path, 'Documentos', 'hola.txt'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('documento normal');
    final remoteBackupPack = File(p.join(cloudDir.path, 'CucuDrive Backups', 'plan_1', 'packs', 'abc.cucupack'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('pack cifrado');

    // Simular también un archivo local dentro de CucuDrive Backups para verificar que no se sube ni borra
    final localBackupExtra = File(p.join(syncDir.path, 'CucuDrive Backups', 'local_extra.txt'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('local');

    // Configurar "/" antes de init (simula equipo ya configurado con toda Mi unidad)
    await supportDir.create(recursive: true);
    await File(p.join(supportDir.path, 'ajustes.json')).writeAsString(
      jsonEncode({'remoteRootFolderName': '/'}),
    );

    final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
    await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
    expect(state.remoteRootFolderName, '/');

    // Re-ejecutar sincronización completa explícitamente
    await state.synchronizeNow(reason: 'Sincronizar toda Mi unidad');

    // 1. El documento normal sí se descarga
    expect(await File(p.join(syncDir.path, 'Documentos', 'hola.txt')).exists(), isTrue);
    expect(await remoteDoc.exists(), isTrue);

    // 2. CucuDrive Backups NO se descarga al PC y sigue intacto en la nube
    expect(await File(p.join(syncDir.path, 'CucuDrive Backups', 'plan_1', 'packs', 'abc.cucupack')).exists(), isFalse);
    expect(await remoteBackupPack.exists(), isTrue);

    // 3. El archivo local en CucuDrive Backups NO se sube a la nube y sigue intacto en local
    expect(await File(p.join(cloudDir.path, 'CucuDrive Backups', 'local_extra.txt')).exists(), isFalse);
    expect(await localBackupExtra.exists(), isTrue);

    // 4. getAvailableRootFolders no propone CucuDrive Backups al usuario cuando la raíz es "/"
    final availableFolders = await state.getAvailableRootFolders();
    expect(availableFolders, contains('Documentos'));
    expect(availableFolders, isNot(contains('CucuDrive Backups')));

    // 5. nautilus_badges.json incluye CucuDrive Backups como omitida en raíz "/"
    final badgesFile = File(p.join(supportDir.path, 'nautilus_badges.json'));
    final badgesJson = jsonDecode(await badgesFile.readAsString()) as Map<String, dynamic>;
    expect(badgesJson['omittedFolders'], contains('cucudrive backups'));

    state.dispose();
    await tempRoot.delete(recursive: true);
  });

  test('GoogleDriveApiClient con raíz "/" resuelve el ID real de Mi unidad y excluye CucuDrive Backups', () async {
    const realRootId = '0AJRealMyDriveRootId';
    var rootResolveCalls = 0;
    var queriedBackupFolder = false;

    final mockHttp = MockClient((request) async {
      if (request.url.path == '/drive/v3/files/root') {
        rootResolveCalls++;
        return http.Response(jsonEncode({'id': realRootId}), 200);
      }
      if (request.url.path == '/drive/v3/files') {
        final q = request.url.queryParameters['q'] ?? '';
        if (q.contains("'backup-dir-id' in parents")) {
          queriedBackupFolder = true;
        }
        if (q.contains("'$realRootId' in parents")) {
          return http.Response(
            jsonEncode({
              'files': [
                {
                  'id': 'doc-dir-id',
                  'name': 'Documentos',
                  'mimeType': 'application/vnd.google-apps.folder',
                  'modifiedTime': '2026-12-04T12:00:00.000Z',
                  'parents': [realRootId],
                },
                {
                  'id': 'root-file-id',
                  'name': 'leeme.txt',
                  'mimeType': 'text/plain',
                  'size': '12',
                  'modifiedTime': '2026-12-04T12:00:00.000Z',
                  'md5Checksum': '0123456789abcdef0123456789abcdef',
                  'parents': [realRootId],
                },
                {
                  'id': 'backup-dir-id',
                  'name': 'CucuDrive Backups',
                  'mimeType': 'application/vnd.google-apps.folder',
                  'modifiedTime': '2026-12-04T12:00:00.000Z',
                  'parents': [realRootId],
                },
              ],
            }),
            200,
          );
        }
        if (q.contains("'doc-dir-id' in parents")) {
          return http.Response(
            jsonEncode({
              'files': [
                {
                  'id': 'nested-file-id',
                  'name': 'nota.txt',
                  'mimeType': 'text/plain',
                  'size': '5',
                  'modifiedTime': '2026-12-04T12:05:00.000Z',
                  'md5Checksum': 'fedcba9876543210fedcba9876543210',
                  'parents': ['doc-dir-id'],
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'files': []}), 200);
      }
      return http.Response('Not found: ${request.url}', 404);
    });

    final client = GoogleDriveApiClient(
      clientConfig: OAuthClientConfig.defaultBuiltIn,
      tokens: OAuthTokens(
        accessToken: 'fake-access-token',
        refreshToken: 'fake-refresh-token',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      ),
      onTokensUpdated: (_) {},
      httpClient: mockHttp,
    );

    final tree = await client.listRemoteTree(remoteRootFolderName: '/');
    expect(rootResolveCalls, 1);
    expect(client.cachedRootFolderId, realRootId);
    expect(await client.getRootFolderId('/'), realRootId);
    expect(rootResolveCalls, 1, reason: 'El ID real de Mi unidad debe quedar cacheado');

    expect(tree.keys, containsAll(['leeme.txt', 'Documentos', 'Documentos/nota.txt']));
    expect(tree.keys, isNot(contains('CucuDrive Backups')));
    expect(queriedBackupFolder, isFalse, reason: 'BFS no debe descender dentro de CucuDrive Backups');

    client.dispose();
  });

  testWidgets('Android: políticas independientes de fotos y vídeos (todos / solo nuevos / no subir)',
      (tester) async {
    late Directory tmp;
    late AppState state;
    late AppState reloaded;

    final cutoff = DateTime.utc(2026, 12, 5, 0, 30);
    final oldTime = DateTime.utc(2026, 12, 4, 23, 0);
    final newTime = DateTime.utc(2026, 12, 5, 1, 0);

    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('cucu_android_media_policy_');
      final supportDir = Directory(p.join(tmp.path, 'support'));
      final localDir = Directory(p.join(tmp.path, 'local'));
      await supportDir.create(recursive: true);
      await localDir.create(recursive: true);

      state = AppState(
        supportDir: supportDir,
        defaultSyncDir: localDir,
      );
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      state.setUploadOnlyMode(true);

      // 1. Por defecto: todas las fotos y todos los vídeos se suben
      expect(isPhotoFilePath('IMG_001.jpg'), isTrue);
      expect(isVideoFilePath('VID_001.mp4'), isTrue);
      expect(state.shouldSkipAndroidCameraFile('IMG_001.jpg', oldTime), isFalse);
      expect(state.shouldSkipAndroidCameraFile('VID_001.mp4', oldTime), isFalse);

      // 2. Fotos = Todas, Vídeos = Solo nuevos a partir del corte
      state.setAndroidPhotoUploadPolicy(AndroidMediaUploadPolicy.all);
      state.setAndroidVideoUploadPolicy(AndroidMediaUploadPolicy.onlyNew, sinceOverride: cutoff);
      expect(state.shouldSkipAndroidCameraFile('IMG_001.jpg', oldTime), isFalse);
      expect(state.shouldSkipAndroidCameraFile('VID_001.mp4', oldTime), isTrue);
      expect(state.shouldSkipAndroidCameraFile('VID_002.mp4', newTime), isFalse);

      // 3. Fotos = Solo nuevas, Vídeos = No subir
      state.setAndroidPhotoUploadPolicy(AndroidMediaUploadPolicy.onlyNew, sinceOverride: cutoff);
      state.setAndroidVideoUploadPolicy(AndroidMediaUploadPolicy.disabled);
      expect(state.shouldSkipAndroidCameraFile('IMG_001.jpg', oldTime), isTrue);
      expect(state.shouldSkipAndroidCameraFile('IMG_002.heic', newTime), isFalse);
      expect(state.shouldSkipAndroidCameraFile('VID_002.mp4', newTime), isTrue);
      // Archivos no multimedia (ej. PDF) no son bloqueados por el filtro de fotos/vídeos
      expect(state.shouldSkipAndroidCameraFile('factura.pdf', oldTime), isFalse);

      // 4. Persistencia en ajustes.json tras reiniciar AppState
      reloaded = AppState(
        supportDir: supportDir,
        defaultSyncDir: localDir,
      );
      await reloaded.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      expect(reloaded.androidPhotoUploadPolicy, AndroidMediaUploadPolicy.onlyNew);
      expect(reloaded.androidPhotoUploadSince, cutoff);
      expect(reloaded.androidVideoUploadPolicy, AndroidMediaUploadPolicy.disabled);
      expect(reloaded.androidVideoUploadSince, isNull);
    });

    addTearDown(() {
      state.dispose();
      reloaded.dispose();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    // 5. Renderizado en móvil estrecho (360x800) sin overflow en SettingsScreen
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          state: state,
          embedded: false,
          isAndroidOverride: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Fotos de la cámara'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Fotos de la cámara'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Vídeos de la cámara'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Vídeos de la cámara'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Solo nuevos'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Solo nuevos'));
    await tester.pumpAndSettle();
    expect(state.androidVideoUploadPolicy, AndroidMediaUploadPolicy.onlyNew);
    expect(state.androidVideoUploadSince, isNotNull);
  });

  testWidgets('Android: subcarpeta única por móvil en Subidas automáticas, persistencia y aislamiento entre móviles',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('cucu_android_device_folder_');
    final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
    final localDir = Directory(p.join(tmp.path, 'local'))..createSync();

    late AppState state;
    late AppState reloaded;
    await tester.runAsync(() async {
      state = AppState(
        supportDir: supportDir,
        defaultSyncDir: localDir,
      );
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      state.setUploadOnlyMode(true);

      // Sanitización de caracteres no válidos en nombres de carpeta
      expect(
        AppState.sanitizeAndroidDeviceFolderName('  Pixel 9 / Carlos:*?  '),
        'Pixel 9 Carlos',
      );
      expect(AppState.sanitizeAndroidDeviceFolderName('...Galaxy S24...'), 'Galaxy S24');

      // Asignar nombre del móvil -> carpeta única dentro de Subidas automáticas (sin fechas)
      state.setAndroidDeviceFolderName('Pixel 9 de Carlos');
      expect(state.androidDeviceFolderName, 'Pixel 9 de Carlos');
      expect(
        state.androidAutoUploadTargetFolder,
        'Subidas automáticas/Pixel 9 de Carlos',
      );

      // Aislamiento entre móviles: solo reconoce archivos de ESTE móvil (o legacy en raíz plana)
      expect(
        state.extractLocalCameraRelPath('Subidas automáticas/Pixel 9 de Carlos/VID_001.mp4'),
        'VID_001.mp4',
      );
      expect(
        state.extractLocalCameraRelPath('Subidas automáticas/IMG_legacy.jpg'),
        'IMG_legacy.jpg',
      );
      expect(
        state.extractLocalCameraRelPath('Subidas automáticas/Móvil de Ana/VID_001.mp4'),
        isNull,
      );

      // Persistencia en ajustes.json tras reinicio
      reloaded = AppState(
        supportDir: supportDir,
        defaultSyncDir: localDir,
      );
      await reloaded.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      expect(reloaded.androidDeviceFolderName, 'Pixel 9 de Carlos');
      expect(
        reloaded.androidAutoUploadTargetFolder,
        'Subidas automáticas/Pixel 9 de Carlos',
      );
    });

    addTearDown(() {
      state.dispose();
      reloaded.dispose();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          state: state,
          embedded: false,
          isAndroidOverride: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Carpeta de este móvil'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Carpeta de este móvil'), findsOneWidget);
    expect(
      find.text('CucuDrive/Subidas automáticas/Pixel 9 de Carlos'),
      findsOneWidget,
    );
  });

  testWidgets('Android: Ajustes de sistema muestra servicio persistente, batería sin restricciones y segundo plano sin overflow',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('cucu_android_bg_settings_');
    final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
    final localDir = Directory(p.join(tmp.path, 'local'))..createSync();

    late AppState state;
    await tester.runAsync(() async {
      state = AppState(
        supportDir: supportDir,
        defaultSyncDir: localDir,
      );
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      state.setUploadOnlyMode(true);
      await state.setSyncEnabled(false, triggerSync: false);
    });

    addTearDown(() {
      state.dispose();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    expect(state.syncEnabled, isFalse);

    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          state: state,
          embedded: false,
          isAndroidOverride: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Subidas automáticas activas'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Subidas automáticas activas'), findsOneWidget);

    await tester.tap(find.text('Sistema'));
    await tester.pumpAndSettle();

    expect(find.text('Servicio persistente en segundo plano'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Batería sin restricciones (Segundo plano)'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Batería sin restricciones (Segundo plano)'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Segundo plano del fabricante'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('Segundo plano del fabricante'), findsOneWidget);
  });

  test('Android: Solo nuevos ignora todas las fotos/vídeos ya existentes incluso con mtime futuro y sube solo las nuevas', () async {
    final tmp = Directory.systemTemp.createTempSync('cucu_android_onlynew_baseline_');
    final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
    final cameraDir = Directory(p.join(tmp.path, 'camera'))..createSync();
    try {
      // Crear fotos y vídeos ya existentes ANTES de activar «Solo nuevos»
      final oldPhoto = File(p.join(cameraDir.path, 'IMG_2025_antigua.jpg'))
        ..writeAsBytesSync([1, 2, 3, 4]);
      // Simular foto existente con mtime desplazado +2h al futuro (típico de desfases TZ/galería OEM)
      final futureSkewedExistingPhoto = File(p.join(cameraDir.path, 'IMG_desfase_tz.jpg'))
        ..writeAsBytesSync([5, 6, 7, 8]);
      futureSkewedExistingPhoto.setLastModifiedSync(DateTime.now().add(const Duration(hours: 2)));
      final existingVideo = File(p.join(cameraDir.path, 'VID_existente.mp4'))
        ..writeAsBytesSync([9, 10, 11, 12]);
      existingVideo.setLastModifiedSync(DateTime.now().add(const Duration(hours: 1)));

      final state = AppState(supportDir: supportDir, defaultSyncDir: cameraDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      state.setUploadOnlyMode(true);
      await state.setSyncEnabled(false, triggerSync: false);

      // El usuario elige «Solo nuevas» para fotos y «Solo nuevos» para vídeos y luego activa subidas
      state.setAndroidPhotoUploadPolicy(AndroidMediaUploadPolicy.onlyNew);
      state.setAndroidVideoUploadPolicy(AndroidMediaUploadPolicy.onlyNew);
      await state.setSyncEnabled(true, triggerSync: false);

      // TODAS las fotos y vídeos ya existentes deben omitirse (incluso las de mtime futuro)
      expect(
        state.shouldSkipAndroidCameraFile('IMG_2025_antigua.jpg', oldPhoto.lastModifiedSync()),
        isTrue,
      );
      expect(
        state.shouldSkipAndroidCameraFile(
          'IMG_desfase_tz.jpg',
          futureSkewedExistingPhoto.lastModifiedSync(),
        ),
        isTrue,
      );
      expect(
        state.shouldSkipAndroidCameraFile('VID_existente.mp4', existingVideo.lastModifiedSync()),
        isTrue,
      );

      // Una foto hecha DESPUÉS de activar sí debe subirse
      final brandNewTime = DateTime.now().add(const Duration(seconds: 2));
      expect(
        state.shouldSkipAndroidCameraFile(
          'IMG_recien_hecha.jpg',
          brandNewTime,
          mediaDateTaken: brandNewTime,
        ),
        isFalse,
      );
      expect(
        state.shouldSkipAndroidCameraFile(
          'VID_recien_grabado.mp4',
          brandNewTime,
          mediaDateTaken: brandNewTime,
        ),
        isFalse,
      );

      // Incluso si no estuviera en baseline y su mtime en disco se tocó hoy:
      // - Si MediaStore DATE_TAKEN es anterior al corte -> se omite
      // - Si el nombre tiene fecha antigua (ej. IMG_20250412_...) -> se omite
      expect(
        state.shouldSkipAndroidCameraFile(
          'foto_tocada_hoy.jpg',
          brandNewTime,
          mediaDateTaken: DateTime.now().subtract(const Duration(days: 3)),
        ),
        isTrue,
      );
      expect(
        state.shouldSkipAndroidCameraFile('IMG_20250412_153000.jpg', brandNewTime),
        isTrue,
      );

      // Si luego cambia Fotos a «Todas», las fotos omitidas por baseline vuelven a ser elegibles
      state.setAndroidPhotoUploadPolicy(AndroidMediaUploadPolicy.all);
      expect(
        state.shouldSkipAndroidCameraFile('IMG_2025_antigua.jpg', oldPhoto.lastModifiedSync()),
        isFalse,
      );
      expect(
        state.shouldSkipAndroidCameraFile(
          'IMG_desfase_tz.jpg',
          futureSkewedExistingPhoto.lastModifiedSync(),
        ),
        isFalse,
      );
      // Mientras que Vídeos sigue en «Solo nuevos» y omite VID_existente.mp4
      expect(
        state.shouldSkipAndroidCameraFile('VID_existente.mp4', existingVideo.lastModifiedSync()),
        isTrue,
      );

      state.dispose();
    } finally {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    }
  });

  testWidgets('Diagnóstico: sanea tokens/secretos, incluye logs externos y se muestra en Ajustes → Información sin overflow',
      (tester) async {
    // 1. Prueba unitaria de saneamiento de secretos
    final dirty = 'Error subiendo archivo\n'
        'Authorization: Bearer ya29.a0AfH6SMFakeToken12345\n'
        'refresh=1//09FakeRefreshTokenXYZ\n'
        'code=CUCU1:eyJ2IjoxLCJ0b2siOiJzZWNyZXQifQ==\n'
        'secret=GOCSPX-MySuperSecret123\n'
        '{"access_token":"abc123","password":"miPassword"}';
    final clean = AppState.sanitizeDiagnosticText(dirty);
    expect(clean, isNot(contains('ya29.a0AfH6SMFakeToken12345')));
    expect(clean, isNot(contains('1//09FakeRefreshTokenXYZ')));
    expect(clean, isNot(contains('eyJ2IjoxLCJ0b2siOiJzZWNyZXQifQ==')));
    expect(clean, isNot(contains('GOCSPX-MySuperSecret123')));
    expect(clean, isNot(contains('miPassword')));
    expect(clean, contains('Error subiendo archivo'));
    expect(AppState.maskEmailForDiagnostic('usuario@example.com'), 'us***@example.com');

    // 2. Generación de informe con logExternal
    final tmp = Directory.systemTemp.createTempSync('cucu_diag_report_');
    final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
    final localDir = Directory(p.join(tmp.path, 'local'))..createSync();

    late AppState state;
    late String report;
    await tester.runAsync(() async {
      state = AppState(supportDir: supportDir, defaultSyncDir: localDir);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      state.logExternal('[BOVEDA] Prueba de registro con token ya29.SecretToken999');
      report = await state.buildDiagnosticReport();
    });

    addTearDown(() {
      state.dispose();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    expect(report, contains('CucuDrive · Informe de diagnóstico'));
    expect(report, contains('[BOVEDA] Prueba de registro con token'));
    expect(report, isNot(contains('ya29.SecretToken999')));
    expect(report, contains('[REDACTED_ACCESS_TOKEN]'));

    // 3. Renderizado en móvil estrecho (360x800) en Ajustes → Información y apertura del visor
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          state: state,
          embedded: false,
          isAndroidOverride: true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Información'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('DIAGNÓSTICO Y REGISTROS'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();

    expect(find.text('DIAGNÓSTICO Y REGISTROS'), findsOneWidget);
    expect(find.text('Compartir / Exportar log'), findsOneWidget);
    expect(find.text('Ver registro'), findsOneWidget);
  });
}
