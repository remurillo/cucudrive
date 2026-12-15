import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import '../backup/native_aes_gcm.dart';

/// Excepción lanzada cuando la contraseña o clave de recuperación de la Bóveda es incorrecta
/// o un archivo/nombre cifrado ha sido manipulado o está corrupto.
class VaultCryptoException implements Exception {
  const VaultCryptoException([
    this.message = 'Contraseña de la Bóveda incorrecta o datos cifrados dañados.',
  ]);

  final String message;

  @override
  String toString() => message;
}

/// Clave maestra de 64 bytes de la Bóveda (32 B para contenido + 32 B para nombres).
/// Nunca se persiste en texto plano en la nube; vive solo en memoria mientras está desbloqueada
/// (y opcionalmente en el llavero seguro del sistema `libsecret` si el usuario lo activa).
class VaultMasterKey {
  VaultMasterKey(Uint8List rawBytes) : _rawBytes = Uint8List.fromList(rawBytes) {
    if (_rawBytes.length != totalLength) {
      throw ArgumentError('VaultMasterKey requiere exactamente $totalLength bytes.');
    }
  }

  static const int totalLength = 64;
  static const int subKeyLength = 32;

  final Uint8List _rawBytes;
  bool _disposed = false;

  bool get isDisposed => _disposed;

  Uint8List get rawBytes {
    _ensureActive();
    return Uint8List.fromList(_rawBytes);
  }

  Uint8List get contentKeyBytes {
    _ensureActive();
    return Uint8List.sublistView(_rawBytes, 0, subKeyLength);
  }

  Uint8List get nameKeyBytes {
    _ensureActive();
    return Uint8List.sublistView(_rawBytes, subKeyLength, totalLength);
  }

  void _ensureActive() {
    if (_disposed) {
      throw const VaultCryptoException('La Bóveda está bloqueada.');
    }
  }

  /// Borra de memoria los bytes de la clave maestra al bloquear la Bóveda.
  void zeroize() {
    if (_disposed) return;
    _rawBytes.fillRange(0, _rawBytes.length, 0);
    _disposed = true;
  }
}

/// Metadatos públicos de la Bóveda guardados en `.cucuvault.json` dentro de `CucuDrive Bóveda`.
/// No contiene ninguna clave en claro: solo sales y la Master Key envuelta por contraseña y por clave de recuperación.
class VaultManifest {
  const VaultManifest({
    required this.version,
    required this.kdf,
    required this.iterations,
    required this.chunkSize,
    required this.passwordSalt,
    required this.wrappedKeyByPassword,
    required this.recoverySalt,
    required this.wrappedKeyByRecovery,
    required this.createdAt,
    required this.updatedAt,
  });

  static const String fileName = 'cucuvault.json';
  static const int currentVersion = 1;
  static const String defaultKdf = 'pbkdf2-hmac-sha256';
  static const int defaultIterations = 200000;
  static const int defaultChunkSize = 4 * 1024 * 1024; // 4 MiB

  final int version;
  final String kdf;
  final int iterations;
  final int chunkSize;
  final String passwordSalt;
  final String wrappedKeyByPassword;
  final String recoverySalt;
  final String wrappedKeyByRecovery;
  final DateTime createdAt;
  final DateTime updatedAt;

  VaultManifest copyWith({
    String? passwordSalt,
    String? wrappedKeyByPassword,
    String? recoverySalt,
    String? wrappedKeyByRecovery,
    DateTime? updatedAt,
  }) =>
      VaultManifest(
        version: version,
        kdf: kdf,
        iterations: iterations,
        chunkSize: chunkSize,
        passwordSalt: passwordSalt ?? this.passwordSalt,
        wrappedKeyByPassword: wrappedKeyByPassword ?? this.wrappedKeyByPassword,
        recoverySalt: recoverySalt ?? this.recoverySalt,
        wrappedKeyByRecovery: wrappedKeyByRecovery ?? this.wrappedKeyByRecovery,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, dynamic> toJson() => {
        'version': version,
        'kdf': kdf,
        'iterations': iterations,
        'chunkSize': chunkSize,
        'passwordSalt': passwordSalt,
        'wrappedKeyByPassword': wrappedKeyByPassword,
        'recoverySalt': recoverySalt,
        'wrappedKeyByRecovery': wrappedKeyByRecovery,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'updatedAt': updatedAt.toUtc().toIso8601String(),
      };

  static VaultManifest fromJson(Map<String, dynamic> json) {
    final version = (json['version'] as num?)?.toInt() ?? 1;
    if (version != currentVersion) {
      throw VaultCryptoException('Versión de Bóveda no soportada: v$version.');
    }
    return VaultManifest(
      version: version,
      kdf: (json['kdf'] as String?) ?? defaultKdf,
      iterations: (json['iterations'] as num?)?.toInt() ?? defaultIterations,
      chunkSize: (json['chunkSize'] as num?)?.toInt() ?? defaultChunkSize,
      passwordSalt: (json['passwordSalt'] as String?) ?? '',
      wrappedKeyByPassword: (json['wrappedKeyByPassword'] as String?) ?? '',
      recoverySalt: (json['recoverySalt'] as String?) ?? '',
      wrappedKeyByRecovery: (json['wrappedKeyByRecovery'] as String?) ?? '',
      createdAt: DateTime.tryParse((json['createdAt'] as String?) ?? '')?.toUtc() ??
          DateTime.now().toUtc(),
      updatedAt: DateTime.tryParse((json['updatedAt'] as String?) ?? '')?.toUtc() ??
          DateTime.now().toUtc(),
    );
  }
}

class VaultFileCryptoResult {
  const VaultFileCryptoResult({
    required this.plainSize,
    required this.encryptedSize,
    required this.plainSha256,
  });

  final int plainSize;
  final int encryptedSize;
  final String plainSha256;
}

/// Motor criptográfico zero-knowledge para **CucuDrive Bóveda**:
/// - **Master Key** aleatoria de 64 B envuelta (Key Wrapping) tanto con la contraseña del usuario
///   como con una **Clave de recuperación** de 160 bits (permite cambiar contraseña sin re-cifrar).
/// - **Nombres de archivos y carpetas**: cifrado determinista SIV por carpeta padre
///   (`HMAC-SHA256` -> nonce 12 B + `AES-256-GCM` + Base64Url + `.cv`).
/// - **Contenidos en streaming**: cabecera fija de 36 B (`CUCV1\0\0\0` + chunkSize + plainSize + fileSalt)
///   + bloques de 4 MiB cifrados con `AES-256-GCM` (acelerado con `NativeAes256Gcm` en Linux) y AAD
///   vinculado a `(header || chunkIndex || isLastChunk)` para detectar cualquier manipulación o truncado.
class VaultCrypto {
  VaultCrypto._();

  static const List<int> fileMagic = [0x43, 0x55, 0x43, 0x56, 0x31, 0x00, 0x00, 0x00]; // CUCV1\0\0\0
  static const int headerLength = 36; // 8 magic + 4 chunkSize + 8 plainSize + 16 fileSalt
  static const int fileSaltLength = 16;
  static const int nonceLength = 12;
  static const int macLength = 16;
  static const int chunkOverhead = nonceLength + macLength; // 28 B
  static const String encryptedNameSuffix = '.cv';

  static const String _wrapPasswordAad = 'CUCV1:WRAP:PW';
  static const String _wrapRecoveryAad = 'CUCV1:WRAP:REC';
  static const String _recoveryAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

  static final Random _secureRng = Random.secure();
  static final AesGcm _dartAesGcm = AesGcm.with256bits();

  static bool get isNativeAccelerated => NativeAes256Gcm.isAvailable;

  static Uint8List _randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = _secureRng.nextInt(256);
    }
    return out;
  }

  /// Genera una clave de recuperación legible de 160 bits (`XXXX-XXXX-...`, 8 grupos de 4 caracteres).
  static String generateRecoveryKey() {
    final chars = <String>[];
    for (var i = 0; i < 32; i++) {
      chars.add(_recoveryAlphabet[_secureRng.nextInt(_recoveryAlphabet.length)]);
    }
    final groups = <String>[];
    for (var i = 0; i < 32; i += 4) {
      groups.add(chars.sublist(i, i + 4).join());
    }
    return groups.join('-');
  }

  /// Normaliza una clave de recuperación introducida por el usuario (ignora guiones, espacios y mayúsculas).
  static String normalizeRecoveryKey(String raw) {
    return raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  }

  /// Deriva una clave AES-256 (32 bytes) desde un secreto y una sal Base64 en un Isolate secundario.
  static Future<Uint8List> deriveKek({
    required String secret,
    required String saltBase64,
    required int iterations,
  }) async {
    return Isolate.run(() async {
      final salt = base64Decode(saltBase64);
      final kdf = Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: iterations,
        bits: 256,
      );
      final derived = await kdf.deriveKeyFromPassword(
        password: secret,
        nonce: salt,
      );
      return Uint8List.fromList(await derived.extractBytes());
    });
  }

  /// Crea una Bóveda nueva: genera la Master Key aleatoria, la clave de recuperación y el manifiesto `.cucuvault.json`.
  static Future<({VaultManifest manifest, VaultMasterKey masterKey, String recoveryKey})> createVault({
    required String password,
    int? iterationsOverride,
    int chunkSize = VaultManifest.defaultChunkSize,
  }) async {
    if (password.length < 6) {
      throw const VaultCryptoException('La contraseña de la Bóveda debe tener al menos 6 caracteres.');
    }
    final iterations = iterationsOverride ?? VaultManifest.defaultIterations;
    final masterRaw = _randomBytes(VaultMasterKey.totalLength);
    final masterKey = VaultMasterKey(masterRaw);
    final recoveryKey = generateRecoveryKey();

    final pwSalt = base64Encode(_randomBytes(16));
    final recSalt = base64Encode(_randomBytes(16));

    final pwKek = await deriveKek(secret: password, saltBase64: pwSalt, iterations: iterations);
    final recKek = await deriveKek(
      secret: normalizeRecoveryKey(recoveryKey),
      saltBase64: recSalt,
      iterations: iterations,
    );

    try {
      final wrappedByPw = await _aesGcmEncrypt(
        plaintext: masterRaw,
        keyBytes: pwKek,
        nonce: _randomBytes(nonceLength),
        aad: Uint8List.fromList(utf8.encode(_wrapPasswordAad)),
      );
      final wrappedByRec = await _aesGcmEncrypt(
        plaintext: masterRaw,
        keyBytes: recKek,
        nonce: _randomBytes(nonceLength),
        aad: Uint8List.fromList(utf8.encode(_wrapRecoveryAad)),
      );
      final now = DateTime.now().toUtc();
      final manifest = VaultManifest(
        version: VaultManifest.currentVersion,
        kdf: VaultManifest.defaultKdf,
        iterations: iterations,
        chunkSize: chunkSize,
        passwordSalt: pwSalt,
        wrappedKeyByPassword: base64Encode(wrappedByPw),
        recoverySalt: recSalt,
        wrappedKeyByRecovery: base64Encode(wrappedByRec),
        createdAt: now,
        updatedAt: now,
      );
      return (manifest: manifest, masterKey: masterKey, recoveryKey: recoveryKey);
    } finally {
      masterRaw.fillRange(0, masterRaw.length, 0);
      pwKek.fillRange(0, pwKek.length, 0);
      recKek.fillRange(0, recKek.length, 0);
    }
  }

  /// Desbloquea una Bóveda existente usando la contraseña del usuario.
  static Future<VaultMasterKey> unlockWithPassword({
    required VaultManifest manifest,
    required String password,
  }) async {
    final kek = await deriveKek(
      secret: password,
      saltBase64: manifest.passwordSalt,
      iterations: manifest.iterations,
    );
    try {
      final payload = base64Decode(manifest.wrappedKeyByPassword);
      final plain = await _aesGcmDecrypt(
        payload: Uint8List.fromList(payload),
        keyBytes: kek,
        aad: Uint8List.fromList(utf8.encode(_wrapPasswordAad)),
      );
      if (plain == null || plain.length != VaultMasterKey.totalLength) {
        throw const VaultCryptoException('La contraseña de la Bóveda no es correcta.');
      }
      final key = VaultMasterKey(plain);
      plain.fillRange(0, plain.length, 0);
      return key;
    } on VaultCryptoException {
      rethrow;
    } catch (_) {
      throw const VaultCryptoException('La contraseña de la Bóveda no es correcta.');
    } finally {
      kek.fillRange(0, kek.length, 0);
    }
  }

  /// Desbloquea una Bóveda existente usando la clave de recuperación.
  static Future<VaultMasterKey> unlockWithRecoveryKey({
    required VaultManifest manifest,
    required String recoveryKey,
  }) async {
    final normalized = normalizeRecoveryKey(recoveryKey);
    if (normalized.length < 16) {
      throw const VaultCryptoException('La clave de recuperación no es válida.');
    }
    final kek = await deriveKek(
      secret: normalized,
      saltBase64: manifest.recoverySalt,
      iterations: manifest.iterations,
    );
    try {
      final payload = base64Decode(manifest.wrappedKeyByRecovery);
      final plain = await _aesGcmDecrypt(
        payload: Uint8List.fromList(payload),
        keyBytes: kek,
        aad: Uint8List.fromList(utf8.encode(_wrapRecoveryAad)),
      );
      if (plain == null || plain.length != VaultMasterKey.totalLength) {
        throw const VaultCryptoException('La clave de recuperación no es correcta.');
      }
      final key = VaultMasterKey(plain);
      plain.fillRange(0, plain.length, 0);
      return key;
    } on VaultCryptoException {
      rethrow;
    } catch (_) {
      throw const VaultCryptoException('La clave de recuperación no es correcta.');
    } finally {
      kek.fillRange(0, kek.length, 0);
    }
  }

  /// Cambia la contraseña de la Bóveda re-envolviendo la Master Key (sin re-cifrar ningún archivo).
  static Future<VaultManifest> changePassword({
    required VaultManifest manifest,
    required VaultMasterKey masterKey,
    required String newPassword,
  }) async {
    if (newPassword.length < 6) {
      throw const VaultCryptoException('La nueva contraseña debe tener al menos 6 caracteres.');
    }
    final newSalt = base64Encode(_randomBytes(16));
    final kek = await deriveKek(
      secret: newPassword,
      saltBase64: newSalt,
      iterations: manifest.iterations,
    );
    final rawMaster = masterKey.rawBytes;
    try {
      final wrapped = await _aesGcmEncrypt(
        plaintext: rawMaster,
        keyBytes: kek,
        nonce: _randomBytes(nonceLength),
        aad: Uint8List.fromList(utf8.encode(_wrapPasswordAad)),
      );
      return manifest.copyWith(
        passwordSalt: newSalt,
        wrappedKeyByPassword: base64Encode(wrapped),
        updatedAt: DateTime.now().toUtc(),
      );
    } finally {
      rawMaster.fillRange(0, rawMaster.length, 0);
      kek.fillRange(0, kek.length, 0);
    }
  }

  // ===========================================================================
  // Cifrado determinista SIV de nombres de archivos y carpetas por segmento
  // Permite renombrar/mover carpetas con miles de archivos en 1 sola llamada atómica
  // sin corromper nunca los nombres de los hijos.
  // ===========================================================================

  static final Uint8List _segmentNameAad = Uint8List.fromList(utf8.encode('CUCV1:NAME:SEG'));

  static String _normalizeRelPath(String relPath) {
    return relPath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
  }

  static Uint8List _deriveSivNonce({
    required Uint8List nameKey,
    required Uint8List aad,
    required Uint8List plainNameBytes,
  }) {
    final hmac = crypto.Hmac(crypto.sha256, nameKey);
    final input = BytesBuilder(copy: false)
      ..add(aad)
      ..addByte(0)
      ..add(plainNameBytes);
    final digest = hmac.convert(input.takeBytes()).bytes;
    return Uint8List.fromList(digest.sublist(0, nonceLength));
  }

  /// Cifra el nombre de un archivo o carpeta con AES-256-GCM SIV (determinista y autenticado).
  static Future<String> encryptSegment({
    required VaultMasterKey masterKey,
    required String plainName,
  }) async {
    final nameKey = masterKey.nameKeyBytes;
    final plainBytes = Uint8List.fromList(utf8.encode(plainName));
    final nonce = _deriveSivNonce(
      nameKey: nameKey,
      aad: _segmentNameAad,
      plainNameBytes: plainBytes,
    );
    final encrypted = await _aesGcmEncrypt(
      plaintext: plainBytes,
      keyBytes: nameKey,
      nonce: nonce,
      aad: _segmentNameAad,
    );
    final encoded = base64Url.encode(encrypted).replaceAll('=', '');
    return '$encoded$encryptedNameSuffix';
  }

  /// Descifra un nombre cifrado `.cv`.
  /// Devuelve `null` si no es un nombre cifrado válido (p. ej. `.cucuvault.json` o archivo ajeno).
  static Future<String?> decryptSegment({
    required VaultMasterKey masterKey,
    required String encryptedName,
  }) async {
    if (!encryptedName.endsWith(encryptedNameSuffix)) return null;
    final body = encryptedName.substring(0, encryptedName.length - encryptedNameSuffix.length);
    if (body.isEmpty) return null;
    try {
      final padded = base64Url.normalize(body);
      final payload = Uint8List.fromList(base64Url.decode(padded));
      if (payload.length < nonceLength + macLength) return null;

      final nameKey = masterKey.nameKeyBytes;
      final plainBytes = await _aesGcmDecrypt(
        payload: payload,
        keyBytes: nameKey,
        aad: _segmentNameAad,
      );
      if (plainBytes == null) return null;

      // Verificación estricta SIV: el nonce debe coincidir exactamente con el HMAC del nombre descifrado
      final expectedNonce = _deriveSivNonce(
        nameKey: nameKey,
        aad: _segmentNameAad,
        plainNameBytes: plainBytes,
      );
      for (var i = 0; i < nonceLength; i++) {
        if (payload[i] != expectedNonce[i]) return null;
      }

      return utf8.decode(plainBytes);
    } catch (_) {
      return null;
    }
  }

  /// Cifra una ruta relativa completa segmento a segmento (`Finanzas/2026/factura.pdf` -> `abc.cv/def.cv/ghi.cv`).
  static Future<String> encryptRelativePath({
    required VaultMasterKey masterKey,
    required String plainRelPath,
  }) async {
    final clean = _normalizeRelPath(plainRelPath);
    if (clean.isEmpty) return '';
    final segments = clean.split('/').where((s) => s.isNotEmpty).toList();
    final encSegments = <String>[];
    for (final seg in segments) {
      encSegments.add(await encryptSegment(masterKey: masterKey, plainName: seg));
    }
    return encSegments.join('/');
  }

  /// Descifra una ruta relativa cifrada segmento a segmento. Devuelve `null` si algún segmento es inválido.
  static Future<String?> decryptRelativePath({
    required VaultMasterKey masterKey,
    required String encryptedRelPath,
  }) async {
    final clean = _normalizeRelPath(encryptedRelPath);
    if (clean.isEmpty) return '';
    final segments = clean.split('/').where((s) => s.isNotEmpty).toList();
    final plainSegments = <String>[];
    for (final seg in segments) {
      final dec = await decryptSegment(masterKey: masterKey, encryptedName: seg);
      if (dec == null) return null;
      plainSegments.add(dec);
    }
    return plainSegments.join('/');
  }

  // ===========================================================================
  // Cifrado y descifrado de archivos en streaming por bloques de 4 MiB
  // ===========================================================================

  /// Calcula el tamaño en claro exacto a partir del tamaño del archivo cifrado en Google Drive
  /// sin necesidad de descargar ni un solo byte.
  static int plainSizeFromEncryptedSize(
    int encryptedSize, {
    int chunkSize = VaultManifest.defaultChunkSize,
  }) {
    if (encryptedSize <= headerLength + chunkOverhead) return 0;
    final bodyLen = encryptedSize - headerLength;
    final encChunkMax = chunkSize + chunkOverhead;
    final numChunks = (bodyLen + encChunkMax - 1) ~/ encChunkMax;
    final plain = bodyLen - numChunks * chunkOverhead;
    return plain < 0 ? 0 : plain;
  }

  /// Calcula el tamaño cifrado exacto que ocupará en Drive un archivo de [plainSize] bytes.
  static int encryptedSizeFromPlainSize(
    int plainSize, {
    int chunkSize = VaultManifest.defaultChunkSize,
  }) {
    if (plainSize <= 0) return headerLength + chunkOverhead;
    final numChunks = (plainSize + chunkSize - 1) ~/ chunkSize;
    return headerLength + plainSize + numChunks * chunkOverhead;
  }

  static Uint8List _buildHeader({
    required int chunkSize,
    required int plainSize,
    required Uint8List fileSalt,
  }) {
    final header = Uint8List(headerLength);
    header.setRange(0, 8, fileMagic);
    final bd = ByteData.sublistView(header);
    bd.setUint32(8, chunkSize, Endian.big);
    bd.setUint64(12, plainSize, Endian.big);
    header.setRange(20, 36, fileSalt);
    return header;
  }

  static ({int chunkSize, int plainSize, Uint8List fileSalt}) _parseHeader(Uint8List header) {
    if (header.length < headerLength) {
      throw const VaultCryptoException('Cabecera de archivo cifrado incompleta.');
    }
    for (var i = 0; i < fileMagic.length; i++) {
      if (header[i] != fileMagic[i]) {
        throw const VaultCryptoException('Formato de archivo cifrado no reconocido.');
      }
    }
    final bd = ByteData.sublistView(header);
    final chunkSize = bd.getUint32(8, Endian.big);
    final plainSize = bd.getUint64(12, Endian.big);
    if (chunkSize < 4096 || chunkSize > 64 * 1024 * 1024) {
      throw VaultCryptoException('Tamaño de bloque inválido en cabecera cifrada: $chunkSize.');
    }
    final fileSalt = Uint8List.fromList(header.sublist(20, 36));
    return (chunkSize: chunkSize, plainSize: plainSize, fileSalt: fileSalt);
  }

  static Uint8List _deriveChunkNonce({
    required Uint8List contentKey,
    required Uint8List fileSalt,
    required int chunkIndex,
  }) {
    final idxBytes = Uint8List(8);
    ByteData.sublistView(idxBytes).setUint64(0, chunkIndex, Endian.big);
    final input = Uint8List(fileSaltLength + 8)
      ..setRange(0, fileSaltLength, fileSalt)
      ..setRange(fileSaltLength, fileSaltLength + 8, idxBytes);
    final digest = crypto.Hmac(crypto.sha256, contentKey).convert(input).bytes;
    return Uint8List.fromList(digest.sublist(0, nonceLength));
  }

  static Uint8List _buildChunkAad({
    required Uint8List headerBytes,
    required int chunkIndex,
    required bool isLastChunk,
  }) {
    final aad = Uint8List(headerLength + 9);
    aad.setRange(0, headerLength, headerBytes);
    ByteData.sublistView(aad).setUint64(headerLength, chunkIndex, Endian.big);
    aad[headerLength + 8] = isLastChunk ? 1 : 0;
    return aad;
  }

  /// Cifra [sourceFile] en streaming por bloques de [chunkSize] hacia [destFile],
  /// calculando al vuelo el SHA-256 del contenido original sin cargar el archivo entero en RAM.
  static Future<VaultFileCryptoResult> encryptFile({
    required File sourceFile,
    required File destFile,
    required VaultMasterKey masterKey,
    int chunkSize = VaultManifest.defaultChunkSize,
    void Function(int processedBytes, int totalBytes)? onProgress,
  }) async {
    final stat = await sourceFile.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw VaultCryptoException('No existe el archivo origen: ${sourceFile.path}');
    }
    final plainSize = stat.size;
    final contentKey = masterKey.contentKeyBytes;
    final fileSalt = _randomBytes(fileSaltLength);
    final header = _buildHeader(chunkSize: chunkSize, plainSize: plainSize, fileSalt: fileSalt);

    await destFile.parent.create(recursive: true);
    final rafIn = await sourceFile.open(mode: FileMode.read);
    final outSink = destFile.openWrite();
    final shaSink = _Sha256Accumulator();
    var encryptedBytesWritten = 0;

    try {
      outSink.add(header);
      encryptedBytesWritten += header.length;

      if (plainSize == 0) {
        final nonce = _deriveChunkNonce(
          contentKey: contentKey,
          fileSalt: fileSalt,
          chunkIndex: 0,
        );
        final aad = _buildChunkAad(headerBytes: header, chunkIndex: 0, isLastChunk: true);
        final encChunk = await _aesGcmEncrypt(
          plaintext: Uint8List(0),
          keyBytes: contentKey,
          nonce: nonce,
          aad: aad,
        );
        outSink.add(encChunk);
        encryptedBytesWritten += encChunk.length;
        onProgress?.call(0, 0);
      } else {
        var offset = 0;
        var chunkIndex = 0;
        while (offset < plainSize) {
          final remaining = plainSize - offset;
          final toRead = remaining < chunkSize ? remaining : chunkSize;
          final plainChunk = await rafIn.read(toRead);
          if (plainChunk.length != toRead) {
            throw const VaultCryptoException('El archivo cambió de tamaño durante el cifrado.');
          }
          shaSink.add(plainChunk);
          offset += plainChunk.length;
          final isLast = offset >= plainSize;

          final nonce = _deriveChunkNonce(
            contentKey: contentKey,
            fileSalt: fileSalt,
            chunkIndex: chunkIndex,
          );
          final aad = _buildChunkAad(
            headerBytes: header,
            chunkIndex: chunkIndex,
            isLastChunk: isLast,
          );
          final encChunk = await _aesGcmEncrypt(
            plaintext: plainChunk,
            keyBytes: contentKey,
            nonce: nonce,
            aad: aad,
          );
          outSink.add(encChunk);
          encryptedBytesWritten += encChunk.length;
          chunkIndex++;
          onProgress?.call(offset, plainSize);
        }
      }

      await outSink.flush();
      await outSink.close();
      return VaultFileCryptoResult(
        plainSize: plainSize,
        encryptedSize: encryptedBytesWritten,
        plainSha256: shaSink.finish(),
      );
    } catch (e) {
      try {
        await outSink.close();
      } catch (_) {}
      try {
        if (await destFile.exists()) await destFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      await rafIn.close();
    }
  }

  /// Descifra [sourceFile] en streaming hacia [destFile] verificando la autenticación GCM de
  /// cada bloque, el orden de bloques, la cabecera y el tamaño final exacto.
  static Future<VaultFileCryptoResult> decryptFile({
    required File sourceFile,
    required File destFile,
    required VaultMasterKey masterKey,
    void Function(int processedBytes, int totalBytes)? onProgress,
  }) async {
    final stat = await sourceFile.stat();
    if (stat.type != FileSystemEntityType.file || stat.size < headerLength + chunkOverhead) {
      throw const VaultCryptoException('Archivo cifrado inválido o truncado.');
    }
    final encryptedSize = stat.size;
    final contentKey = masterKey.contentKeyBytes;

    await destFile.parent.create(recursive: true);
    final tmpFile = File('${destFile.path}.cucudec.${DateTime.now().microsecondsSinceEpoch}');
    final rafIn = await sourceFile.open(mode: FileMode.read);
    final outSink = tmpFile.openWrite();
    final shaSink = _Sha256Accumulator();

    try {
      final header = await rafIn.read(headerLength);
      final parsed = _parseHeader(header);
      final chunkSize = parsed.chunkSize;
      final expectedPlainSize = parsed.plainSize;
      final fileSalt = parsed.fileSalt;
      final expectedEncSize = encryptedSizeFromPlainSize(expectedPlainSize, chunkSize: chunkSize);
      if (encryptedSize != expectedEncSize) {
        throw const VaultCryptoException(
          'El archivo cifrado tiene un tamaño incoherente (posible truncado o manipulación).',
        );
      }

      final numChunks = expectedPlainSize == 0
          ? 1
          : (expectedPlainSize + chunkSize - 1) ~/ chunkSize;
      var plainWritten = 0;

      for (var chunkIndex = 0; chunkIndex < numChunks; chunkIndex++) {
        final isLast = chunkIndex == numChunks - 1;
        final expectedChunkPlainLen = expectedPlainSize == 0
            ? 0
            : (isLast
                ? (expectedPlainSize - chunkIndex * chunkSize)
                : chunkSize);
        final expectedChunkEncLen = expectedChunkPlainLen + chunkOverhead;

        final encChunk = await rafIn.read(expectedChunkEncLen);
        if (encChunk.length != expectedChunkEncLen) {
          throw const VaultCryptoException('Bloque cifrado incompleto.');
        }

        final expectedNonce = _deriveChunkNonce(
          contentKey: contentKey,
          fileSalt: fileSalt,
          chunkIndex: chunkIndex,
        );
        for (var i = 0; i < nonceLength; i++) {
          if (encChunk[i] != expectedNonce[i]) {
            throw const VaultCryptoException('Nonce de bloque inválido o archivo manipulado.');
          }
        }

        final aad = _buildChunkAad(
          headerBytes: header,
          chunkIndex: chunkIndex,
          isLastChunk: isLast,
        );
        final plainChunk = await _aesGcmDecrypt(
          payload: encChunk,
          keyBytes: contentKey,
          aad: aad,
        );
        if (plainChunk == null || plainChunk.length != expectedChunkPlainLen) {
          throw const VaultCryptoException(
            'Error de autenticación al descifrar bloque (contraseña incorrecta o archivo manipulado).',
          );
        }

        if (plainChunk.isNotEmpty) {
          shaSink.add(plainChunk);
          outSink.add(plainChunk);
          plainWritten += plainChunk.length;
        }
        onProgress?.call(plainWritten, expectedPlainSize);
      }

      if (plainWritten != expectedPlainSize) {
        throw const VaultCryptoException('Tamaño descifrado distinto del declarado en cabecera.');
      }

      await outSink.flush();
      await outSink.close();
      if (await destFile.exists()) {
        await destFile.delete();
      }
      await tmpFile.rename(destFile.path);
      return VaultFileCryptoResult(
        plainSize: plainWritten,
        encryptedSize: encryptedSize,
        plainSha256: shaSink.finish(),
      );
    } catch (_) {
      try {
        await outSink.close();
      } catch (_) {}
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
      rethrow;
    } finally {
      await rafIn.close();
    }
  }

  /// Calcula el SHA-256 de un archivo local en streaming.
  static Future<String> sha256File(File file) async {
    final acc = _Sha256Accumulator();
    await for (final chunk in file.openRead()) {
      acc.add(chunk);
    }
    return acc.finish();
  }

  // ===========================================================================
  // Primitivas AES-256-GCM (NativeAes256Gcm OpenSSL con fallback Dart)
  // ===========================================================================

  static Future<Uint8List> _aesGcmEncrypt({
    required Uint8List plaintext,
    required Uint8List keyBytes,
    required Uint8List nonce,
    Uint8List? aad,
  }) async {
    final native = NativeAes256Gcm.instance;
    if (native != null) {
      return native.encrypt(
        plaintext: plaintext,
        keyBytes: keyBytes,
        nonce: nonce,
        aad: aad,
      );
    }
    final box = await _dartAesGcm.encrypt(
      plaintext,
      secretKey: SecretKey(keyBytes),
      nonce: nonce,
      aad: aad ?? const <int>[],
    );
    final out = Uint8List(nonceLength + box.cipherText.length + macLength);
    out.setRange(0, nonceLength, box.nonce);
    out.setRange(nonceLength, nonceLength + box.cipherText.length, box.cipherText);
    out.setRange(nonceLength + box.cipherText.length, out.length, box.mac.bytes);
    return out;
  }

  static Future<Uint8List?> _aesGcmDecrypt({
    required Uint8List payload,
    required Uint8List keyBytes,
    Uint8List? aad,
  }) async {
    if (payload.length < nonceLength + macLength) return null;
    final native = NativeAes256Gcm.instance;
    if (native != null) {
      return native.decrypt(
        payload: payload,
        keyBytes: keyBytes,
        aad: aad,
      );
    }
    try {
      final nonce = payload.sublist(0, nonceLength);
      final macOffset = payload.length - macLength;
      final cipherText = payload.sublist(nonceLength, macOffset);
      final mac = Mac(payload.sublist(macOffset));
      final plain = await _dartAesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: mac),
        secretKey: SecretKey(keyBytes),
        aad: aad ?? const <int>[],
      );
      return Uint8List.fromList(plain);
    } catch (_) {
      return null;
    }
  }
}

class _Sha256Accumulator {
  _Sha256Accumulator() {
    _sink = crypto.sha256.startChunkedConversion(_CaptureSink((d) => _digest = d));
  }

  late final ByteConversionSink _sink;
  crypto.Digest? _digest;

  void add(List<int> bytes) => _sink.add(bytes);

  String finish() {
    _sink.close();
    return _digest!.toString();
  }
}

class _CaptureSink implements Sink<crypto.Digest> {
  _CaptureSink(this._onDigest);
  final void Function(crypto.Digest) _onDigest;

  @override
  void add(crypto.Digest data) => _onDigest(data);

  @override
  void close() {}
}
