import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../models.dart';
import '../storage_analyzer.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../widgets.dart';
import 'photo_viewer.dart';

/// Abre la pantalla dedicada del Analizador de espacio y detector de duplicados exactos por MD5.
Future<void> showStorageAnalyzerDialog(
  BuildContext context, {
  required AppState state,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (_) => StorageAnalyzerDialog(state: state),
    ),
  );
}

sealed class _DupListRow {
  const _DupListRow();
}

class _DupHeaderRow extends _DupListRow {
  const _DupHeaderRow(this.group, {required this.isFirst});
  final StorageDuplicateGroup group;
  final bool isFirst;
}

class _DupEntryRow extends _DupListRow {
  const _DupEntryRow(this.group, this.entry, {required this.isLast});
  final StorageDuplicateGroup group;
  final SyncEntry entry;
  final bool isLast;
}

/// Pantalla dedicada a pantalla completa para analizar ocupación de espacio y gestionar duplicados MD5.
class StorageAnalyzerDialog extends StatefulWidget {
  const StorageAnalyzerDialog({
    super.key,
    required this.state,
    this.onOpenEntryOverride,
  });

  final AppState state;
  final Future<void> Function(SyncEntry entry)? onOpenEntryOverride;

  @override
  State<StorageAnalyzerDialog> createState() => _StorageAnalyzerDialogState();
}

class _StorageAnalyzerDialogState extends State<StorageAnalyzerDialog> {
  int _tabIndex = 0; // 0 = Espacio ocupado, 1 = Duplicados MD5
  final Set<String> _selectedForDelete = {};
  final Map<String, int> _selectedCountByGroupMd5 = {};
  int _selectedBytes = 0;

  StorageAnalysisReport? _report;
  List<_DupListRow> _flatDupRows = const [];
  bool _analyzing = false;

  // Progreso en vivo durante la eliminación masiva de duplicados
  bool _deleting = false;
  bool _cancelDeleteRequested = false;
  int _deleteCompleted = 0;
  int _deleteTotal = 0;
  int _deleteFreedBytes = 0;
  String? _deleteCurrentPath;
  String? _statusMsg;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    final entries = s.entries;
    if (entries.length < 1500) {
      _applyReport(StorageAnalyzer.analyze(entries));
    } else {
      _runAnalysisAsync();
    }
  }

  void _applyReport(StorageAnalysisReport report) {
    final rows = <_DupListRow>[];
    for (var gIdx = 0; gIdx < report.duplicateGroups.length; gIdx++) {
      final group = report.duplicateGroups[gIdx];
      rows.add(_DupHeaderRow(group, isFirst: gIdx == 0));
      for (var i = 0; i < group.entries.length; i++) {
        rows.add(
          _DupEntryRow(
            group,
            group.entries[i],
            isLast: i == group.entries.length - 1,
          ),
        );
      }
    }
    _report = report;
    _flatDupRows = rows;
    _selectedForDelete.clear();
    _selectedCountByGroupMd5.clear();
    _selectedBytes = 0;
  }

  Future<void> _runAnalysisAsync() async {
    setState(() => _analyzing = true);
    try {
      final report = await StorageAnalyzer.analyzeAsync(s.entries);
      if (!mounted) return;
      setState(() {
        _applyReport(report);
        _analyzing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _analyzing = false;
        _statusMsg = 'Error analizando el índice: $e';
      });
    }
  }

  static bool _isVideoName(String name) {
    final l = name.toLowerCase();
    return l.endsWith('.mp4') ||
        l.endsWith('.mkv') ||
        l.endsWith('.mov') ||
        l.endsWith('.avi') ||
        l.endsWith('.webm') ||
        l.endsWith('.m4v') ||
        l.endsWith('.3gp') ||
        l.endsWith('.wmv') ||
        l.endsWith('.flv');
  }

  IconData _openIconFor(SyncEntry entry) {
    if (entry.isImage) return Icons.visibility_outlined;
    if (_isVideoName(entry.name)) return Icons.play_circle_outline_rounded;
    return Icons.open_in_new_rounded;
  }

  String _openTooltipFor(SyncEntry entry) {
    if (entry.isImage) return 'Ver foto';
    if (_isVideoName(entry.name)) return 'Reproducir vídeo';
    return 'Abrir archivo';
  }

  Future<void> _openEntry(SyncEntry entry, {List<SyncEntry>? galleryContext}) async {
    if (widget.onOpenEntryOverride != null) {
      await widget.onOpenEntryOverride!(entry);
      return;
    }

    if (entry.isImage) {
      final photos = (galleryContext != null && galleryContext.isNotEmpty)
          ? galleryContext.where((e) => e.isImage).toList()
          : [entry];
      final initialIdx = photos.indexWhere((e) => e.relativePath == entry.relativePath);
      if (!mounted) return;
      PhotoGalleryViewer.open(
        context,
        photos: photos.isNotEmpty ? photos : [entry],
        initialIndex: initialIdx >= 0 ? initialIdx : 0,
        state: s,
      );
      return;
    }

    if (Platform.isAndroid) {
      final file = await s.ensureLocalFileForOpen(entry);
      if (file == null || !mounted) return;
      final ok = await s.openAndroidFileWithSystem(file);
      if (!ok && mounted) {
        setState(() => _statusMsg = 'Archivo descargado en: ${file.path}');
      }
      return;
    }

    final fullPath = p.joinAll([s.localSyncPath, ...entry.relativePath.split('/')]);
    if (File(fullPath).existsSync()) {
      try {
        await Process.start(
          'xdg-open',
          [fullPath],
          mode: ProcessStartMode.detached,
        );
        return;
      } catch (_) {}
    }

    // Fallback si el archivo no está descargado localmente: abrir en Google Drive Web
    final uri = s.driveWebUriForEntry(entry);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } else if (mounted) {
      setState(() => _statusMsg = 'No se encontró la copia local de «${entry.name}».');
    }
  }

  Future<void> _openContainingFolder(SyncEntry entry) async {
    if (Platform.isAndroid) return;
    final fullPath = p.joinAll([s.localSyncPath, ...entry.relativePath.split('/')]);
    final parentDir = p.dirname(fullPath);
    if (!Directory(parentDir).existsSync()) return;
    try {
      await Process.start(
        'xdg-open',
        [parentDir],
        mode: ProcessStartMode.detached,
      );
    } catch (_) {}
  }

  void _selectAllRedundant(StorageAnalysisReport report) {
    setState(() {
      _selectedForDelete.clear();
      _selectedCountByGroupMd5.clear();
      _selectedBytes = 0;
      for (final g in report.duplicateGroups) {
        final count = g.entries.length - 1;
        if (count <= 0) continue;
        _selectedCountByGroupMd5[g.md5] = count;
        for (var i = 1; i < g.entries.length; i++) {
          _selectedForDelete.add(g.entries[i].relativePath);
          _selectedBytes += g.entries[i].size;
        }
      }
    });
  }

  void _clearSelection() {
    setState(() {
      _selectedForDelete.clear();
      _selectedCountByGroupMd5.clear();
      _selectedBytes = 0;
    });
  }

  bool _canSelectCopy(StorageDuplicateGroup group, String relPath) {
    if (_selectedForDelete.contains(relPath)) return true;
    final selectedInGroup = _selectedCountByGroupMd5[group.md5] ?? 0;
    return selectedInGroup < group.entries.length - 1;
  }

  void _toggleCopySelection(StorageDuplicateGroup group, SyncEntry entry, bool select) {
    final path = entry.relativePath;
    setState(() {
      if (select) {
        if (_selectedForDelete.add(path)) {
          _selectedCountByGroupMd5[group.md5] = (_selectedCountByGroupMd5[group.md5] ?? 0) + 1;
          _selectedBytes += entry.size;
        }
      } else {
        if (_selectedForDelete.remove(path)) {
          final next = (_selectedCountByGroupMd5[group.md5] ?? 1) - 1;
          if (next <= 0) {
            _selectedCountByGroupMd5.remove(group.md5);
          } else {
            _selectedCountByGroupMd5[group.md5] = next;
          }
          _selectedBytes = (_selectedBytes - entry.size).clamp(0, 1 << 62);
        }
      }
    });
  }

  Future<void> _deleteSelectedDuplicates(StorageAnalysisReport report) async {
    final targets = <SyncEntry>[];
    for (final g in report.duplicateGroups) {
      final groupSelected =
          g.entries.where((e) => _selectedForDelete.contains(e.relativePath)).toList();
      if (groupSelected.length >= g.entries.length) continue; // doble garantía de seguridad
      targets.addAll(groupSelected);
    }
    if (targets.isEmpty) return;

    final bytesToFree = targets.fold<int>(0, (sum, e) => sum + e.size);
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Eliminar copias duplicadas'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Text(
            'Se enviarán ${targets.length} ${targets.length == 1 ? 'copia duplicada' : 'copias duplicadas'} '
            '(${formatBytes(bytesToFree)}) a la papelera de Google Drive.\n\n'
            'Siempre se conserva al menos 1 copia original intacta de cada archivo.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            key: const Key('confirm_delete_duplicates_btn'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.delete_outline_rounded, size: 17),
            label: const Text('Enviar a papelera'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _deleting = true;
      _cancelDeleteRequested = false;
      _deleteCompleted = 0;
      _deleteTotal = targets.length;
      _deleteFreedBytes = 0;
      _deleteCurrentPath = targets.first.relativePath;
      _statusMsg = null;
    });
    try {
      final removed = await s.trashEntries(
        targets,
        isCancelled: () => _cancelDeleteRequested || !mounted,
        onProgress: (processed, total, current, freedBytes) {
          if (!mounted) return;
          setState(() {
            _deleteCompleted = processed;
            _deleteTotal = total;
            _deleteFreedBytes = freedBytes;
            _deleteCurrentPath = current.relativePath;
          });
        },
      );
      final wasCancelled = _cancelDeleteRequested;
      final freedTotal = _deleteFreedBytes;
      final refreshed = await StorageAnalyzer.analyzeAsync(s.entries);
      if (!mounted) return;
      setState(() {
        _applyReport(refreshed);
        _deleting = false;
        _cancelDeleteRequested = false;
        _deleteCurrentPath = null;
        _statusMsg = wasCancelled
            ? 'Eliminación detenida: se enviaron $removed de ${targets.length} copias (${formatBytes(freedTotal)}) a la papelera de Drive.'
            : 'Eliminadas $removed copias duplicadas (${formatBytes(freedTotal)} enviados a la papelera de Drive).';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _cancelDeleteRequested = false;
        _deleteCurrentPath = null;
        _statusMsg = 'Error eliminando duplicados: $e';
      });
    }
  }

  Widget _buildDeleteProgressCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final ratio = _deleteTotal > 0 ? (_deleteCompleted / _deleteTotal).clamp(0.0, 1.0) : 0.0;
    final pct = (ratio * 100).round();
    final remaining = (_deleteTotal - _deleteCompleted).clamp(0, _deleteTotal);

    return Container(
      key: const Key('duplicates_delete_progress_card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cucuBlue.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2.2, color: cucuBlue),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _cancelDeleteRequested
                      ? 'Deteniendo tras completar el archivo actual…'
                      : 'Eliminando $_deleteCompleted de $_deleteTotal archivos ($pct %) · $remaining pendientes',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                key: const Key('btn_cancel_delete_duplicates'),
                onPressed: _cancelDeleteRequested
                    ? null
                    : () => setState(() => _cancelDeleteRequested = true),
                icon: const Icon(Icons.stop_circle_outlined, size: 17),
                label: Text(_cancelDeleteRequested ? 'Cancelando…' : 'Cancelar'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: _deleteTotal > 0 ? ratio : null,
              minHeight: 7,
              backgroundColor: scheme.surfaceContainerHighest,
              color: cucuBlue,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  _deleteCurrentPath != null ? 'Actual: $_deleteCurrentPath' : 'Procesando…',
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                '${formatBytes(_deleteFreedBytes)} liberados',
                style: t.labelSmall?.copyWith(
                  color: const Color(0xFF16A34A),
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final report = _report;

    return PopScope(
      canPop: !_deleting,
      child: Scaffold(
        key: const Key('storage_analyzer_screen'),
        backgroundColor: scheme.surface,
        appBar: AppBar(
          leading: IconButton(
            tooltip: _deleting ? 'Espera o cancela la eliminación en curso' : 'Volver',
            icon: const Icon(Icons.arrow_back_rounded),
            onPressed: _deleting ? null : () => Navigator.of(context).maybePop(),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Analizador de espacio y duplicados',
                style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              Text(
                report == null
                    ? 'Analizando índice de archivos…'
                    : '${report.totalFiles} archivos indexados · ${formatBytes(report.totalBytes)}'
                        '${report.totalWastedBytes > 0 ? ' · ${formatBytes(report.totalWastedBytes)} duplicados' : ''}',
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          actions: [
            TextButton.icon(
              onPressed: (_analyzing || _deleting) ? null : _runAnalysisAsync,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Actualizar'),
            ),
            const SizedBox(width: 8),
          ],
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1020),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
              child: _analyzing || report == null
                  ? const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(strokeWidth: 2.5),
                          SizedBox(height: 12),
                          Text('Analizando espacio y hashes MD5 en segundo plano…'),
                        ],
                      ),
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: SegmentedButton<int>(
                                segments: [
                                  const ButtonSegment<int>(
                                    value: 0,
                                    icon: Icon(Icons.folder_copy_outlined, size: 17),
                                    label: Text('Espacio ocupado'),
                                  ),
                                  ButtonSegment<int>(
                                    value: 1,
                                    icon: const Icon(Icons.file_copy_outlined, size: 17),
                                    label: Text(
                                      'Duplicados MD5 (${report.duplicateGroups.length})',
                                    ),
                                  ),
                                ],
                                selected: {_tabIndex},
                                onSelectionChanged: _deleting
                                    ? null
                                    : (sel) => setState(() => _tabIndex = sel.first),
                              ),
                            ),
                          ],
                        ),
                        if (_deleting) ...[
                          const SizedBox(height: 12),
                          _buildDeleteProgressCard(context),
                        ],
                        if (_statusMsg != null && !_deleting) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: const Color(0xFF22C55E).withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10),
                              border:
                                  Border.all(color: const Color(0xFF22C55E).withValues(alpha: 0.4)),
                            ),
                            child: Row(
                              children: [
                                const Icon(Icons.check_circle_outline_rounded,
                                    size: 18, color: Color(0xFF16A34A)),
                                const SizedBox(width: 8),
                                Expanded(child: Text(_statusMsg!, style: t.bodySmall)),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Expanded(
                          child: _tabIndex == 0
                              ? _buildSpaceTab(context, report)
                              : _buildDuplicatesTab(context, report),
                        ),
                      ],
                    ),
            ),
          ),
        ),
        bottomNavigationBar: (_tabIndex == 1 &&
                report != null &&
                _selectedForDelete.isNotEmpty &&
                !_deleting)
            ? Container(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  border: Border(
                    top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
                  ),
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1020),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${_selectedForDelete.length} ${_selectedForDelete.length == 1 ? 'copia seleccionada' : 'copias seleccionadas'} · '
                            '${formatBytes(_selectedBytes)} por liberar en Google Drive',
                            style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ),
                        TextButton(
                          onPressed: _clearSelection,
                          child: const Text('Limpiar selección'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.icon(
                          key: const Key('btn_delete_selected_duplicates'),
                          style: FilledButton.styleFrom(
                            backgroundColor: scheme.error,
                            foregroundColor: scheme.onError,
                          ),
                          onPressed: () => _deleteSelectedDuplicates(report),
                          icon: const Icon(Icons.delete_outline_rounded, size: 18),
                          label: Text(
                            'Eliminar ${_selectedForDelete.length} (${formatBytes(_selectedBytes)})',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            : null,
      ),
    );
  }

  Widget _buildSpaceTab(BuildContext context, StorageAnalysisReport report) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    if (report.totalFiles == 0) {
      return Center(
        child: Text(
          'No hay archivos sincronizados en el índice todavía.',
          style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
      );
    }

    return ListView(
      children: [
        Text(
          'Carpetas que más espacio ocupan',
          style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        for (final folder in report.topFolders.take(15)) ...[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.folder_rounded, size: 17, color: cucuBeak),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        folder.displayName,
                        style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${formatBytes(folder.totalBytes)} (${folder.fileCount} ${folder.fileCount == 1 ? 'archivo' : 'archivos'})',
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: report.totalBytes > 0
                        ? (folder.totalBytes / report.totalBytes).clamp(0.02, 1.0)
                        : 0,
                    minHeight: 5,
                    backgroundColor: scheme.surfaceContainerHighest,
                    color: cucuBlue,
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 18),
        Text(
          'Archivos más grandes',
          style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 6),
        for (final file in report.largestFiles.take(25))
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            onTap: () => _openEntry(file),
            leading: Icon(
              file.isImage
                  ? Icons.image_outlined
                  : (_isVideoName(file.name)
                      ? Icons.movie_outlined
                      : Icons.insert_drive_file_outlined),
              size: 18,
              color: scheme.primary,
            ),
            title: Text(
              file.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              file.relativePath,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  formatBytes(file.size),
                  style: t.labelMedium?.copyWith(fontWeight: FontWeight.w700, color: cucuBlue),
                ),
                const SizedBox(width: 4),
                IconButton(
                  key: Key('largest_open_${file.relativePath}'),
                  tooltip: _openTooltipFor(file),
                  visualDensity: VisualDensity.compact,
                  icon: Icon(_openIconFor(file), size: 18, color: scheme.primary),
                  onPressed: () => _openEntry(file),
                ),
                if (!Platform.isAndroid)
                  IconButton(
                    tooltip: 'Abrir carpeta contenedora',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.folder_open_rounded, size: 18, color: scheme.onSurfaceVariant),
                    onPressed: () => _openContainingFolder(file),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildDuplicatesTab(BuildContext context, StorageAnalysisReport report) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    if (report.duplicateGroups.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.verified_outlined, size: 42, color: Color(0xFF22C55E)),
            const SizedBox(height: 10),
            Text(
              '¡Sin archivos duplicados exactos!',
              style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              'No se detectaron archivos con el mismo hash MD5 en ubicaciones distintas.',
              style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      );
    }

    final borderSide = BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              '${report.duplicateGroups.length} grupos · ${report.totalRedundantCopies} copias redundantes (${formatBytes(report.totalWastedBytes)} recuperables)',
              style: t.bodySmall?.copyWith(
                color: cucuBeak,
                fontWeight: FontWeight.w700,
              ),
            ),
            Wrap(
              spacing: 6,
              children: [
                OutlinedButton.icon(
                  key: const Key('btn_select_redundant_duplicates'),
                  onPressed: _deleting ? null : () => _selectAllRedundant(report),
                  icon: const Icon(Icons.checklist_rounded, size: 16),
                  label: const Text('Seleccionar redundantes'),
                ),
                if (_selectedForDelete.isNotEmpty)
                  TextButton(
                    onPressed: _deleting ? null : _clearSelection,
                    child: const Text('Limpiar'),
                  ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: ListView.builder(
            addAutomaticKeepAlives: false,
            itemCount: _flatDupRows.length,
            itemBuilder: (ctx, idx) {
              final row = _flatDupRows[idx];
              if (row is _DupHeaderRow) {
                final group = row.group;
                return Padding(
                  padding: EdgeInsets.only(top: row.isFirst ? 0 : 8),
                  child: ClipRRect(
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
                    child: Container(
                      key: Key('dup_group_${group.md5}'),
                      padding: const EdgeInsets.fromLTRB(10, 9, 10, 8),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerLow,
                        border: Border(
                          top: borderSide,
                          left: borderSide,
                          right: borderSide,
                          bottom: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.28)),
                        ),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.file_copy_outlined, size: 16, color: cucuBeak),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '${group.entries.length} copias idénticas · ${formatBytes(group.sizeBytes)} c/u '
                              '(MD5: ${group.md5.substring(0, group.md5.length >= 8 ? 8 : group.md5.length)})',
                              style: t.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            'Ahorro: ${formatBytes(group.wastedBytes)}',
                            style: t.labelSmall?.copyWith(
                              color: cucuBeak,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }

              final entryRow = row as _DupEntryRow;
              final group = entryRow.group;
              final entry = entryRow.entry;
              final checked = _selectedForDelete.contains(entry.relativePath);
              final allowed = _canSelectCopy(group, entry.relativePath);

              return Material(
                color: scheme.surfaceContainerLow,
                clipBehavior: Clip.antiAlias,
                shape: RoundedRectangleBorder(
                  borderRadius: entryRow.isLast
                      ? const BorderRadius.vertical(bottom: Radius.circular(12))
                      : BorderRadius.zero,
                ),
                child: Container(
                  decoration: BoxDecoration(
                    border: Border(
                      left: borderSide,
                      right: borderSide,
                      bottom: entryRow.isLast ? borderSide : BorderSide.none,
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                  child: Row(
                    children: [
                      Checkbox(
                        key: Key('dup_cb_${entry.relativePath}'),
                        value: checked,
                        onChanged: (_deleting || !allowed)
                            ? null
                            : (v) => _toggleCopySelection(group, entry, v == true),
                      ),
                      Expanded(
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => _openEntry(entry, galleryContext: group.entries),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  entry.relativePath,
                                  style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  !allowed
                                      ? 'Copia protegida (se conserva al menos 1 copia) · ${formatShortTime(entry.modifiedAt)}'
                                      : 'Modificado: ${formatShortTime(entry.modifiedAt)}',
                                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        key: Key('dup_open_${entry.relativePath}'),
                        tooltip: _openTooltipFor(entry),
                        visualDensity: VisualDensity.compact,
                        icon: Icon(_openIconFor(entry), size: 19, color: scheme.primary),
                        onPressed: () => _openEntry(entry, galleryContext: group.entries),
                      ),
                      if (!Platform.isAndroid)
                        IconButton(
                          key: Key('dup_folder_${entry.relativePath}'),
                          tooltip: 'Abrir carpeta contenedora',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.folder_open_rounded,
                            size: 18,
                            color: scheme.onSurfaceVariant,
                          ),
                          onPressed: () => _openContainingFolder(entry),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
