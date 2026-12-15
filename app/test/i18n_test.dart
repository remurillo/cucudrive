import 'dart:io';

import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/i18n.dart';
import 'package:cucu_drive/main.dart';
import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

void main() {
  tearDown(() async {
    // Restaurar siempre español por defecto para no contaminar otros tests
    await CucuI18n.instance.init(savedCode: 'es');
  });

  group('Motor i18n basado en archivos idiomas/*.conf', () {
    test('parseConf interpreta comentarios, espacios, comillas, \\n y variables', () {
      const sample = '''
# Comentario principal
; Comentario alternativo

meta.code = fr
meta.native_name = "Français"
saludo = Bonjour {name}!\\nBienvenue dans CucuDrive.
clave.con.igual = a = b = c
linea_invalida_sin_igual
''';
      final parsed = CucuI18n.parseConf(sample);
      expect(parsed['meta.code'], 'fr');
      expect(parsed['meta.native_name'], 'Français');
      expect(parsed['saludo'], 'Bonjour {name}!\nBienvenue dans CucuDrive.');
      expect(parsed['clave.con.igual'], 'a = b = c');
      expect(parsed.containsKey('linea_invalida_sin_igual'), isFalse);
    });

    test('es.conf y en.conf integrados tienen paridad completa de claves', () {
      final esFile = File('assets/idiomas/es.conf').existsSync()
          ? File('assets/idiomas/es.conf')
          : File('app/assets/idiomas/es.conf');
      final enFile = File('assets/idiomas/en.conf').existsSync()
          ? File('assets/idiomas/en.conf')
          : File('app/assets/idiomas/en.conf');

      expect(esFile.existsSync(), isTrue);
      expect(enFile.existsSync(), isTrue);

      final esMap = CucuI18n.parseConf(esFile.readAsStringSync());
      final enMap = CucuI18n.parseConf(enFile.readAsStringSync());

      final missingInEn = esMap.keys.where((k) => !enMap.containsKey(k)).toList();
      final extraInEn = enMap.keys.where((k) => !esMap.containsKey(k)).toList();

      expect(missingInEn, isEmpty, reason: 'Claves presentes en es.conf pero faltan en en.conf');
      expect(extraInEn, isEmpty, reason: 'Claves extra en en.conf que no están en es.conf');
      expect(esMap.length, greaterThan(180));
    });

    test('Español por defecto, cambio en vivo a inglés, idioma externo fr.conf y fallback a es.conf',
        () async {
      final tmp = await Directory.systemTemp.createTemp('cucu_i18n_test_');
      try {
        final i18n = CucuI18n.instance;
        await i18n.init(supportDir: tmp);

        // Español por defecto
        expect(i18n.resolvedCode, 'es');
        expect(i18n.isSpanish, isTrue);
        expect(tr('nav.sync'), 'Sincronización');
        expect(tr('nav.settings'), 'Ajustes');
        expect(tr('sidebar.md5_files', {'count': 7}), '7 ficheros sin resubir');

        // Cambio a inglés integrado
        i18n.setLanguage('en');
        expect(i18n.resolvedCode, 'en');
        expect(i18n.isSpanish, isFalse);
        expect(tr('nav.sync'), 'Sync');
        expect(tr('nav.settings'), 'Settings');
        expect(tr('sidebar.md5_files', {'count': 7}), '7 files skipped');

        // Exportar plantilla_es.conf
        final tpl = await i18n.exportTemplateFile();
        expect(tpl.existsSync(), isTrue);
        expect(p.basename(tpl.path), 'plantilla_es.conf');
        expect(tpl.readAsStringSync(), contains('meta.code = es'));

        // Añadir idioma externo fr.conf parcial en <supportDir>/idiomas/
        final frFile = File(p.join(tmp.path, 'idiomas', 'fr.conf'));
        await frFile.writeAsString('''
meta.code = fr
meta.name = French
meta.native_name = Français
nav.sync = Synchronisation
nav.settings = Paramètres
''');
        await i18n.reloadExternalLanguages();

        final codes = i18n.availableLanguages.map((l) => l.code).toList();
        expect(codes, containsAll(['es', 'en', 'fr']));
        final frInfo = i18n.availableLanguages.firstWhere((l) => l.code == 'fr');
        expect(frInfo.isExternal, isTrue);
        expect(frInfo.nativeName, 'Français');

        // Seleccionar francés: traduce claves presentes y cae a español en las ausentes
        i18n.setLanguage('fr');
        expect(i18n.resolvedCode, 'fr');
        expect(tr('nav.sync'), 'Synchronisation');
        expect(tr('nav.settings'), 'Paramètres');
        expect(tr('nav.backups'), 'Backups');
        expect(tr('sidebar.md5_title'), 'AHORRO POR MD5');
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('AppState persiste languageCode en ajustes.json entre reinicios', () async {
      final tmp = await Directory.systemTemp.createTemp('cucu_i18n_persist_');
      final syncDir = Directory(p.join(tmp.path, 'CucuDrive'))..createSync(recursive: true);
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync(recursive: true);
      try {
        final s1 = AppState(
          defaultSyncDir: syncDir,
          supportDir: supportDir,
        );
        await s1.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        expect(s1.languageCode, 'es');
        expect(CucuI18n.instance.resolvedCode, 'es');

        s1.setLanguageCode('en');
        expect(s1.languageCode, 'en');
        expect(CucuI18n.instance.resolvedCode, 'en');
        s1.dispose();

        // Reabrir AppState desde el mismo supportDir
        final s2 = AppState(
          defaultSyncDir: syncDir,
          supportDir: supportDir,
        );
        await s2.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
        expect(s2.languageCode, 'en');
        expect(CucuI18n.instance.resolvedCode, 'en');
        expect(tr('nav.settings'), 'Settings');
        s2.dispose();
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });

  testWidgets('UI cambia en vivo de Español a Inglés en Escritorio (Sync, Backups, Ayuda, Ajustes)',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    late Directory tmp;
    late AppState appState;
    late BackupManager bm;

    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('cucu_i18n_ui_');
      final syncDir = Directory(p.join(tmp.path, 'CucuDrive'))..createSync(recursive: true);
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync(recursive: true);
      final cloudDir = Directory(p.join(tmp.path, 'cloud'))..createSync(recursive: true);

      appState = AppState(
        defaultSyncDir: syncDir,
        supportDir: supportDir,
      );
      await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      bm = BackupManager(
        supportDir: supportDir,
        backendProvider: () => SimulatedDriveBackend(cloudStorageDir: cloudDir),
      );
      await bm.init(enableScheduler: false);
    });

    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(state: appState, backupManager: bm),
      ),
    );
    await tester.pumpAndSettle();

    // Inicialmente en español
    expect(find.text('Sincronización'), findsWidgets);
    expect(find.text('Ajustes'), findsWidgets);
    expect(find.text('Abrir ~/CucuDrive'), findsOneWidget);

    // Cambiar a inglés en caliente
    appState.setLanguageCode('en');
    await tester.pumpAndSettle();

    expect(find.text('Sync'), findsWidgets);
    expect(find.text('Settings'), findsWidgets);
    expect(find.text('Open ~/CucuDrive'), findsOneWidget);
    expect(find.text('MD5 SAVINGS'), findsOneWidget);

    // Abrir pestaña Backups y verificar sub-pestañas en inglés
    await tester.tap(find.text('Backups').first);
    await tester.pumpAndSettle();
    expect(find.text('Plans'), findsOneWidget);
    expect(find.text('Policies'), findsOneWidget);
    expect(find.text('Oldest & Cleanup'), findsOneWidget);

    // Abrir pestaña Ayuda y verificar Centro de Ayuda en inglés
    await tester.tap(find.text('Help').first);
    await tester.pumpAndSettle();
    expect(find.text('Help & Features Center'), findsOneWidget);
    expect(find.text('Virtual Drive (CucuDriveCloud)'), findsOneWidget);

    // Abrir pestaña Ajustes → Apariencia y verificar sección LANGUAGE
    await tester.tap(find.text('Settings').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Appearance'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Export es.conf template'),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('LANGUAGE'), findsOneWidget);
    expect(find.text('Export es.conf template'), findsOneWidget);

    // Volver a español para comprobar restauración instantánea
    appState.setLanguageCode('es');
    await tester.pumpAndSettle();
    expect(find.text('IDIOMA'), findsOneWidget);
    expect(find.text('Ajustes'), findsWidgets);

    bm.dispose();
    appState.dispose();
    await tester.runAsync(() => tmp.delete(recursive: true));
  });

  testWidgets('CucuDriveApp arranca con el idioma guardado en AppState', (tester) async {
    late Directory tmp;
    late AppState appState;

    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('cucu_i18n_app_');
      final syncDir = Directory(p.join(tmp.path, 'CucuDrive'))..createSync(recursive: true);
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync(recursive: true);
      appState = AppState(
        defaultSyncDir: syncDir,
        supportDir: supportDir,
      );
      await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      appState.setLanguageCode('en');
    });

    await tester.pumpWidget(CucuDriveApp(state: appState));
    await tester.pumpAndSettle();

    expect(find.text('Settings'), findsWidgets);

    appState.dispose();
    await tester.runAsync(() => tmp.delete(recursive: true));
  });
}
