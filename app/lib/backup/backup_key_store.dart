import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

/// Almacén seguro de claves derivadas AES-256 para planes de backup cifrados.
///
/// Nunca persiste contraseñas en texto plano ni en `backups_config.json`:
/// en escritorio Linux utiliza el llavero cifrado del usuario (GNOME Keyring / KWallet)
/// mediante `libsecret-1.so.0` (`org.freedesktop.secrets`).
abstract class BackupKeyStore {
  const BackupKeyStore();

  /// Indica si el llavero nativo del sistema está disponible en este equipo.
  bool get isAvailable;

  /// Guarda la clave derivada AES-256 (32 bytes) asociada al plan.
  Future<bool> saveKey({
    required String planId,
    required String label,
    required List<int> keyBytes,
  });

  /// Recupera la clave derivada AES-256 del llavero, o `null` si no existe.
  Future<List<int>?> readKey(String planId);

  /// Elimina la clave asociada al plan del llavero del sistema.
  Future<bool> deleteKey(String planId);

  /// Guarda un secreto UTF-8 arbitrario (p. ej. contraseña SFTP o passphrase SSH)
  /// identificado por [secretId] en el llavero cifrado del sistema.
  Future<bool> saveSecret({
    required String secretId,
    required String label,
    required String secretValue,
  });

  /// Lee un secreto UTF-8 previamente guardado bajo [secretId], o `null` si no existe.
  Future<String?> readSecret(String secretId);

  /// Elimina el secreto identificado por [secretId] del llavero del sistema.
  Future<bool> deleteSecret(String secretId);
}

/// Implementación vacía (usada en Android, plataformas sin llavero o tests sin mock explícito).
class NoopBackupKeyStore extends BackupKeyStore {
  const NoopBackupKeyStore();

  @override
  bool get isAvailable => false;

  @override
  Future<bool> saveKey({
    required String planId,
    required String label,
    required List<int> keyBytes,
  }) async =>
      false;

  @override
  Future<List<int>?> readKey(String planId) async => null;

  @override
  Future<bool> deleteKey(String planId) async => false;

  @override
  Future<bool> saveSecret({
    required String secretId,
    required String label,
    required String secretValue,
  }) async =>
      false;

  @override
  Future<String?> readSecret(String secretId) async => null;

  @override
  Future<bool> deleteSecret(String secretId) async => false;
}

/// Implementación en memoria para tests unitarios (sin tocar el llavero real del sistema).
class MemoryBackupKeyStore extends BackupKeyStore {
  MemoryBackupKeyStore({this.available = true});

  final bool available;
  final Map<String, List<int>> _keys = {};
  final Map<String, String> _secrets = {};

  int get count => _keys.length;
  int get secretCount => _secrets.length;

  @override
  bool get isAvailable => available;

  @override
  Future<bool> saveKey({
    required String planId,
    required String label,
    required List<int> keyBytes,
  }) async {
    if (!available) return false;
    _keys[planId] = List<int>.from(keyBytes);
    return true;
  }

  @override
  Future<List<int>?> readKey(String planId) async {
    if (!available) return null;
    final found = _keys[planId];
    return found == null ? null : List<int>.from(found);
  }

  @override
  Future<bool> deleteKey(String planId) async {
    if (!available) return false;
    return _keys.remove(planId) != null;
  }

  @override
  Future<bool> saveSecret({
    required String secretId,
    required String label,
    required String secretValue,
  }) async {
    if (!available) return false;
    _secrets[secretId] = secretValue;
    return true;
  }

  @override
  Future<String?> readSecret(String secretId) async {
    if (!available) return null;
    return _secrets[secretId];
  }

  @override
  Future<bool> deleteSecret(String secretId) async {
    if (!available) return false;
    return _secrets.remove(secretId) != null;
  }
}

// -----------------------------------------------------------------------------
// Typedefs FFI para libglib-2.0.so.0 + libsecret-1.so.0 (API no variádica)
// -----------------------------------------------------------------------------

typedef _GMallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr nBytes);
typedef _GMallocDart = ffi.Pointer<ffi.Uint8> Function(int nBytes);

typedef _GFreeNative = ffi.Void Function(ffi.Pointer<ffi.Void> mem);
typedef _GFreeDart = void Function(ffi.Pointer<ffi.Void> mem);

typedef _GErrorFreeNative = ffi.Void Function(ffi.Pointer<ffi.Void> err);
typedef _GErrorFreeDart = void Function(ffi.Pointer<ffi.Void> err);

typedef _GHashTableNewNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void> hashFunc,
  ffi.Pointer<ffi.Void> keyEqualFunc,
);
typedef _GHashTableNewDart = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Void> hashFunc,
  ffi.Pointer<ffi.Void> keyEqualFunc,
);

typedef _GHashTableInsertNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> hashTable,
  ffi.Pointer<ffi.Void> key,
  ffi.Pointer<ffi.Void> value,
);
typedef _GHashTableInsertDart = int Function(
  ffi.Pointer<ffi.Void> hashTable,
  ffi.Pointer<ffi.Void> key,
  ffi.Pointer<ffi.Void> value,
);

typedef _GHashTableUnrefNative = ffi.Void Function(ffi.Pointer<ffi.Void> hashTable);
typedef _GHashTableUnrefDart = void Function(ffi.Pointer<ffi.Void> hashTable);

typedef _SecretSchemaNewvNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Uint8> name,
  ffi.Int32 flags,
  ffi.Pointer<ffi.Void> attributeNamesAndTypes,
);
typedef _SecretSchemaNewvDart = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Uint8> name,
  int flags,
  ffi.Pointer<ffi.Void> attributeNamesAndTypes,
);

typedef _SecretSchemaUnrefNative = ffi.Void Function(ffi.Pointer<ffi.Void> schema);
typedef _SecretSchemaUnrefDart = void Function(ffi.Pointer<ffi.Void> schema);

typedef _SecretStorevSyncNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> schema,
  ffi.Pointer<ffi.Void> attributes,
  ffi.Pointer<ffi.Uint8> collection,
  ffi.Pointer<ffi.Uint8> label,
  ffi.Pointer<ffi.Uint8> password,
  ffi.Pointer<ffi.Void> cancellable,
  ffi.Pointer<ffi.Pointer<ffi.Void>> error,
);
typedef _SecretStorevSyncDart = int Function(
  ffi.Pointer<ffi.Void> schema,
  ffi.Pointer<ffi.Void> attributes,
  ffi.Pointer<ffi.Uint8> collection,
  ffi.Pointer<ffi.Uint8> label,
  ffi.Pointer<ffi.Uint8> password,
  ffi.Pointer<ffi.Void> cancellable,
  ffi.Pointer<ffi.Pointer<ffi.Void>> error,
);

typedef _SecretLookupvSyncNative = ffi.Pointer<ffi.Uint8> Function(
  ffi.Pointer<ffi.Void> schema,
  ffi.Pointer<ffi.Void> attributes,
  ffi.Pointer<ffi.Void> cancellable,
  ffi.Pointer<ffi.Pointer<ffi.Void>> error,
);
typedef _SecretLookupvSyncDart = ffi.Pointer<ffi.Uint8> Function(
  ffi.Pointer<ffi.Void> schema,
  ffi.Pointer<ffi.Void> attributes,
  ffi.Pointer<ffi.Void> cancellable,
  ffi.Pointer<ffi.Pointer<ffi.Void>> error,
);

typedef _SecretClearvSyncNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> schema,
  ffi.Pointer<ffi.Void> attributes,
  ffi.Pointer<ffi.Void> cancellable,
  ffi.Pointer<ffi.Pointer<ffi.Void>> error,
);
typedef _SecretClearvSyncDart = int Function(
  ffi.Pointer<ffi.Void> schema,
  ffi.Pointer<ffi.Void> attributes,
  ffi.Pointer<ffi.Void> cancellable,
  ffi.Pointer<ffi.Pointer<ffi.Void>> error,
);

typedef _SecretPasswordFreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8> password);
typedef _SecretPasswordFreeDart = void Function(ffi.Pointer<ffi.Uint8> password);

class _LibsecretBindings {
  _LibsecretBindings._({
    required this.gMalloc,
    required this.gFree,
    required this.gErrorFree,
    required this.gStrHashAddr,
    required this.gStrEqualAddr,
    required this.gHashTableNew,
    required this.gHashTableInsert,
    required this.gHashTableUnref,
    required this.secretSchemaNewv,
    required this.secretSchemaUnref,
    required this.secretStorevSync,
    required this.secretLookupvSync,
    required this.secretClearvSync,
    required this.secretPasswordFree,
  });

  final _GMallocDart gMalloc;
  final _GFreeDart gFree;
  final _GErrorFreeDart gErrorFree;
  final ffi.Pointer<ffi.Void> gStrHashAddr;
  final ffi.Pointer<ffi.Void> gStrEqualAddr;
  final _GHashTableNewDart gHashTableNew;
  final _GHashTableInsertDart gHashTableInsert;
  final _GHashTableUnrefDart gHashTableUnref;
  final _SecretSchemaNewvDart secretSchemaNewv;
  final _SecretSchemaUnrefDart secretSchemaUnref;
  final _SecretStorevSyncDart secretStorevSync;
  final _SecretLookupvSyncDart secretLookupvSync;
  final _SecretClearvSyncDart secretClearvSync;
  final _SecretPasswordFreeDart secretPasswordFree;

  static bool _attempted = false;
  static _LibsecretBindings? _instance;

  static _LibsecretBindings? tryLoad() {
    if (_attempted) return _instance;
    _attempted = true;
    if (!Platform.isLinux) return null;
    // Sin sesión D-Bus activa (ej. entornos headless/CI) no hay llavero disponible.
    if ((Platform.environment['DBUS_SESSION_BUS_ADDRESS'] ?? '').trim().isEmpty) {
      return null;
    }
    try {
      final glib = ffi.DynamicLibrary.open('libglib-2.0.so.0');
      final libsecret = ffi.DynamicLibrary.open('libsecret-1.so.0');
      _instance = _LibsecretBindings._(
        gMalloc: glib.lookupFunction<_GMallocNative, _GMallocDart>('g_malloc'),
        gFree: glib.lookupFunction<_GFreeNative, _GFreeDart>('g_free'),
        gErrorFree: glib.lookupFunction<_GErrorFreeNative, _GErrorFreeDart>('g_error_free'),
        gStrHashAddr: glib.lookup<ffi.Void>('g_str_hash'),
        gStrEqualAddr: glib.lookup<ffi.Void>('g_str_equal'),
        gHashTableNew: glib.lookupFunction<_GHashTableNewNative, _GHashTableNewDart>(
          'g_hash_table_new',
        ),
        gHashTableInsert: glib.lookupFunction<_GHashTableInsertNative, _GHashTableInsertDart>(
          'g_hash_table_insert',
        ),
        gHashTableUnref: glib.lookupFunction<_GHashTableUnrefNative, _GHashTableUnrefDart>(
          'g_hash_table_unref',
        ),
        secretSchemaNewv: libsecret.lookupFunction<_SecretSchemaNewvNative, _SecretSchemaNewvDart>(
          'secret_schema_newv',
        ),
        secretSchemaUnref:
            libsecret.lookupFunction<_SecretSchemaUnrefNative, _SecretSchemaUnrefDart>(
          'secret_schema_unref',
        ),
        secretStorevSync:
            libsecret.lookupFunction<_SecretStorevSyncNative, _SecretStorevSyncDart>(
          'secret_password_storev_sync',
        ),
        secretLookupvSync:
            libsecret.lookupFunction<_SecretLookupvSyncNative, _SecretLookupvSyncDart>(
          'secret_password_lookupv_sync',
        ),
        secretClearvSync:
            libsecret.lookupFunction<_SecretClearvSyncNative, _SecretClearvSyncDart>(
          'secret_password_clearv_sync',
        ),
        secretPasswordFree:
            libsecret.lookupFunction<_SecretPasswordFreeNative, _SecretPasswordFreeDart>(
          'secret_password_free',
        ),
      );
      return _instance;
    } catch (_) {
      return null;
    }
  }

  ffi.Pointer<ffi.Uint8> allocCString(String s) {
    final encoded = utf8.encode(s);
    final ptr = gMalloc(encoded.length + 1);
    final view = ptr.asTypedList(encoded.length + 1);
    view.setAll(0, encoded);
    view[encoded.length] = 0;
    return ptr;
  }

  String readCString(ffi.Pointer<ffi.Uint8> ptr) {
    var len = 0;
    while (ptr[len] != 0) {
      len++;
    }
    return utf8.decode(ptr.asTypedList(len));
  }
}

/// Almacén nativo de Linux apoyado en `libsecret-1.so.0` (GNOME Keyring y KWallet).
class LinuxLibsecretKeyStore extends BackupKeyStore {
  const LinuxLibsecretKeyStore._();

  static const LinuxLibsecretKeyStore instance = LinuxLibsecretKeyStore._();

  static const String _schemaName = 'com.cucudrive.backup.key';
  static const String _appAttrKey = 'application';
  static const String _appAttrVal = 'cucudrive';
  static const String _planAttrKey = 'plan_id';

  @override
  bool get isAvailable => _LibsecretBindings.tryLoad() != null;

  T _withSchemaAndAttrs<T>(
    _LibsecretBindings b,
    String planId,
    T Function(
      ffi.Pointer<ffi.Void> schema,
      ffi.Pointer<ffi.Void> attrs,
      ffi.Pointer<ffi.Pointer<ffi.Void>> errPtr,
    ) action,
  ) {
    final schemaNamePtr = b.allocCString(_schemaName);
    final kApp = b.allocCString(_appAttrKey);
    final kPlan = b.allocCString(_planAttrKey);
    final vApp = b.allocCString(_appAttrVal);
    final vPlan = b.allocCString(planId);
    final errSlot = b.gMalloc(ffi.sizeOf<ffi.Pointer<ffi.Void>>()).cast<ffi.Pointer<ffi.Void>>();
    errSlot.value = ffi.nullptr;

    final schemaHt = b.gHashTableNew(b.gStrHashAddr, b.gStrEqualAddr);
    final attrsHt = b.gHashTableNew(b.gStrHashAddr, b.gStrEqualAddr);
    ffi.Pointer<ffi.Void> schema = ffi.nullptr;

    try {
      // SECRET_SCHEMA_ATTRIBUTE_STRING == 0
      b.gHashTableInsert(schemaHt, kApp.cast(), ffi.nullptr);
      b.gHashTableInsert(schemaHt, kPlan.cast(), ffi.nullptr);
      schema = b.secretSchemaNewv(schemaNamePtr, 0, schemaHt);

      b.gHashTableInsert(attrsHt, kApp.cast(), vApp.cast());
      b.gHashTableInsert(attrsHt, kPlan.cast(), vPlan.cast());

      return action(schema, attrsHt, errSlot);
    } finally {
      if (errSlot.value != ffi.nullptr) {
        b.gErrorFree(errSlot.value);
      }
      if (schema != ffi.nullptr) {
        b.secretSchemaUnref(schema);
      }
      b.gHashTableUnref(attrsHt);
      b.gHashTableUnref(schemaHt);
      b.gFree(errSlot.cast());
      b.gFree(vPlan.cast());
      b.gFree(vApp.cast());
      b.gFree(kPlan.cast());
      b.gFree(kApp.cast());
      b.gFree(schemaNamePtr.cast());
    }
  }

  @override
  Future<bool> saveKey({
    required String planId,
    required String label,
    required List<int> keyBytes,
  }) async {
    final b = _LibsecretBindings.tryLoad();
    if (b == null) return false;
    try {
      final collectionPtr = b.allocCString('default');
      final labelPtr = b.allocCString(label);
      final secretPtr = b.allocCString(base64Encode(keyBytes));
      try {
        return _withSchemaAndAttrs<bool>(b, planId, (schema, attrs, errPtr) {
          final ok = b.secretStorevSync(
            schema,
            attrs,
            collectionPtr,
            labelPtr,
            secretPtr,
            ffi.nullptr,
            errPtr,
          );
          return ok != 0 && errPtr.value == ffi.nullptr;
        });
      } finally {
        // Sobrescribir en memoria antes de liberar
        final len = base64Encode(keyBytes).length;
        final view = secretPtr.asTypedList(len);
        for (var i = 0; i < view.length; i++) {
          view[i] = 0;
        }
        b.gFree(secretPtr.cast());
        b.gFree(labelPtr.cast());
        b.gFree(collectionPtr.cast());
      }
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<int>?> readKey(String planId) async {
    final b = _LibsecretBindings.tryLoad();
    if (b == null) return null;
    try {
      return _withSchemaAndAttrs<List<int>?>(b, planId, (schema, attrs, errPtr) {
        final secretPtr = b.secretLookupvSync(schema, attrs, ffi.nullptr, errPtr);
        if (secretPtr == ffi.nullptr || errPtr.value != ffi.nullptr) {
          if (secretPtr != ffi.nullptr) b.secretPasswordFree(secretPtr);
          return null;
        }
        try {
          final encoded = b.readCString(secretPtr).trim();
          if (encoded.isEmpty) return null;
          final bytes = base64Decode(encoded);
          return bytes.length == 32 ? bytes : null;
        } catch (_) {
          return null;
        } finally {
          b.secretPasswordFree(secretPtr);
        }
      });
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> deleteKey(String planId) async {
    final b = _LibsecretBindings.tryLoad();
    if (b == null) return false;
    try {
      return _withSchemaAndAttrs<bool>(b, planId, (schema, attrs, errPtr) {
        final ok = b.secretClearvSync(schema, attrs, ffi.nullptr, errPtr);
        return ok != 0 && errPtr.value == ffi.nullptr;
      });
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> saveSecret({
    required String secretId,
    required String label,
    required String secretValue,
  }) async {
    return saveKey(
      planId: secretId,
      label: label,
      keyBytes: utf8.encode(secretValue),
    );
  }

  @override
  Future<String?> readSecret(String secretId) async {
    final b = _LibsecretBindings.tryLoad();
    if (b == null) return null;
    try {
      return _withSchemaAndAttrs<String?>(b, secretId, (schema, attrs, errPtr) {
        final secretPtr = b.secretLookupvSync(schema, attrs, ffi.nullptr, errPtr);
        if (secretPtr == ffi.nullptr || errPtr.value != ffi.nullptr) {
          if (secretPtr != ffi.nullptr) b.secretPasswordFree(secretPtr);
          return null;
        }
        try {
          final encoded = b.readCString(secretPtr).trim();
          if (encoded.isEmpty) return null;
          final bytes = base64Decode(encoded);
          return utf8.decode(bytes);
        } catch (_) {
          return null;
        } finally {
          b.secretPasswordFree(secretPtr);
        }
      });
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> deleteSecret(String secretId) async {
    return deleteKey(secretId);
  }
}

/// Selecciona automáticamente el llavero apropiado para el entorno actual.
BackupKeyStore defaultBackupKeyStore() {
  if (Platform.environment['FLUTTER_TEST'] == 'true') {
    return const NoopBackupKeyStore();
  }
  if (Platform.isLinux) {
    return LinuxLibsecretKeyStore.instance;
  }
  return const NoopBackupKeyStore();
}
