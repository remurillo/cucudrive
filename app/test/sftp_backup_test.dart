import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cucu_drive/backup/backup_audit.dart';
import 'package:cucu_drive/backup/backup_engine.dart';
import 'package:cucu_drive/backup/backup_key_store.dart';
import 'package:cucu_drive/backup/backup_models.dart';
import 'package:cucu_drive/backup/chunker.dart';
import 'package:cucu_drive/backup/sftp_client.dart';
import 'package:cucu_drive/drive_client.dart';
import 'package:cucu_drive/screens/backups_screen.dart';
import 'package:cucu_drive/sync_engine.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

class _MemNode {
  _MemNode.dir({
    required this.modifiedAt,
    this.mode = 0x41ED, // 040755
  })  : isDirectory = true,
        isSymlink = false,
        bytes = Uint8List(0),
        uid = 0,
        gid = 0,
        symlinkTarget = null;

  _MemNode.file({
    required this.bytes,
    required this.modifiedAt,
    this.mode = 0x81A4, // 0100644
    this.uid = 33,
    this.gid = 33,
  })  : isDirectory = false,
        isSymlink = false,
        symlinkTarget = null;

  _MemNode.symlink({
    required this.symlinkTarget,
    required this.modifiedAt,
  })  : isDirectory = false,
        isSymlink = true,
        mode = 0xA1FF,
        uid = 0,
        gid = 0,
        bytes = Uint8List(0);

  final bool isDirectory;
  final bool isSymlink;
  Uint8List bytes;
  DateTime modifiedAt;
  int mode;
  int? uid;
  int? gid;
  String? symlinkTarget;
}

class _FakeSftpServer {
  _FakeSftpServer() {
    nodes['/'] = _MemNode.dir(modifiedAt: DateTime.utc(2026, 1, 1));
  }

  String? expectedPassword;
  String? expectedPassphrase;
  String fingerprint = 'ssh-ed25519 SHA256:FakeTestServerFingerprint123456';
  final Map<String, _MemNode> nodes = {};
  final List<String> openedReadPaths = [];
  final List<String> writtenPaths = [];
  final List<({String command, Map<String, String>? env})> executedCommands = [];
  Future<BackupCommandResult> Function(String command, Map<String, String>? env)? onExecuteCommand;
  final Map<String, Object> openReadErrors = {};
  void Function(String remotePath)? onBeforeOpenRead;
  Future<void> Function(String remotePath)? onBeforeListDirectory;

  void putDir(String path, {DateTime? modifiedAt, int mode = 0x41ED}) {
    final norm = SftpSourceConfig.normalizeRemotePath(path);
    final segs = norm.split('/').where((s) => s.isNotEmpty).toList();
    var cur = '';
    for (final s in segs) {
      cur = '$cur/$s';
      nodes.putIfAbsent(
        cur,
        () => _MemNode.dir(modifiedAt: modifiedAt ?? DateTime.utc(2026, 1, 1), mode: mode),
      );
    }
  }

  void putFile(
    String path,
    List<int> data, {
    DateTime? modifiedAt,
    int mode = 0x81A4,
    int uid = 33,
    int gid = 33,
  }) {
    final norm = SftpSourceConfig.normalizeRemotePath(path);
    final parent = p.posix.dirname(norm);
    if (parent != '/') putDir(parent);
    nodes[norm] = _MemNode.file(
      bytes: Uint8List.fromList(data),
      modifiedAt: modifiedAt ?? DateTime.utc(2026, 5, 1, 12, 0),
      mode: mode,
      uid: uid,
      gid: gid,
    );
  }

  void putSymlink(String path, String target, {DateTime? modifiedAt}) {
    final norm = SftpSourceConfig.normalizeRemotePath(path);
    final parent = p.posix.dirname(norm);
    if (parent != '/') putDir(parent);
    nodes[norm] = _MemNode.symlink(
      symlinkTarget: target,
      modifiedAt: modifiedAt ?? DateTime.utc(2026, 5, 1, 12, 0),
    );
  }

  void remove(String path) {
    nodes.remove(SftpSourceConfig.normalizeRemotePath(path));
  }
}

class _FakeSftpConnector implements BackupSftpConnector {
  _FakeSftpConnector(this.server);

  final _FakeSftpServer server;
  int connectCount = 0;

  @override
  Future<BackupSftpSession> connect(
    SftpSourceConfig config, {
    String? password,
    String? passphrase,
    Duration timeout = const Duration(seconds: 20),
    bool allowUnpinnedHostKey = true,
  }) async {
    connectCount++;
    if (config.hostKeyFingerprint != null &&
        config.hostKeyFingerprint!.isNotEmpty &&
        config.hostKeyFingerprint != server.fingerprint) {
      throw SftpHostKeyMismatchException(
        host: config.host,
        expectedFingerprint: config.hostKeyFingerprint!,
        actualFingerprint: server.fingerprint,
      );
    }
    if (config.authType == SftpAuthType.password) {
      if (server.expectedPassword != null && password != server.expectedPassword) {
        throw StateError('Autenticación SSH rechazada: contraseña incorrecta.');
      }
    } else if (server.expectedPassphrase != null && passphrase != server.expectedPassphrase) {
      throw StateError('Passphrase de clave SSH incorrecta.');
    }
    return _FakeSftpSession(server);
  }
}

class _FakeSftpSession implements BackupSftpSession {
  _FakeSftpSession(this.server);

  final _FakeSftpServer server;
  bool closed = false;

  @override
  String? get serverHostFingerprint => server.fingerprint;

  SftpRemoteEntry _toEntry(String path, _MemNode node) {
    return SftpRemoteEntry(
      path: path,
      name: p.posix.basename(path),
      isDirectory: node.isDirectory,
      isSymlink: node.isSymlink,
      size: node.bytes.length,
      modifiedAt: node.modifiedAt,
      mode: node.mode,
      uid: node.uid,
      gid: node.gid,
      symlinkTarget: node.symlinkTarget,
    );
  }

  @override
  Future<SftpRemoteEntry?> lstat(String remotePath) async {
    final norm = SftpSourceConfig.normalizeRemotePath(remotePath);
    final node = server.nodes[norm];
    if (node == null) return null;
    return _toEntry(norm, node);
  }

  @override
  Future<List<SftpRemoteEntry>> listDirectory(String remotePath) async {
    final norm = SftpSourceConfig.normalizeRemotePath(remotePath);
    if (server.onBeforeListDirectory != null) {
      await server.onBeforeListDirectory!(norm);
    }
    final dir = server.nodes[norm];
    if (dir == null || !dir.isDirectory) {
      throw StateError('No existe el directorio remoto: $norm');
    }
    final prefix = norm == '/' ? '/' : '$norm/';
    final result = <SftpRemoteEntry>[];
    for (final kv in server.nodes.entries) {
      if (kv.key == norm) continue;
      if (!kv.key.startsWith(prefix)) continue;
      final rest = kv.key.substring(prefix.length);
      if (rest.contains('/')) continue;
      result.add(_toEntry(kv.key, kv.value));
    }
    result.sort((a, b) => a.path.compareTo(b.path));
    return result;
  }

  @override
  Future<String> readlink(String remotePath) async {
    final node = server.nodes[SftpSourceConfig.normalizeRemotePath(remotePath)];
    if (node == null || !node.isSymlink || node.symlinkTarget == null) {
      throw StateError('No es un enlace simbólico: $remotePath');
    }
    return node.symlinkTarget!;
  }

  @override
  Stream<Uint8List> openRead(String remotePath) async* {
    final norm = SftpSourceConfig.normalizeRemotePath(remotePath);
    server.openedReadPaths.add(norm);
    server.onBeforeOpenRead?.call(norm);
    final forcedError = server.openReadErrors[norm];
    if (forcedError != null) {
      throw forcedError;
    }
    final node = server.nodes[norm];
    if (node == null || node.isDirectory) {
      throw SftpPathException(
        operation: 'abrir archivo',
        remotePath: norm,
        statusCode: SftpStatusCode.noSuchFile,
        serverMessage: 'No such file',
      );
    }
    // Emitir en paquetes pequeños (simula red SFTP real)
    const packetSize = 11 * 1024;
    for (var i = 0; i < node.bytes.length; i += packetSize) {
      final end = (i + packetSize) > node.bytes.length ? node.bytes.length : (i + packetSize);
      yield Uint8List.fromList(node.bytes.sublist(i, end));
    }
  }

  @override
  Future<void> mkdirRecursive(String remotePath) async {
    server.putDir(remotePath);
  }

  @override
  Future<void> writeStream(
    String remotePath,
    Stream<Uint8List> data, {
    int? mode,
    DateTime? modifiedAt,
    int? uid,
    int? gid,
  }) async {
    final norm = SftpSourceConfig.normalizeRemotePath(remotePath);
    final builder = BytesBuilder(copy: false);
    await for (final chunk in data) {
      builder.add(chunk);
    }
    server.writtenPaths.add(norm);
    server.putFile(
      norm,
      builder.takeBytes(),
      modifiedAt: modifiedAt ?? DateTime.now().toUtc(),
      mode: mode ?? 0x81A4,
      uid: uid ?? 0,
      gid: gid ?? 0,
    );
  }

  @override
  Future<void> createSymlink(String linkPath, String targetPath) async {
    server.putSymlink(linkPath, targetPath);
  }

  @override
  Future<void> removeFile(String remotePath) async {
    server.remove(remotePath);
  }

  @override
  Future<void> setMetadata(
    String remotePath, {
    int? mode,
    DateTime? modifiedAt,
    int? uid,
    int? gid,
  }) async {
    final node = server.nodes[SftpSourceConfig.normalizeRemotePath(remotePath)];
    if (node == null) return;
    if (mode != null && (mode & 0x0FFF) != 0) {
      node.mode = (node.mode & ~0x0FFF) | (mode & 0x0FFF);
    }
    if (modifiedAt != null) node.modifiedAt = modifiedAt.toUtc();
    if (uid != null) node.uid = uid;
    if (gid != null) node.gid = gid;
  }

  @override
  Future<int?> statVfsAvailableBytes(String remotePath) async => 10 * 1024 * 1024 * 1024;

  @override
  Future<BackupCommandResult> executeCommand(
    String command, {
    Duration timeout = const Duration(minutes: 10),
    Map<String, String>? environment,
  }) async {
    server.executedCommands.add((command: command, env: environment));
    if (server.onExecuteCommand != null) {
      return server.onExecuteCommand!(command, environment);
    }
    return BackupCommandResult(
      command: command,
      exitCode: 0,
      stdout: 'ok',
      stderr: '',
      durationMs: 5,
      isRemoteSsh: true,
    );
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

void main() {
  group('SftpSourceConfig URI parsing & helpers', () {
    test('parsea sftp://root@domain-o-IP/var/www y puertos personalizados', () {
      final p1 = SftpSourceConfig.tryParseSftpUri('sftp://root@mi-servidor.com/var/www');
      expect(p1, isNotNull);
      expect(p1!.username, 'root');
      expect(p1.host, 'mi-servidor.com');
      expect(p1.port, 22);
      expect(p1.remotePath, '/var/www');

      final p2 = SftpSourceConfig.tryParseSftpUri('sftp://admin@192.168.1.40:2222/var/www/');
      expect(p2, isNotNull);
      expect(p2!.username, 'admin');
      expect(p2.host, '192.168.1.40');
      expect(p2.port, 2222);
      expect(p2.remotePath, '/var/www');

      final p3 = SftpSourceConfig.tryParseSftpUri('root@10.0.0.5:/etc/nginx/');
      expect(p3, isNotNull);
      expect(p3!.username, 'root');
      expect(p3.host, '10.0.0.5');
      expect(p3.port, 22);
      expect(p3.remotePath, '/etc/nginx');

      final cfg = SftpSourceConfig(
        host: 'mi-servidor.com',
        port: 2222,
        username: 'root',
        privateKeyPath: '/home/usuario/.ssh/id_rsa',
      );
      expect(cfg.displayUriForPath('/var/www'), 'sftp://root@mi-servidor.com:2222/var/www');
      expect(
        cfg.sshCopyIdCommand,
        'ssh-copy-id -p 2222 -i /home/usuario/.ssh/id_rsa.pub root@mi-servidor.com',
      );
    });
  });

  group('FastCdcChunker.chunkStream', () {
    test('produce bloques idénticos a chunkBytes independientemente del tamaño de paquete', () async {
      final chunker = FastCdcChunker(
        minSize: 16 * 1024,
        avgSize: 64 * 1024,
        maxSize: 256 * 1024,
      );
      final payload = Uint8List(700 * 1024);
      for (var i = 0; i < payload.length; i++) {
        payload[i] = (i * 31 + (i >> 7)) & 0xFF;
      }

      final fromBytes = chunker.chunkBytes(payload);
      // Fragmentar en paquetes pequeños e irregulares (7 KiB) como llegan por red SFTP
      Stream<List<int>> fragmentedStream() async* {
        const step = 7 * 1024;
        for (var i = 0; i < payload.length; i += step) {
          final end = (i + step > payload.length) ? payload.length : i + step;
          yield payload.sublist(i, end);
        }
      }

      final fromStream = await chunker.chunkStream(fragmentedStream()).toList();
      expect(fromStream.length, fromBytes.length);
      for (var i = 0; i < fromBytes.length; i++) {
        expect(fromStream[i].sha256Hex, fromBytes[i].sha256Hex);
        expect(fromStream[i].size, fromBytes[i].size);
      }
    });
  });

  group('Backup & Restore SFTP end-to-end', () {
    late Directory tempRoot;
    late Directory supportDir;
    late Directory cloudDir;
    late SimulatedDriveBackend driveBackend;
    late _FakeSftpServer sftpServer;
    late _FakeSftpConnector sftpConnector;
    late MemoryBackupKeyStore keyStore;
    late BackupManager manager;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('cucu_sftp_backup_test_');
      supportDir = Directory(p.join(tempRoot.path, 'support'));
      cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
      await supportDir.create(recursive: true);
      await cloudDir.create(recursive: true);

      driveBackend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      sftpServer = _FakeSftpServer();
      sftpConnector = _FakeSftpConnector(sftpServer);
      keyStore = MemoryBackupKeyStore(available: true);

      manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => driveBackend,
        hostNameOverride: 'ubuntu-test',
        keyStore: keyStore,
        sftpConnector: sftpConnector,
        kdfIterationsOverride: 1000,
      );
      await manager.init();
    });

    tearDown(() async {
      manager.dispose();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('FULL + incremental SFTP omite archivos sin cambios y fija huella SSH', () async {
      sftpServer.putFile(
        '/var/www/index.html',
        utf8.encode('<h1>Hola desde SFTP</h1>'),
        modifiedAt: DateTime.utc(2026, 6, 1, 10, 0),
        mode: 0x81A4,
      );
      sftpServer.putFile(
        '/var/www/assets/app.js',
        utf8.encode('console.log("v1");' * 500),
        modifiedAt: DateTime.utc(2026, 6, 1, 10, 5),
        mode: 0x81ED, // 0755
      );
      sftpServer.putSymlink('/var/www/current', 'assets/app.js');
      // Archivo excluido por patrón del plan
      sftpServer.putFile('/var/www/.git/HEAD', utf8.encode('ref: refs/heads/main'));

      final plan = await manager.createPlan(
        name: 'Web Producción',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'mi-vps.example.com',
          port: 22,
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
        enableJournal: true, // Debe desactivarse automáticamente en SFTP
      );
      expect(plan.isSftpPlan, isTrue);
      expect(plan.enableJournal, isFalse);

      // 1) Backup FULL
      final snap1 = await manager.runBackup(plan.id);
      expect(snap1.isFull, isTrue);
      expect(snap1.totalFiles, 3); // index.html + app.js + symlink current (.git excluido)
      expect(sftpServer.openedReadPaths, containsAll(['/var/www/index.html', '/var/www/assets/app.js']));

      // Huella fijada automáticamente
      final updatedPlan = manager.planById(plan.id)!;
      expect(updatedPlan.sftpSource!.hostKeyFingerprint, sftpServer.fingerprint);

      // 2) Salud del plan SFTP no debe quejarse porque /var/www no exista en disco local
      final health = manager.computeHealthReport();
      final planHealth = health.planStatuses.single;
      expect(planHealth.missingSources, isEmpty);

      // 3) Backup incremental sin cambios: NO debe abrir ni leer ningún archivo remoto
      sftpServer.openedReadPaths.clear();
      final snap2 = await manager.runBackup(plan.id);
      expect(snap2.isFull, isFalse);
      expect(snap2.changedFiles, 0);
      expect(sftpServer.openedReadPaths, isEmpty);

      // 4) Modificar un solo archivo y ejecutar incremental: solo lee ese archivo
      sftpServer.putFile(
        '/var/www/index.html',
        utf8.encode('<h1>Hola versión 2</h1>'),
        modifiedAt: DateTime.utc(2026, 6, 2, 10, 0),
        mode: 0x81A4,
      );
      final snap3 = await manager.runBackup(plan.id);
      expect(snap3.changedFiles, 1);
      expect(sftpServer.openedReadPaths, ['/var/www/index.html']);

      // 5) Si la huella del servidor cambia (posible MITM), debe rechazar la conexión
      sftpServer.fingerprint = 'ssh-ed25519 SHA256:ChangedEvilHostKey';
      await expectLater(
        () => manager.runBackup(plan.id),
        throwsA(isA<SftpHostKeyMismatchException>()),
      );
    });

    test('Restaura backup SFTP tanto en carpeta local como de vuelta al servidor SFTP', () async {
      sftpServer.putFile(
        '/var/www/index.html',
        utf8.encode('<h1>Original Web</h1>'),
        modifiedAt: DateTime.utc(2026, 6, 1, 10, 0),
        mode: 0x81A4,
      );
      sftpServer.putFile(
        '/var/www/sub/config.php',
        utf8.encode('<?php echo "ok"; ?>'),
        modifiedAt: DateTime.utc(2026, 6, 1, 10, 0),
        mode: 0x8180, // 0600
      );
      sftpServer.putSymlink('/var/www/latest.html', 'index.html');

      final plan = await manager.createPlan(
        name: 'Servidor Web',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'web.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
        enableEncryption: true,
        encryptionPassword: 'clave-super-secreta',
      );

      final snap = await manager.runBackup(plan.id);
      expect(snap.totalFiles, 3);

      // A) Restauración en carpeta LOCAL del PC
      final localRestoreDir = Directory(p.join(tempRoot.path, 'restored_local'));
      final localRes = await manager.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap.id,
        targetDirectory: localRestoreDir.path,
        restoreToOriginalPaths: false,
      );
      expect(localRes.restoredFiles, 3);
      expect(
        await File(p.join(localRestoreDir.path, 'www', 'index.html')).readAsString(),
        '<h1>Original Web</h1>',
      );
      expect(
        await File(p.join(localRestoreDir.path, 'www', 'sub', 'config.php')).readAsString(),
        '<?php echo "ok"; ?>',
      );
      expect(
        await Link(p.join(localRestoreDir.path, 'www', 'latest.html')).target(),
        'index.html',
      );

      // B) Restauración directa en el servidor SFTP en otra carpeta (/var/www_restaurado)
      final sftpAltRes = await manager.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap.id,
        targetDirectory: '/var/www_restaurado',
        restoreToOriginalPaths: false,
        sftpTarget: SftpRestoreTarget(config: manager.planById(plan.id)!.sftpSource!),
      );
      expect(sftpAltRes.restoredFiles, 3);
      expect(
        utf8.decode(sftpServer.nodes['/var/www_restaurado/www/index.html']!.bytes),
        '<h1>Original Web</h1>',
      );
      expect(
        sftpServer.nodes['/var/www_restaurado/www/sub/config.php']!.mode & 0x0FFF,
        0x180,
      );
      expect(
        sftpServer.nodes['/var/www_restaurado/www/latest.html']!.symlinkTarget,
        'index.html',
      );

      // C) Borrar /var/www/index.html en el servidor y restaurar en ubicación original SFTP
      // con política skipExisting (debe recuperar solo el borrado y omitir los que ya existen)
      sftpServer.remove('/var/www/index.html');
      final origRes = await manager.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap.id,
        restoreToOriginalPaths: true,
        conflictPolicy: RestoreConflictPolicy.skipExisting,
      );
      expect(origRes.restoredFiles, 1);
      expect(origRes.skippedFiles, 2);
      expect(
        utf8.decode(sftpServer.nodes['/var/www/index.html']!.bytes),
        '<h1>Original Web</h1>',
      );
    });

    test('Autenticación SFTP por contraseña guarda secreto en llavero y nunca en JSON', () async {
      sftpServer.expectedPassword = 'mi-password-sftp';
      sftpServer.putFile('/var/www/hello.txt', utf8.encode('hola'));

      final plan = await manager.createPlan(
        name: 'VPS Password',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.password,
        ),
        sftpPassword: 'mi-password-sftp',
        rememberSftpSecret: true,
      );

      // Comprobar que backups_config.json NO contiene la contraseña en texto plano
      final configRaw = await File(p.join(supportDir.path, 'backups_config.json')).readAsString();
      expect(configRaw.contains('mi-password-sftp'), isFalse);
      expect(manager.isSftpSecretRememberedInKeyring(plan.id), isTrue);

      // Prueba de conexión usando credencial guardada
      final testRes = await manager.testSftpConnection(
        config: plan.sftpSource!,
        checkPaths: ['/var/www'],
        existingPlanId: plan.id,
      );
      expect(testRes.ok, isTrue);
      expect(testRes.verifiedPaths, ['/var/www']);

      // Prueba con ruta inexistente
      final missingRes = await manager.testSftpConnection(
        config: plan.sftpSource!,
        checkPaths: ['/var/no-existe'],
        existingPlanId: plan.id,
      );
      expect(missingRes.ok, isFalse);
      expect(missingRes.missingPaths, ['/var/no-existe']);

      // Reiniciar BackupManager y comprobar que recupera la contraseña del llavero automáticamente
      manager.dispose();
      manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => driveBackend,
        hostNameOverride: 'ubuntu-test',
        keyStore: keyStore,
        sftpConnector: sftpConnector,
        kdfIterationsOverride: 1000,
      );
      await manager.init();

      final snap = await manager.runBackup(plan.id);
      expect(snap.totalFiles, 1);

      // Si borramos credenciales, runBackup lanza SftpAuthRequiredException
      await manager.clearSftpCredentials(plan.id);
      await expectLater(
        () => manager.runBackup(plan.id),
        throwsA(isA<SftpAuthRequiredException>()),
      );

      // Borrar el plan limpia el llavero
      await manager.deletePlan(plan.id);
      expect(keyStore.secretCount, 0);
    });

    test('Cancelar un backup en curso durante escaneo detiene limpiamente sin marcar error', () async {
      final localDir = Directory(p.join(tempRoot.path, 'cancel_src'));
      await localDir.create(recursive: true);
      for (var i = 0; i < 40; i++) {
        await File(p.join(localDir.path, 'f_$i.txt')).writeAsString('contenido $i' * 200);
      }
      final plan = await manager.createPlan(
        name: 'Cancelable',
        sourcePaths: [localDir.path],
      );

      var sawCancelButton = false;
      void listener() {
        final p = manager.progress;
        if (!sawCancelButton && p != null && p.canCancel) {
          sawCancelButton = true;
          Future.microtask(manager.cancelCurrentRun);
        }
      }

      manager.addListener(listener);
      try {
        await expectLater(
          () => manager.runBackup(plan.id),
          throwsA(isA<BackupCancelledException>()),
        );
      } finally {
        manager.removeListener(listener);
      }

      expect(sawCancelButton, isTrue);
      expect(manager.isRunning, isFalse);
      expect(manager.planById(plan.id)!.lastError, isNull);
    });

    test('Archivo SFTP eliminado durante el backup (code 2) se omite con aviso sin abortar', () async {
      sftpServer.putFile('/var/www/index.html', utf8.encode('<h1>OK</h1>'));
      sftpServer.putFile('/var/www/cache/tmp_vanished.dat', utf8.encode('temporal efimero'));
      sftpServer.putFile('/var/www/app.js', utf8.encode('console.log("ok");'));

      // Simular que tmp_vanished.dat se borra en el servidor justo entre el escaneo y la lectura
      sftpServer.onBeforeOpenRead = (path) {
        if (path == '/var/www/cache/tmp_vanished.dat') {
          sftpServer.remove(path);
        }
      };

      final plan = await manager.createPlan(
        name: 'Web Con Temporales',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      final snap = await manager.runBackup(plan.id);
      expect(snap.totalFiles, 2);
      expect(snap.changedFiles, 2);
      expect(manager.planById(plan.id)!.lastError, isNull);
      expect(manager.planById(plan.id)!.lastStatus, contains('1 omitido'));

      final backupEvent = manager.events.firstWhere((e) => e.planId == plan.id);
      expect(backupEvent.status, BackupEventStatus.warning);
      expect(backupEvent.errorDetail, contains('/var/www/cache/tmp_vanished.dat'));

      final auditEntries = await manager.loadAuditEntries(backupEvent.id);
      expect(
        auditEntries.any(
          (e) =>
              e.action == AuditEntryAction.warning &&
              e.path == 'www/cache/tmp_vanished.dat',
        ),
        isTrue,
      );
    });

    test('Archivo previamente activo eliminado justo antes de leerse por SFTP pasa a inactivo', () async {
      sftpServer.putFile(
        '/var/www/keep.txt',
        utf8.encode('mantener'),
        modifiedAt: DateTime.utc(2026, 6, 1, 10, 0),
      );
      sftpServer.putFile(
        '/var/www/ephemeral.log',
        utf8.encode('v1'),
        modifiedAt: DateTime.utc(2026, 6, 1, 10, 0),
      );

      final plan = await manager.createPlan(
        name: 'Logs Activos',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      final snap1 = await manager.runBackup(plan.id);
      expect(snap1.totalFiles, 2);

      // En el segundo backup, ephemeral.log cambia (pasa a leerse) pero desaparece con SftpStatusError(2)
      sftpServer.putFile(
        '/var/www/ephemeral.log',
        utf8.encode('v2 antes de rotar'),
        modifiedAt: DateTime.utc(2026, 6, 2, 10, 0),
      );
      sftpServer.openReadErrors['/var/www/ephemeral.log'] =
          SftpStatusError(SftpStatusCode.noSuchFile, 'No such file');

      final snap2 = await manager.runBackup(plan.id);
      expect(snap2.totalFiles, 1);
      expect(snap2.deletedFilesSincePrev, 1);

      final latestEvent = manager.events.first;
      expect(latestEvent.status, BackupEventStatus.warning);
      expect(latestEvent.errorDetail, contains('/var/www/ephemeral.log'));
    });

    test('Permiso denegado (code 3) omite el archivo con aviso; corte de conexión aborta con ruta', () async {
      sftpServer.putFile('/var/www/public.txt', utf8.encode('publico'));
      sftpServer.putFile('/var/www/root_only.key', utf8.encode('secreto'));
      sftpServer.openReadErrors['/var/www/root_only.key'] = SftpPathException(
        operation: 'abrir archivo',
        remotePath: '/var/www/root_only.key',
        statusCode: SftpStatusCode.permissionDenied,
        serverMessage: 'Permission denied',
      );

      final plan = await manager.createPlan(
        name: 'Permisos y Corte',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'www-data',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      final snap1 = await manager.runBackup(plan.id);
      expect(snap1.totalFiles, 1);
      expect(manager.events.first.status, BackupEventStatus.warning);
      expect(manager.events.first.errorDetail, contains('/var/www/root_only.key'));

      // Un corte real de conexión SFTP NO debe omitirse; debe fallar mostrando la ruta exacta
      sftpServer.openReadErrors.clear();
      sftpServer.putFile(
        '/var/www/big.sql',
        utf8.encode('SELECT 1;' * 100),
        modifiedAt: DateTime.utc(2026, 6, 3, 10, 0),
      );
      sftpServer.openReadErrors['/var/www/big.sql'] =
          const SocketException('Connection reset by peer');

      await expectLater(
        () => manager.runBackup(plan.id),
        throwsA(
          isA<BackupFileReadException>().having(
            (e) => e.toString(),
            'toString',
            allOf(contains('/var/www/big.sql'), contains('Connection reset by peer')),
          ),
        ),
      );
      expect(manager.planById(plan.id)!.lastError, contains('/var/www/big.sql'));
    });

    test('SftpRemoteEntry marca archivos especiales como no regulares', () {
      final sock = SftpRemoteEntry(
        path: '/var/www/php-fpm.sock',
        name: 'php-fpm.sock',
        isDirectory: false,
        isSymlink: false,
        isSpecialFile: true,
        size: 0,
        modifiedAt: DateTime.utc(2026, 6, 1),
      );
      expect(sock.isRegularFile, isFalse);
    });

    test('Respalda y restaura ficheros individuales SFTP respetando su ruta original', () async {
      sftpServer.putFile(
        '/var/spool/cron/crontabs/root',
        utf8.encode('0 3 * * * /usr/local/bin/backup.sh\n'),
        modifiedAt: DateTime.utc(2026, 6, 1, 8, 0),
        mode: 0x8180, // 0600
      );
      sftpServer.putFile(
        '/var/www/index.html',
        utf8.encode('<h1>Web</h1>'),
        modifiedAt: DateTime.utc(2026, 6, 1, 8, 0),
        mode: 0x81A4,
      );

      final plan = await manager.createPlan(
        name: 'Cron + Web SFTP',
        sourcePaths: ['/var/spool/cron/crontabs/root', '/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      // testSftpConnection debe aceptar ficheros individuales y carpetas juntos
      final testRes = await manager.testSftpConnection(
        config: plan.sftpSource!,
        checkPaths: ['/var/spool/cron/crontabs/root', '/var/www'],
        existingPlanId: plan.id,
      );
      expect(testRes.ok, isTrue);
      expect(
        testRes.verifiedPaths,
        containsAll(['/var/spool/cron/crontabs/root', '/var/www']),
      );

      // Si el fichero individual no tiene permiso de lectura, testSftpConnection lo detecta
      sftpServer.openReadErrors['/var/spool/cron/crontabs/root'] = SftpPathException(
        operation: 'abrir archivo',
        remotePath: '/var/spool/cron/crontabs/root',
        statusCode: SftpStatusCode.permissionDenied,
        serverMessage: 'Permission denied',
      );
      final deniedRes = await manager.testSftpConnection(
        config: plan.sftpSource!,
        checkPaths: ['/var/spool/cron/crontabs/root'],
        existingPlanId: plan.id,
      );
      expect(deniedRes.ok, isFalse);
      expect(deniedRes.missingPaths, ['/var/spool/cron/crontabs/root']);
      sftpServer.openReadErrors.clear();

      // 1) Backup FULL: incluye el fichero individual respetando `var/spool/cron/crontabs/root`
      final snap1 = await manager.runBackup(plan.id);
      expect(snap1.totalFiles, 2);
      expect(snap1.changedFiles, 2);
      expect(manager.events.first.status, BackupEventStatus.success);

      final loadedSnap1 = await manager.loadSnapshot(plan.id, snap1.id);
      final cronEntry = loadedSnap1.entries.firstWhere(
        (e) => e.relativePath == 'var/spool/cron/crontabs/root',
      );
      expect(cronEntry.sourceRoot, '/var/spool/cron/crontabs/root');
      expect(cronEntry.isFolder, isFalse);

      final auditEntries = await manager.loadAuditEntries(manager.events.first.id);
      expect(
        auditEntries.any(
          (e) =>
              e.action == AuditEntryAction.uploaded &&
              e.path == 'var/spool/cron/crontabs/root',
        ),
        isTrue,
      );

      // 2) Backup incremental sin cambios: no vuelve a subir el fichero individual
      final snap2 = await manager.runBackup(plan.id);
      expect(snap2.totalFiles, 2);
      expect(snap2.changedFiles, 0);
      expect(manager.events.first.status, BackupEventStatus.success);

      // 3) Restauración en carpeta local: conserva estructura `var/spool/cron/crontabs/root`
      final localRestoreDir = Directory(p.join(tempRoot.path, 'restored_single_file'));
      final localRes = await manager.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap1.id,
        targetDirectory: localRestoreDir.path,
        restoreToOriginalPaths: false,
      );
      expect(localRes.restoredFiles, 2);
      expect(
        await File(
          p.join(localRestoreDir.path, 'var', 'spool', 'cron', 'crontabs', 'root'),
        ).readAsString(),
        '0 3 * * * /usr/local/bin/backup.sh\n',
      );

      // 4) Borrar en el servidor SFTP y restaurar en ubicación original: vuelve a `/var/spool/cron/crontabs/root`
      sftpServer.remove('/var/spool/cron/crontabs/root');
      final origRes = await manager.restoreFromSnapshot(
        planId: plan.id,
        snapshotId: snap1.id,
        restoreToOriginalPaths: true,
        conflictPolicy: RestoreConflictPolicy.skipExisting,
      );
      expect(origRes.restoredFiles, 1);
      expect(origRes.skippedFiles, 1);
      expect(
        utf8.decode(sftpServer.nodes['/var/spool/cron/crontabs/root']!.bytes),
        '0 3 * * * /usr/local/bin/backup.sh\n',
      );
      expect(
        sftpServer.nodes['/var/spool/cron/crontabs/root']!.mode & 0x0FFF,
        0x180,
      );
    });

    test('Ruta remota SFTP inexistente marca Warning si hay otras válidas y Error si fallan todas', () async {
      sftpServer.putFile('/var/www/index.html', utf8.encode('<h1>OK</h1>'));

      // A) Una ruta válida + una inexistente -> debe completar con WARNING (nunca success)
      final partialPlan = await manager.createPlan(
        name: 'Parcial Con Aviso',
        sourcePaths: ['/var/www', '/var/spool/cron/crontabs/inexistente'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      final snap = await manager.runBackup(partialPlan.id);
      expect(snap.totalFiles, 1);
      final partialEvent = manager.events.firstWhere((e) => e.planId == partialPlan.id);
      expect(partialEvent.status, BackupEventStatus.warning);
      expect(partialEvent.errorDetail, contains('/var/spool/cron/crontabs/inexistente'));
      expect(manager.planById(partialPlan.id)!.lastStatus, contains('1 aviso'));

      // B) Todas las rutas inexistentes -> debe fallar (ERROR) en lugar de crear snapshot vacío OK
      final emptyPlan = await manager.createPlan(
        name: 'Todo Inexistente',
        sourcePaths: ['/var/spool/cron/crontabs/no-existe'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      await expectLater(
        () => manager.runBackup(emptyPlan.id),
        throwsA(
          isA<StateError>().having(
            (e) => e.toString(),
            'toString',
            contains('/var/spool/cron/crontabs/no-existe'),
          ),
        ),
      );
      final failedEvent = manager.events.firstWhere((e) => e.planId == emptyPlan.id);
      expect(failedEvent.status, BackupEventStatus.failed);
      expect(failedEvent.errorDetail, contains('/var/spool/cron/crontabs/no-existe'));
    });

    test('Marcar avisos/errores como revisados y descartar notificaciones persiste tras reinicio', () async {
      sftpServer.putFile('/var/www/ok.txt', utf8.encode('ok'));

      final partialPlan = await manager.createPlan(
        name: 'Plan Aviso',
        sourcePaths: ['/var/www', '/var/no-existe'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
      await manager.runBackup(partialPlan.id);

      final failPlan = await manager.createPlan(
        name: 'Plan Error',
        sourcePaths: ['/var/tampoco-existe'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
      await expectLater(() => manager.runBackup(failPlan.id), throwsA(isA<StateError>()));

      expect(manager.unreviewedErrorCount, 1);
      expect(manager.unreviewedWarningCount, 1);
      expect(manager.unreviewedAlertCount, 2);

      // Marcar solo el error como revisado
      final errEv = manager.events.firstWhere((e) => e.status == BackupEventStatus.failed);
      await manager.markEventReviewed(errEv.id);
      expect(manager.unreviewedErrorCount, 0);
      expect(manager.unreviewedWarningCount, 1);
      expect(manager.unreviewedAlertCount, 1);

      // Reiniciar BackupManager y comprobar que el estado revisado persiste en backups_config.json
      manager.dispose();
      manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => driveBackend,
        hostNameOverride: 'ubuntu-test',
        keyStore: keyStore,
        sftpConnector: sftpConnector,
        kdfIterationsOverride: 1000,
      );
      await manager.init();
      expect(manager.unreviewedErrorCount, 0);
      expect(manager.unreviewedWarningCount, 1);

      // Marcar todos los avisos restantes como revisados
      await manager.markAllAlertsReviewed();
      expect(manager.unreviewedAlertCount, 0);

      // Descartar un evento individual elimina solo ese evento
      final countBefore = manager.events.length;
      await manager.deleteEvent(errEv.id);
      expect(manager.events.length, countBefore - 1);
      expect(manager.events.any((e) => e.id == errEv.id), isFalse);
    });

    test('Cancelar un backup SFTP mientras escanea carpeta remota bloqueada detiene de inmediato', () async {
      sftpServer.putFile('/var/www/a.txt', utf8.encode('hola'));
      final startedScan = Completer<void>();
      final neverFinishingScan = Completer<void>();
      sftpServer.onBeforeListDirectory = (path) async {
        if (!startedScan.isCompleted) startedScan.complete();
        await neverFinishingScan.future;
      };

      final plan = await manager.createPlan(
        name: 'SFTP Escaneo Lento',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      final runFuture = manager.runBackup(plan.id);
      await startedScan.future;
      expect(manager.isRunning, isTrue);

      manager.cancelCurrentRun();
      await expectLater(runFuture, throwsA(isA<BackupCancelledException>()));
      expect(manager.isRunning, isFalse);
      expect(manager.planById(plan.id)!.lastError, isNull);
    });

    test('Opción ignoreVanishedFiles omite ficheros desaparecidos e inexistentes sin generar warning', () async {
      sftpServer.putFile('/var/www/keep.txt', utf8.encode('estable'));
      sftpServer.putFile('/var/www/temp_vanish.tmp', utf8.encode('desaparece'));

      sftpServer.onBeforeOpenRead = (path) {
        if (path == '/var/www/temp_vanish.tmp') {
          sftpServer.remove(path);
        }
      };

      final plan = await manager.createPlan(
        name: 'SFTP Ignorar Desaparecidos',
        sourcePaths: ['/var/www', '/var/spool/cron/crontabs/opcional_ausente'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
        excludePatterns: const [],
        ignoreVanishedFiles: true,
      );
      expect(plan.ignoreVanishedFiles, isTrue);

      final snap = await manager.runBackup(plan.id);
      expect(snap.totalFiles, 1);
      expect(manager.events.first.status, BackupEventStatus.success);
      expect(manager.unreviewedAlertCount, 0);

      // Comprobar que el log de auditoría sí deja constancia informativa sin ser warning
      final auditEntries = await manager.loadAuditEntries(manager.events.first.id);
      expect(
        auditEntries.any(
          (e) => e.action == AuditEntryAction.info && e.path == 'www/temp_vanish.tmp',
        ),
        isTrue,
      );
      expect(auditEntries.any((e) => e.action == AuditEntryAction.warning), isFalse);

      // Verificar persistencia de ignoreVanishedFiles tras reinicio
      manager.dispose();
      manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => driveBackend,
        hostNameOverride: 'ubuntu-test',
        keyStore: keyStore,
        sftpConnector: sftpConnector,
        kdfIterationsOverride: 1000,
      );
      await manager.init();
      expect(manager.planById(plan.id)!.ignoreVanishedFiles, isTrue);
    });

    test('runAllPlansSequentially ejecuta en orden de uno en uno, reporta estados y evita concurrencia', () async {
      sftpServer.putFile('/var/www/index.html', utf8.encode('<h1>1</h1>'));
      sftpServer.putFile('/var/spool/cron/crontabs/root', utf8.encode('0 * * * * true\n'));

      final p1 = await manager.createPlan(
        name: '1-Web',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
      final p2 = await manager.createPlan(
        name: '2-Fallido',
        sourcePaths: ['/var/no-existe-batch'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
      final p3 = await manager.createPlan(
        name: '3-Cron',
        sourcePaths: ['/var/spool/cron/crontabs/root'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );

      final runningOrder = <String>[];
      var maxSimultaneousRunning = 0;
      var sawRejectConcurrent = false;
      final holdFirst = Completer<void>();
      final firstEntered = Completer<void>();

      sftpServer.onBeforeListDirectory = (path) async {
        if (path == '/var/www' && !firstEntered.isCompleted) {
          firstEntered.complete();
          await holdFirst.future;
        }
      };

      void observer() {
        final b = manager.batchState;
        if (b == null) return;
        final running = b.items.where((i) => i.status == BatchPlanRunStatus.running).toList();
        if (running.length > maxSimultaneousRunning) {
          maxSimultaneousRunning = running.length;
        }
        if (running.length == 1 &&
            (runningOrder.isEmpty || runningOrder.last != running.single.planId)) {
          runningOrder.add(running.single.planId);
        }
      }

      manager.addListener(observer);
      try {
        final batchFuture = manager.runAllPlansSequentially();
        await firstEntered.future;

        // Intentar lanzar otro backup o lote mientras la cola está activa debe fallar
        try {
          await manager.runAllPlansSequentially();
        } on StateError {
          sawRejectConcurrent = true;
        }
        expect(sawRejectConcurrent, isTrue);
        expect(manager.batchItemForPlan(p1.id)!.status, BatchPlanRunStatus.running);
        expect(manager.batchItemForPlan(p2.id)!.status, BatchPlanRunStatus.pending);
        expect(manager.batchItemForPlan(p3.id)!.status, BatchPlanRunStatus.pending);

        holdFirst.complete();
        final res = await batchFuture;

        expect(res.active, isFalse);
        expect(maxSimultaneousRunning, 1);
        expect(runningOrder, [p1.id, p2.id, p3.id]);
        expect(res.completedCount, 2);
        expect(res.failedCount, 1);
        expect(res.itemForPlan(p1.id)!.status, BatchPlanRunStatus.completed);
        expect(res.itemForPlan(p2.id)!.status, BatchPlanRunStatus.failed);
        expect(res.itemForPlan(p3.id)!.status, BatchPlanRunStatus.completed);

        manager.dismissBatchSummary();
        expect(manager.batchState, isNull);
      } finally {
        manager.removeListener(observer);
      }
    });

    test('Comandos/scripts .sh pre y post en backup local se ejecutan y registran en Actividad', () async {
      final srcDir = Directory(p.join(tempRoot.path, 'local_hook_src'));
      final scriptsDir = Directory(p.join(tempRoot.path, 'scripts'));
      await srcDir.create(recursive: true);
      await scriptsDir.create(recursive: true);
      final markerFile = File(p.join(tempRoot.path, 'hook_trace.txt'));
      final generatedFile = File(p.join(srcDir.path, 'dump.sql'));

      // pre.sh SIN permisos +x (comprueba soporte automático vía /bin/sh)
      final preScript = File(p.join(scriptsDir.path, 'pre.sh'));
      await preScript.writeAsString(
        '#!/bin/sh\n'
        'echo "PRE:\$CUCUDRIVE_HOOK_PHASE" >> "${markerFile.path}"\n'
        'echo "SELECT 42;" > "${generatedFile.path}"\n',
      );

      // post.sh CON permisos +x
      final postScript = File(p.join(scriptsDir.path, 'post.sh'));
      await postScript.writeAsString(
        '#!/bin/sh\n'
        'echo "POST:\$CUCUDRIVE_BACKUP_STATUS" >> "${markerFile.path}"\n',
      );
      if (Platform.isLinux || Platform.isMacOS) {
        await Process.run('chmod', ['+x', postScript.path]);
      }

      final plan = await manager.createPlan(
        name: 'Local Con Scripts',
        sourcePaths: [srcDir.path],
        preBackupCommand: preScript.path,
        postBackupCommand: postScript.path,
      );

      final snap = await manager.runBackup(plan.id);
      // El archivo generado por pre.sh DEBE incluirse en el backup
      expect(snap.totalFiles, 1);

      final traceLines = (await markerFile.readAsLines()).map((l) => l.trim()).toList();
      expect(traceLines, ['PRE:pre', 'POST:success']);

      final ev = manager.events.firstWhere((e) => e.planId == plan.id);
      expect(ev.status, BackupEventStatus.success);
      expect(ev.summary, contains('Scripts OK'));

      final audit = await manager.loadAuditEntries(ev.id);
      expect(audit.any((e) => e.message.contains('Comando previo (local) completado')), isTrue);
      expect(audit.any((e) => e.message.contains('Comando posterior (local) completado')), isTrue);
    });

    test('Comandos pre y post por SSH remoto en backup SFTP (éxito, fallo pre, fallo post y reinicio tras error)', () async {
      sftpServer.putFile('/var/www/index.html', utf8.encode('<h1>base</h1>'));
      final logOrder = <String>[];

      sftpServer.onExecuteCommand = (cmd, env) async {
        logOrder.add(cmd);
        if (cmd == '/usr/local/bin/pre-dump.sh') {
          sftpServer.putFile('/var/www/db_dump.sql', utf8.encode('CREATE TABLE t(x INT);'));
          return BackupCommandResult(
            command: cmd,
            exitCode: 0,
            stdout: 'Servicio detenido y dump generado',
            stderr: '',
            durationMs: 12,
            isRemoteSsh: true,
          );
        }
        if (cmd == '/usr/local/bin/post-start.sh') {
          return BackupCommandResult(
            command: cmd,
            exitCode: 0,
            stdout: 'Servicio reiniciado (${env?['CUCUDRIVE_BACKUP_STATUS']})',
            stderr: '',
            durationMs: 8,
            isRemoteSsh: true,
          );
        }
        if (cmd == '/usr/local/bin/fail-pre.sh') {
          return BackupCommandResult(
            command: cmd,
            exitCode: 2,
            stdout: '',
            stderr: 'No se pudo detener el servicio',
            durationMs: 4,
            isRemoteSsh: true,
          );
        }
        if (cmd == '/usr/local/bin/fail-post.sh') {
          return BackupCommandResult(
            command: cmd,
            exitCode: 1,
            stdout: '',
            stderr: 'Fallo al reiniciar servicio',
            durationMs: 6,
            isRemoteSsh: true,
          );
        }
        return BackupCommandResult(
          command: cmd,
          exitCode: 0,
          stdout: '',
          stderr: '',
          durationMs: 1,
          isRemoteSsh: true,
        );
      };

      // A) Pre + Post SSH correctos -> incluye el dump recién creado
      final okPlan = await manager.createPlan(
        name: 'SFTP Con Hooks OK',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
        preBackupCommand: '/usr/local/bin/pre-dump.sh',
        postBackupCommand: '/usr/local/bin/post-start.sh',
      );
      final snap = await manager.runBackup(okPlan.id);
      expect(snap.totalFiles, 2); // index.html + db_dump.sql creado por pre-dump.sh
      expect(logOrder, ['/usr/local/bin/pre-dump.sh', '/usr/local/bin/post-start.sh']);
      expect(manager.events.first.status, BackupEventStatus.success);
      expect(manager.events.first.summary, contains('Scripts OK'));

      // B) Si falla el comando previo -> aborta el backup (failed) y NO ejecuta el posterior
      logOrder.clear();
      final failPrePlan = await manager.createPlan(
        name: 'SFTP Pre Fallido',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
        preBackupCommand: '/usr/local/bin/fail-pre.sh',
        postBackupCommand: '/usr/local/bin/post-start.sh',
      );
      await expectLater(() => manager.runBackup(failPrePlan.id), throwsA(isA<StateError>()));
      expect(logOrder, ['/usr/local/bin/fail-pre.sh']);
      expect(manager.events.first.status, BackupEventStatus.failed);
      expect(manager.events.first.errorDetail, contains('No se pudo detener el servicio'));

      // C) Si falla el comando posterior -> backup se guarda pero el evento queda en Warning
      logOrder.clear();
      final failPostPlan = await manager.createPlan(
        name: 'SFTP Post Fallido',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
        postBackupCommand: '/usr/local/bin/fail-post.sh',
      );
      await manager.runBackup(failPostPlan.id);
      expect(manager.events.first.status, BackupEventStatus.warning);
      expect(manager.events.first.errorDetail, contains('Fallo al reiniciar servicio'));

      // D) Si el backup falla tras un comando previo exitoso -> el posterior SE EJECUTA IGUAL
      logOrder.clear();
      final failBodyPlan = await manager.createPlan(
        name: 'SFTP Fallo Tras Pre',
        sourcePaths: ['/var/carpeta-inexistente'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
        preBackupCommand: '/usr/local/bin/pre-dump.sh',
        postBackupCommand: '/usr/local/bin/post-start.sh',
      );
      await expectLater(() => manager.runBackup(failBodyPlan.id), throwsA(isA<StateError>()));
      expect(logOrder, ['/usr/local/bin/pre-dump.sh', '/usr/local/bin/post-start.sh']);
    });
  });

  testWidgets('UI «Ejecutar todos los backups» muestra pendiente, en ejecución y completado', (tester) async {
    late Directory tempRoot;
    late AppState appState;
    late BackupManager manager;
    late _FakeSftpServer sftpServer;
    late BackupPlan planA;
    late BackupPlan planB;
    late Completer<void> startedA;
    late Completer<void> releaseA;

    await tester.runAsync(() async {
      startedA = Completer<void>();
      releaseA = Completer<void>();
      tempRoot = await Directory.systemTemp.createTemp('cucu_sftp_batch_ui_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
      final syncDir = Directory(p.join(tempRoot.path, 'sync'));
      await supportDir.create(recursive: true);
      await cloudDir.create(recursive: true);
      await syncDir.create(recursive: true);

      final driveBackend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      sftpServer = _FakeSftpServer();
      sftpServer.putFile('/var/a/f1.txt', utf8.encode('uno'));
      sftpServer.putFile('/var/b/f2.txt', utf8.encode('dos'));
      sftpServer.onBeforeListDirectory = (path) async {
        if (path == '/var/a' && !startedA.isCompleted) {
          startedA.complete();
          await releaseA.future;
        }
      };

      appState = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => driveBackend,
        hostNameOverride: 'ubuntu-test',
        keyStore: MemoryBackupKeyStore(available: true),
        sftpConnector: _FakeSftpConnector(sftpServer),
        kdfIterationsOverride: 1000,
      );
      await manager.init(enableScheduler: false);

      planA = await manager.createPlan(
        name: 'Plan A',
        sourcePaths: ['/var/a'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
      planB = await manager.createPlan(
        name: 'Plan B',
        sourcePaths: ['/var/b'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
    });

    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BackupsScreen(appState: appState, backupManager: manager),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('btn_run_all_backups')), findsOneWidget);
    expect(find.text('Ejecutar todos los backups'), findsOneWidget);

    // Lanzar la cola secuencial
    late Future<BackupBatchState> batchFuture;
    await tester.runAsync(() async {
      batchFuture = manager.runAllPlansSequentially();
      await startedA.future.timeout(const Duration(seconds: 5));
    });
    await tester.pump();

    // Plan A en ejecución, Plan B en cola pendiente, botón «Ejecutar todos» deshabilitado
    expect(find.byKey(const Key('backup_batch_status_card')), findsOneWidget);
    expect(find.byKey(Key('plan_running_badge_${planA.id}')), findsOneWidget);
    expect(find.byKey(Key('plan_batch_badge_${planB.id}')), findsOneWidget);
    expect(find.text('En cola · Pendiente'), findsOneWidget);
    final runAllBtn = tester.widget<FilledButton>(
      find.byKey(const Key('btn_run_all_backups')),
    );
    expect(runAllBtn.onPressed, isNull);

    // Liberar Plan A -> Plan B se ejecuta automáticamente y ambos terminan completados
    await tester.runAsync(() async {
      releaseA.complete();
      await batchFuture.timeout(const Duration(seconds: 10));
    });
    await tester.pumpAndSettle();

    expect(find.byKey(Key('batch_item_${planA.id}_completed')), findsOneWidget);
    expect(find.byKey(Key('batch_item_${planB.id}_completed')), findsOneWidget);

    await tester.runAsync(() async {
      manager.dispose();
      appState.dispose();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });
  });

  testWidgets('Identifica visualmente el plan en ejecución (FULL) y permite cancelarlo desde la UI', (tester) async {
    late Directory tempRoot;
    late AppState appState;
    late BackupManager manager;
    late _FakeSftpServer sftpServer;
    late BackupPlan webPlan;
    late BackupPlan dbPlan;
    late Completer<void> startedScan;
    late Completer<void> holdScan;

    await tester.runAsync(() async {
      startedScan = Completer<void>();
      holdScan = Completer<void>();
      tempRoot = await Directory.systemTemp.createTemp('cucu_sftp_ui_test_');
      final supportDir = Directory(p.join(tempRoot.path, 'support'));
      final cloudDir = Directory(p.join(tempRoot.path, 'cloud'));
      final syncDir = Directory(p.join(tempRoot.path, 'sync_ui'));
      await supportDir.create(recursive: true);
      await cloudDir.create(recursive: true);
      await syncDir.create(recursive: true);

      final driveBackend = SimulatedDriveBackend(cloudStorageDir: cloudDir);
      sftpServer = _FakeSftpServer();
      sftpServer.putFile('/var/www/index.html', utf8.encode('<h1>ok</h1>'));
      sftpServer.putFile('/var/db/dump.sql', utf8.encode('SELECT 1;'));
      sftpServer.onBeforeListDirectory = (path) async {
        if (!startedScan.isCompleted) startedScan.complete();
        await holdScan.future;
      };

      appState = AppState(supportDir: supportDir, defaultSyncDir: syncDir);
      await appState.init(enableBackgroundWatchers: false, useSimulatedForTests: true);

      manager = BackupManager(
        supportDir: supportDir,
        backendProvider: () => driveBackend,
        hostNameOverride: 'ubuntu-test',
        keyStore: MemoryBackupKeyStore(available: true),
        sftpConnector: _FakeSftpConnector(sftpServer),
        kdfIterationsOverride: 1000,
      );
      await manager.init(enableScheduler: false);

      webPlan = await manager.createPlan(
        name: 'Servidor Web',
        sourcePaths: ['/var/www'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
      dbPlan = await manager.createPlan(
        name: 'Base de Datos',
        sourcePaths: ['/var/db'],
        sftpSource: const SftpSourceConfig(
          host: 'vps.example.com',
          username: 'root',
          authType: SftpAuthType.sshKey,
          privateKeyPath: '/home/usuario/.ssh/id_rsa',
        ),
      );
    });

    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BackupsScreen(appState: appState, backupManager: manager),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Lanzar backup FULL sobre webPlan (se queda esperando en listDirectory)
    late Future<void> runFuture;
    await tester.runAsync(() async {
      runFuture = manager.runBackup(webPlan.id).then(
        (_) {
          if (!startedScan.isCompleted) {
            startedScan.completeError(StateError('runBackup terminó sin llamar a listDirectory'));
          }
        },
        onError: (Object e, StackTrace st) {
          if (e is! BackupCancelledException && !startedScan.isCompleted) {
            startedScan.completeError(e, st);
          }
        },
      );
      await startedScan.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw TimeoutException(
          'Timeout esperando listDirectory; isRunning=${manager.isRunning}, '
          'phase=${manager.progress?.phase}, lastError=${manager.lastGlobalError}',
        ),
      );
    });
    await tester.pump();

    // 1) webPlan muestra badge de estado y botón de actividad deshabilitado; dbPlan NO
    expect(find.byKey(Key('plan_running_badge_${webPlan.id}')), findsOneWidget);
    expect(find.text('Backup en curso · FULL'), findsOneWidget);
    expect(find.byKey(Key('plan_running_button_${webPlan.id}')), findsOneWidget);
    expect(find.text('Ejecutando FULL…'), findsOneWidget);
    expect(find.byKey(Key('plan_running_badge_${dbPlan.id}')), findsNothing);

    // 2) El botón «Nuevo plan de backup» permanece habilitado durante el backup
    final newPlanBtn = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Nuevo plan de backup'),
        matching: find.byType(FilledButton),
      ),
    );
    expect(newPlanBtn.onPressed, isNotNull);

    // 3) Cancelar desde el botón Cancelar de la barra de progreso detiene inmediatamente el escaneo
    await tester.tap(find.text('Cancelar'));
    await tester.pump();
    await tester.runAsync(() => runFuture.timeout(const Duration(seconds: 3)));
    if (!holdScan.isCompleted) holdScan.complete();
    await tester.pumpAndSettle();

    expect(manager.isRunning, isFalse);
    expect(find.byKey(Key('plan_running_badge_${webPlan.id}')), findsNothing);

    await tester.runAsync(() async {
      manager.dispose();
      appState.dispose();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });
  });
}
