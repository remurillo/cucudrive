import 'dart:isolate';

import 'models.dart';

/// Desglose de espacio ocupado por una carpeta dentro del árbol sincronizado.
class StorageFolderStat {
  const StorageFolderStat({
    required this.folderPath,
    required this.displayName,
    required this.totalBytes,
    required this.fileCount,
  });

  /// Ruta relativa de la carpeta (`''` representa archivos directamente en la raíz).
  final String folderPath;
  final String displayName;
  final int totalBytes;
  final int fileCount;
}

/// Grupo de archivos idénticos (mismo hash MD5 y tamaño > 0) en distintas ubicaciones.
class StorageDuplicateGroup {
  const StorageDuplicateGroup({
    required this.md5,
    required this.sizeBytes,
    required this.entries,
  });

  final String md5;
  final int sizeBytes;
  final List<SyncEntry> entries;

  /// Espacio recuperable si se conserva 1 copia y se eliminan las redundantes.
  int get wastedBytes => entries.length > 1 ? sizeBytes * (entries.length - 1) : 0;
  int get redundantCopiesCount => entries.length > 1 ? entries.length - 1 : 0;
}

/// Informe completo de ocupación de almacenamiento y duplicados exactos en Google Drive.
class StorageAnalysisReport {
  const StorageAnalysisReport({
    required this.totalFiles,
    required this.totalBytes,
    required this.topFolders,
    required this.largestFiles,
    required this.duplicateGroups,
    required this.totalWastedBytes,
    required this.totalRedundantCopies,
  });

  final int totalFiles;
  final int totalBytes;
  final List<StorageFolderStat> topFolders;
  final List<SyncEntry> largestFiles;
  final List<StorageDuplicateGroup> duplicateGroups;
  final int totalWastedBytes;
  final int totalRedundantCopies;
}

typedef _RawFileRecord = ({int index, String relPath, int size, int modifiedMs, String? md5});

typedef _IsolateAnalysisPayload = ({
  int totalFiles,
  int totalBytes,
  List<({String folderPath, int totalBytes, int fileCount})> topFolders,
  List<int> largestIndices,
  List<({String md5, int sizeBytes, List<int> indices})> duplicateGroups,
  int totalWastedBytes,
  int totalRedundantCopies,
});

/// Analizador de espacio y detector de duplicados exactos basado en el índice MD5 local.
class StorageAnalyzer {
  StorageAnalyzer._();

  static String _cleanRelPath(String raw) {
    final s = raw.contains(r'\') ? raw.replaceAll(r'\', '/') : raw;
    var start = 0;
    var end = s.length;
    while (start < end && s.codeUnitAt(start) == 47) {
      start++;
    }
    while (end > start && s.codeUnitAt(end - 1) == 47) {
      end--;
    }
    return (start == 0 && end == s.length) ? s : s.substring(start, end);
  }

  static _IsolateAnalysisPayload _analyzeRecords(
    List<_RawFileRecord> records, {
    required int topFoldersLimit,
    required int largestFilesLimit,
  }) {
    var totalBytes = 0;
    final folderBytes = <String, int>{};
    final folderFiles = <String, int>{};
    final byMd5 = <String, List<_RawFileRecord>>{};
    final topLargest = <_RawFileRecord>[];
    var minLargestSize = -1;

    for (final r in records) {
      final sz = r.size;
      totalBytes += sz;

      // Mantener top-K archivos más grandes sin ordenar el array entero (O(N) en lugar de O(N log N))
      if (largestFilesLimit > 0) {
        if (topLargest.length < largestFilesLimit) {
          topLargest.add(r);
          if (topLargest.length == largestFilesLimit) {
            topLargest.sort((a, b) => b.size.compareTo(a.size));
            minLargestSize = topLargest.last.size;
          }
        } else if (sz > minLargestSize) {
          topLargest[topLargest.length - 1] = r;
          topLargest.sort((a, b) => b.size.compareTo(a.size));
          minLargestSize = topLargest.last.size;
        }
      }

      // Acumular en la carpeta padre directa y ancestros sin expresiones regulares
      final cleanRel = _cleanRelPath(r.relPath);
      final slash = cleanRel.lastIndexOf('/');
      if (slash < 0) {
        folderBytes[''] = (folderBytes[''] ?? 0) + sz;
        folderFiles[''] = (folderFiles[''] ?? 0) + 1;
      } else {
        var cur = cleanRel.substring(0, slash);
        while (cur.isNotEmpty) {
          folderBytes[cur] = (folderBytes[cur] ?? 0) + sz;
          folderFiles[cur] = (folderFiles[cur] ?? 0) + 1;
          final prevSlash = cur.lastIndexOf('/');
          cur = prevSlash < 0 ? '' : cur.substring(0, prevSlash);
        }
      }

      final md5 = r.md5;
      if (sz > 0 && md5 != null && md5.isNotEmpty) {
        byMd5.putIfAbsent('$md5:$sz', () => []).add(r);
      }
    }

    if (topLargest.length < largestFilesLimit) {
      topLargest.sort((a, b) => b.size.compareTo(a.size));
    }

    final folders = <({String folderPath, int totalBytes, int fileCount})>[
      for (final kv in folderBytes.entries)
        (
          folderPath: kv.key,
          totalBytes: kv.value,
          fileCount: folderFiles[kv.key] ?? 0,
        ),
    ]..sort((a, b) => b.totalBytes.compareTo(a.totalBytes));

    final duplicates = <({String md5, int sizeBytes, List<int> indices, int wasted})>[];
    var totalWasted = 0;
    var totalRedundant = 0;
    for (final list in byMd5.values) {
      if (list.length < 2) continue;
      list.sort((a, b) => a.modifiedMs.compareTo(b.modifiedMs));
      final sz = list.first.size;
      final wasted = sz * (list.length - 1);
      duplicates.add((
        md5: list.first.md5!,
        sizeBytes: sz,
        indices: [for (final item in list) item.index],
        wasted: wasted,
      ));
      totalWasted += wasted;
      totalRedundant += (list.length - 1);
    }
    duplicates.sort((a, b) => b.wasted.compareTo(a.wasted));

    return (
      totalFiles: records.length,
      totalBytes: totalBytes,
      topFolders: folders.take(topFoldersLimit).toList(growable: false),
      largestIndices: [for (final r in topLargest) r.index],
      duplicateGroups: [
        for (final d in duplicates) (md5: d.md5, sizeBytes: d.sizeBytes, indices: d.indices),
      ],
      totalWastedBytes: totalWasted,
      totalRedundantCopies: totalRedundant,
    );
  }

  static List<_RawFileRecord> _extractRecords(List<SyncEntry> source) {
    final records = <_RawFileRecord>[];
    for (var i = 0; i < source.length; i++) {
      final e = source[i];
      if (e.isFolder) continue;
      final rawMd5 = e.remoteMd5 ?? e.localMd5 ?? e.syncedMd5;
      final md5 = (rawMd5 != null && rawMd5.isNotEmpty) ? rawMd5.trim().toLowerCase() : null;
      records.add((
        index: i,
        relPath: e.relativePath,
        size: e.size < 0 ? 0 : e.size,
        modifiedMs: e.modifiedAt.millisecondsSinceEpoch,
        md5: md5,
      ));
    }
    return records;
  }

  static StorageAnalysisReport _hydrateReport(
    List<SyncEntry> source,
    _IsolateAnalysisPayload payload,
  ) {
    return StorageAnalysisReport(
      totalFiles: payload.totalFiles,
      totalBytes: payload.totalBytes,
      topFolders: List.unmodifiable([
        for (final f in payload.topFolders)
          StorageFolderStat(
            folderPath: f.folderPath,
            displayName: f.folderPath.isEmpty ? 'Raíz de CucuDrive' : f.folderPath,
            totalBytes: f.totalBytes,
            fileCount: f.fileCount,
          ),
      ]),
      largestFiles: List.unmodifiable([
        for (final idx in payload.largestIndices) source[idx],
      ]),
      duplicateGroups: List.unmodifiable([
        for (final g in payload.duplicateGroups)
          StorageDuplicateGroup(
            md5: g.md5,
            sizeBytes: g.sizeBytes,
            entries: List.unmodifiable([for (final idx in g.indices) source[idx]]),
          ),
      ]),
      totalWastedBytes: payload.totalWastedBytes,
      totalRedundantCopies: payload.totalRedundantCopies,
    );
  }

  static StorageAnalysisReport analyze(
    Iterable<SyncEntry> entries, {
    int topFoldersLimit = 25,
    int largestFilesLimit = 30,
  }) {
    final source = entries is List<SyncEntry> ? entries : entries.toList(growable: false);
    final records = _extractRecords(source);
    final payload = _analyzeRecords(
      records,
      topFoldersLimit: topFoldersLimit,
      largestFilesLimit: largestFilesLimit,
    );
    return _hydrateReport(source, payload);
  }

  /// Ejecuta el análisis en un `Isolate` secundario cuando el volumen de archivos es alto
  /// (>= 1500 entradas) para no bloquear jamás el hilo de interfaz de usuario.
  static Future<StorageAnalysisReport> analyzeAsync(
    List<SyncEntry> entries, {
    int topFoldersLimit = 25,
    int largestFilesLimit = 30,
  }) async {
    final source = List<SyncEntry>.of(entries, growable: false);
    final records = _extractRecords(source);
    if (records.length < 1500) {
      final payload = _analyzeRecords(
        records,
        topFoldersLimit: topFoldersLimit,
        largestFilesLimit: largestFilesLimit,
      );
      return _hydrateReport(source, payload);
    }
    final payload = await Isolate.run(
      () => _analyzeRecords(
        records,
        topFoldersLimit: topFoldersLimit,
        largestFilesLimit: largestFilesLimit,
      ),
    );
    return _hydrateReport(source, payload);
  }
}
