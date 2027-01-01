import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../backup/backup_engine.dart';
import '../backup/backup_models.dart';
import '../backup/snapshot_diff.dart';
import '../theme.dart';
import '../widgets.dart';

/// Abre el comparador visual (diff) entre dos snapshots de un plan de backup.
Future<void> showBackupSnapshotDiffDialog(
  BuildContext context, {
  required BackupManager backupManager,
  required BackupPlan plan,
  Future<String?> Function()? pickTargetDirOverride,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => BackupSnapshotDiffDialog(
      backupManager: backupManager,
      plan: plan,
      pickTargetDirOverride: pickTargetDirOverride,
    ),
  );
}

class BackupSnapshotDiffDialog extends StatefulWidget {
  const BackupSnapshotDiffDialog({
    super.key,
    required this.backupManager,
    required this.plan,
    this.pickTargetDirOverride,
  });

  final BackupManager backupManager;
  final BackupPlan plan;
  final Future<String?> Function()? pickTargetDirOverride;

  @override
  State<BackupSnapshotDiffDialog> createState() => _BackupSnapshotDiffDialogState();
}

class _BackupSnapshotDiffDialogState extends State<BackupSnapshotDiffDialog> {
  late List<BackupSnapshotSummary> _snapshots;
  String? _olderId;
  String? _newerId;
  SnapshotDiffKind? _kindFilter;
  final TextEditingController _searchCtrl = TextEditingController();
  bool _loading = true;
  bool _restoring = false;
  String? _error;
  String? _statusMsg;
  SnapshotDiffReport? _report;

  BackupManager get bm => widget.backupManager;

  @override
  void initState() {
    super.initState();
    final cat = bm.catalogForPlan(widget.plan.id);
    _snapshots = List<BackupSnapshotSummary>.from(cat?.snapshots ?? const [])
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    if (_snapshots.length >= 2) {
      _olderId = _snapshots[_snapshots.length - 2].id;
      _newerId = _snapshots[_snapshots.length - 1].id;
    } else if (_snapshots.length == 1) {
      _olderId = _snapshots.first.id;
      _newerId = _snapshots.first.id;
    }
    _searchCtrl.addListener(() => setState(() {}));
    _loadDiff();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _formatSnapLabel(BackupSnapshotSummary s) {
    final l = s.createdAt.toLocal();
    final dd = l.day.toString().padLeft(2, '0');
    final mm = l.month.toString().padLeft(2, '0');
    final hh = l.hour.toString().padLeft(2, '0');
    final mi = l.minute.toString().padLeft(2, '0');
    return '$dd/$mm/${l.year} · $hh:$mi (${s.totalFiles} arch.)';
  }

  String _formatSignedBytes(int delta) {
    if (delta == 0) return '0 B';
    final prefix = delta > 0 ? '+' : '-';
    return '$prefix${formatBytes(delta.abs())}';
  }

  Future<void> _loadDiff() async {
    if (_olderId == null || _newerId == null) {
      setState(() {
        _loading = false;
        _error = 'Se necesitan al menos 2 snapshots para comparar diferencias.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _statusMsg = null;
    });
    try {
      final olderSummary = _snapshots.firstWhere((s) => s.id == _olderId);
      final newerSummary = _snapshots.firstWhere((s) => s.id == _newerId);
      final olderData = await bm.loadSnapshot(widget.plan.id, olderSummary.id);
      final newerData = await bm.loadSnapshot(widget.plan.id, newerSummary.id);
      final report = SnapshotDiffEngine.compare(
        olderSnapshot: olderSummary,
        newerSnapshot: newerSummary,
        olderEntries: olderData.entries,
        newerEntries: newerData.entries,
      );
      if (!mounted) return;
      setState(() {
        _report = report;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'No se pudo calcular la comparación: $e';
      });
    }
  }

  Future<void> _restoreItem(SnapshotDiffItem item, {required bool fromOlder}) async {
    final snapId = fromOlder ? _olderId : _newerId;
    if (snapId == null) return;

    final String? dirPath;
    if (widget.pickTargetDirOverride != null) {
      dirPath = await widget.pickTargetDirOverride!();
    } else {
      dirPath = await FilePicker.getDirectoryPath(
        dialogTitle: 'Elige la carpeta donde restaurar «${item.relativePath}»',
      );
    }
    if (dirPath == null || dirPath.trim().isEmpty || !mounted) return;

    setState(() {
      _restoring = true;
      _error = null;
      _statusMsg = null;
    });
    try {
      final res = await bm.restoreFromSnapshot(
        planId: widget.plan.id,
        snapshotId: snapId,
        onlyRelativePath: item.relativePath,
        targetDirectory: dirPath,
      );
      if (!mounted) return;
      setState(() {
        _restoring = false;
        _statusMsg =
            'Restaurado «${item.relativePath}» (${formatBytes(res.restoredBytes)}) en $dirPath.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _restoring = false;
        _error = 'Error restaurando «${item.relativePath}»: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final report = _report;
    final query = _searchCtrl.text.trim().toLowerCase();

    final filteredItems = report == null
        ? const <SnapshotDiffItem>[]
        : report.allItems.where((item) {
            if (_kindFilter != null && item.kind != _kindFilter) return false;
            if (query.isNotEmpty && !item.relativePath.toLowerCase().contains(query)) return false;
            return true;
          }).toList();

    return AlertDialog(
      title: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: cucuBlue.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(Icons.compare_arrows_rounded, color: cucuBlue, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Comparar snapshots (Diff)',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  widget.plan.name,
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 720,
        height: 520,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_snapshots.length >= 2) ...[
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      key: const Key('diff_older_dropdown'),
                      initialValue: _olderId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: 'Snapshot anterior (A)',
                        isDense: true,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      items: [
                        for (final s in _snapshots)
                          DropdownMenuItem(
                            value: s.id,
                            child: Text(_formatSnapLabel(s), overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      onChanged: _loading
                          ? null
                          : (v) {
                              if (v != null && v != _olderId) {
                                setState(() => _olderId = v);
                                _loadDiff();
                              }
                            },
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: Icon(Icons.arrow_forward_rounded, size: 18),
                  ),
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      key: const Key('diff_newer_dropdown'),
                      initialValue: _newerId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: 'Snapshot posterior (B)',
                        isDense: true,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      items: [
                        for (final s in _snapshots)
                          DropdownMenuItem(
                            value: s.id,
                            child: Text(_formatSnapLabel(s), overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      onChanged: _loading
                          ? null
                          : (v) {
                              if (v != null && v != _newerId) {
                                setState(() => _newerId = v);
                                _loadDiff();
                              }
                            },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
            ],
            if (report != null) ...[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilterChip(
                    selected: _kindFilter == null,
                    label: Text('Todos (${report.totalChanges})'),
                    onSelected: (_) => setState(() => _kindFilter = null),
                  ),
                  FilterChip(
                    key: const Key('diff_filter_added'),
                    selected: _kindFilter == SnapshotDiffKind.added,
                    label: Text('+${report.added.length} añadidos'),
                    onSelected: (_) => setState(
                      () => _kindFilter = _kindFilter == SnapshotDiffKind.added
                          ? null
                          : SnapshotDiffKind.added,
                    ),
                  ),
                  FilterChip(
                    key: const Key('diff_filter_modified'),
                    selected: _kindFilter == SnapshotDiffKind.modified,
                    label: Text('~${report.modified.length} modificados'),
                    onSelected: (_) => setState(
                      () => _kindFilter = _kindFilter == SnapshotDiffKind.modified
                          ? null
                          : SnapshotDiffKind.modified,
                    ),
                  ),
                  FilterChip(
                    key: const Key('diff_filter_deleted'),
                    selected: _kindFilter == SnapshotDiffKind.deleted,
                    label: Text('-${report.deleted.length} eliminados'),
                    onSelected: (_) => setState(
                      () => _kindFilter = _kindFilter == SnapshotDiffKind.deleted
                          ? null
                          : SnapshotDiffKind.deleted,
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'Impacto neto: ${_formatSignedBytes(report.netSizeDeltaBytes)}',
                      style: t.labelSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _searchCtrl,
                decoration: InputDecoration(
                  hintText: 'Filtrar por nombre o ruta…',
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                ),
              ),
            ],
            if (_restoring) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
            if (_statusMsg != null) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF22C55E).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFF22C55E).withValues(alpha: 0.4)),
                ),
                child: Text(_statusMsg!, style: t.bodySmall),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator(strokeWidth: 2.5))
                  : filteredItems.isEmpty
                      ? Center(
                          child: Text(
                            report != null && report.totalChanges == 0
                                ? 'Ambos snapshots son idénticos (0 cambios).'
                                : 'No hay elementos que coincidan con el filtro.',
                            style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        )
                      : ListView.separated(
                          itemCount: filteredItems.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 1,
                            color: scheme.outlineVariant.withValues(alpha: 0.3),
                          ),
                          itemBuilder: (ctx, i) {
                            final item = filteredItems[i];
                            final (Color badgeColor, String badgeText, String sizeDetail) =
                                switch (item.kind) {
                              SnapshotDiffKind.added => (
                                  const Color(0xFF16A34A),
                                  'Añadido',
                                  '+${formatBytes(item.newerSize)}',
                                ),
                              SnapshotDiffKind.modified => (
                                  cucuBeak,
                                  'Modificado',
                                  '${formatBytes(item.olderSize)} → ${formatBytes(item.newerSize)} (${_formatSignedBytes(item.sizeDeltaBytes)})',
                                ),
                              SnapshotDiffKind.deleted => (
                                  scheme.error,
                                  'Eliminado',
                                  '-${formatBytes(item.olderSize)}',
                                ),
                            };

                            return Padding(
                              key: Key('diff_row_${item.relativePath}'),
                              padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
                              child: Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: badgeColor.withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      badgeText,
                                      style: t.labelSmall?.copyWith(
                                        color: badgeColor,
                                        fontWeight: FontWeight.w700,
                                        fontSize: 10.5,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          item.relativePath,
                                          style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        Text(
                                          sizeDetail,
                                          style: t.labelSmall?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  if (item.kind == SnapshotDiffKind.deleted)
                                    FilledButton.tonalIcon(
                                      key: Key('diff_restore_${item.relativePath}'),
                                      onPressed: _restoring
                                          ? null
                                          : () => _restoreItem(item, fromOlder: true),
                                      icon: const Icon(Icons.restore_rounded, size: 16),
                                      label: const Text('Restaurar (A)'),
                                    )
                                  else if (item.kind == SnapshotDiffKind.modified)
                                    Wrap(
                                      spacing: 4,
                                      children: [
                                        OutlinedButton(
                                          key: Key('diff_restore_older_${item.relativePath}'),
                                          onPressed: _restoring
                                              ? null
                                              : () => _restoreItem(item, fromOlder: true),
                                          child: const Text('Restaurar A'),
                                        ),
                                        FilledButton.tonal(
                                          key: Key('diff_restore_${item.relativePath}'),
                                          onPressed: _restoring
                                              ? null
                                              : () => _restoreItem(item, fromOlder: false),
                                          child: const Text('Restaurar B'),
                                        ),
                                      ],
                                    )
                                  else
                                    OutlinedButton(
                                      key: Key('diff_restore_${item.relativePath}'),
                                      onPressed: _restoring
                                          ? null
                                          : () => _restoreItem(item, fromOlder: false),
                                      child: const Text('Restaurar'),
                                    ),
                                ],
                              ),
                            );
                          },
                        ),
            ),
          ],
        ),
      ),
      actions: [
        FilledButton.tonal(
          onPressed: _restoring ? null : () => Navigator.of(context).pop(),
          child: const Text('Cerrar'),
        ),
      ],
    );
  }
}
