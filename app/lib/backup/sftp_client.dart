import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

import 'backup_models.dart';

/// Entrada remota devuelta por una sesión SFTP (`lstat` o `listdir`).
class SftpRemoteEntry {
  const SftpRemoteEntry({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.isSymlink,
    required this.size,
    required this.modifiedAt,
    this.mode = 0,
    this.uid,
    this.gid,
    this.symlinkTarget,
    this.isSpecialFile = false,
  });

  final String path;
  final String name;
  final bool isDirectory;
  final bool isSymlink;
  final int size;
  final DateTime modifiedAt;
  final int mode;
  final int? uid;
  final int? gid;
  final String? symlinkTarget;
  final bool isSpecialFile;

  bool get isRegularFile => !isDirectory && !isSymlink && !isSpecialFile;
}

/// Excepción SFTP enriquecida con la operación y la ruta remota afectada.
class SftpPathException implements Exception {
  SftpPathException({
    required this.operation,
    required this.remotePath,
    required this.statusCode,
    required this.serverMessage,
    this.cause,
  });

  final String operation;
  final String remotePath;
  final int statusCode;
  final String serverMessage;
  final Object? cause;

  bool get isNotFound => statusCode == SftpStatusCode.noSuchFile;
  bool get isPermissionDenied => statusCode == SftpStatusCode.permissionDenied;

  @override
  String toString() =>
      'Error SFTP al $operation «$remotePath»: $serverMessage (code $statusCode)';
}

/// Indica si [error] corresponde a un archivo/ruta inexistente en SFTP (`code 2`).
bool isSftpNotFoundError(Object error) {
  if (error is SftpPathException) return error.isNotFound;
  if (error is SftpStatusError) return error.code == SftpStatusCode.noSuchFile;
  return false;
}

/// Indica si [error] corresponde a permiso denegado en SFTP (`code 3`).
bool isSftpPermissionDeniedError(Object error) {
  if (error is SftpPathException) return error.isPermissionDenied;
  if (error is SftpStatusError) return error.code == SftpStatusCode.permissionDenied;
  return false;
}

/// Excepción lanzada cuando la clave de host del servidor SFTP cambia respecto a la huella fijada.
class SftpHostKeyMismatchException implements Exception {
  SftpHostKeyMismatchException({
    required this.host,
    required this.expectedFingerprint,
    required this.actualFingerprint,
  });

  final String host;
  final String expectedFingerprint;
  final String actualFingerprint;

  @override
  String toString() =>
      'La huella SSH del servidor «$host» ha cambiado.\n'
      'Esperada: $expectedFingerprint\n'
      'Recibida: $actualFingerprint\n'
      'Por seguridad se abortó la conexión. Si reinstalaste el servidor, edita el plan y vuelve a probar la conexión.';
}

/// Excepción lanzada cuando falta una contraseña SFTP o la passphrase de una clave SSH cifrada.
class SftpAuthRequiredException implements Exception {
  SftpAuthRequiredException({
    required this.planId,
    required this.planName,
    required this.needsPassphrase,
    required this.message,
  });

  final String planId;
  final String planName;
  final bool needsPassphrase;
  final String message;

  @override
  String toString() => message;
}

/// Sesión SFTP activa y abstraída para facilitar tests unitarios sin servidor SSH real.
abstract class BackupSftpSession {
  /// Huella verificada del servidor durante el handshake (`<algoritmo> SHA256:...`).
  String? get serverHostFingerprint;

  /// Obtiene metadatos de [remotePath] sin seguir enlaces simbólicos (`lstat`).
  /// Devuelve `null` si la ruta no existe.
  Future<SftpRemoteEntry?> lstat(String remotePath);

  /// Lista las entradas directas de [remotePath] omitiendo `.` y `..`.
  Future<List<SftpRemoteEntry>> listDirectory(String remotePath);

  /// Lee el destino de un enlace simbólico remoto.
  Future<String> readlink(String remotePath);

  /// Abre un archivo remoto para lectura en streaming sin cargarlo entero en RAM.
  Stream<Uint8List> openRead(String remotePath);

  /// Crea [remotePath] y sus directorios padre si no existen.
  Future<void> mkdirRecursive(String remotePath);

  /// Escribe [data] en [remotePath] usando fichero temporal + rename atómico cuando sea posible.
  Future<void> writeStream(
    String remotePath,
    Stream<Uint8List> data, {
    int? mode,
    DateTime? modifiedAt,
    int? uid,
    int? gid,
  });

  /// Crea o reemplaza un enlace simbólico en [linkPath] apuntando a [targetPath].
  Future<void> createSymlink(String linkPath, String targetPath);

  /// Elimina un archivo o enlace remoto.
  Future<void> removeFile(String remotePath);

  /// Aplica permisos y fecha de modificación en [remotePath] (best-effort).
  Future<void> setMetadata(
    String remotePath, {
    int? mode,
    DateTime? modifiedAt,
    int? uid,
    int? gid,
  });

  /// Consulta bytes libres disponibles en el sistema de archivos remoto (`statvfs`), si está soportado.
  Future<int?> statVfsAvailableBytes(String remotePath);

  /// Ejecuta un comando o script `.sh` en el servidor remoto a través de la sesión SSH activa.
  Future<BackupCommandResult> executeCommand(
    String command, {
    Duration timeout = const Duration(minutes: 10),
    Map<String, String>? environment,
  });

  /// Cierra la sesión SFTP y el socket SSH subyacente.
  Future<void> close();
}

/// Factoría de conexiones SFTP inyectable en [BackupManager].
abstract class BackupSftpConnector {
  Future<BackupSftpSession> connect(
    SftpSourceConfig config, {
    String? password,
    String? passphrase,
    Duration timeout = const Duration(seconds: 20),
    bool allowUnpinnedHostKey = true,
  });
}

/// Detecta las claves privadas SSH habituales en `~/.ssh/` del usuario actual.
List<String> discoverDefaultSshKeyPaths() {
  final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  if (home == null || home.trim().isEmpty) return const [];
  const candidates = ['id_ed25519', 'id_rsa', 'id_ecdsa'];
  final found = <String>[];
  for (final name in candidates) {
    final full = p.join(home, '.ssh', name);
    try {
      if (File(full).existsSync()) {
        found.add(full);
      }
    } catch (_) {}
  }
  return found;
}

/// Implementación real en Dart puro basada en `dartssh2` (sin dependencias de CLI externos).
class DartSshSftpConnector implements BackupSshSftpConnectorBase, BackupSftpConnector {
  const DartSshSftpConnector();

  @override
  Future<BackupSftpSession> connect(
    SftpSourceConfig config, {
    String? password,
    String? passphrase,
    Duration timeout = const Duration(seconds: 20),
    bool allowUnpinnedHostKey = true,
  }) async {
    final host = config.host.trim();
    final username = config.username.trim();
    if (host.isEmpty) {
      throw ArgumentError('Debes indicar el host o dirección IP del servidor SFTP.');
    }
    if (username.isEmpty) {
      throw ArgumentError('Debes indicar el usuario SSH/SFTP.');
    }

    List<SSHKeyPair>? identities;
    if (config.authType == SftpAuthType.sshKey) {
      final keyPath = _resolvePrivateKeyPath(config.privateKeyPath);
      if (keyPath == null || keyPath.isEmpty) {
        throw StateError(
          'No se encontró ninguna clave privada SSH en ~/.ssh/ (id_ed25519 o id_rsa). '
          'Selecciona tu archivo id_rsa o cambia a autenticación por contraseña.',
        );
      }
      final keyFile = File(keyPath);
      if (!await keyFile.exists()) {
        throw StateError('No existe el archivo de clave privada SSH: $keyPath');
      }
      final pem = await keyFile.readAsString();
      try {
        identities = SSHKeyPair.fromPem(
          pem,
          (passphrase != null && passphrase.isNotEmpty) ? passphrase : null,
        );
      } catch (e) {
        final msg = '$e'.toLowerCase();
        if (msg.contains('passphrase') ||
            msg.contains('encrypted') ||
            msg.contains('cipher') ||
            msg.contains('decrypt') ||
            msg.contains('password')) {
          throw StateError(
            'La clave SSH «${p.basename(keyPath)}» está protegida con contraseña (passphrase) '
            'o la passphrase introducida es incorrecta.',
          );
        }
        throw StateError('No se pudo leer la clave privada SSH «$keyPath»: $e');
      }
    }

    final socket = await SSHSocket.connect(
      host,
      config.port,
      timeout: timeout,
    );

    String? observedFingerprint;
    SftpHostKeyMismatchException? mismatchError;

    try {
      var passwordAttempted = false;
      final client = SSHClient(
        socket,
        username: username,
        identities: identities,
        handshakeTimeout: timeout,
        authTimeout: timeout,
        keepAliveInterval: const Duration(seconds: 15),
        onVerifyHostKey: (type, fingerprintBytes) {
          final fpText = _formatHostKeyFingerprint(type, fingerprintBytes);
          observedFingerprint = fpText;
          final expected = config.hostKeyFingerprint?.trim();
          if (expected != null && expected.isNotEmpty) {
            if (expected != fpText) {
              mismatchError = SftpHostKeyMismatchException(
                host: host,
                expectedFingerprint: expected,
                actualFingerprint: fpText,
              );
              return false;
            }
            return true;
          }
          return allowUnpinnedHostKey;
        },
        onPasswordRequest: config.authType == SftpAuthType.password
            ? () {
                if (passwordAttempted) return null;
                passwordAttempted = true;
                return password;
              }
            : null,
        onUserInfoRequest: config.authType == SftpAuthType.password
            ? (req) {
                if (passwordAttempted || password == null) return null;
                passwordAttempted = true;
                return List<String>.filled(req.prompts.length, password);
              }
            : null,
      );

      try {
        await client.authenticated;
      } catch (e) {
        client.close();
        if (mismatchError != null) {
          throw mismatchError!;
        }
        if (config.authType == SftpAuthType.sshKey) {
          throw StateError(
            'Autenticación por clave SSH rechazada por $username@$host:${config.port}. '
            'Asegúrate de haber autorizado tu clave pública con: ${config.sshCopyIdCommand} '
            '(detalle: $e)',
          );
        }
        throw StateError(
          'Autenticación SSH rechazada para $username@$host:${config.port}. '
          'Verifica el usuario y la contraseña (detalle: $e)',
        );
      }

      final sftp = await client.sftp();
      return _DartSshSftpSession(
        client,
        sftp,
        serverHostFingerprint: observedFingerprint,
      );
    } catch (e) {
      try {
        socket.destroy();
      } catch (_) {}
      rethrow;
    }
  }

  static String? _resolvePrivateKeyPath(String? configured) {
    final raw = configured?.trim();
    if (raw != null && raw.isNotEmpty) {
      if (raw.startsWith('~/')) {
        final home = Platform.environment['HOME'];
        if (home != null && home.isNotEmpty) {
          return p.join(home, raw.substring(2));
        }
      }
      return raw;
    }
    final discovered = discoverDefaultSshKeyPaths();
    return discovered.isNotEmpty ? discovered.first : null;
  }

  static String _formatHostKeyFingerprint(String type, Uint8List fingerprintBytes) {
    // dartssh2 4.x pasa los bytes UTF-8 de "SHA256:<base64>" o bytes binarios según versión;
    // normalizamos de forma segura para que siempre sea legible y determinista.
    try {
      final asUtf8 = utf8.decode(fingerprintBytes);
      if (asUtf8.startsWith('SHA256:') || asUtf8.startsWith('MD5:')) {
        return '$type $asUtf8';
      }
    } catch (_) {}
    final hexParts = fingerprintBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':');
    return '$type $hexParts';
  }
}

/// Marcador interno para mantener extensibilidad sin romper imports.
abstract class BackupSshSftpConnectorBase {}

class _DartSshSftpSession implements BackupSftpSession {
  _DartSshSftpSession(
    this._client,
    this._sftp, {
    required this.serverHostFingerprint,
  });

  final SSHClient _client;
  final SftpClient _sftp;

  @override
  final String? serverHostFingerprint;

  bool _closed = false;

  /// Normaliza únicamente barras iniciales/duplicadas sin alterar espacios ni
  /// barras invertidas literales que formen parte de nombres de archivo POSIX reales.
  static String _prepareRemotePath(String rawPath) {
    if (rawPath.isEmpty) return '/';
    var s = rawPath.startsWith('/') ? rawPath : '/$rawPath';
    s = s.replaceAll(RegExp(r'/+'), '/');
    if (s.length > 1 && s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  static SftpRemoteEntry _entryFromAttrs(
    String remotePath,
    String name,
    SftpFileAttrs attrs, {
    String? symlinkTarget,
  }) {
    final isDir = attrs.isDirectory;
    final isLink = attrs.isSymbolicLink;
    final isSpecial = attrs.isSocket ||
        attrs.isPipe ||
        attrs.isBlockDevice ||
        attrs.isCharacterDevice ||
        attrs.isWhiteout;
    final mtimeSec = attrs.modifyTime ?? 0;
    final modifiedAt = mtimeSec > 0
        ? DateTime.fromMillisecondsSinceEpoch(mtimeSec * 1000, isUtc: true)
        : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    return SftpRemoteEntry(
      path: remotePath,
      name: name,
      isDirectory: isDir,
      isSymlink: isLink,
      size: attrs.size ?? 0,
      modifiedAt: modifiedAt,
      mode: attrs.mode?.value ?? 0,
      uid: attrs.userID,
      gid: attrs.groupID,
      symlinkTarget: symlinkTarget,
      isSpecialFile: isSpecial,
    );
  }

  @override
  Future<SftpRemoteEntry?> lstat(String remotePath) async {
    final norm = _prepareRemotePath(remotePath);
    try {
      final attrs = await _sftp.stat(norm, followLink: false);
      String? target;
      if (attrs.isSymbolicLink) {
        try {
          target = await _sftp.readlink(norm);
        } catch (_) {}
      }
      return _entryFromAttrs(norm, p.posix.basename(norm), attrs, symlinkTarget: target);
    } on SftpStatusError catch (e) {
      if (e.code == SftpStatusCode.noSuchFile) return null;
      throw SftpPathException(
        operation: 'consultar',
        remotePath: norm,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    }
  }

  @override
  Future<List<SftpRemoteEntry>> listDirectory(String remotePath) async {
    final norm = _prepareRemotePath(remotePath);
    final List<SftpName> names;
    try {
      names = await _sftp.listdir(norm);
    } on SftpStatusError catch (e) {
      throw SftpPathException(
        operation: 'listar carpeta',
        remotePath: norm,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    }
    final entries = <SftpRemoteEntry>[];
    for (final item in names) {
      final name = item.filename;
      if (name == '.' || name == '..') continue;
      final childPath = norm == '/' ? '/$name' : '$norm/$name';
      entries.add(_entryFromAttrs(childPath, name, item.attr));
    }
    entries.sort((a, b) => a.path.compareTo(b.path));
    return entries;
  }

  @override
  Future<String> readlink(String remotePath) async {
    final norm = _prepareRemotePath(remotePath);
    try {
      return await _sftp.readlink(norm);
    } on SftpStatusError catch (e) {
      throw SftpPathException(
        operation: 'leer enlace simbólico',
        remotePath: norm,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    }
  }

  @override
  Stream<Uint8List> openRead(String remotePath) async* {
    final norm = _prepareRemotePath(remotePath);
    final SftpFile file;
    try {
      file = await _sftp.open(norm, mode: SftpFileOpenMode.read);
    } on SftpStatusError catch (e) {
      throw SftpPathException(
        operation: 'abrir archivo',
        remotePath: norm,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    }
    try {
      await for (final chunk in file.read()) {
        yield chunk;
      }
    } on SftpStatusError catch (e) {
      throw SftpPathException(
        operation: 'leer archivo',
        remotePath: norm,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    } finally {
      try {
        await file.close();
      } catch (_) {}
    }
  }

  @override
  Future<void> mkdirRecursive(String remotePath) async {
    final norm = _prepareRemotePath(remotePath);
    if (norm == '/') return;

    final existing = await lstat(norm);
    if (existing != null && existing.isDirectory) return;

    final segments = norm.split('/').where((s) => s.isNotEmpty).toList();
    var current = '';
    for (final seg in segments) {
      current = '$current/$seg';
      final st = await lstat(current);
      if (st != null) {
        if (st.isDirectory) continue;
        throw StateError('La ruta remota «$current» ya existe y no es una carpeta.');
      }
      try {
        await _sftp.mkdir(current);
      } on SftpStatusError catch (e) {
        // Puede haberse creado en paralelo; verificamos con lstat.
        final verify = await lstat(current);
        if (verify == null || !verify.isDirectory) {
          throw SftpPathException(
            operation: 'crear carpeta',
            remotePath: current,
            statusCode: e.code,
            serverMessage: e.message,
            cause: e,
          );
        }
      }
    }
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
    final norm = _prepareRemotePath(remotePath);
    final parent = p.posix.dirname(norm);
    if (parent != '/' && parent != '.' && parent.isNotEmpty) {
      await mkdirRecursive(parent);
    }

    final tmpPath = '$norm.cucurestore';
    final SftpFile file;
    try {
      file = await _sftp.open(
        tmpPath,
        mode: SftpFileOpenMode.write | SftpFileOpenMode.create | SftpFileOpenMode.truncate,
      );
    } on SftpStatusError catch (e) {
      throw SftpPathException(
        operation: 'crear archivo temporal',
        remotePath: tmpPath,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    }
    var closedFile = false;
    try {
      final writer = file.write(data);
      await writer.done;
      await file.close();
      closedFile = true;

      // Reemplazo atómico (dartssh2 usa posix-rename@openssh.com si está disponible).
      // Si el servidor SFTP no soporta rename sobre destino existente, borramos destino y reintentamos.
      try {
        await _sftp.rename(tmpPath, norm);
      } on SftpStatusError {
        final existing = await lstat(norm);
        if (existing != null && !existing.isDirectory) {
          await _sftp.remove(norm);
        }
        await _sftp.rename(tmpPath, norm);
      }
    } on SftpStatusError catch (e) {
      if (!closedFile) {
        try {
          await file.close();
        } catch (_) {}
      }
      try {
        await _sftp.remove(tmpPath);
      } catch (_) {}
      throw SftpPathException(
        operation: 'escribir archivo',
        remotePath: norm,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    } catch (_) {
      if (!closedFile) {
        try {
          await file.close();
        } catch (_) {}
      }
      try {
        await _sftp.remove(tmpPath);
      } catch (_) {}
      rethrow;
    }

    await setMetadata(
      norm,
      mode: mode,
      modifiedAt: modifiedAt,
      uid: uid,
      gid: gid,
    );
  }

  @override
  Future<void> createSymlink(String linkPath, String targetPath) async {
    final normLink = _prepareRemotePath(linkPath);
    final parent = p.posix.dirname(normLink);
    if (parent != '/' && parent != '.' && parent.isNotEmpty) {
      await mkdirRecursive(parent);
    }
    final existing = await lstat(normLink);
    if (existing != null && !existing.isDirectory) {
      await _sftp.remove(normLink);
    }
    // En dartssh2: sftp.link(linkPath, targetPath) crea un symlink en targetPath que apunta a linkPath
    // (convención OpenSSH sftp-server).
    try {
      await _sftp.link(targetPath, normLink);
    } on SftpStatusError catch (e) {
      throw SftpPathException(
        operation: 'crear enlace simbólico',
        remotePath: normLink,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    }
  }

  @override
  Future<void> removeFile(String remotePath) async {
    final norm = _prepareRemotePath(remotePath);
    try {
      await _sftp.remove(norm);
    } on SftpStatusError catch (e) {
      throw SftpPathException(
        operation: 'eliminar archivo',
        remotePath: norm,
        statusCode: e.code,
        serverMessage: e.message,
        cause: e,
      );
    }
  }

  @override
  Future<void> setMetadata(
    String remotePath, {
    int? mode,
    DateTime? modifiedAt,
    int? uid,
    int? gid,
  }) async {
    final norm = _prepareRemotePath(remotePath);
    final permBits = mode != null ? (mode & 0x0FFF) : 0;
    final mtimeSec = modifiedAt != null ? (modifiedAt.toUtc().millisecondsSinceEpoch ~/ 1000) : null;

    if (permBits != 0 || mtimeSec != null) {
      try {
        await _sftp.setStat(
          norm,
          SftpFileAttrs(
            mode: permBits != 0 ? SftpFileMode.value(permBits) : null,
            accessTime: mtimeSec,
            modifyTime: mtimeSec,
          ),
        );
      } catch (_) {}
    }

    if (uid != null && gid != null) {
      try {
        await _sftp.setStat(
          norm,
          SftpFileAttrs(userID: uid, groupID: gid),
        );
      } catch (_) {
        // chown puede fallar si no somos root en el servidor; best-effort silencioso.
      }
    }
  }

  @override
  Future<int?> statVfsAvailableBytes(String remotePath) async {
    try {
      final vfs = await _sftp.statvfs(_prepareRemotePath(remotePath));
      final blockBytes = vfs.fundamentalBlockSize > 0 ? vfs.fundamentalBlockSize : vfs.blockSize;
      if (blockBytes <= 0) return null;
      return vfs.freeBlocksForNonRoot * blockBytes;
    } catch (_) {
      return null;
    }
  }

  static String _shellQuotePosix(String value) => "'${value.replaceAll("'", r"'\''")}'";

  /// Prepara el comando remoto para admitir tanto comandos directos como rutas a `.sh`
  /// (ejecutándolos directamente si tienen `+x` o mediante `/bin/sh` en caso contrario).
  static String _buildRemoteShellCommand(String rawCommand) {
    final trimmed = rawCommand.trim();
    final isSingleShPath =
        trimmed.endsWith('.sh') && !trimmed.contains(RegExp(r'''\s|[;&|<>`$()"']'''));
    if (isSingleShPath) {
      final q = _shellQuotePosix(trimmed);
      return 'if [ -x $q ]; then $q; else /bin/sh $q; fi';
    }
    return trimmed;
  }

  @override
  Future<BackupCommandResult> executeCommand(
    String command, {
    Duration timeout = const Duration(minutes: 10),
    Map<String, String>? environment,
  }) async {
    final trimmed = command.trim();
    final effectiveCmd = _buildRemoteShellCommand(trimmed);
    final sw = Stopwatch()..start();
    final res = await _client
        .runWithResult(
          effectiveCmd,
          environment: environment,
        )
        .timeout(timeout);
    sw.stop();
    return BackupCommandResult(
      command: trimmed,
      exitCode: res.exitCode ?? (res.exitSignal != null ? 128 : 0),
      stdout: utf8.decode(res.stdout, allowMalformed: true),
      stderr: utf8.decode(res.stderr, allowMalformed: true),
      durationMs: sw.elapsedMilliseconds,
      isRemoteSsh: true,
    );
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      _sftp.close();
    } catch (_) {}
    try {
      _client.close();
    } catch (_) {}
  }
}
