import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'package:cucu_drive/backup/backup_key_store.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/screens/home.dart';
import 'package:cucu_drive/screens/vault_screen.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:cucu_drive/vault/encrypted_drive_backend.dart';
import 'package:cucu_drive/vault/vault_crypto.dart';
import 'package:cucu_drive/vault/vault_engine.dart';

class _DirectHttpOverrides extends HttpOverrides {}

void main() {
  group('VaultCrypto (zero-knowledge AES-256-GCM)', () {
    test('crear bóveda, desbloquear, rechazar contraseña errónea, recuperar y cambiar contraseña sin cambiar MasterKey',
        () async {
      final created = await VaultCrypto.createVault(
        password: 'mi-clave-super-secreta',
        iterationsOverride: 2000,
      );

      final origRaw = created.masterKey.rawBytes;

      // Desbloqueo con contraseña correcta
      final unlocked = await VaultCrypto.unlockWithPassword(
        manifest: created.manifest,
        password: 'mi-clave-super-secreta',
      );
      expect(unlocked.rawBytes, equals(origRaw));

      // Contraseña incorrecta debe fallar
      await expectLater(
        () => VaultCrypto.unlockWithPassword(
          manifest: created.manifest,
          password: 'otra-clave-incorrecta',
        ),
        throwsA(isA<VaultCryptoException>()),
      );

      // Desbloqueo con clave de recuperación (en minúsculas y sin guiones)
      final recNormalizedInput = created.recoveryKey.toLowerCase().replaceAll('-', ' ');
      final recovered = await VaultCrypto.unlockWithRecoveryKey(
        manifest: created.manifest,
        recoveryKey: recNormalizedInput,
      );
      expect(recovered.rawBytes, equals(origRaw));

      // Cambiar contraseña re-envuelve exactamente la misma Master Key (0 archivos re-cifrados)
      final updatedManifest = await VaultCrypto.changePassword(
        manifest: created.manifest,
        masterKey: recovered,
        newPassword: 'nueva-clave-muy-segura',
      );

      await expectLater(
        () => VaultCrypto.unlockWithPassword(
          manifest: updatedManifest,
          password: 'mi-clave-super-secreta',
        ),
        throwsA(isA<VaultCryptoException>()),
      );

      final unlockedNew = await VaultCrypto.unlockWithPassword(
        manifest: updatedManifest,
        password: 'nueva-clave-muy-segura',
      );
      expect(unlockedNew.rawBytes, equals(origRaw));

      created.masterKey.zeroize();
      unlocked.zeroize();
      recovered.zeroize();
      unlockedNew.zeroize();
      expect(created.masterKey.isDisposed, isTrue);
    });

    test('cifrado SIV de nombres con Unicode/emojis, determinismo y detección de manipulación', () async {
      final created = await VaultCrypto.createVault(
        password: 'password-nombres',
        iterationsOverride: 2000,
      );
      final key = created.masterKey;

      const names = [
        'Nómina 2026 📄.pdf',
        'Café & Té (copia)',
        'Contabilidad',
        'clave_maestra.kdbx',
      ];
      for (final name in names) {
        final enc1 = await VaultCrypto.encryptSegment(masterKey: key, plainName: name);
        final enc2 = await VaultCrypto.encryptSegment(masterKey: key, plainName: name);
        expect(enc1, equals(enc2));
        expect(enc1.endsWith('.cv'), isTrue);
        expect(enc1.contains(name), isFalse);

        final dec = await VaultCrypto.decryptSegment(masterKey: key, encryptedName: enc1);
        expect(dec, equals(name));

        // Alterar 1 carácter del nombre cifrado debe invalidarlo
        final body = enc1.substring(0, enc1.length - 3);
        final flippedChar = body[5] == 'A' ? 'B' : 'A';
        final tampered = '${body.substring(0, 5)}$flippedChar${body.substring(6)}.cv';
        expect(
          await VaultCrypto.decryptSegment(masterKey: key, encryptedName: tampered),
          isNull,
        );
      }

      // Archivo de manifiesto nunca se descifra como archivo de usuario
      expect(
        await VaultCrypto.decryptSegment(masterKey: key, encryptedName: VaultManifest.fileName),
        isNull,
      );

      // Ruta anidada completa
      final encPath = await VaultCrypto.encryptRelativePath(
        masterKey: key,
        plainRelPath: 'Finanzas/2026/Declaración Renta.pdf',
      );
      expect(encPath.split('/').length, 3);
      expect(encPath.contains('Finanzas'), isFalse);
      expect(encPath.contains('Declaración'), isFalse);
      expect(
        await VaultCrypto.decryptRelativePath(masterKey: key, encryptedRelPath: encPath),
        'Finanzas/2026/Declaración Renta.pdf',
      );
      key.zeroize();
    });

    test('cifrado y descifrado en streaming por bloques (0 B, multi-bloque) y detección de manipulación', () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_vault_stream_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final created = await VaultCrypto.createVault(
        password: 'password-stream',
        iterationsOverride: 2000,
        chunkSize: 16 * 1024, // 16 KiB para probar múltiples bloques rápidamente
      );
      final key = created.masterKey;

      // 1. Archivo vacío (0 bytes)
      final emptyIn = File(p.join(tmp.path, 'empty.bin'))..writeAsBytesSync(const []);
      final emptyEnc = File(p.join(tmp.path, 'empty.enc'));
      final emptyOut = File(p.join(tmp.path, 'empty.out'));
      final emptyRes = await VaultCrypto.encryptFile(
        sourceFile: emptyIn,
        destFile: emptyEnc,
        masterKey: key,
        chunkSize: 16 * 1024,
      );
      expect(emptyRes.plainSize, 0);
      expect(emptyRes.encryptedSize, VaultCrypto.headerLength + VaultCrypto.chunkOverhead);
      expect(VaultCrypto.plainSizeFromEncryptedSize(emptyRes.encryptedSize, chunkSize: 16 * 1024), 0);
      final emptyDec = await VaultCrypto.decryptFile(
        sourceFile: emptyEnc,
        destFile: emptyOut,
        masterKey: key,
      );
      expect(emptyDec.plainSize, 0);
      expect(emptyOut.readAsBytesSync(), isEmpty);

      // 2. Archivo multi-bloque (100 KiB = 7 bloques de 16 KiB)
      final rng = Random(42);
      final originalData = Uint8List.fromList(List<int>.generate(100 * 1024 + 333, (_) => rng.nextInt(256)));
      final multiIn = File(p.join(tmp.path, 'multi.bin'))..writeAsBytesSync(originalData);
      final multiEnc = File(p.join(tmp.path, 'multi.enc'));
      final multiOut = File(p.join(tmp.path, 'multi.out'));

      final encRes = await VaultCrypto.encryptFile(
        sourceFile: multiIn,
        destFile: multiEnc,
        masterKey: key,
        chunkSize: 16 * 1024,
      );
      expect(encRes.plainSize, originalData.length);
      expect(
        VaultCrypto.plainSizeFromEncryptedSize(encRes.encryptedSize, chunkSize: 16 * 1024),
        originalData.length,
      );

      final decRes = await VaultCrypto.decryptFile(
        sourceFile: multiEnc,
        destFile: multiOut,
        masterKey: key,
      );
      expect(decRes.plainSha256, encRes.plainSha256);
      expect(multiOut.readAsBytesSync(), equals(originalData));

      // 3. Manipular 1 byte del cuerpo cifrado -> DEBE fallar GCM
      final tamperedBytes = Uint8List.fromList(multiEnc.readAsBytesSync());
      tamperedBytes[40000] ^= 0x01;
      final tamperedFile = File(p.join(tmp.path, 'tampered.enc'))..writeAsBytesSync(tamperedBytes);
      await expectLater(
        () => VaultCrypto.decryptFile(
          sourceFile: tamperedFile,
          destFile: File(p.join(tmp.path, 'tampered.out')),
          masterKey: key,
        ),
        throwsA(isA<VaultCryptoException>()),
      );

      // 4. Truncar 1 byte -> DEBE fallar
      final truncatedFile = File(p.join(tmp.path, 'trunc.enc'))
        ..writeAsBytesSync(multiEnc.readAsBytesSync().sublist(0, encRes.encryptedSize - 1));
      await expectLater(
        () => VaultCrypto.decryptFile(
          sourceFile: truncatedFile,
          destFile: File(p.join(tmp.path, 'trunc.out')),
          masterKey: key,
        ),
        throwsA(isA<VaultCryptoException>()),
      );

      // 5. Intercambiar bloque 0 y bloque 1 -> DEBE fallar (chunkIndex en AAD + nonce)
      final swappedBytes = Uint8List.fromList(multiEnc.readAsBytesSync());
      const encChunkLen = 16 * 1024 + VaultCrypto.chunkOverhead;
      final c0 = swappedBytes.sublist(VaultCrypto.headerLength, VaultCrypto.headerLength + encChunkLen);
      final c1 = swappedBytes.sublist(
        VaultCrypto.headerLength + encChunkLen,
        VaultCrypto.headerLength + encChunkLen * 2,
      );
      swappedBytes.setRange(VaultCrypto.headerLength, VaultCrypto.headerLength + encChunkLen, c1);
      swappedBytes.setRange(
        VaultCrypto.headerLength + encChunkLen,
        VaultCrypto.headerLength + encChunkLen * 2,
        c0,
      );
      final swappedFile = File(p.join(tmp.path, 'swapped.enc'))..writeAsBytesSync(swappedBytes);
      await expectLater(
        () => VaultCrypto.decryptFile(
          sourceFile: swappedFile,
          destFile: File(p.join(tmp.path, 'swapped.out')),
          masterKey: key,
        ),
        throwsA(isA<VaultCryptoException>()),
      );

      key.zeroize();
    });
  });

  group('EncryptedDriveBackend y VaultEngine (Unidad virtual + Carpeta local)', () {
    test('zero-knowledge en Drive, renombrado atómico de carpeta y exclusión de sincronización normal', () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_vault_backend_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final cloudDir = Directory(p.join(tmp.path, 'nube_simulada'))..createSync();
      final sim = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final created = await VaultCrypto.createVault(
        password: 'vault-backend-pass',
        iterationsOverride: 2000,
      );
      final enc = EncryptedDriveBackend(
        inner: sim,
        masterKey: created.masterKey,
        tempDir: Directory(p.join(tmp.path, 'tmp')),
      );

      final src = File(p.join(tmp.path, 'secreto.txt'))
        ..writeAsStringSync('Contraseña del banco: 1234-5678-SECRETO');
      await enc.uploadFile(
        localFile: src,
        relativePath: 'Finanzas/2026/Declaración.txt',
        remoteRootFolderName: VaultEngine.vaultRootFolderName,
      );

      // Verificar que en la nube simulada NO existe ningún nombre ni texto en claro
      final vaultCloudDir = Directory(p.join(tmp.path, 'nube_simulada_boveda'));
      final rawEntries = vaultCloudDir.listSync(recursive: true);
      expect(rawEntries, isNotEmpty);
      for (final e in rawEntries) {
        expect(e.path.contains('Finanzas'), isFalse);
        expect(e.path.contains('Declaración'), isFalse);
        if (e is File) {
          final rawContent = e.readAsBytesSync();
          expect(utf8.decode(rawContent, allowMalformed: true).contains('SECRETO'), isFalse);
        }
      }

      // Listar árbol descifrado
      final tree = await enc.listRemoteTree(remoteRootFolderName: VaultEngine.vaultRootFolderName);
      expect(tree.containsKey('Finanzas'), isTrue);
      expect(tree.containsKey('Finanzas/2026'), isTrue);
      expect(tree.containsKey('Finanzas/2026/Declaración.txt'), isTrue);
      expect(tree['Finanzas/2026/Declaración.txt']!.size, src.lengthSync());

      // Renombrar carpeta padre "Finanzas" -> "Impuestos" en 1 operación atómica
      await enc.moveRemoteItem(
        driveFileId: tree['Finanzas']!.id,
        newRelativePath: 'Impuestos',
        remoteRootFolderName: VaultEngine.vaultRootFolderName,
      );

      final treeAfter = await enc.listRemoteTree(remoteRootFolderName: VaultEngine.vaultRootFolderName);
      expect(treeAfter.containsKey('Finanzas'), isFalse);
      expect(treeAfter.containsKey('Impuestos/2026/Declaración.txt'), isTrue);

      final downloaded = File(p.join(tmp.path, 'descifrado.txt'));
      await enc.downloadFile(
        driveFileId: treeAfter['Impuestos/2026/Declaración.txt']!.id,
        targetFile: downloaded,
      );
      expect(downloaded.readAsStringSync(), 'Contraseña del banco: 1234-5678-SECRETO');

      // La sincronización normal con raíz "/" protege automáticamente CucuDrive Bóveda
      expect(
        GoogleDriveApiClient.isAutoProtectedBackupPath('CucuDrive Bóveda/xyz.cv', '/'),
        isTrue,
      );

      created.masterKey.zeroize();
    });

    test('Modo Unidad virtual (WebDAV) sube cifrado, lee descifrado y al bloquear borra caché y clave', () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_vault_webdav_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final cloudDir = Directory(p.join(tmp.path, 'nube_simulada'))..createSync();
      final sim = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
      final keyStore = MemoryBackupKeyStore();

      final engine = VaultEngine(
        supportDir: supportDir,
        backendProvider: () => sim,
        keyStore: keyStore,
        enableBackgroundWatchers: false,
        integrateWithDesktop: false,
        kdfIterationsOverride: 2000,
      );
      addTearDown(engine.dispose);

      await engine.init();
      await engine.createVault(
        password: 'clave-webdav-123',
        mode: VaultAccessMode.virtualDrive,
        rememberInKeyring: true,
      );
      expect(engine.isUnlocked, isTrue);
      expect(engine.isVirtualMounted, isTrue);
      expect(engine.virtualHttpUrl, isNotNull);

      // Subir un archivo vía HTTP PUT al servidor WebDAV local de la Bóveda
      await HttpOverrides.runWithHttpOverrides(() async {
        final client = HttpClient();
        try {
          final baseUri = Uri.parse(engine.virtualHttpUrl!);
          final putReq = await client.putUrl(baseUri.resolve('nota_privada.txt'));
          putReq.write('Contenido confidencial por WebDAV');
          final putResp = await putReq.close();
          expect(putResp.statusCode, anyOf(200, 201, 204));
          await putResp.drain<void>();

          // Leer vía HTTP GET -> debe volver en claro
          final getReq = await client.getUrl(baseUri.resolve('nota_privada.txt'));
          final getResp = await getReq.close();
          expect(getResp.statusCode, 200);
          final body = await utf8.decodeStream(getResp);
          expect(body, 'Contenido confidencial por WebDAV');
        } finally {
          client.close();
        }
      }, _DirectHttpOverrides());

      // Bloquear -> desmonta WebDAV, borra caché descifrada y limpia RAM
      await engine.lock();
      expect(engine.isUnlocked, isFalse);
      expect(engine.isVirtualMounted, isFalse);
      final cacheDir = Directory(p.join(supportDir.path, 'vault_virtual_cache'));
      if (cacheDir.existsSync()) {
        expect(cacheDir.listSync(), isEmpty);
      }

      // Auto-desbloqueo desde llavero (MemoryBackupKeyStore)
      final unlockedFromKeyring = await engine.tryAutoUnlockFromKeyring();
      expect(unlockedFromKeyring, isTrue);
      expect(engine.isUnlocked, isTrue);
      await engine.lock(forgetKeyring: true);
      expect(await engine.tryAutoUnlockFromKeyring(), isFalse);
    });

    test('Modo Carpeta local sincronizada entre 2 PCs + cambio de modo Local -> Virtual limpiando SSD', () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_vault_sync_');
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final cloudDir = Directory(p.join(tmp.path, 'nube_simulada'))..createSync();
      final sim = SimulatedDriveBackend(cloudStorageDir: cloudDir);

      final pc1Support = Directory(p.join(tmp.path, 'pc1_support'))..createSync();
      final pc1VaultDir = Directory(p.join(tmp.path, 'pc1_boveda'))..createSync();
      final pc2Support = Directory(p.join(tmp.path, 'pc2_support'))..createSync();
      final pc2VaultDir = Directory(p.join(tmp.path, 'pc2_boveda'))..createSync();

      final pc1 = VaultEngine(
        supportDir: pc1Support,
        backendProvider: () => sim,
        defaultLocalVaultDir: pc1VaultDir,
        enableBackgroundWatchers: false,
        integrateWithDesktop: false,
        kdfIterationsOverride: 2000,
      );
      final pc2 = VaultEngine(
        supportDir: pc2Support,
        backendProvider: () => sim,
        defaultLocalVaultDir: pc2VaultDir,
        enableBackgroundWatchers: false,
        integrateWithDesktop: false,
        kdfIterationsOverride: 2000,
      );
      addTearDown(() {
        pc1.dispose();
        pc2.dispose();
      });

      // PC 1 crea la Bóveda en modo Carpeta local y guarda un archivo en subcarpeta
      await pc1.init();
      await pc1.createVault(
        password: 'clave-compartida-2pcs',
        mode: VaultAccessMode.localSynced,
      );
      final f1 = File(p.join(pc1VaultDir.path, 'Documentos', 'contrato.txt'));
      f1.parent.createSync(recursive: true);
      f1.writeAsStringSync('Versión 1 del contrato confidencial');
      await pc1.syncLocalNow();

      // PC 2 detecta la Bóveda remota, desbloquea en modo Carpeta local y sincroniza
      await pc2.init();
      await pc2.checkRemoteStatus();
      expect(pc2.hasRemoteVault, isTrue);
      await pc2.setMode(VaultAccessMode.localSynced);
      await pc2.unlockWithPassword('clave-compartida-2pcs');

      final f2 = File(p.join(pc2VaultDir.path, 'Documentos', 'contrato.txt'));
      expect(f2.existsSync(), isTrue);
      expect(f2.readAsStringSync(), 'Versión 1 del contrato confidencial');

      // PC 2 edita el archivo -> PC 1 recibe la actualización descifrada
      await Future<void>.delayed(const Duration(milliseconds: 50));
      f2.writeAsStringSync('Versión 2 editada desde PC 2 (más larga)');
      await pc2.syncLocalNow();

      await pc1.syncLocalNow();
      expect(f1.readAsStringSync(), 'Versión 2 editada desde PC 2 (más larga)');

      // Sondeo silencioso en segundo plano sin cambios -> NO activa isSyncing ni parpadea la UI
      var sawSyncingFlicker = false;
      var silentNotifications = 0;
      void listener() {
        silentNotifications++;
        if (pc1.isSyncing) sawSyncingFlicker = true;
      }
      pc1.addListener(listener);
      await pc1.syncLocalNow(reason: 'Sondeo silencioso', isBackground: true);
      pc1.removeListener(listener);
      expect(sawSyncingFlicker, isFalse);
      expect(silentNotifications, 0);

      // PC 1 cambia a modo Unidad virtual eliminando la copia en claro de su SSD
      await pc1.setMode(
        VaultAccessMode.virtualDrive,
        deleteLocalPlaintextFolder: true,
      );
      expect(pc1.mode, VaultAccessMode.virtualDrive);
      expect(pc1.isVirtualMounted, isTrue);
      expect(pc1VaultDir.existsSync(), isFalse);
      expect(File(p.join(pc1Support.path, 'vault_index.json')).existsSync(), isFalse);

      // Y el archivo sigue accesible descifrado en la Bóveda remota
      final items = await pc1.browseFolder('Documentos');
      expect(items.map((e) => e.name), contains('contrato.txt'));

      await pc1.lock();
      await pc2.lock();
    });
  });

  testWidgets('VaultScreen permite elegir entre Unidad virtual y Carpeta local sin overflow', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('cucu_vault_ui_');
    final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
    final syncDir = Directory(p.join(tmp.path, 'sync'))..createSync();
    final vaultDir = Directory(p.join(tmp.path, 'boveda'))..createSync();

    late AppState appState;
    late VaultEngine vaultEngine;
    await tester.runAsync(() async {
      appState = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      vaultEngine = VaultEngine(
        supportDir: supportDir,
        backendProvider: () => appState.activeDriveBackend,
        defaultLocalVaultDir: vaultDir,
        enableBackgroundWatchers: false,
        integrateWithDesktop: false,
        kdfIterationsOverride: 1000,
      );
      await vaultEngine.init();
      await vaultEngine.checkRemoteStatus();
    });

    addTearDown(() async {
      await vaultEngine.lock();
      vaultEngine.dispose();
      appState.dispose();
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    tester.view.physicalSize = const Size(1100, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VaultScreen(
            appState: appState,
            vaultEngine: vaultEngine,
            isWide: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CREAR BÓVEDA CIFRADA'), findsOneWidget);
    expect(find.text('Unidad virtual cifrada'), findsOneWidget);
    expect(find.text('Carpeta local sincronizada'), findsOneWidget);

    // Seleccionar Carpeta local sincronizada muestra el selector de ruta local
    await tester.tap(find.text('Carpeta local sincronizada'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Carpeta local:'), findsOneWidget);

    // Crear bóveda y comprobar vista desbloqueada sin overflow
    await tester.runAsync(() async {
      await vaultEngine.createVault(
        password: 'clave-ui-test',
        mode: VaultAccessMode.localSynced,
      );
    });
    await tester.pumpAndSettle();
    expect(find.text('Bóveda cifrada activa'), findsOneWidget);
    expect(find.text('Opciones y seguridad de la bóveda'), findsOneWidget);
    expect(find.text('Desbloqueada'), findsOneWidget);
    expect(find.text('Bloquear Bóveda'), findsOneWidget);
  });

  testWidgets('VaultScreen en Android (360x800): modo bajo demanda, explorador completo y limpieza al bloquear',
      (tester) async {
    final tmp = Directory.systemTemp.createTempSync('cucu_vault_android_ui_');
    final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
    final syncDir = Directory(p.join(tmp.path, 'sync'))..createSync();

    late AppState appState;
    late VaultEngine vaultEngine;
    await tester.runAsync(() async {
      appState = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);
      vaultEngine = VaultEngine(
        supportDir: supportDir,
        backendProvider: () => appState.activeDriveBackend,
        cloudOnly: true,
        enableBackgroundWatchers: false,
        integrateWithDesktop: false,
        kdfIterationsOverride: 1000,
      );
      await vaultEngine.init();
      await vaultEngine.checkRemoteStatus();
    });

    addTearDown(() async {
      await vaultEngine.lock();
      vaultEngine.dispose();
      appState.dispose();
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
        home: Scaffold(
          body: VaultScreen(
            appState: appState,
            vaultEngine: vaultEngine,
            isWide: false,
            isAndroidOverride: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // En móvil no muestra los modos exclusivos de PC
    expect(find.text('Unidad virtual cifrada'), findsNothing);
    expect(find.text('Carpeta local sincronizada'), findsNothing);

    // Crear bóveda y subir un archivo en modo bajo demanda
    await tester.runAsync(() async {
      await vaultEngine.createVault(
        password: 'clave-movil-123',
        mode: VaultAccessMode.cloudOnDemand,
      );
      final sample = File(p.join(tmp.path, 'dni_secreto.txt'))
        ..writeAsStringSync('Documento privado desde móvil');
      await vaultEngine.uploadFilesToVault([sample]);
    });
    for (var i = 0; i < 20 && find.text('dni_secreto.txt').evaluate().isEmpty; i++) {
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
    }
    await tester.pump();

    expect(vaultEngine.mode, VaultAccessMode.cloudOnDemand);
    expect(find.text('Desbloqueada'), findsOneWidget);
    expect(find.text('Bloquear'), findsOneWidget);
    expect(find.text('dni_secreto.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Descifrar bajo demanda en caché privada y verificar borrado al bloquear
    await tester.runAsync(() async {
      final items = await vaultEngine.browseFolder('');
      final opened = await vaultEngine.openVaultFile(items.first);
      expect(opened.readAsStringSync(), 'Documento privado desde móvil');
      await vaultEngine.lock();
      final previewCache = Directory(p.join(supportDir.path, 'vault_preview_cache'));
      if (previewCache.existsSync()) {
        expect(previewCache.listSync(), isEmpty);
      }
    });
  });

  group('Renombrar, mover y eliminación múltiple (Archivos y Bóveda)', () {
    test('AppState renombra, mueve en lote archivos+carpetas y elimina en lote', () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_multi_sync_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
      final syncDir = Directory(p.join(tmp.path, 'sync'))..createSync();
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      File(p.join(syncDir.path, 'nota.txt')).writeAsStringSync('hola');
      File(p.join(syncDir.path, 'Proyectos', 'plan.txt'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('plan secreto');
      Directory(p.join(syncDir.path, 'Archivo')).createSync(recursive: true);

      final state = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      addTearDown(state.dispose);
      await state.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      expect(state.listKnownFolderPaths(), containsAll(['', 'Archivo', 'Proyectos']));

      // Renombrar un archivo
      final nota = state.entryByPath('nota.txt')!;
      await state.renameOrMoveEntry(nota, 'nota_renombrada.txt');
      expect(state.entryByPath('nota.txt'), isNull);
      expect(state.entryByPath('nota_renombrada.txt'), isNotNull);

      // Mover en lote un archivo y una carpeta (con hijo dentro) hacia 'Archivo'
      final toMove = [
        state.entryByPath('nota_renombrada.txt')!,
        state.entryByPath('Proyectos')!,
      ];
      final movedCount = await state.moveEntries(toMove, 'Archivo');
      expect(movedCount, 2);
      expect(state.entryByPath('Archivo/nota_renombrada.txt'), isNotNull);
      expect(state.entryByPath('Archivo/Proyectos'), isNotNull);
      expect(state.entryByPath('Archivo/Proyectos/plan.txt'), isNotNull);

      // Evitar mover una carpeta dentro de sí misma
      expect(
        () => state.renameOrMoveEntry(
          state.entryByPath('Archivo')!,
          'Archivo/Sub',
        ),
        throwsArgumentError,
      );

      // Eliminar en lote la carpeta padre + archivo hijo redundante
      final deleted = await state.trashEntries([
        state.entryByPath('Archivo/Proyectos')!,
        state.entryByPath('Archivo/Proyectos/plan.txt')!,
        state.entryByPath('Archivo/nota_renombrada.txt')!,
      ]);
      expect(deleted, 2); // Proyectos (que incluye plan.txt) + nota_renombrada.txt
      expect(state.entryByPath('Archivo/Proyectos'), isNull);
      expect(state.entryByPath('Archivo/Proyectos/plan.txt'), isNull);
      expect(state.entryByPath('Archivo/nota_renombrada.txt'), isNull);
    });

    test('VaultEngine renombra, mueve en lote archivos+carpetas cifradas y elimina en lote', () async {
      final tmp = Directory.systemTemp.createTempSync('cucu_multi_vault_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
      final cloudDir = Directory(p.join(tmp.path, 'cloud'))..createSync();
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });

      final backend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      final vault = VaultEngine(
        supportDir: supportDir,
        backendProvider: () => backend,
        cloudOnly: true,
        enableBackgroundWatchers: false,
        integrateWithDesktop: false,
        kdfIterationsOverride: 1000,
      );
      addTearDown(() async {
        await vault.lock();
        vault.dispose();
      });

      await vault.init();
      await vault.createVault(password: 'clave-multi-test', mode: VaultAccessMode.cloudOnDemand);
      await vault.createFolderInVault('Destino');
      await vault.createFolderInVault('Caja');
      final f1 = File(p.join(tmp.path, 'uno.txt'))..writeAsStringSync('contenido 1');
      final f2 = File(p.join(tmp.path, 'dos.txt'))..writeAsStringSync('contenido 2');
      await vault.uploadFilesToVault([f1]);
      await vault.uploadFilesToVault([f2], targetFolder: 'Caja');

      final folders = await vault.listAllVaultFolderPaths();
      expect(folders, containsAll(['', 'Caja', 'Destino']));

      // Renombrar archivo en raíz
      final rootItems = await vault.browseFolder('');
      final uno = rootItems.firstWhere((e) => e.name == 'uno.txt');
      await vault.renameOrMoveItemInVault(uno, 'uno_nuevo.txt');

      // Mover en lote archivo y carpeta 'Caja' hacia 'Destino'
      final rootAfterRename = await vault.browseFolder('');
      final moved = await vault.moveItemsInVault([
        rootAfterRename.firstWhere((e) => e.name == 'uno_nuevo.txt'),
        rootAfterRename.firstWhere((e) => e.name == 'Caja'),
      ], 'Destino');
      expect(moved, 2);

      final destinoItems = await vault.browseFolder('Destino');
      expect(destinoItems.map((e) => e.name), containsAll(['uno_nuevo.txt', 'Caja']));
      final cajaInside = await vault.browseFolder('Destino/Caja');
      expect(cajaInside.map((e) => e.name), contains('dos.txt'));

      // Eliminar en lote
      final deleted = await vault.deleteItemsFromVault(destinoItems);
      expect(deleted, 2);
      expect(await vault.browseFolder('Destino'), isEmpty);
    });

    testWidgets('Android (360x800): pulsación larga activa selección múltiple en Archivos y Bóveda',
        (tester) async {
      final tmp = Directory.systemTemp.createTempSync('cucu_multi_ui_');
      final supportDir = Directory(p.join(tmp.path, 'support'))..createSync();
      final syncDir = Directory(p.join(tmp.path, 'sync'))..createSync();

      late AppState appState;
      late VaultEngine vaultEngine;
      await tester.runAsync(() async {
        File(p.join(syncDir.path, 'informe.pdf')).writeAsStringSync('pdf');
        File(p.join(syncDir.path, 'Viajes', 'foto.txt'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('foto');
        appState = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
        await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

        vaultEngine = VaultEngine(
          supportDir: supportDir,
          backendProvider: () => appState.activeDriveBackend,
          cloudOnly: true,
          enableBackgroundWatchers: false,
          integrateWithDesktop: false,
          kdfIterationsOverride: 1000,
        );
        await vaultEngine.init();
        await vaultEngine.createVault(
          password: 'clave-multi-ui',
          mode: VaultAccessMode.cloudOnDemand,
        );
        await vaultEngine.createFolderInVault('Secretos');
        final vf = File(p.join(tmp.path, 'clave.txt'))..writeAsStringSync('top secret');
        await vaultEngine.uploadFilesToVault([vf]);
      });

      addTearDown(() async {
        await vaultEngine.lock();
        vaultEngine.dispose();
        appState.dispose();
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
          home: HomeScreen(
            state: appState,
            vaultEngine: vaultEngine,
            isAndroidOverride: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Pulsación larga sobre carpeta en Archivos -> barra de selección múltiple
      expect(find.text('Viajes'), findsOneWidget);
      expect(find.text('informe.pdf'), findsOneWidget);
      await tester.longPress(find.text('Viajes'));
      await tester.pumpAndSettle();

      expect(find.text('1 seleccionado'), findsOneWidget);
      expect(find.text('Renombrar'), findsOneWidget);
      expect(find.text('Mover'), findsOneWidget);
      expect(find.text('Eliminar'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Tocar un segundo elemento añade a la selección (2 seleccionados -> oculta Renombrar)
      await tester.tap(find.text('informe.pdf'));
      await tester.pumpAndSettle();
      expect(find.text('2 seleccionados'), findsOneWidget);
      expect(find.text('Renombrar'), findsNothing);
      expect(find.text('Mover'), findsOneWidget);
      expect(find.text('Eliminar'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2. Cambiar a pestaña Bóveda (limpia selección anterior) y probar long-press en Bóveda
      await tester.tap(find.text('Bóveda'));
      for (var i = 0; i < 20 && find.text('clave.txt').evaluate().isEmpty; i++) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      }
      await tester.pump();

      expect(find.text('Secretos'), findsOneWidget);
      expect(find.text('clave.txt'), findsOneWidget);

      await tester.longPress(find.text('Secretos'));
      await tester.pumpAndSettle();
      expect(find.text('1 seleccionado'), findsOneWidget);
      expect(find.text('Renombrar'), findsOneWidget);
      expect(find.text('Mover'), findsOneWidget);

      // Pulsar 'Todos' selecciona carpeta + archivo en Bóveda
      await tester.tap(find.text('Todos'));
      await tester.pumpAndSettle();
      expect(find.text('2 seleccionados'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
