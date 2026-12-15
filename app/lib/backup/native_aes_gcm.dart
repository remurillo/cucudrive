import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

// Typedefs nativos de libc (malloc/free) y OpenSSL libcrypto EVP AES-256-GCM.
typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr size);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int size);

typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Void> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Void> ptr);

typedef _EvpCipherCtxNewNative = ffi.Pointer<ffi.Void> Function();
typedef _EvpCipherCtxNewDart = ffi.Pointer<ffi.Void> Function();

typedef _EvpCipherCtxFreeNative = ffi.Void Function(ffi.Pointer<ffi.Void> ctx);
typedef _EvpCipherCtxFreeDart = void Function(ffi.Pointer<ffi.Void> ctx);

typedef _EvpAes256GcmNative = ffi.Pointer<ffi.Void> Function();
typedef _EvpAes256GcmDart = ffi.Pointer<ffi.Void> Function();

typedef _EvpInitExNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> ctx,
  ffi.Pointer<ffi.Void> type,
  ffi.Pointer<ffi.Void> impl,
  ffi.Pointer<ffi.Uint8> key,
  ffi.Pointer<ffi.Uint8> iv,
);
typedef _EvpInitExDart = int Function(
  ffi.Pointer<ffi.Void> ctx,
  ffi.Pointer<ffi.Void> type,
  ffi.Pointer<ffi.Void> impl,
  ffi.Pointer<ffi.Uint8> key,
  ffi.Pointer<ffi.Uint8> iv,
);

typedef _EvpUpdateNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> ctx,
  ffi.Pointer<ffi.Uint8> out,
  ffi.Pointer<ffi.Int32> outl,
  ffi.Pointer<ffi.Uint8> input,
  ffi.Int32 inl,
);
typedef _EvpUpdateDart = int Function(
  ffi.Pointer<ffi.Void> ctx,
  ffi.Pointer<ffi.Uint8> out,
  ffi.Pointer<ffi.Int32> outl,
  ffi.Pointer<ffi.Uint8> input,
  int inl,
);

typedef _EvpFinalExNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> ctx,
  ffi.Pointer<ffi.Uint8> out,
  ffi.Pointer<ffi.Int32> outl,
);
typedef _EvpFinalExDart = int Function(
  ffi.Pointer<ffi.Void> ctx,
  ffi.Pointer<ffi.Uint8> out,
  ffi.Pointer<ffi.Int32> outl,
);

typedef _EvpCtrlNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> ctx,
  ffi.Int32 type,
  ffi.Int32 arg,
  ffi.Pointer<ffi.Void> ptr,
);
typedef _EvpCtrlDart = int Function(
  ffi.Pointer<ffi.Void> ctx,
  int type,
  int arg,
  ffi.Pointer<ffi.Void> ptr,
);

/// Aceleración nativa de AES-256-GCM mediante OpenSSL (`libcrypto.so.3` / `libcrypto.so`)
/// con soporte hardware AES-NI en Linux.
///
/// Usa exactamente el mismo formato de cable que `BackupCrypto`:
/// `[12 bytes nonce][ciphertext (len == plaintext.length)][16 bytes GCM MAC]`.
/// Si `libcrypto` no está disponible (p. ej. Android), [isAvailable] es `false` y
/// `BackupCrypto` utiliza automáticamente el motor Dart estándar.
class NativeAes256Gcm {
  NativeAes256Gcm._(
    this._malloc,
    this._free,
    this._ctxNew,
    this._ctxFree,
    this._cipher,
    this._encryptInitEx,
    this._encryptUpdate,
    this._encryptFinalEx,
    this._decryptInitEx,
    this._decryptUpdate,
    this._decryptFinalEx,
    this._ctxCtrl,
  );

  static const int _evpCtrlGcmSetIvLen = 0x9;
  static const int _evpCtrlGcmGetTag = 0x10;
  static const int _evpCtrlGcmSetTag = 0x11;
  static const int nonceLength = 12;
  static const int macLength = 16;

  final _MallocDart _malloc;
  final _FreeDart _free;
  final _EvpCipherCtxNewDart _ctxNew;
  final _EvpCipherCtxFreeDart _ctxFree;
  final ffi.Pointer<ffi.Void> _cipher;
  final _EvpInitExDart _encryptInitEx;
  final _EvpUpdateDart _encryptUpdate;
  final _EvpFinalExDart _encryptFinalEx;
  final _EvpInitExDart _decryptInitEx;
  final _EvpUpdateDart _decryptUpdate;
  final _EvpFinalExDart _decryptFinalEx;
  final _EvpCtrlDart _ctxCtrl;

  static bool _initialized = false;
  static NativeAes256Gcm? _instance;

  static NativeAes256Gcm? get instance {
    if (!_initialized) {
      _initialized = true;
      _instance = _tryLoad();
    }
    return _instance;
  }

  static bool get isAvailable => instance != null;

  static NativeAes256Gcm? _tryLoad() {
    if (!Platform.isLinux) return null;
    ffi.DynamicLibrary? lib;
    for (final name in const ['libcrypto.so.3', 'libcrypto.so.1.1', 'libcrypto.so']) {
      try {
        lib = ffi.DynamicLibrary.open(name);
        break;
      } catch (_) {}
    }
    if (lib == null) return null;

    try {
      final proc = ffi.DynamicLibrary.process();
      final mallocFn = proc.lookupFunction<_MallocNative, _MallocDart>('malloc');
      final freeFn = proc.lookupFunction<_FreeNative, _FreeDart>('free');

      final aes256Gcm = lib.lookupFunction<_EvpAes256GcmNative, _EvpAes256GcmDart>('EVP_aes_256_gcm');
      final loaded = NativeAes256Gcm._(
        mallocFn,
        freeFn,
        lib.lookupFunction<_EvpCipherCtxNewNative, _EvpCipherCtxNewDart>('EVP_CIPHER_CTX_new'),
        lib.lookupFunction<_EvpCipherCtxFreeNative, _EvpCipherCtxFreeDart>('EVP_CIPHER_CTX_free'),
        aes256Gcm(),
        lib.lookupFunction<_EvpInitExNative, _EvpInitExDart>('EVP_EncryptInit_ex'),
        lib.lookupFunction<_EvpUpdateNative, _EvpUpdateDart>('EVP_EncryptUpdate'),
        lib.lookupFunction<_EvpFinalExNative, _EvpFinalExDart>('EVP_EncryptFinal_ex'),
        lib.lookupFunction<_EvpInitExNative, _EvpInitExDart>('EVP_DecryptInit_ex'),
        lib.lookupFunction<_EvpUpdateNative, _EvpUpdateDart>('EVP_DecryptUpdate'),
        lib.lookupFunction<_EvpFinalExNative, _EvpFinalExDart>('EVP_DecryptFinal_ex'),
        lib.lookupFunction<_EvpCtrlNative, _EvpCtrlDart>('EVP_CIPHER_CTX_ctrl'),
      );
      if (loaded._cipher == ffi.nullptr) return null;
      return loaded;
    } catch (_) {
      return null;
    }
  }

  /// Cifra [plaintext] con [keyBytes] (32 B) y [nonce] (12 B) devolviendo
  /// `[12 B nonce][ciphertext][16 B GCM tag]`.
  Uint8List encrypt({
    required Uint8List plaintext,
    required Uint8List keyBytes,
    required Uint8List nonce,
    Uint8List? aad,
  }) {
    if (keyBytes.length != 32 || nonce.length != nonceLength) {
      throw ArgumentError('AES-256-GCM requiere clave de 32 B y nonce de 12 B.');
    }

    final inLen = plaintext.length;
    final aadLen = aad?.length ?? 0;
    final ctx = _ctxNew();
    if (ctx == ffi.nullptr) {
      throw StateError('No se pudo asignar EVP_CIPHER_CTX en OpenSSL.');
    }

    final keyPtr = _malloc(32);
    final ivPtr = _malloc(nonceLength);
    final tagPtr = _malloc(macLength);
    final outLenPtr = _malloc(4).cast<ffi.Int32>();
    final aadPtr = aadLen > 0 ? _malloc(aadLen) : ffi.nullptr;
    final inPtr = inLen > 0 ? _malloc(inLen) : ffi.nullptr;
    final outPtr = _malloc(inLen + 32);

    try {
      keyPtr.asTypedList(32).setAll(0, keyBytes);
      ivPtr.asTypedList(nonceLength).setAll(0, nonce);
      if (aadLen > 0) {
        aadPtr.asTypedList(aadLen).setAll(0, aad!);
      }
      if (inLen > 0) {
        inPtr.asTypedList(inLen).setAll(0, plaintext);
      }

      if (_encryptInitEx(ctx, _cipher, ffi.nullptr, ffi.nullptr, ffi.nullptr) != 1) {
        throw StateError('OpenSSL EVP_EncryptInit_ex (cipher) falló.');
      }
      if (_ctxCtrl(ctx, _evpCtrlGcmSetIvLen, nonceLength, ffi.nullptr) != 1) {
        throw StateError('OpenSSL EVP_CTRL_GCM_SET_IVLEN falló.');
      }
      if (_encryptInitEx(ctx, ffi.nullptr, ffi.nullptr, keyPtr, ivPtr) != 1) {
        throw StateError('OpenSSL EVP_EncryptInit_ex (key/iv) falló.');
      }
      if (aadLen > 0) {
        if (_encryptUpdate(ctx, ffi.nullptr, outLenPtr, aadPtr, aadLen) != 1) {
          throw StateError('OpenSSL EVP_EncryptUpdate (AAD) falló.');
        }
      }

      var totalOut = 0;
      if (inLen > 0) {
        if (_encryptUpdate(ctx, outPtr, outLenPtr, inPtr, inLen) != 1) {
          throw StateError('OpenSSL EVP_EncryptUpdate falló.');
        }
        totalOut += outLenPtr.value;
      }

      final finalOutPtr = ffi.Pointer<ffi.Uint8>.fromAddress(outPtr.address + totalOut);
      if (_encryptFinalEx(ctx, finalOutPtr, outLenPtr) != 1) {
        throw StateError('OpenSSL EVP_EncryptFinal_ex falló.');
      }
      totalOut += outLenPtr.value;

      if (_ctxCtrl(ctx, _evpCtrlGcmGetTag, macLength, tagPtr.cast<ffi.Void>()) != 1) {
        throw StateError('OpenSSL EVP_CTRL_GCM_GET_TAG falló.');
      }

      final result = Uint8List(nonceLength + totalOut + macLength);
      result.setRange(0, nonceLength, nonce);
      if (totalOut > 0) {
        result.setRange(nonceLength, nonceLength + totalOut, outPtr.asTypedList(totalOut));
      }
      result.setRange(nonceLength + totalOut, result.length, tagPtr.asTypedList(macLength));
      return result;
    } finally {
      _ctxFree(ctx);
      _free(keyPtr.cast());
      _free(ivPtr.cast());
      _free(tagPtr.cast());
      _free(outLenPtr.cast());
      if (aadPtr != ffi.nullptr) _free(aadPtr.cast());
      if (inPtr != ffi.nullptr) _free(inPtr.cast());
      _free(outPtr.cast());
    }
  }

  /// Descifra y verifica el tag GCM de [payload] (`[12 B nonce][ciphertext][16 B MAC]`).
  /// Devuelve `null` si falla la autenticación GCM (contraseña incorrecta o bloque manipulado).
  Uint8List? decrypt({
    required Uint8List payload,
    required Uint8List keyBytes,
    Uint8List? aad,
  }) {
    if (keyBytes.length != 32 || payload.length < nonceLength + macLength) {
      return null;
    }

    final cipherLen = payload.length - nonceLength - macLength;
    final aadLen = aad?.length ?? 0;
    final ctx = _ctxNew();
    if (ctx == ffi.nullptr) {
      throw StateError('No se pudo asignar EVP_CIPHER_CTX en OpenSSL.');
    }

    final keyPtr = _malloc(32);
    final ivPtr = _malloc(nonceLength);
    final tagPtr = _malloc(macLength);
    final outLenPtr = _malloc(4).cast<ffi.Int32>();
    final aadPtr = aadLen > 0 ? _malloc(aadLen) : ffi.nullptr;
    final inPtr = cipherLen > 0 ? _malloc(cipherLen) : ffi.nullptr;
    final outPtr = _malloc(cipherLen + 32);

    try {
      keyPtr.asTypedList(32).setAll(0, keyBytes);
      ivPtr.asTypedList(nonceLength).setRange(0, nonceLength, payload, 0);
      if (aadLen > 0) {
        aadPtr.asTypedList(aadLen).setAll(0, aad!);
      }
      if (cipherLen > 0) {
        inPtr.asTypedList(cipherLen).setRange(0, cipherLen, payload, nonceLength);
      }
      tagPtr.asTypedList(macLength).setRange(0, macLength, payload, nonceLength + cipherLen);

      if (_decryptInitEx(ctx, _cipher, ffi.nullptr, ffi.nullptr, ffi.nullptr) != 1) {
        return null;
      }
      if (_ctxCtrl(ctx, _evpCtrlGcmSetIvLen, nonceLength, ffi.nullptr) != 1) {
        return null;
      }
      if (_decryptInitEx(ctx, ffi.nullptr, ffi.nullptr, keyPtr, ivPtr) != 1) {
        return null;
      }
      if (aadLen > 0) {
        if (_decryptUpdate(ctx, ffi.nullptr, outLenPtr, aadPtr, aadLen) != 1) {
          return null;
        }
      }

      var totalOut = 0;
      if (cipherLen > 0) {
        if (_decryptUpdate(ctx, outPtr, outLenPtr, inPtr, cipherLen) != 1) {
          return null;
        }
        totalOut += outLenPtr.value;
      }

      if (_ctxCtrl(ctx, _evpCtrlGcmSetTag, macLength, tagPtr.cast<ffi.Void>()) != 1) {
        return null;
      }

      final finalOutPtr = ffi.Pointer<ffi.Uint8>.fromAddress(outPtr.address + totalOut);
      if (_decryptFinalEx(ctx, finalOutPtr, outLenPtr) != 1) {
        // Fallo de autenticación GCM (contraseña incorrecta o datos manipulados)
        return null;
      }
      totalOut += outLenPtr.value;

      final plain = Uint8List(totalOut);
      if (totalOut > 0) {
        plain.setRange(0, totalOut, outPtr.asTypedList(totalOut));
      }
      return plain;
    } finally {
      _ctxFree(ctx);
      _free(keyPtr.cast());
      _free(ivPtr.cast());
      _free(tagPtr.cast());
      _free(outLenPtr.cast());
      if (aadPtr != ffi.nullptr) _free(aadPtr.cast());
      if (inPtr != ffi.nullptr) _free(inPtr.cast());
      _free(outPtr.cast());
    }
  }
}
