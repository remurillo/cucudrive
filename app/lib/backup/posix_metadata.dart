import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

// =============================================================================
// Typedefs FFI contra libc (Linux POSIX)
// =============================================================================

typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr size);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int size);

typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Void> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Void> ptr);

typedef _ChmodNative = ffi.Int32 Function(ffi.Pointer<ffi.Uint8> path, ffi.Uint32 mode);
typedef _ChmodDart = int Function(ffi.Pointer<ffi.Uint8> path, int mode);

typedef _LchownNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8> path,
  ffi.Uint32 uid,
  ffi.Uint32 gid,
);
typedef _LchownDart = int Function(ffi.Pointer<ffi.Uint8> path, int uid, int gid);

typedef _LinkNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8> oldPath,
  ffi.Pointer<ffi.Uint8> newPath,
);
typedef _LinkDart = int Function(ffi.Pointer<ffi.Uint8> oldPath, ffi.Pointer<ffi.Uint8> newPath);

typedef _LlistxattrNative = ffi.IntPtr Function(
  ffi.Pointer<ffi.Uint8> path,
  ffi.Pointer<ffi.Uint8> list,
  ffi.IntPtr size,
);
typedef _LlistxattrDart = int Function(
  ffi.Pointer<ffi.Uint8> path,
  ffi.Pointer<ffi.Uint8> list,
  int size,
);

typedef _LgetxattrNative = ffi.IntPtr Function(
  ffi.Pointer<ffi.Uint8> path,
  ffi.Pointer<ffi.Uint8> name,
  ffi.Pointer<ffi.Uint8> value,
  ffi.IntPtr size,
);
typedef _LgetxattrDart = int Function(
  ffi.Pointer<ffi.Uint8> path,
  ffi.Pointer<ffi.Uint8> name,
  ffi.Pointer<ffi.Uint8> value,
  int size,
);

typedef _LsetxattrNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8> path,
  ffi.Pointer<ffi.Uint8> name,
  ffi.Pointer<ffi.Uint8> value,
  ffi.IntPtr size,
  ffi.Int32 flags,
);
typedef _LsetxattrDart = int Function(
  ffi.Pointer<ffi.Uint8> path,
  ffi.Pointer<ffi.Uint8> name,
  ffi.Pointer<ffi.Uint8> value,
  int size,
  int flags,
);

typedef _StatxNative = ffi.Int32 Function(
  ffi.Int32 dirfd,
  ffi.Pointer<ffi.Uint8> pathname,
  ffi.Int32 flags,
  ffi.Uint32 mask,
  ffi.Pointer<ffi.Uint8> buf,
);
typedef _StatxDart = int Function(
  int dirfd,
  ffi.Pointer<ffi.Uint8> pathname,
  int flags,
  int mask,
  ffi.Pointer<ffi.Uint8> buf,
);

/// Información POSIX de un inodo obtenida sin seguir enlaces simbólicos (`statx` con `AT_SYMLINK_NOFOLLOW`).
class PosixStatInfo {
  const PosixStatInfo({
    required this.mode,
    required this.uid,
    required this.gid,
    required this.nlink,
    required this.inode,
    required this.devMajor,
    required this.devMinor,
    required this.size,
  });

  /// Bits completos de modo POSIX (tipo + permisos `07777`, incluyendo setuid/setgid/sticky).
  final int mode;
  final int uid;
  final int gid;
  final int nlink;
  final int inode;
  final int devMajor;
  final int devMinor;
  final int size;

  int get permissionBits => mode & 0x0FFF; // 07777 octal
  bool get isSymlink => (mode & 0xF000) == 0xA000; // S_IFLNK
  bool get isRegularFile => (mode & 0xF000) == 0x8000; // S_IFREG
  bool get isDirectory => (mode & 0xF000) == 0x4000; // S_IFDIR

  /// Clave única de inodo dentro del dispositivo para detectar hard links (`nlink > 1`).
  String get inodeKey => '$devMajor:$devMinor:$inode';
}

/// Metadatos POSIX capturados para una entrada de backup:
/// permisos, propietario, ACL POSIX (`system.posix_acl_*`) y atributos extendidos (`xattrs`).
class PosixFileMetadata {
  const PosixFileMetadata({
    this.statInfo,
    this.aclAccessBase64,
    this.aclDefaultBase64,
    this.xattrs = const {},
  });

  final PosixStatInfo? statInfo;

  /// ACL POSIX de acceso (`system.posix_acl_access`) codificada en Base64.
  final String? aclAccessBase64;

  /// ACL POSIX por defecto para directorios (`system.posix_acl_default`) codificada en Base64.
  final String? aclDefaultBase64;

  /// Otros atributos extendidos (`user.*`, etc.) como `nombre -> base64(valor)`.
  final Map<String, String> xattrs;

  bool get hasAcl =>
      (aclAccessBase64 != null && aclAccessBase64!.isNotEmpty) ||
      (aclDefaultBase64 != null && aclDefaultBase64!.isNotEmpty);
}

/// Resultado de aplicar metadatos POSIX durante una restauración (no fatal: devuelve avisos).
class PosixRestoreResult {
  const PosixRestoreResult({
    this.permissionsApplied = false,
    this.aclApplied = false,
    this.xattrsAppliedCount = 0,
    this.warnings = const [],
  });

  final bool permissionsApplied;
  final bool aclApplied;
  final int xattrsAppliedCount;
  final List<String> warnings;
}

/// Puente FFI contra `libc` en Linux para:
/// - Permisos POSIX (`statx`, `chmod`, `lchown`)
/// - ACL POSIX (`system.posix_acl_access` y `system.posix_acl_default` vía `lgetxattr`/`lsetxattr`)
/// - Atributos extendidos (`llistxattr`, `lgetxattr`, `lsetxattr`)
/// - Hard links (`link`) y detección de inodos compartidos (`stx_nlink > 1`)
/// - Espacio libre en disco para estimación de recuperación
class PosixMetadataBridge {
  PosixMetadataBridge._(
    this._malloc,
    this._free,
    this._chmod,
    this._lchown,
    this._link,
    this._llistxattr,
    this._lgetxattr,
    this._lsetxattr,
    this._statx,
  );

  static const String _aclAccessAttr = 'system.posix_acl_access';
  static const String _aclDefaultAttr = 'system.posix_acl_default';

  // Constantes UAPI del kernel Linux para `statx` (arquitectura independiente)
  static const int _atFdcwd = -100;
  static const int _atSymlinkNofollow = 0x100;
  static const int _statxBasicStats = 0x7ff;
  static const int _statxStructSize = 256;

  final _MallocDart _malloc;
  final _FreeDart _free;
  final _ChmodDart _chmod;
  final _LchownDart _lchown;
  final _LinkDart _link;
  final _LlistxattrDart _llistxattr;
  final _LgetxattrDart _lgetxattr;
  final _LsetxattrDart _lsetxattr;
  final _StatxDart? _statx;

  static PosixMetadataBridge? _instance;
  static bool _loadAttempted = false;

  /// Instancia compartida (o `null` fuera de Linux o si `libc` no está disponible).
  static PosixMetadataBridge? get instance {
    if (!_loadAttempted) {
      _loadAttempted = true;
      _instance = _tryLoad();
    }
    return _instance;
  }

  static bool get isSupported => instance != null;

  static PosixMetadataBridge? _tryLoad() {
    if (!Platform.isLinux) return null;
    try {
      final libc = ffi.DynamicLibrary.process();
      final malloc = libc.lookupFunction<_MallocNative, _MallocDart>('malloc');
      final free = libc.lookupFunction<_FreeNative, _FreeDart>('free');
      final chmod = libc.lookupFunction<_ChmodNative, _ChmodDart>('chmod');
      final lchown = libc.lookupFunction<_LchownNative, _LchownDart>('lchown');
      final link = libc.lookupFunction<_LinkNative, _LinkDart>('link');
      final llistxattr = libc.lookupFunction<_LlistxattrNative, _LlistxattrDart>('llistxattr');
      final lgetxattr = libc.lookupFunction<_LgetxattrNative, _LgetxattrDart>('lgetxattr');
      final lsetxattr = libc.lookupFunction<_LsetxattrNative, _LsetxattrDart>('lsetxattr');
      _StatxDart? statx;
      try {
        statx = libc.lookupFunction<_StatxNative, _StatxDart>('statx');
      } catch (_) {}
      return PosixMetadataBridge._(
        malloc,
        free,
        chmod,
        lchown,
        link,
        llistxattr,
        lgetxattr,
        lsetxattr,
        statx,
      );
    } catch (_) {
      return null;
    }
  }

  ffi.Pointer<ffi.Uint8> _allocCString(String s) {
    final encoded = utf8.encode(s);
    final ptr = _malloc(encoded.length + 1);
    final view = ptr.asTypedList(encoded.length + 1);
    view.setRange(0, encoded.length, encoded);
    view[encoded.length] = 0;
    return ptr;
  }

  /// Lee `statx` sin seguir symlinks (obtiene modo exacto, uid, gid, nlink, inodo y dispositivo).
  PosixStatInfo? lstat(String path) {
    final fn = _statx;
    if (fn == null) return null;
    final pathPtr = _allocCString(path);
    final buf = _malloc(_statxStructSize);
    try {
      final view = buf.asTypedList(_statxStructSize);
      view.fillRange(0, _statxStructSize, 0);
      final rc = fn(_atFdcwd, pathPtr, _atSymlinkNofollow, _statxBasicStats, buf);
      if (rc != 0) return null;
      final bd = ByteData.sublistView(view);
      final nlink = bd.getUint32(16, Endian.host);
      final uid = bd.getUint32(20, Endian.host);
      final gid = bd.getUint32(24, Endian.host);
      final mode = bd.getUint16(28, Endian.host);
      final ino = bd.getUint64(32, Endian.host);
      final size = bd.getUint64(40, Endian.host);
      final devMajor = bd.getUint32(136, Endian.host);
      final devMinor = bd.getUint32(140, Endian.host);
      return PosixStatInfo(
        mode: mode,
        uid: uid,
        gid: gid,
        nlink: nlink,
        inode: ino,
        devMajor: devMajor,
        devMinor: devMinor,
        size: size,
      );
    } finally {
      _free(pathPtr.cast());
      _free(buf.cast());
    }
  }

  /// Lee un atributo extendido concreto sin seguir symlinks.
  Uint8List? _readXattr(ffi.Pointer<ffi.Uint8> pathPtr, String name) {
    final namePtr = _allocCString(name);
    try {
      final size = _lgetxattr(pathPtr, namePtr, ffi.nullptr, 0);
      if (size < 0) return null;
      if (size == 0) return Uint8List(0);
      final valBuf = _malloc(size);
      try {
        final actual = _lgetxattr(pathPtr, namePtr, valBuf, size);
        if (actual < 0) return null;
        return Uint8List.fromList(valBuf.asTypedList(actual));
      } finally {
        _free(valBuf.cast());
      }
    } finally {
      _free(namePtr.cast());
    }
  }

  /// Captura los metadatos POSIX solicitados de una ruta (archivo, carpeta o symlink).
  PosixFileMetadata readMetadata(
    String path, {
    bool readPermissions = true,
    bool readAcl = true,
    bool readXattrs = true,
  }) {
    final statInfo = readPermissions ? lstat(path) : null;
    if (!readAcl && !readXattrs) {
      return PosixFileMetadata(statInfo: statInfo);
    }

    String? aclAccess;
    String? aclDefault;
    final xattrs = <String, String>{};

    final pathPtr = _allocCString(path);
    try {
      // Listar todos los nombres de atributos extendidos (separados por '\0')
      final listSize = _llistxattr(pathPtr, ffi.nullptr, 0);
      if (listSize > 0) {
        final listBuf = _malloc(listSize);
        try {
          final actual = _llistxattr(pathPtr, listBuf, listSize);
          if (actual > 0) {
            final raw = listBuf.asTypedList(actual);
            var start = 0;
            for (var i = 0; i < actual; i++) {
              if (raw[i] == 0) {
                if (i > start) {
                  final attrName = utf8.decode(raw.sublist(start, i), allowMalformed: true);
                  if (attrName == _aclAccessAttr) {
                    if (readAcl) {
                      final bytes = _readXattr(pathPtr, attrName);
                      if (bytes != null && bytes.isNotEmpty) {
                        aclAccess = base64Encode(bytes);
                      }
                    }
                  } else if (attrName == _aclDefaultAttr) {
                    if (readAcl) {
                      final bytes = _readXattr(pathPtr, attrName);
                      if (bytes != null && bytes.isNotEmpty) {
                        aclDefault = base64Encode(bytes);
                      }
                    }
                  } else if (readXattrs) {
                    // Omitir atributos efímeros/internos de SELinux si no son user.*, salvo lectura explícita
                    if (attrName.startsWith('user.') ||
                        attrName.startsWith('trusted.') ||
                        attrName.startsWith('security.capability')) {
                      final bytes = _readXattr(pathPtr, attrName);
                      if (bytes != null) {
                        xattrs[attrName] = base64Encode(bytes);
                      }
                    }
                  }
                }
                start = i + 1;
              }
            }
          }
        } finally {
          _free(listBuf.cast());
        }
      }
    } finally {
      _free(pathPtr.cast());
    }

    return PosixFileMetadata(
      statInfo: statInfo,
      aclAccessBase64: aclAccess,
      aclDefaultBase64: aclDefault,
      xattrs: xattrs,
    );
  }

  /// Aplica un atributo extendido concreto vía `lsetxattr`. Devuelve `true` si tuvo éxito.
  bool setXattr(String path, String name, Uint8List value) {
    final pathPtr = _allocCString(path);
    final namePtr = _allocCString(name);
    final valPtr = value.isEmpty ? _malloc(1) : _malloc(value.length);
    try {
      if (value.isNotEmpty) {
        valPtr.asTypedList(value.length).setRange(0, value.length, value);
      }
      final rc = _lsetxattr(pathPtr, namePtr, valPtr, value.length, 0);
      return rc == 0;
    } finally {
      _free(pathPtr.cast());
      _free(namePtr.cast());
      _free(valPtr.cast());
    }
  }

  /// Aplica `chmod(path, mode & 07777)`. Nunca debe llamarse sobre symlinks.
  bool chmod(String path, int mode) {
    final perm = mode & 0x0FFF;
    final pathPtr = _allocCString(path);
    try {
      return _chmod(pathPtr, perm) == 0;
    } finally {
      _free(pathPtr.cast());
    }
  }

  /// Aplica `lchown(path, uid, gid)` de forma best-effort (requiere privilegios si cambia de usuario).
  bool lchown(String path, int uid, int gid) {
    final pathPtr = _allocCString(path);
    try {
      return _lchown(pathPtr, uid, gid) == 0;
    } finally {
      _free(pathPtr.cast());
    }
  }

  /// Crea un enlace duro (`hard link`) de [newPath] apuntando al mismo inodo que [existingPath].
  bool createHardLink(String existingPath, String newPath) {
    final oldPtr = _allocCString(existingPath);
    final newPtr = _allocCString(newPath);
    try {
      return _link(oldPtr, newPtr) == 0;
    } finally {
      _free(oldPtr.cast());
      _free(newPtr.cast());
    }
  }

  /// Aplica permisos, ACL POSIX y atributos extendidos a un archivo/carpeta restaurado.
  PosixRestoreResult applyMetadata(
    String path, {
    required bool isSymlink,
    int mode = 0,
    int? uid,
    int? gid,
    String? aclAccessBase64,
    String? aclDefaultBase64,
    Map<String, String> xattrs = const {},
    bool restorePermissions = true,
    bool restoreAcl = true,
    bool restoreXattrs = true,
  }) {
    var permsApplied = false;
    var aclApplied = false;
    var xattrsApplied = 0;
    final warnings = <String>[];

    // 1. Propietario (best-effort antes de chmod para no perder setuid/setgid)
    if (restorePermissions && uid != null && gid != null) {
      lchown(path, uid, gid);
    }

    // 2. Permisos POSIX (nunca sobre symlinks: en Linux chmod sigue el destino)
    if (restorePermissions && !isSymlink && mode != 0) {
      if (chmod(path, mode)) {
        permsApplied = true;
      } else {
        warnings.add('No se pudieron aplicar permisos octal ${(mode & 0x0FFF).toRadixString(8)}');
      }
    }

    // 3. ACL POSIX (después de chmod, ya que chmod modifica la máscara ACL)
    if (restoreAcl && !isSymlink) {
      if (aclAccessBase64 != null && aclAccessBase64.isNotEmpty) {
        try {
          final raw = Uint8List.fromList(base64Decode(aclAccessBase64));
          if (setXattr(path, _aclAccessAttr, raw)) {
            aclApplied = true;
          } else {
            warnings.add('El sistema de archivos destino no aceptó ACL de acceso');
          }
        } catch (e) {
          warnings.add('ACL de acceso inválida: $e');
        }
      }
      if (aclDefaultBase64 != null && aclDefaultBase64.isNotEmpty) {
        try {
          final raw = Uint8List.fromList(base64Decode(aclDefaultBase64));
          if (setXattr(path, _aclDefaultAttr, raw)) {
            aclApplied = true;
          } else {
            warnings.add('El sistema de archivos destino no aceptó ACL por defecto');
          }
        } catch (e) {
          warnings.add('ACL por defecto inválida: $e');
        }
      }
    }

    // 4. Atributos extendidos (`xattrs`)
    if (restoreXattrs && xattrs.isNotEmpty) {
      for (final kv in xattrs.entries) {
        try {
          final raw = Uint8List.fromList(base64Decode(kv.value));
          if (setXattr(path, kv.key, raw)) {
            xattrsApplied++;
          } else {
            warnings.add('No se pudo restaurar xattr «${kv.key}»');
          }
        } catch (e) {
          warnings.add('xattr «${kv.key}» inválido: $e');
        }
      }
    }

    return PosixRestoreResult(
      permissionsApplied: permsApplied,
      aclApplied: aclApplied,
      xattrsAppliedCount: xattrsApplied,
      warnings: warnings,
    );
  }

  /// Consulta los bytes libres disponibles en el sistema de archivos donde reside [targetPath]
  /// (subiendo al ancestro más cercano existente si [targetPath] aún no existe).
  static Future<int?> getAvailableDiskBytes(String targetPath) async {
    if (!Platform.isLinux && !Platform.isMacOS) return null;
    try {
      var probe = Directory(targetPath);
      var guard = 0;
      while (!await probe.exists() && guard < 32) {
        final parent = probe.parent;
        if (parent.path == probe.path) break;
        probe = parent;
        guard++;
      }
      if (!await probe.exists()) return null;
      final res = await Process.run('df', ['-B1', '--output=avail', probe.path]);
      if (res.exitCode != 0) return null;
      final lines = (res.stdout as String)
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (lines.length < 2) return null;
      return int.tryParse(lines.last);
    } catch (_) {
      return null;
    }
  }

  /// Formatea un modo POSIX a notación legible (`0755` o `rwxr-xr-x`).
  static String formatModeOctal(int mode) {
    final perm = mode & 0x0FFF;
    return perm.toRadixString(8).padLeft(4, '0');
  }
}
