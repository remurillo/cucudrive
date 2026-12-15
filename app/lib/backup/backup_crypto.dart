import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'native_aes_gcm.dart';

/// Excepción lanzada cuando la contraseña de cifrado del backup es incorrecta
/// o los datos cifrados han sido alterados.
class BackupDecryptionException implements Exception {
  const BackupDecryptionException([
    this.message = 'Contraseña de cifrado incorrecta o bloque de backup dañado.',
  ]);

  final String message;

  @override
  String toString() => message;
}

/// Motor criptográfico autenticado para backups cifrados en cliente:
/// - Derivación de clave: PBKDF2-HMAC-SHA256 (100.000 iteraciones, 256 bits)
/// - Cifrado autenticado por bloque: AES-256-GCM (nonce aleatorio de 12 B + MAC de 16 B)
class BackupCrypto {
  BackupCrypto._();

  static final AesGcm _aesGcm = AesGcm.with256bits();
  static const int _nonceLength = 12;
  static const int _macLength = 16;
  static const String _canaryPlaintext = 'CUCU_BACKUP_VERIFIER_V1';

  /// Genera una sal criptográfica aleatoria de 16 bytes en Base64.
  static String generateSaltBase64() {
    final rng = Random.secure();
    final bytes = Uint8List.fromList(List<int>.generate(16, (_) => rng.nextInt(256)));
    return base64Encode(bytes);
  }

  /// Deriva una clave AES-256 a partir de una contraseña y la sal del plan en un Isolate
  /// en segundo plano para no bloquear nunca la interfaz (100.000 iteraciones PBKDF2).
  static Future<SecretKey> deriveKey({
    required String password,
    required String saltBase64,
    int? iterationsOverride,
  }) async {
    final iterations = iterationsOverride ?? 100000;
    final rawKeyBytes = await Isolate.run(() async {
      final salt = base64Decode(saltBase64);
      final kdf = Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: iterations,
        bits: 256,
      );
      final derived = await kdf.deriveKeyFromPassword(
        password: password,
        nonce: salt,
      );
      return Uint8List.fromList(await derived.extractBytes());
    });
    return SecretKey(rawKeyBytes);
  }

  /// Crea un verificador cifrado para validar la contraseña al instante en futuras ejecuciones.
  static Future<String> createVerifier(SecretKey key) async {
    final encrypted = await encryptBytes(
      Uint8List.fromList(utf8.encode(_canaryPlaintext)),
      key,
    );
    return base64Encode(encrypted);
  }

  /// Verifica que la contraseña coincide con el verificador almacenado en el plan.
  static Future<SecretKey> deriveAndVerifyKey({
    required String password,
    required String saltBase64,
    required String verifierBase64,
    int? iterationsOverride,
  }) async {
    final key = await deriveKey(
      password: password,
      saltBase64: saltBase64,
      iterationsOverride: iterationsOverride,
    );
    try {
      final plain = await decryptBytes(base64Decode(verifierBase64), key);
      if (utf8.decode(plain) != _canaryPlaintext) {
        throw const BackupDecryptionException('La contraseña introducida no es correcta.');
      }
      return key;
    } on BackupDecryptionException {
      rethrow;
    } catch (_) {
      throw const BackupDecryptionException('La contraseña introducida no es correcta.');
    }
  }

  /// Verifica una clave AES-256 ya derivada (32 bytes, p. ej. recuperada del llavero del sistema)
  /// contra el verificador almacenado en el plan. Devuelve `null` si no coincide.
  static Future<SecretKey?> verifyDerivedKeyBytes({
    required List<int> keyBytes,
    required String verifierBase64,
  }) async {
    if (keyBytes.length != 32) return null;
    final key = SecretKey(List<int>.from(keyBytes));
    try {
      final plain = await decryptBytes(base64Decode(verifierBase64), key);
      if (utf8.decode(plain) != _canaryPlaintext) return null;
      return key;
    } catch (_) {
      return null;
    }
  }

  static final Random _secureRng = Random.secure();
  static final Expando<Uint8List> _cachedRawKeyBytes = Expando<Uint8List>('rawAesKey');

  static bool get isNativeAccelerated => NativeAes256Gcm.isAvailable;

  static Future<Uint8List> _extractKeyBytes(SecretKey key) async {
    final cached = _cachedRawKeyBytes[key];
    if (cached != null) return cached;
    final bytes = Uint8List.fromList(await key.extractBytes());
    _cachedRawKeyBytes[key] = bytes;
    return bytes;
  }

  static Uint8List _generateNonce() {
    final out = Uint8List(_nonceLength);
    for (var i = 0; i < _nonceLength; i++) {
      out[i] = _secureRng.nextInt(256);
    }
    return out;
  }

  /// Cifra un bloque en formato `[12 bytes nonce][ciphertext][16 bytes MAC]`.
  /// En Linux usa OpenSSL nativo (`libcrypto` con AES-NI); en otras plataformas usa Dart.
  static Future<Uint8List> encryptBytes(Uint8List plaintext, SecretKey key) async {
    final native = NativeAes256Gcm.instance;
    if (native != null) {
      final rawKey = await _extractKeyBytes(key);
      return native.encrypt(
        plaintext: plaintext,
        keyBytes: rawKey,
        nonce: _generateNonce(),
      );
    }
    return encryptBytesPureDart(plaintext, key);
  }

  /// Cifrado AES-256-GCM en Dart puro (respaldo multiplataforma y pruebas de interoperabilidad).
  static Future<Uint8List> encryptBytesPureDart(Uint8List plaintext, SecretKey key) async {
    final nonce = _aesGcm.newNonce();
    final box = await _aesGcm.encrypt(
      plaintext,
      secretKey: key,
      nonce: nonce,
    );
    final out = Uint8List(_nonceLength + box.cipherText.length + _macLength);
    out.setRange(0, _nonceLength, box.nonce);
    out.setRange(_nonceLength, _nonceLength + box.cipherText.length, box.cipherText);
    out.setRange(_nonceLength + box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  /// Descifra y autentica un bloque en formato `[12 bytes nonce][ciphertext][16 bytes MAC]`.
  static Future<Uint8List> decryptBytes(Uint8List payload, SecretKey key) async {
    if (payload.length < _nonceLength + _macLength) {
      throw const BackupDecryptionException('Bloque cifrado incompleto o corrupto.');
    }
    final native = NativeAes256Gcm.instance;
    if (native != null) {
      final rawKey = await _extractKeyBytes(key);
      final clear = native.decrypt(payload: payload, keyBytes: rawKey);
      if (clear == null) {
        throw const BackupDecryptionException(
          'Error de autenticación AES-256-GCM: contraseña incorrecta o datos modificados.',
        );
      }
      return clear;
    }
    return decryptBytesPureDart(payload, key);
  }

  /// Descifrado AES-256-GCM en Dart puro (respaldo multiplataforma y pruebas de interoperabilidad).
  static Future<Uint8List> decryptBytesPureDart(Uint8List payload, SecretKey key) async {
    if (payload.length < _nonceLength + _macLength) {
      throw const BackupDecryptionException('Bloque cifrado incompleto o corrupto.');
    }
    final nonce = payload.sublist(0, _nonceLength);
    final macStart = payload.length - _macLength;
    final cipherText = payload.sublist(_nonceLength, macStart);
    final macBytes = payload.sublist(macStart);
    try {
      final clear = await _aesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
        secretKey: key,
      );
      return Uint8List.fromList(clear);
    } on SecretBoxAuthenticationError {
      throw const BackupDecryptionException(
        'Error de autenticación AES-256-GCM: contraseña incorrecta o datos modificados.',
      );
    }
  }
}
