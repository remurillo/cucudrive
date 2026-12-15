import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cucu_drive_tv/main.dart';
import 'package:cucu_drive_tv/tv_drive_client.dart';
import 'package:cucu_drive_tv/tv_models.dart';
import 'package:cucu_drive_tv/tv_pairing_server.dart';
import 'package:cucu_drive_tv/tv_state.dart';
import 'package:cucu_drive_tv/tv_theme.dart';
import 'package:cucu_drive_tv/tv_thumbnail_cache.dart';
import 'package:cucu_drive_tv/tv_update.dart';
import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

class FakeTvDriveService implements TvDriveService {
  FakeTvDriveService(this.tree, {this.collectDelay = Duration.zero});

  final Map<String, List<TvMediaItem>> tree;
  final Duration collectDelay;
  final List<String> scannedFolderIds = [];

  @override
  Future<List<TvMediaItem>> listFolder(
    String folderId, {
    required Set<String> customExcludedFolders,
    String folderPathLabel = '',
  }) async {
    final raw = tree[folderId] ?? const [];
    return raw
        .where((item) => !item.isFolder || !isTvFolderExcluded(item.name, customExcludedFolders))
        .map(
          (item) => TvMediaItem(
            id: item.id,
            name: item.name,
            mimeType: item.mimeType,
            kind: item.kind,
            size: item.size,
            modifiedAt: item.modifiedAt,
            thumbnailLink: item.thumbnailLink,
            durationMs: item.durationMs,
            parentId: folderId,
            folderPathLabel: folderPathLabel,
          ),
        )
        .toList();
  }

  @override
  Future<List<TvMediaItem>> collectMediaForSlideshow(
    String folderId, {
    required Set<String> customExcludedFolders,
    bool includeSubfolders = true,
    bool includeVideos = true,
    String rootLabel = '',
    int maxItems = 2500,
    void Function(int foundCount, String currentFolder)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final collected = <TvMediaItem>[];
    final queue = <({String id, String label})>[(id: folderId, label: rootLabel)];
    while (queue.isNotEmpty && collected.length < maxItems) {
      if (isCancelled?.call() == true) return const [];
      final cur = queue.removeAt(0);
      scannedFolderIds.add(cur.id);
      if (collectDelay > Duration.zero) {
        await Future<void>.delayed(collectDelay);
        if (isCancelled?.call() == true) return const [];
      }
      final children = await listFolder(
        cur.id,
        customExcludedFolders: customExcludedFolders,
        folderPathLabel: cur.label,
      );
      for (final item in children) {
        if (item.isFolder && includeSubfolders) {
          queue.add((id: item.id, label: '${cur.label} / ${item.name}'));
        } else if (item.isPhoto || (includeVideos && item.isVideo)) {
          collected.add(item);
        }
      }
      onProgress?.call(collected.length, cur.label);
    }
    return collected;
  }

  @override
  Future<TvMediaItem?> findRootFolderByName(String name) async {
    final rootItems = tree['root'] ?? const [];
    for (final item in rootItems) {
      if (item.isFolder && item.name.toLowerCase() == name.toLowerCase()) {
        return item;
      }
    }
    return null;
  }

  @override
  Future<Map<String, String>> getAuthHeaders() async => const {'Authorization': 'Bearer fake'};

  @override
  Uri mediaContentUri(String fileId) => Uri.parse('https://example.invalid/files/$fileId');

  @override
  void dispose() {}
}

String _makeSampleCucu1Code({String email = 'familia@example.com'}) {
  final payload = {
    'v': 1,
    'email': email,
    'folder': 'CucuDrive',
    'cfg': {
      'clientId': 'test-client-id.apps.googleusercontent.com',
      'clientSecret': 'test-client-secret',
      'projectId': 'cucudrive-test',
    },
    'tok': {
      'accessToken': 'ya29.fake-access',
      'refreshToken': '1//fake-refresh-token',
      'expiresAt': DateTime.now().add(const Duration(hours: 1)).toIso8601String(),
    },
  };
  return 'CUCU1:${base64Url.encode(utf8.encode(jsonEncode(payload)))}';
}

void main() {
  group('Exclusiones de carpetas de fábrica y personalizadas', () {
    test('excluye CucuMail Backups, CucuDrive Backups, Bóvedas y carpetas personalizadas', () {
      expect(isTvFolderExcluded('CucuMail Backups', const {}), isTrue);
      expect(isTvFolderExcluded('cucumail backups', const {}), isTrue);
      expect(isTvFolderExcluded('CucuDrive Backups', const {}), isTrue);
      expect(isTvFolderExcluded('CucuDrive Bóveda', const {}), isTrue);
      expect(isTvFolderExcluded('CucuNotas Backups', const {}), isTrue);
      expect(isTvFolderExcluded('Fotos Vacaciones', const {}), isFalse);
      expect(isTvFolderExcluded('Vídeos Familia', const {}), isFalse);
      expect(isTvFolderExcluded('Trabajo Privado', const {'Trabajo Privado'}), isTrue);
    });
  });

  group('TvSessionBundle.parse (compatibilidad CUCU1)', () {
    test('decodifica correctamente una sesión CUCU1 exportada desde CucuDrive', () {
      final raw = _makeSampleCucu1Code(email: 'salon@example.com');
      final bundle = TvSessionBundle.parse(raw);

      expect(bundle.email, 'salon@example.com');
      expect(bundle.folderName, 'CucuDrive');
      expect(bundle.config.clientId, 'test-client-id.apps.googleusercontent.com');
      expect(bundle.tokens.refreshToken, '1//fake-refresh-token');
    });

    test('rechaza formatos inválidos', () {
      expect(() => TvSessionBundle.parse(''), throwsFormatException);
      expect(() => TvSessionBundle.parse('CUCU1:no-es-base64-valido!!!'), throwsFormatException);
    });
  });

  group('TvAppState: PIN de 4 dígitos y persistencia', () {
    test('guarda, verifica, persiste y desactiva el PIN de 4 dígitos', () async {
      final tmpDir = await Directory.systemTemp.createTemp('cucudrive_tv_test_');
      addTearDown(() => tmpDir.delete(recursive: true));

      final state1 = TvAppState(supportDirOverride: tmpDir);
      await state1.init();
      await state1.importSessionBundle(_makeSampleCucu1Code());
      expect(state1.isLinked, isTrue);
      expect(state1.pinEnabled, isFalse);

      await state1.setPin('4821');
      expect(state1.pinEnabled, isTrue);
      expect(state1.isLocked, isFalse);
      expect(state1.verifyPinOnly('0000'), isFalse);
      expect(state1.verifyPinOnly('4821'), isTrue);

      state1.lockNow();
      expect(state1.isLocked, isTrue);
      expect(state1.verifyAndUnlockPin('1234'), isFalse);
      expect(state1.isLocked, isTrue);
      expect(state1.verifyAndUnlockPin('4821'), isTrue);
      expect(state1.isLocked, isFalse);

      // Al reabrir la app con PIN activo debe arrancar bloqueada
      final state2 = TvAppState(supportDirOverride: tmpDir);
      await state2.init();
      expect(state2.isLinked, isTrue);
      expect(state2.pinEnabled, isTrue);
      expect(state2.isLocked, isTrue);
      expect(state2.verifyAndUnlockPin('4821'), isTrue);
      expect(state2.isLocked, isFalse);

      await state2.disablePin();
      expect(state2.pinEnabled, isFalse);
      expect(state2.isLocked, isFalse);
      state1.dispose();
      state2.dispose();
    });
  });

  group('TvPairingServer (vinculación LAN CUCUPAIR -> CUCU1)', () {
    test('recibe sesión CUCU1 tras validar código de 6 caracteres y rechaza código erróneo', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final server = await TvPairingServer.start(tvName: 'TV Salón');
      // Si el entorno de test no tiene interfaz LAN no-loopback, omitir sin fallo falso
      if (server == null) return;
      addTearDown(server.close);

      expect(server.pairingUrl, startsWith('CUCUPAIR:http://'));
      expect(server.pairingUrl, contains('type=tv'));
      expect(server.code.length, 6);

      final waitFuture = server.waitForSession(timeout: const Duration(seconds: 5));
      final sampleSession = _makeSampleCucu1Code(email: 'tv@example.com');

      // 1) Código erróneo -> 401
      final badUri = Uri.parse('http://127.0.0.1:${server.port}/pair?token=WRONG1');
      final badResp = await http.post(
        badUri,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'session': sampleSession}),
      );
      expect(badResp.statusCode, HttpStatus.unauthorized, reason: 'body=${badResp.body}');

      // 2) Código correcto -> 200 y entrega la sesión
      final okUri = Uri.parse('http://127.0.0.1:${server.port}/pair?token=${server.code}');
      final okResp = await http.post(
        okUri,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'session': sampleSession}),
      );
      expect(okResp.statusCode, HttpStatus.ok, reason: 'body=${okResp.body}');

      final received = await waitFuture;
      expect(received, sampleSession);
    });
  });

  group('UI de CucuDrive TV (PIN + explorador + exclusiones + diapositivas)', () {
    testWidgets('bloquea con PIN, desbloquea, oculta CucuMail Backups y abre diapositivas con subcarpetas', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          const TvMediaItem(
            id: 'f_backups',
            name: 'CucuMail Backups',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
          const TvMediaItem(
            id: 'f_fotos',
            name: 'Fotos Viajes',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
          const TvMediaItem(
            id: 'f_videos',
            name: 'Vídeos Cumple',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
        ],
        'f_fotos': [
          const TvMediaItem(
            id: 'f_sub',
            name: 'Playa 2026',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
          TvMediaItem(
            id: 'img_1',
            name: 'atardecer.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
            modifiedAt: DateTime(2026, 8, 12),
          ),
        ],
        'f_sub': [
          TvMediaItem(
            id: 'img_2',
            name: 'mar.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
            modifiedAt: DateTime(2026, 8, 13),
          ),
        ],
        'f_backups': [
          const TvMediaItem(
            id: 'secret_img',
            name: 'adjunto_backup.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_ui_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async {
        await state.init();
        await state.setPin('1357');
        state.lockNow();
      });
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Debe mostrar la pantalla de PIN bloqueada
      expect(find.text('Introduce tu PIN de 4 dígitos'), findsOneWidget);
      expect(find.text('Fotos Viajes'), findsNothing);

      // Introducir PIN incorrecto 9999
      for (final d in ['9', '9', '9', '9']) {
        await tester.tap(find.text(d));
        await tester.pump();
      }
      expect(find.textContaining('incorrecto'), findsOneWidget);

      // Introducir PIN correcto 1357
      for (final d in ['1', '3', '5', '7']) {
        await tester.tap(find.text(d));
        await tester.pump();
      }
      await tester.pumpAndSettle();

      // Ahora vemos las carpetas de Fotos y Vídeos, pero NUNCA CucuMail Backups
      expect(find.text('Fotos Viajes'), findsOneWidget);
      expect(find.text('Vídeos Cumple'), findsOneWidget);
      expect(find.text('CucuMail Backups'), findsNothing);

      // Entrar en "Fotos Viajes"
      await tester.tap(find.text('Fotos Viajes'));
      await tester.pumpAndSettle();
      expect(find.text('Playa 2026'), findsOneWidget);
      expect(find.text('atardecer.jpg'), findsOneWidget);

      // Lanzar diapositivas incluyendo subcarpetas -> debe recopilar 2 fotos (atardecer.jpg + mar.jpg)
      await tester.tap(find.text('+ Subcarpetas'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.text('1 / 2'), findsOneWidget);
      expect(find.text('Pausar presentación'), findsOneWidget);

      // Desmontar el visor para cancelar los temporizadores de diapositivas/HUD limpiamente
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('navegación 100 % con mando TV (D-Pad): oferta de PIN tras vincular, Ahora no y abrir carpeta con OK', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          const TvMediaItem(
            id: 'f_fotos',
            name: 'Fotos Salón',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
        ],
        'f_fotos': [
          const TvMediaItem(
            id: 'img_1',
            name: 'familia.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_dpad_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async {
        await state.init();
        await state.importSessionBundle(_makeSampleCucu1Code(), promptOptionalPin: true);
      });
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Debe estar en la pantalla dedicada de oferta de PIN con foco inicial garantizado
      expect(find.text('¡Televisión vinculada!'), findsOneWidget);
      expect(find.text('Crear PIN de 4 dígitos'), findsOneWidget);
      expect(find.text('Ahora no'), findsOneWidget);

      // Mover a la izquierda con el D-Pad hacia «Ahora no» y pulsar OK (select)
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      // Ya estamos en la pantalla principal con «Fotos Salón» enfocada
      expect(find.text('Fotos Salón'), findsOneWidget);

      // Pulsar OK (select) en el mando abre la carpeta enfocada sin tocar la pantalla
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('familia.jpg'), findsOneWidget);
    });

    testWidgets('navegación con mando TV (D-Pad): aceptar Crear PIN de 4 dígitos y crear 1111 solo con OK', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          const TvMediaItem(
            id: 'f_fotos',
            name: 'Fotos Salón',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_dpad_pin_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async {
        await state.init();
        await state.importSessionBundle(_makeSampleCucu1Code(), promptOptionalPin: true);
      });
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Pulsar OK directamente sobre «Crear PIN de 4 dígitos» (ya tiene el foco inicial)
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(find.text('Crea un PIN de 4 dígitos'), findsOneWidget);

      // El botón '1' tiene el foco inicial: pulsar OK 4 veces -> paso de confirmación
      for (int i = 0; i < 4; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pump();
      }
      expect(find.text('Confirma tu PIN de 4 dígitos'), findsOneWidget);

      // Confirmar '1111' pulsando OK 4 veces (el 4.º guarda en disco -> runAsync)
      for (int i = 0; i < 3; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pump();
      }
      await tester.runAsync(() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      expect(state.pinEnabled, isTrue);
      expect(state.verifyPinOnly('1111'), isTrue);
      expect(find.text('Fotos Salón'), findsOneWidget);
    });

    testWidgets('puente nativo TvRemoteBridge (MainActivity -> Dart) mueve foco y pulsa OK incluso sin foco previo', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          const TvMediaItem(
            id: 'f_fotos',
            name: 'Fotos Salón',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
          const TvMediaItem(
            id: 'f_videos',
            name: 'Vídeos Casa',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
        ],
        'f_videos': [
          const TvMediaItem(
            id: 'vid_1',
            name: 'cumple.mp4',
            mimeType: 'video/mp4',
            kind: TvMediaKind.video,
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_bridge_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async {
        await state.init();
        await state.importSessionBundle(_makeSampleCucu1Code(), promptOptionalPin: true);
      });
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Simular pérdida total de foco (peor caso en Android TV) y recuperación automática con TvRemoteBridge
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      TvRemoteBridge.handleAction('right');
      await tester.pumpAndSettle();

      // Mover hacia «Ahora no» y pulsar OK usando TvRemoteBridge (idéntico al canal nativo de MainActivity.kt)
      TvRemoteBridge.handleAction('left');
      await tester.pumpAndSettle();
      TvRemoteBridge.handleAction('select');
      await tester.pumpAndSettle();

      expect(find.text('Fotos Salón'), findsOneWidget);
      expect(find.text('Vídeos Casa'), findsOneWidget);

      // Mover a la derecha de «Fotos Salón» a «Vídeos Casa» y pulsar OK -> entra en la carpeta
      TvRemoteBridge.handleAction('right');
      await tester.pumpAndSettle();
      TvRemoteBridge.handleAction('select');
      await tester.pumpAndSettle();

      expect(find.text('cumple.mp4'), findsOneWidget);
    });

    testWidgets('visor de diapositivas permite moverse entre todos los botones inferiores (Siguiente, intervalo, Aleatorio) con el mando', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          TvMediaItem(
            id: 'img_1',
            name: 'foto1.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
            modifiedAt: DateTime(2026, 9, 3),
          ),
          TvMediaItem(
            id: 'img_2',
            name: 'foto2.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
            modifiedAt: DateTime(2026, 9, 2),
          ),
          TvMediaItem(
            id: 'img_3',
            name: 'foto3.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
            modifiedAt: DateTime(2026, 9, 1),
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_hud_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async {
        await state.init();
      });
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Abrir la primera foto con OK
      TvRemoteBridge.handleAction('select');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('1 / 3'), findsOneWidget);
      expect(find.text('Iniciar diapositivas'), findsOneWidget);
      expect(find.text('8s'), findsOneWidget);
      expect(find.text('Aleatorio: No'), findsOneWidget);

      // Foco inicial en «Iniciar diapositivas»: Derecha -> «Siguiente» -> OK pasa a 2 / 3
      TvRemoteBridge.handleAction('right');
      await tester.pump();
      TvRemoteBridge.handleAction('select');
      await tester.pump();
      expect(find.text('2 / 3'), findsOneWidget);

      // Derecha -> «8s» -> OK cambia intervalo a 12s
      TvRemoteBridge.handleAction('right');
      await tester.pump();
      await tester.runAsync(() async {
        TvRemoteBridge.handleAction('select');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(find.text('12s'), findsOneWidget);

      // Derecha -> «Aleatorio: No» -> OK activa Aleatorio: Sí
      TvRemoteBridge.handleAction('right');
      await tester.pump();
      TvRemoteBridge.handleAction('select');
      await tester.pump();
      expect(find.text('Aleatorio: Sí'), findsOneWidget);

      // Abajo oculta el HUD y Derecha pasa directamente a la siguiente foto
      TvRemoteBridge.handleAction('down');
      await tester.pump();
      TvRemoteBridge.handleAction('right');
      await tester.pump();
      expect(find.text('2 / 3'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('asistente inicial permite elegir varias carpetas (Fotos + Vídeos) y diapositivas solo escanea esas rutas', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          const TvMediaItem(
            id: 'f_fotos',
            name: 'Fotos Familia',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
          const TvMediaItem(
            id: 'f_videos',
            name: 'Vídeos Viajes',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
          const TvMediaItem(
            id: 'f_docs',
            name: 'Otros Documentos',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
        ],
        'f_fotos': [
          const TvMediaItem(
            id: 'img_f1',
            name: 'playa.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
          ),
        ],
        'f_videos': [
          const TvMediaItem(
            id: 'img_v1',
            name: 'portada_video.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
          ),
        ],
        'f_docs': [
          const TvMediaItem(
            id: 'img_doc',
            name: 'factura.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_lib_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
      );
      await tester.runAsync(() async => state.init());
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Debe preguntar si quiere especificar sus carpetas de fotos y vídeos
      expect(find.text('¿Quieres especificar las carpetas donde tienes tus fotos y vídeos?'), findsOneWidget);

      // Pulsar OK sobre «Sí, elegir carpetas»
      TvRemoteBridge.handleAction('select');
      await tester.pumpAndSettle();

      expect(find.text('Fotos Familia'), findsOneWidget);
      expect(find.text('Vídeos Viajes'), findsOneWidget);

      // Marcar las dos primeras carpetas («Fotos Familia» y «Vídeos Viajes»)
      await tester.tap(find.text('Seleccionar').first);
      await tester.pump();
      await tester.tap(find.text('Seleccionar').first);
      await tester.pump();
      expect(find.text('Guardar (2)'), findsOneWidget);

      await tester.runAsync(() async {
        await tester.tap(find.text('Guardar (2)'));
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await tester.pumpAndSettle();

      // Debe abrir directamente «Mis carpetas» mostrando solo las 2 elegidas (NO Otros Documentos)
      expect(find.text('Mis carpetas'), findsWidgets);
      expect(find.text('Fotos Familia'), findsOneWidget);
      expect(find.text('Vídeos Viajes'), findsOneWidget);
      expect(find.text('Otros Documentos'), findsNothing);

      // Lanzar Diapositivas desde Mis carpetas -> solo escanea f_fotos y f_videos (nunca f_docs)
      await tester.tap(find.text('Diapositivas'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('1 / 2'), findsOneWidget);
      expect(fakeDrive.scannedFolderIds, containsAll(['f_fotos', 'f_videos']));
      expect(fakeDrive.scannedFolderIds, isNot(contains('f_docs')));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('botón Cancelar detiene inmediatamente el escaneo de diapositivas', (tester) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService(
        {
          'root': [
            const TvMediaItem(
              id: 'f_1',
              name: 'Carpeta Grande',
              mimeType: 'application/vnd.google-apps.folder',
              kind: TvMediaKind.folder,
            ),
          ],
          'f_1': [
            const TvMediaItem(
              id: 'img_1',
              name: 'foto.jpg',
              mimeType: 'image/jpeg',
              kind: TvMediaKind.photo,
            ),
          ],
        },
        collectDelay: const Duration(milliseconds: 500),
      );

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_cancel_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async => state.init());
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Lanzar + Subcarpetas -> aparece el overlay con botón Cancelar enfocado
      await tester.tap(find.text('+ Subcarpetas'));
      await tester.pump();
      expect(find.text('Recopilando fotos y vídeos...'), findsOneWidget);
      expect(find.text('Cancelar'), findsOneWidget);

      // Cancelar con el botón OK del mando
      TvRemoteBridge.handleAction('select');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));

      // El overlay desapareció y NO se abrió el visor
      expect(find.text('Recopilando fotos y vídeos...'), findsNothing);
      expect(find.text('Carpeta Grande'), findsOneWidget);
      expect(find.text('Pausar presentación'), findsNothing);
    });

    testWidgets('menú lateral fijo mantiene visibles Mis carpetas, Mi unidad, Favoritos, Bloquear y Ajustes en 960x540 sin desbordar', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          const TvMediaItem(
            id: 'f_fotos',
            name: 'Fotos',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
          const TvMediaItem(
            id: 'f_videos',
            name: 'Vídeos',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
        ],
        'f_fotos': [
          const TvMediaItem(
            id: 'img_1',
            name: 'verano.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_sidebar_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
      );
      await tester.runAsync(() async {
        await state.init();
        await state.setPin('2468');
        await state.setLibraryFolders(const [
          TvFavoriteFolder(id: 'f_fotos', name: 'Fotos', pathLabel: 'Mi unidad / Fotos'),
          TvFavoriteFolder(id: 'f_videos', name: 'Vídeos', pathLabel: 'Mi unidad / Vídeos'),
        ]);
      });
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Todos los botones del menú lateral deben ser visibles a la vez sin scroll horizontal
      expect(find.text('Mis carpetas'), findsWidgets);
      expect(find.text('Mi unidad'), findsOneWidget);
      expect(find.text('CucuDrive'), findsWidgets);
      expect(find.text('Favoritos'), findsOneWidget);
      expect(find.text('Bloquear'), findsOneWidget);
      expect(find.text('Ajustes'), findsOneWidget);

      // Entrar en subcarpeta «Fotos» para validar también la barra superior con Subir + Fijar + Diapositivas + Subcarpetas
      await tester.tap(find.text('Fotos'));
      await tester.pumpAndSettle();
      expect(find.text('Subir'), findsOneWidget);
      expect(find.text('Fijar'), findsOneWidget);
      expect(find.text('Diapositivas'), findsOneWidget);
      expect(find.text('+ Subcarpetas'), findsOneWidget);
      expect(find.text('verano.jpg'), findsOneWidget);
    });
  });

  group('TvUpdater (firma Ed25519 + SHA-256 + comprobación local)', () {
    test('compara versiones, verifica firma Ed25519, rechaza firmas manipuladas y descarga APK verificado', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      expect(isNewerTvVersion('1.0.6', '1.0.5'), isTrue);
      expect(isNewerTvVersion('1.1.0', '1.0.9'), isTrue);
      expect(isNewerTvVersion('1.0.5', '1.0.5'), isFalse);
      expect(isNewerTvVersion('1.0.4', '1.0.5'), isFalse);

      final keyPair = ed.generateKey();
      final pubHex = keyPair.publicKey.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final apkBytes = Uint8List.fromList(utf8.encode('APK-DEMO-CUCUDRIVE-TV-1.0.6'));
      final apkHash = sha256.convert(apkBytes).toString();
      final manifestBytes = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'version': '1.0.6',
            'notes': 'Mejoras de reproducción',
            'file': {
              'name': 'cucu-drive-tv_1.0.6_android-tv.apk',
              'sha256': apkHash,
              'size': apkBytes.length,
            },
          }),
        ),
      );
      final sigBytes = ed.sign(keyPair.privateKey, manifestBytes);

      // Firma válida pasa; firma manipulada falla
      final info = verifyTvManifest(manifestBytes, sigBytes, publicKey: pubHex);
      expect(info.version, '1.0.6');
      final badSig = Uint8List.fromList(sigBytes)..[0] ^= 0xFF;
      expect(
        () => verifyTvManifest(manifestBytes, badSig, publicKey: pubHex),
        throwsException,
      );

      // Servidor HTTP local simulando https://cucudrive.com/app/
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (req.uri.path == '/latest-android-tv.json') {
          req.response.add(manifestBytes);
        } else if (req.uri.path == '/latest-android-tv.json.sig') {
          req.response.add(sigBytes);
        } else if (req.uri.path == '/cucu-drive-tv_1.0.6_android-tv.apk') {
          req.response.add(apkBytes);
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final tmpDir = await Directory.systemTemp.createTemp('cucudrive_tv_upd_');
      addTearDown(() => tmpDir.delete(recursive: true));

      final updater = TvUpdater(
        supportDir: tmpDir,
        downloadDir: Directory('${tmpDir.path}/dl'),
        server: 'http://127.0.0.1:${server.port}/',
        currentVersion: '1.0.5',
        publicKey: pubHex,
        platform: 'android-tv',
      );
      addTearDown(updater.dispose);

      final found = await updater.check();
      expect(found, isNotNull);
      expect(found!.version, '1.0.6');

      final downloaded = await updater.download(found);
      expect(await downloaded.exists(), isTrue);
      expect(await downloaded.readAsBytes(), apkBytes);
    });
  });

  group('TvThumbnailCache (caché en disco + limpieza LRU)', () {
    test('descarga una vez, sirve desde disco en siguientes peticiones, purga LRU y vacía', () async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits++;
        req.response.add(List<int>.filled(600, 65 + (hits % 20)));
        await req.response.close();
      });

      final tmpDir = await Directory.systemTemp.createTemp('cucudrive_tv_thumb_');
      addTearDown(() => tmpDir.delete(recursive: true));

      final cache = TvThumbnailCache(
        cacheDir: tmpDir,
        maxBytes: 1000,
        targetBytesAfterPrune: 700,
      );
      addTearDown(cache.dispose);

      final url1 = 'http://127.0.0.1:${server.port}/t1';
      final url2 = 'http://127.0.0.1:${server.port}/t2';

      final f1 = await cache.getOrFetch(fileId: 'id1', url: url1, headers: const {});
      expect(f1, isNotNull);
      expect(hits, 1);

      // Segunda petición -> caché en disco, sin llamada HTTP extra
      final f1Again = await cache.getOrFetch(fileId: 'id1', url: url1, headers: const {});
      expect(f1Again?.path, f1?.path);
      expect(hits, 1);

      // Segundo archivo supera maxBytes (1200 > 1000) -> pruneIfNeeded elimina el más antiguo
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final f2 = await cache.getOrFetch(fileId: 'id2', url: url2, headers: const {});
      expect(f2, isNotNull);
      await cache.pruneIfNeeded();
      expect(await cache.totalSizeBytes(), lessThanOrEqualTo(700));

      await cache.clear();
      expect(await cache.totalSizeBytes(), 0);
    });
  });

  group('Nuevas funciones v1.1.0: filtro/orden, rotar/zoom, marco digital y preferencias de vídeo', () {
    testWidgets('filtro rápido Todo/Fotos/Vídeos, orden y visor con Rotar, Zoom 2x y fecha en esquina', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          TvMediaItem(
            id: 'img_b',
            name: 'playa.jpg',
            mimeType: 'image/jpeg',
            kind: TvMediaKind.photo,
            modifiedAt: DateTime(2026, 8, 10),
          ),
          TvMediaItem(
            id: 'vid_a',
            name: 'barco.mp4',
            mimeType: 'video/mp4',
            kind: TvMediaKind.video,
            modifiedAt: DateTime(2026, 8, 12),
            durationMs: 45000,
          ),
        ],
      });

      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_v110_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async {
        await state.init();
        await state.updateSlideshowPrefs(
          kenBurnsEnabled: true,
          showPhotoDateOverlay: true,
          showClockOverlay: true,
          muteVideos: true,
          maxVideoSeconds: 15,
        );
      });
      addTearDown(state.dispose);

      expect(state.kenBurnsEnabled, isTrue);
      expect(state.slideshowMuteVideos, isTrue);
      expect(state.slideshowMaxVideoSeconds, 15);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Ambos visibles con filtro Todo
      expect(find.text('playa.jpg'), findsOneWidget);
      expect(find.text('barco.mp4'), findsOneWidget);

      // Cambiar filtro Todo -> Fotos (oculta el vídeo)
      await tester.tap(find.text('Todo'));
      await tester.pumpAndSettle();
      expect(find.text('Fotos'), findsOneWidget);
      expect(find.text('playa.jpg'), findsOneWidget);
      expect(find.text('barco.mp4'), findsNothing);

      // Abrir la foto y probar Rotar + Zoom 2x + ocultar HUD para ver fecha "Agosto 2026"
      await tester.tap(find.text('playa.jpg'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('Rotar'), findsOneWidget);
      expect(find.text('Zoom 2×'), findsOneWidget);

      await tester.tap(find.text('Rotar'));
      await tester.pump();
      await tester.tap(find.text('Zoom 2×'));
      await tester.pump();
      expect(find.text('Zoom 1×'), findsOneWidget);

      // Ocultar HUD pulsando Abajo -> debe aparecer la fecha de marco digital "Agosto 2026"
      TvRemoteBridge.handleAction('down');
      await tester.pump();
      expect(find.text('Agosto 2026'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('pulsar Actualizar en el menú lateral inicia la descarga directa sin pedir PIN', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({'root': const []});
      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_direct_upd_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final updater = TvUpdater(
        supportDir: tmpDir,
        downloadDir: Directory('${tmpDir.path}/dl'),
        server: 'http://127.0.0.1:1/',
        currentVersion: '1.1.0',
        platform: 'android-tv',
      );
      updater.available = const TvUpdateInfo(
        version: '1.1.1',
        notes: 'Actualización directa sin PIN',
        name: 'cucu-drive-tv_1.1.1_android-tv.apk',
        sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        size: 1024,
      );
      addTearDown(updater.dispose);

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        updaterOverride: updater,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async {
        await state.init();
        await state.setPin('1234');
      });
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      expect(find.text('Actualizar v1.1.1'), findsOneWidget);

      // Pulsar Actualizar con PIN activo NO debe pedir PIN ni abrir Ajustes
      await tester.tap(find.text('Actualizar v1.1.1'));
      await tester.pump();

      expect(find.text('Introduce el PIN para Ajustes'), findsNothing);
      expect(find.text('Ajustes'), findsOneWidget);
      // Debe mostrar el overlay de descarga o el resultado directo de la actualización
      expect(
        find.textContaining('Descargando actualización').evaluate().isNotEmpty ||
            find.text('Actualización').evaluate().isNotEmpty,
        isTrue,
      );
    });

    testWidgets('Ajustes en 2 columnas cambia limpiamente entre las 5 categorías en 960x540 sin desbordar', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final fakeDrive = FakeTvDriveService({
        'root': [
          const TvMediaItem(
            id: 'f_1',
            name: 'Vacaciones',
            mimeType: 'application/vnd.google-apps.folder',
            kind: TvMediaKind.folder,
          ),
        ],
      });
      final tmpDir = Directory.systemTemp.createTempSync('cucudrive_tv_settings_cats_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final state = TvAppState(
        supportDirOverride: tmpDir,
        driveServiceOverride: fakeDrive,
        initialLibrarySetupCompleted: true,
      );
      await tester.runAsync(() async => state.init());
      addTearDown(state.dispose);

      await tester.pumpWidget(CucuDriveTvApp(stateOverride: state));
      await tester.pumpAndSettle();

      // Abrir Ajustes desde el menú lateral
      await tester.tap(find.text('Ajustes'));
      await tester.pumpAndSettle();

      // Categoría inicial: Diapositivas y marco
      expect(find.text('Diapositivas y marco'), findsOneWidget);
      expect(find.text('Presentación de diapositivas'), findsOneWidget);
      expect(find.text('Modo Marco digital'), findsOneWidget);

      // Cambiar a Carpetas
      await tester.tap(find.text('Carpetas'));
      await tester.pumpAndSettle();
      expect(find.text('Carpetas de fotos y vídeos'), findsOneWidget);
      expect(find.text('Carpetas ocultas en esta TV'), findsOneWidget);

      // Cambiar a Seguridad (PIN)
      await tester.tap(find.text('Seguridad (PIN)'));
      await tester.pumpAndSettle();
      expect(find.text('Seguridad con PIN de 4 dígitos'), findsOneWidget);

      // Cambiar a Almacenamiento
      await tester.tap(find.text('Almacenamiento'));
      await tester.pumpAndSettle();
      expect(find.text('Caché local de miniaturas'), findsOneWidget);

      // Cambiar a Cuenta y app
      await tester.tap(find.text('Cuenta y app'));
      await tester.pumpAndSettle();
      expect(find.text('Cuenta Google Drive'), findsOneWidget);
    });
  });
}
