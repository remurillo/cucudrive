import 'backup_models.dart';

/// Tipo de cambio detectado al comparar dos snapshots de un mismo plan de backup.
enum SnapshotDiffKind {
  added,
  modified,
  deleted,
}

/// Elemento individual del comparador entre dos snapshots.
class SnapshotDiffItem {
  const SnapshotDiffItem({
    required this.relativePath,
    required this.kind,
    this.olderEntry,
    this.newerEntry,
  });

  final String relativePath;
  final SnapshotDiffKind kind;
  final SnapshotFileEntry? olderEntry;
  final SnapshotFileEntry? newerEntry;

  int get olderSize => olderEntry?.size ?? 0;
  int get newerSize => newerEntry?.size ?? 0;
  int get sizeDeltaBytes => newerSize - olderSize;
}

/// Informe comparativo (diff) entre un snapshot anterior y uno posterior.
class SnapshotDiffReport {
  const SnapshotDiffReport({
    required this.olderSnapshot,
    required this.newerSnapshot,
    required this.added,
    required this.modified,
    required this.deleted,
    required this.totalAddedBytes,
    required this.totalDeletedBytes,
    required this.netSizeDeltaBytes,
  });

  final BackupSnapshotSummary olderSnapshot;
  final BackupSnapshotSummary newerSnapshot;
  final List<SnapshotDiffItem> added;
  final List<SnapshotDiffItem> modified;
  final List<SnapshotDiffItem> deleted;
  final int totalAddedBytes;
  final int totalDeletedBytes;
  final int netSizeDeltaBytes;

  List<SnapshotDiffItem> get allItems => [...modified, ...deleted, ...added];
  int get totalChanges => added.length + modified.length + deleted.length;
}

/// Motor puro para calcular el diff entre dos snapshots de backup.
class SnapshotDiffEngine {
  SnapshotDiffEngine._();

  static bool _sameChunks(List<ChunkRef> a, List<ChunkRef> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].sha256 != b[i].sha256 || a[i].rawSize != b[i].rawSize) {
        return false;
      }
    }
    return true;
  }

  static bool _entriesDiffer(SnapshotFileEntry older, SnapshotFileEntry newer) {
    if (older.entryType != newer.entryType) return true;
    if (older.symlinkTarget != newer.symlinkTarget) return true;
    if (older.size != newer.size) return true;
    if (!_sameChunks(older.chunks, newer.chunks)) return true;
    return false;
  }

  static SnapshotDiffReport compare({
    required BackupSnapshotSummary olderSnapshot,
    required BackupSnapshotSummary newerSnapshot,
    required List<SnapshotFileEntry> olderEntries,
    required List<SnapshotFileEntry> newerEntries,
  }) {
    final olderByPath = <String, SnapshotFileEntry>{
      for (final e in olderEntries)
        if (!e.isFolder) e.relativePath: e,
    };
    final newerByPath = <String, SnapshotFileEntry>{
      for (final e in newerEntries)
        if (!e.isFolder) e.relativePath: e,
    };

    final added = <SnapshotDiffItem>[];
    final modified = <SnapshotDiffItem>[];
    final deleted = <SnapshotDiffItem>[];
    var totalAddedBytes = 0;
    var totalDeletedBytes = 0;
    var netDelta = 0;

    for (final kv in newerByPath.entries) {
      final prev = olderByPath[kv.key];
      if (prev == null) {
        added.add(
          SnapshotDiffItem(
            relativePath: kv.key,
            kind: SnapshotDiffKind.added,
            newerEntry: kv.value,
          ),
        );
        totalAddedBytes += kv.value.size;
        netDelta += kv.value.size;
      } else if (_entriesDiffer(prev, kv.value)) {
        modified.add(
          SnapshotDiffItem(
            relativePath: kv.key,
            kind: SnapshotDiffKind.modified,
            olderEntry: prev,
            newerEntry: kv.value,
          ),
        );
        netDelta += (kv.value.size - prev.size);
      }
    }

    for (final kv in olderByPath.entries) {
      if (!newerByPath.containsKey(kv.key)) {
        deleted.add(
          SnapshotDiffItem(
            relativePath: kv.key,
            kind: SnapshotDiffKind.deleted,
            olderEntry: kv.value,
          ),
        );
        totalDeletedBytes += kv.value.size;
        netDelta -= kv.value.size;
      }
    }

    added.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    modified.sort((a, b) => a.relativePath.compareTo(b.relativePath));
    deleted.sort((a, b) => a.relativePath.compareTo(b.relativePath));

    return SnapshotDiffReport(
      olderSnapshot: olderSnapshot,
      newerSnapshot: newerSnapshot,
      added: List.unmodifiable(added),
      modified: List.unmodifiable(modified),
      deleted: List.unmodifiable(deleted),
      totalAddedBytes: totalAddedBytes,
      totalDeletedBytes: totalDeletedBytes,
      netSizeDeltaBytes: netDelta,
    );
  }
}
