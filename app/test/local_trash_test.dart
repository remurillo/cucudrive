import 'dart:io';

import 'package:cucu_drive/i18n.dart';
import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/screens/settings_screen.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  setUp(() async {
    await CucuI18n.instance.init(savedCode: 'es');
  });

  group('Papelera local de seguridad y autoborrado configurable', () {
    test('Persiste localTrashRetentionDays en ajustes.json y calcula tamaño/archivos', () async {
      final tmp = await Directory.systemTemp.createTemp('cucu_local_trash_persist_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync(recursive: true);
      final syncDir = Directory(p.join(tmp.path, 'CucuDrive'))..createSync(recursive: true);

      try {
        final s1 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await s1.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        expect(s1.localTrashRetentionDays, 30);
        expect(s1.localTrashBytes, 0);
        expect(s1.localTrashFileCount, 0);

        await s1.setLocalTrashRetentionDays(15);
        expect(s1.localTrashRetentionDays, 15);
        s1.dispose();

        // Crear archivos simulados en papelera_local/
        final nestedDir = Directory(p.join(supportDir.path, 'papelera_local', 'docs'))
          ..createSync(recursive: true);
        final f1 = File(p.join(nestedDir.path, 'a.bin'))..writeAsBytesSync(List.filled(2048, 7));
        final f2 = File(p.join(supportDir.path, 'papelera_local', 'b.txt'))
          ..writeAsBytesSync(List.filled(512, 9));
        expect(f1.existsSync(), isTrue);
        expect(f2.existsSync(), isTrue);

        // Al reiniciar, debe leer la retención guardada (15) y el tamaño real (2560 B, 2 archivos)
        final s2 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await s2.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        expect(s2.localTrashRetentionDays, 15);
        expect(s2.localTrashBytes, 2560);
        expect(s2.localTrashFileCount, 2);

        // Probar desactivar autoborrado (0) y persistencia
        await s2.setLocalTrashRetentionDays(0);
        expect(s2.localTrashRetentionDays, 0);
        s2.dispose();

        final s3 = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await s3.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        expect(s3.localTrashRetentionDays, 0);
        expect(s3.localTrashBytes, 2560);
        s3.dispose();
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('purgeExpiredLocalTrash elimina solo archivos caducados y limpia subcarpetas vacías', () async {
      final tmp = await Directory.systemTemp.createTemp('cucu_local_trash_purge_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync(recursive: true);
      final syncDir = Directory(p.join(tmp.path, 'CucuDrive'))..createSync(recursive: true);

      try {
        final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        final oldSubDir = Directory(p.join(state.localTrashDir.path, 'antiguo', 'sub'))
          ..createSync(recursive: true);
        final recentSubDir = Directory(p.join(state.localTrashDir.path, 'reciente'))
          ..createSync(recursive: true);

        final now = DateTime.now();
        final oldFile = File(p.join(oldSubDir.path, 'viejo.dat'))
          ..writeAsBytesSync(List.filled(4096, 1));
        await oldFile.setLastModified(now.subtract(const Duration(days: 40)));

        final recentFile = File(p.join(recentSubDir.path, 'nuevo.dat'))
          ..writeAsBytesSync(List.filled(1024, 2));
        await recentFile.setLastModified(now.subtract(const Duration(days: 5)));

        // Con autoborrado desactivado (0) no borra nada
        await state.setLocalTrashRetentionDays(0);
        final resDisabled = await state.purgeExpiredLocalTrash(force: true, now: now);
        expect(resDisabled.deletedFiles, 0);
        expect(oldFile.existsSync(), isTrue);
        expect(state.localTrashBytes, 5120);
        expect(state.localTrashFileCount, 2);

        // Activar retención de 30 días purga viejo.dat y elimina subcarpetas vacías
        final res30 = await state.setLocalTrashRetentionDays(30);
        expect(res30.deletedFiles, 1);
        expect(res30.freedBytes, 4096);
        expect(oldFile.existsSync(), isFalse);
        expect(Directory(p.join(state.localTrashDir.path, 'antiguo')).existsSync(), isFalse);
        expect(recentFile.existsSync(), isTrue);
        expect(state.localTrashBytes, 1024);
        expect(state.localTrashFileCount, 1);

        // Vaciar manualmente libera el resto
        final freed = await state.emptyLocalTrash();
        expect(freed, 1024);
        expect(recentFile.existsSync(), isFalse);
        expect(state.localTrashBytes, 0);
        expect(state.localTrashFileCount, 0);

        state.dispose();
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('Archivo con mtime antiguo borrado en Drive entra en papelera_local con mtime actual', () async {
      final tmp = await Directory.systemTemp.createTemp('cucu_local_trash_sync_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync(recursive: true);
      final syncDir = Directory(p.join(tmp.path, 'CucuDrive'))..createSync(recursive: true);

      try {
        final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        await state.setLocalTrashRetentionDays(30);

        // Crear un archivo local con fecha de modificación de hace 2 años y sincronizarlo
        final photo = File(p.join(syncDir.path, 'foto_vieja.jpg'))
          ..writeAsBytesSync(List.filled(3072, 42));
        await photo.setLastModified(DateTime.now().subtract(const Duration(days: 730)));
        await state.synchronizeNow(reason: 'Subir foto antigua');

        // Borrar en la nube simulada
        final cloudCopy = File(p.join(supportDir.path, 'nube_simulada', 'foto_vieja.jpg'));
        expect(cloudCopy.existsSync(), isTrue);
        await cloudCopy.delete();

        // Sincronizar de nuevo: debe mover foto_vieja.jpg a papelera_local/ y tocar su mtime
        await state.synchronizeNow(reason: 'Detectar borrado remoto');

        final trashed = File(p.join(state.localTrashDir.path, 'foto_vieja.jpg'));
        expect(photo.existsSync(), isFalse);
        expect(trashed.existsSync(), isTrue);
        expect(state.localTrashBytes, 3072);
        expect(state.localTrashFileCount, 1);

        // Aunque el archivo original tenía 2 años, entró HOY en la papelera: no debe purgarse aún
        final purgeToday = await state.purgeExpiredLocalTrash(force: true);
        expect(purgeToday.deletedFiles, 0);
        expect(trashed.existsSync(), isTrue);

        // 31 días después sí debe purgarse automáticamente
        final purgeLater = await state.purgeExpiredLocalTrash(
          force: true,
          now: DateTime.now().add(const Duration(days: 31)),
        );
        expect(purgeLater.deletedFiles, 1);
        expect(purgeLater.freedBytes, 3072);
        expect(trashed.existsSync(), isFalse);
        expect(state.localTrashBytes, 0);

        state.dispose();
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    testWidgets('Barra lateral muestra Papelera local con tamaño y botón Vaciar; Ajustes permite configurar autoborrado',
        (tester) async {
      final tmp = Directory.systemTemp.createTempSync('cucu_local_trash_ui_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync(recursive: true);
      final syncDir = Directory(p.join(tmp.path, 'CucuDrive'))..createSync(recursive: true);

      late AppState state;
      await tester.runAsync(() async {
        state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        final trashFile = File(p.join(state.localTrashDir.path, 'respaldo.bin'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(List.filled(2048, 5));
        expect(trashFile.existsSync(), isTrue);
        await state.refreshLocalTrashStats();
      });

      addTearDown(() {
        state.dispose();
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      // 1. Verificar barra lateral izquierda en HomeScreen
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(state: state),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('PAPELERAS'), findsOneWidget);
      expect(find.text('Local: 2.0 KB'), findsOneWidget);
      expect(find.byTooltip('Vaciar papelera local de seguridad'), findsOneWidget);

      // Vaciar desde el botón de la barra lateral
      await tester.tap(find.byTooltip('Vaciar papelera local de seguridad'));
      await tester.pumpAndSettle();
      expect(find.text('Vaciar papelera local de CucuDrive'), findsOneWidget);

      await tester.tap(find.text('Liberar 2.0 KB'));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (!state.isEmptyingLocalTrash && state.localTrashBytes == 0) break;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      }
      await tester.pumpAndSettle();

      expect(state.isEmptyingLocalTrash, isFalse);
      expect(state.localTrashBytes, 0);
      expect(find.text('Local: vacía'), findsOneWidget);

      // 2. Verificar sección en Ajustes → Sincronización
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(state: state, embedded: false),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('PAPELERA LOCAL DE SEGURIDAD'),
        250,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();

      expect(find.text('PAPELERA LOCAL DE SEGURIDAD'), findsOneWidget);
      expect(find.text('Autoborrado automático'), findsOneWidget);
      expect(find.text('Después de 30 días (Recomendado)'), findsOneWidget);
    });
  });
}
