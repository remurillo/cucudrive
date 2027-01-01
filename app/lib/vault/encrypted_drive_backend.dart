import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../drive_client.dart';
import '../models.dart';
import 'vault_crypto.dart';

/// Envoltorio cifrado zero-knowledge sobre cualquier [DriveBackend] (Google Drive API v3 o
/// nube simulada). Implementa íntegramente [DriveBackend] para que tanto el servidor WebDAV
/// (`CucuVirtualDriveService`) como el motor de sincronización local (`VaultEngine`) operen
/// con rutas y archivos en claro mientras Google Drive solo recibe nombres `.cv` y bloques
/// AES-256-GCM.
class EncryptedDriveBackend implements DriveBackend {
  EncryptedDriveBackend({
    required this.inner,
    required this.masterKey,
    required this.tempDir,
    this.chunkSize = VaultManifest.defaultChunkSize,
    this.vaultRootFolderName = GoogleDriveApiClient.internalVaultRootFolder,
  });

  final DriveBackend inner;
  final VaultMasterKey masterKey;
  final Directory tempDir;
  final int chunkSize;
  final String vaultRootFolderName;

  int _tmpCounter = 0;

  File _nextTempFile(String prefix) {
    _tmpCounter++;
    return File(
      p.join(
        tempDir.path,
        '${prefix}_${DateTime.now().microsecondsSinceEpoch}_$_tmpCounter.tmp',
      ),
    );
  }

  /// Lee `cucuvault.json` de la carpeta remota de la Bóveda, o `null` si aún no existe.
  static Future<({VaultManifest manifest, String driveFileId})?> fetchRemoteManifest({
    required DriveBackend inner,
    required Directory tempDir,
    String vaultRootFolderName = GoogleDriveApiClient.internalVaultRootFolder,
  }) async {
    final children = await inner.listFolderChildren(
      '',
      remoteRootFolderName: vaultRootFolderName,
    );
    RemoteDriveItem? manifestItem;
    for (final c in children) {
      if (!c.isFolder && c.name == VaultManifest.fileName) {
        manifestItem = c;
        break;
      }
    }
    if (manifestItem == null) return null;

    await tempDir.create(recursive: true);
    final tmp = File(
      p.join(tempDir.path, 'manifest_${DateTime.now().microsecondsSinceEpoch}.json'),
    );
    try {
      await inner.downloadFile(
        driveFileId: manifestItem.id,
        targetFile: tmp,
        expectedSize: manifestItem.size > 0 ? manifestItem.size : null,
      );
      final raw = jsonDecode(await tmp.readAsString()) as Map<String, dynamic>;
      return (manifest: VaultManifest.fromJson(raw), driveFileId: manifestItem.id);
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// Sube o actualiza `cucuvault.json` en la raíz remota de la Bóveda.
  static Future<RemoteDriveItem> uploadRemoteManifest({
    required DriveBackend inner,
    required Directory tempDir,
    required VaultManifest manifest,
    String? existingDriveId,
    String vaultRootFolderName = GoogleDriveApiClient.internalVaultRootFolder,
  }) async {
    await tempDir.create(recursive: true);
    final tmp = File(
      p.join(tempDir.path, 'manifest_up_${DateTime.now().microsecondsSinceEpoch}.json'),
    );
    try {
      await tmp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(manifest.toJson()),
      );
      return await inner.uploadFile(
        localFile: tmp,
        relativePath: VaultManifest.fileName,
        existingDriveId: existingDriveId,
        remoteRootFolderName: vaultRootFolderName,
      );
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  @override
  Future<({String email, String displayName, int usedBytes, int totalBytes, int trashBytes})>
      getAccountAbout() => inner.getAccountAbout();

  @override
  Future<void> emptyDriveTrash() => inner.emptyDriveTrash();

  @override
  Future<String> getStartPageToken() => inner.getStartPageToken();

  @override
  Future<String> getRootFolderId(String remoteRootFolderName) =>
      inner.getRootFolderId(vaultRootFolderName);

  @override
  String? get cachedRootFolderId => inner.cachedRootFolderId;

  @override
  Future<({bool hasChanges, String newPageToken, List<DriveChangeItem> changes})> checkChangesSince(
    String pageToken,
  ) =>
      inner.checkChangesSince(pageToken);

  @override
  Future<Map<String, RemoteDriveItem>> listRemoteTree({
    required String remoteRootFolderName,
    List<String>? omittedFolders,
    List<String>? excludePatterns,
  }) async {
    final encTree = await inner.listRemoteTree(
      remoteRootFolderName: vaultRootFolderName,
    );
    final result = <String, RemoteDriveItem>{};
    for (final entry in encTree.entries) {
      final item = entry.value;
      if (item.name == VaultManifest.fileName) continue;
      final plainRel = await VaultCrypto.decryptRelativePath(
        masterKey: masterKey,
        encryptedRelPath: entry.key,
      );
      if (plainRel == null || plainRel.isEmpty) continue;
      final plainName = p.posix.basename(plainRel);
      final plainSize = item.isFolder
          ? 0
          : VaultCrypto.plainSizeFromEncryptedSize(item.size, chunkSize: chunkSize);
      result[plainRel] = RemoteDriveItem(
        id: item.id,
        name: plainName,
        relativePath: plainRel,
        isFolder: item.isFolder,
        size: plainSize,
        modifiedAt: item.modifiedAt,
        md5Checksum: item.md5Checksum,
      );
    }
    return result;
  }

  @override
  Future<List<RemoteDriveItem>> listFolderChildren(
    String folderRelativePath, {
    required String remoteRootFolderName,
  }) async {
    final cleanFolder = folderRelativePath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    final encFolder = await VaultCrypto.encryptRelativePath(
      masterKey: masterKey,
      plainRelPath: cleanFolder,
    );
    final encChildren = await inner.listFolderChildren(
      encFolder,
      remoteRootFolderName: vaultRootFolderName,
    );
    final result = <RemoteDriveItem>[];
    for (final item in encChildren) {
      if (item.name == VaultManifest.fileName) continue;
      final plainName = await VaultCrypto.decryptSegment(
        masterKey: masterKey,
        encryptedName: item.name,
      );
      if (plainName == null || plainName.isEmpty) continue;
      final plainRel = cleanFolder.isEmpty ? plainName : '$cleanFolder/$plainName';
      final plainSize = item.isFolder
          ? 0
          : VaultCrypto.plainSizeFromEncryptedSize(item.size, chunkSize: chunkSize);
      result.add(
        RemoteDriveItem(
          id: item.id,
          name: plainName,
          relativePath: plainRel,
          isFolder: item.isFolder,
          size: plainSize,
          modifiedAt: item.modifiedAt,
          md5Checksum: item.md5Checksum,
        ),
      );
    }
    return result;
  }

  @override
  Future<RemoteDriveItem> ensureRemoteFolder(
    String relativePath, {
    required String remoteRootFolderName,
  }) async {
    final cleanRel = relativePath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    final encRel = await VaultCrypto.encryptRelativePath(
      masterKey: masterKey,
      plainRelPath: cleanRel,
    );
    final created = await inner.ensureRemoteFolder(
      encRel,
      remoteRootFolderName: vaultRootFolderName,
    );
    return RemoteDriveItem(
      id: created.id,
      name: cleanRel.isEmpty ? vaultRootFolderName : p.posix.basename(cleanRel),
      relativePath: cleanRel,
      isFolder: true,
      size: 0,
      modifiedAt: created.modifiedAt,
    );
  }

  /// Sube un archivo cifrándolo previamente en streaming hacia un temporal y borrando el
  /// temporal al terminar. Devuelve los metadatos con tamaño en claro y `md5Checksum` remoto
  /// del archivo cifrado (para detección rápida de cambios sin descargar).
  @override
  Future<RemoteDriveItem> uploadFile({
    required File localFile,
    required String relativePath,
    String? existingDriveId,
    required String remoteRootFolderName,
    bool skipRemoteExistenceCheck = false,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    final cleanRel = relativePath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    final encRel = await VaultCrypto.encryptRelativePath(
      masterKey: masterKey,
      plainRelPath: cleanRel,
    );

    await tempDir.create(recursive: true);
    final encTmp = _nextTempFile('vault_up');
    try {
      final cryptoRes = await VaultCrypto.encryptFile(
        sourceFile: localFile,
        destFile: encTmp,
        masterKey: masterKey,
        chunkSize: chunkSize,
      );
      final uploaded = await inner.uploadFile(
        localFile: encTmp,
        relativePath: encRel,
        existingDriveId: existingDriveId,
        remoteRootFolderName: vaultRootFolderName,
        skipRemoteExistenceCheck: skipRemoteExistenceCheck,
        onProgress: onProgress == null
            ? null
            : (sent, total) {
                final mappedSent = total > 0 && cryptoRes.plainSize > 0
                    ? ((sent * cryptoRes.plainSize) ~/ total).clamp(0, cryptoRes.plainSize)
                    : sent;
                onProgress(mappedSent, cryptoRes.plainSize);
              },
      );
      return RemoteDriveItem(
        id: uploaded.id,
        name: p.posix.basename(cleanRel),
        relativePath: cleanRel,
        isFolder: false,
        size: cryptoRes.plainSize,
        modifiedAt: uploaded.modifiedAt,
        md5Checksum: uploaded.md5Checksum,
      );
    } finally {
      try {
        if (await encTmp.exists()) await encTmp.delete();
      } catch (_) {}
    }
  }

  /// Descarga un archivo cifrado a un temporal, lo descifra en streaming verificando todos los
  /// bloques GCM hacia [targetFile] y elimina el temporal cifrado al terminar.
  @override
  Future<void> downloadFile({
    required String driveFileId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    await tempDir.create(recursive: true);
    final encTmp = _nextTempFile('vault_dn');
    final expectedEncSize = expectedSize != null
        ? VaultCrypto.encryptedSizeFromPlainSize(expectedSize, chunkSize: chunkSize)
        : null;
    try {
      await inner.downloadFile(
        driveFileId: driveFileId,
        targetFile: encTmp,
        expectedSize: expectedEncSize,
        onProgress: onProgress == null
            ? null
            : (received, total) {
                final targetTotal = expectedSize ?? total;
                final mapped = total > 0 && targetTotal > 0
                    ? ((received * targetTotal) ~/ total).clamp(0, targetTotal)
                    : received;
                onProgress(mapped, targetTotal);
              },
      );
      await VaultCrypto.decryptFile(
        sourceFile: encTmp,
        destFile: targetFile,
        masterKey: masterKey,
      );
    } finally {
      try {
        if (await encTmp.exists()) await encTmp.delete();
      } catch (_) {}
    }
  }

  @override
  Future<List<DriveFileRevision>> listFileRevisions(String driveFileId) =>
      inner.listFileRevisions(driveFileId);

  @override
  Future<void> downloadFileRevision({
    required String driveFileId,
    required String revisionId,
    required File targetFile,
    int? expectedSize,
    void Function(int transferredBytes, int totalBytes)? onProgress,
  }) async {
    await tempDir.create(recursive: true);
    final encTmp = _nextTempFile('vault_rev');
    final expectedEncSize = expectedSize != null
        ? VaultCrypto.encryptedSizeFromPlainSize(expectedSize, chunkSize: chunkSize)
        : null;
    try {
      await inner.downloadFileRevision(
        driveFileId: driveFileId,
        revisionId: revisionId,
        targetFile: encTmp,
        expectedSize: expectedEncSize,
        onProgress: onProgress,
      );
      await VaultCrypto.decryptFile(
        sourceFile: encTmp,
        destFile: targetFile,
        masterKey: masterKey,
      );
    } finally {
      try {
        if (await encTmp.exists()) await encTmp.delete();
      } catch (_) {}
    }
  }

  @override
  Future<({String url, bool publicShared})> createOrGetShareLink(
    String driveFileId, {
    bool isFolder = false,
    bool allowEdit = false,
  }) =>
      inner.createOrGetShareLink(driveFileId, isFolder: isFolder, allowEdit: allowEdit);

  @override
  Future<List<DrivePermissionItem>> listFilePermissions(String driveFileId) =>
      inner.listFilePermissions(driveFileId);

  @override
  Future<void> deleteFilePermission({
    required String driveFileId,
    required String permissionId,
  }) =>
      inner.deleteFilePermission(driveFileId: driveFileId, permissionId: permissionId);

  @override
  Future<void> trashRemoteItem(String driveFileId) => inner.trashRemoteItem(driveFileId);

  @override
  Future<void> moveRemoteItem({
    required String driveFileId,
    required String newRelativePath,
    required String remoteRootFolderName,
  }) async {
    final cleanNew = newRelativePath
        .trim()
        .replaceAll(r'\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    final encNew = await VaultCrypto.encryptRelativePath(
      masterKey: masterKey,
      plainRelPath: cleanNew,
    );
    await inner.moveRemoteItem(
      driveFileId: driveFileId,
      newRelativePath: encNew,
      remoteRootFolderName: vaultRootFolderName,
    );
  }
}
