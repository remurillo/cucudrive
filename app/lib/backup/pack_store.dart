import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;

import '../drive_client.dart';
import 'backup_crypto.dart';
import 'backup_models.dart';
import 'chunker.dart';

/// Raíz aislada en Google Drive para todos los backups de CucuDrive.
const String kBackupDriveRootFolder = 'CucuDrive Backups';

/// Cabecera fija de 8 bytes de cada archivo contenedor `.cucupack`.
final Uint8List kPackMagicHeader = Uint8List.fromList(utf8.encode('CUCUPCK1'));

/// Tamaño objetivo de cada contenedor `.cucupack` (16 MiB por defecto).
const int kDefaultMaxPackBytes = 16 * 1024 * 1024;

/// Escritor de contenedores `.cucupack` que agrupa bloques deduplicados y los sube
/// a Google Drive en paquetes de ~16 MiB para maximizar la velocidad y no saturar la API.
class PackWriter {
  PackWriter({
    required this.backend,
    required this.remotePlanPrefix,
    required this.tempDir,
    this.maxPackBytes = kDefaultMaxPackBytes,
    this.retainCommittedInMemory = true,
    this.onPackUploaded,
    this.beforeUploadPack,
  });

  final DriveBackend backend;
  final String remotePlanPrefix;
  final Directory tempDir;
  final int maxPackBytes;

  /// Cuando es `false`, los chunks confirmados se entregan a [onPackUploaded] y no se
  /// duplican en [committedLocations], reduciendo el uso de RAM en backups de muchos GB.
  final bool retainCommittedInMemory;
  final void Function(PackInfo pack, Map<String, PackChunkLocation> packChunks)? onPackUploaded;
  final Future<void> Function()? beforeUploadPack;

  final Random _rng = Random.secure();
  String? _currentPackId;
  File? _currentTempFile;
  RandomAccessFile? _currentRaf;
  int _currentOffset = 0;
  int _currentChunkCount = 0;
  int _totalUploadedPacksCount = 0;
  final Map<String, PackChunkLocation> _pendingLocations = {};
  final List<PackInfo> uploadedPacks = [];
  final Map<String, PackChunkLocation> committedLocations = {};

  int get totalUploadedPacksCount => _totalUploadedPacksCount;
  int get pendingChunkCount => _currentChunkCount;
  bool containsPendingChunk(String sha256Hex) => _pendingLocations.containsKey(sha256Hex);

  /// Elimina contenedores `.cucupack` temporales sobrantes de ejecuciones interrumpidas.
  static Future<void> cleanupStaleTempFiles(Directory dir) async {
    try {
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.cucupack')) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  String _generatePackId() {
    final ts = DateTime.now().toUtc().millisecondsSinceEpoch.toRadixString(36);
    final rand = List<String>.generate(6, (_) => _rng.nextInt(36).toRadixString(36)).join();
    return 'pk_${ts}_$rand';
  }

  Future<void> _openNewPack() async {
    await tempDir.create(recursive: true);
    _currentPackId = _generatePackId();
    _currentTempFile = File(p.join(tempDir.path, '$_currentPackId.cucupack'));
    _currentRaf = await _currentTempFile!.open(mode: FileMode.write);
    await _currentRaf!.writeFrom(kPackMagicHeader);
    _currentOffset = kPackMagicHeader.length;
    _currentChunkCount = 0;
    _pendingLocations.clear();
  }

  /// Añade un bloque ya procesado (comprimido/cifrado) al contenedor actual.
  /// Si el contenedor alcanza `maxPackBytes`, se sube automáticamente a Drive.
  Future<PackChunkLocation> appendChunk({
    required String sha256Hex,
    required Uint8List storedPayload,
    required int rawSize,
    required bool compressed,
    required bool encrypted,
  }) async {
    if (_currentRaf == null) {
      await _openNewPack();
    } else if (_currentOffset + storedPayload.length > maxPackBytes && _currentChunkCount > 0) {
      await flushCurrentPack();
      await _openNewPack();
    }

    final offset = _currentOffset;
    await _currentRaf!.writeFrom(storedPayload);
    _currentOffset += storedPayload.length;
    _currentChunkCount++;

    final loc = PackChunkLocation(
      packId: _currentPackId!,
      offset: offset,
      storedSize: storedPayload.length,
      rawSize: rawSize,
      compressed: compressed,
      encrypted: encrypted,
    );
    _pendingLocations[sha256Hex] = loc;
    return loc;
  }

  /// Cierra y sube el contenedor actual a Google Drive (si tiene al menos 1 bloque).
  Future<PackInfo?> flushCurrentPack() async {
    if (_currentRaf == null || _currentTempFile == null || _currentPackId == null) {
      return null;
    }
    final raf = _currentRaf!;
    final tempFile = _currentTempFile!;
    final packId = _currentPackId!;
    final chunkCount = _currentChunkCount;
    final sizeBytes = _currentOffset;

    _currentRaf = null;
    _currentTempFile = null;
    _currentPackId = null;
    _currentOffset = 0;
    _currentChunkCount = 0;

    await raf.flush();
    await raf.close();

    if (chunkCount == 0) {
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
      _pendingLocations.clear();
      return null;
    }

    try {
      if (beforeUploadPack != null) {
        await beforeUploadPack!();
      }
      final remoteRel = '$remotePlanPrefix/packs/$packId.cucupack';
      final uploaded = await backend.uploadFile(
        localFile: tempFile,
        relativePath: remoteRel,
        remoteRootFolderName: kBackupDriveRootFolder,
        skipRemoteExistenceCheck: true,
      );
      final info = PackInfo(
        packId: packId,
        driveFileId: uploaded.id,
        sizeBytes: sizeBytes,
        chunkCount: chunkCount,
        createdAt: DateTime.now().toUtc(),
      );
      _totalUploadedPacksCount++;
      final committedNow = Map<String, PackChunkLocation>.from(_pendingLocations);
      _pendingLocations.clear();
      if (retainCommittedInMemory) {
        uploadedPacks.add(info);
        committedLocations.addAll(committedNow);
      }
      onPackUploaded?.call(info, committedNow);
      return info;
    } finally {
      try {
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
    }
  }

  /// Limpia archivos temporales si se aborta la operación.
  Future<void> abort() async {
    if (_currentRaf != null) {
      try {
        await _currentRaf!.close();
      } catch (_) {}
      _currentRaf = null;
    }
    if (_currentTempFile != null) {
      try {
        if (await _currentTempFile!.exists()) await _currentTempFile!.delete();
      } catch (_) {}
      _currentTempFile = null;
    }
    _pendingLocations.clear();
  }
}

/// Lector de contenedores `.cucupack` con caché local temporal para restauraciones
/// y compactación (Reclamation), validando siempre el SHA-256 de cada bloque extraído.
class PackReader {
  PackReader({
    required this.backend,
    required this.packs,
    required this.cacheDir,
    this.decryptionKey,
  });

  final DriveBackend backend;
  final Map<String, PackInfo> packs;
  final Directory cacheDir;
  final SecretKey? decryptionKey;

  final Map<String, File> _downloadedPackFiles = {};

  Future<File> _ensurePackLocal(String packId) async {
    final existing = _downloadedPackFiles[packId];
    if (existing != null && await existing.exists()) return existing;

    final info = packs[packId];
    if (info == null) {
      throw Exception('El contenedor $packId no existe en el catálogo del backup.');
    }
    await cacheDir.create(recursive: true);
    final localFile = File(p.join(cacheDir.path, '$packId.cucupack'));
    if (!await localFile.exists() || (await localFile.stat()).size != info.sizeBytes) {
      await backend.downloadFile(
        driveFileId: info.driveFileId,
        targetFile: localFile,
        expectedSize: info.sizeBytes,
      );
    }
    _downloadedPackFiles[packId] = localFile;
    return localFile;
  }

  /// Lee los bytes crudos almacenados (sin descifrar ni descomprimir) — útil para Reclamation.
  Future<Uint8List> readRawStoredChunk(PackChunkLocation loc) async {
    final file = await _ensurePackLocal(loc.packId);
    final raf = await file.open(mode: FileMode.read);
    try {
      await raf.setPosition(loc.offset);
      final buf = await raf.read(loc.storedSize);
      if (buf.length != loc.storedSize) {
        throw Exception(
          'Lectura truncada en pack ${loc.packId} (offset ${loc.offset}, esperados ${loc.storedSize} B).',
        );
      }
      return buf;
    } finally {
      await raf.close();
    }
  }

  /// Extrae, descifra (si aplica), descomprime (si aplica) y verifica el SHA-256 de un bloque.
  Future<Uint8List> readVerifiedChunk({
    required String expectedSha256,
    required PackChunkLocation loc,
  }) async {
    var data = await readRawStoredChunk(loc);

    if (loc.encrypted) {
      final key = decryptionKey;
      if (key == null) {
        throw const BackupDecryptionException(
          'Este backup está cifrado. Introduce la contraseña del plan para restaurarlo.',
        );
      }
      data = await BackupCrypto.decryptBytes(data, key);
    }

    if (loc.compressed) {
      data = BackupCompression.decompress(data);
    }

    final actualSha = sha256.convert(data).toString();
    if (actualSha != expectedSha256) {
      throw Exception(
        'Fallo de integridad SHA-256 en bloque $expectedSha256 (obtenido: $actualSha).',
      );
    }
    return data;
  }

  /// Elimina los archivos temporales descargados en caché.
  /// Libera de la caché local un contenedor concreto ya procesado (mantiene el uso de disco acotado).
  Future<void> evictPack(String packId) async {
    final f = _downloadedPackFiles.remove(packId);
    if (f != null) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  Future<void> dispose() async {
    for (final f in _downloadedPackFiles.values) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    _downloadedPackFiles.clear();
  }
}
