import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../models.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../widgets.dart';

/// Abre el diálogo de Historial de versiones de Google Drive para un archivo sincronizado.
Future<SyncEntry?> showDriveRevisionsDialog(
  BuildContext context, {
  required AppState state,
  required SyncEntry entry,
  Future<String?> Function()? pickDownloadDirOverride,
}) {
  return showDialog<SyncEntry>(
    context: context,
    builder: (_) => DriveRevisionsDialog(
      state: state,
      entry: entry,
      pickDownloadDirOverride: pickDownloadDirOverride,
    ),
  );
}

class DriveRevisionsDialog extends StatefulWidget {
  const DriveRevisionsDialog({
    super.key,
    required this.state,
    required this.entry,
    this.pickDownloadDirOverride,
  });

  final AppState state;
  final SyncEntry entry;
  final Future<String?> Function()? pickDownloadDirOverride;

  @override
  State<DriveRevisionsDialog> createState() => _DriveRevisionsDialogState();
}

class _DriveRevisionsDialogState extends State<DriveRevisionsDialog> {
  late SyncEntry _entry;
  bool _loading = true;
  bool _busyAction = false;
  String? _busyLabel;
  double? _progress;
  String? _error;
  String? _statusMessage;
  List<DriveFileRevision> _revisions = const [];
  SyncEntry? _restoredEntry;

  @override
  void initState() {
    super.initState();
    _entry = widget.entry;
    _loadRevisions();
  }

  Future<void> _loadRevisions() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.state.listDriveFileRevisions(_entry);
      if (!mounted) return;
      setState(() {
        _revisions = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e'.replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  String _formatDateTime(DateTime dt) {
    final l = dt.toLocal();
    final dd = l.day.toString().padLeft(2, '0');
    final mm = l.month.toString().padLeft(2, '0');
    final hh = l.hour.toString().padLeft(2, '0');
    final mi = l.minute.toString().padLeft(2, '0');
    return '$dd/$mm/${l.year} · $hh:$mi';
  }

  String _buildSuggestedDownloadFilename(DriveFileRevision rev) {
    final l = rev.modifiedAt.toLocal();
    final stamp =
        '${l.year}${l.month.toString().padLeft(2, '0')}${l.day.toString().padLeft(2, '0')}-'
        '${l.hour.toString().padLeft(2, '0')}${l.minute.toString().padLeft(2, '0')}';
    final ext = p.extension(_entry.name);
    final stem = ext.isEmpty
        ? _entry.name
        : _entry.name.substring(0, _entry.name.length - ext.length);
    return '${stem}_v_$stamp$ext';
  }

  File _uniqueTargetFile(String dirPath, String fileName) {
    var candidate = File(p.join(dirPath, fileName));
    if (!candidate.existsSync()) return candidate;
    final ext = p.extension(fileName);
    final stem = ext.isEmpty ? fileName : fileName.substring(0, fileName.length - ext.length);
    for (var i = 2; i < 1000; i++) {
      candidate = File(p.join(dirPath, '${stem}_$i$ext'));
      if (!candidate.existsSync()) return candidate;
    }
    return File(p.join(dirPath, '${stem}_${DateTime.now().millisecondsSinceEpoch}$ext'));
  }

  Future<void> _downloadRevision(DriveFileRevision rev) async {
    final String? dirPath;
    if (widget.pickDownloadDirOverride != null) {
      dirPath = await widget.pickDownloadDirOverride!();
    } else {
      dirPath = await FilePicker.getDirectoryPath(
        dialogTitle: 'Elige la carpeta donde guardar esta versión',
      );
    }
    if (dirPath == null || dirPath.trim().isEmpty || !mounted) return;

    final targetFile = _uniqueTargetFile(dirPath, _buildSuggestedDownloadFilename(rev));
    setState(() {
      _busyAction = true;
      _busyLabel = 'Descargando versión del ${_formatDateTime(rev.modifiedAt)}…';
      _progress = 0;
      _error = null;
      _statusMessage = null;
    });
    try {
      final saved = await widget.state.downloadDriveFileRevision(
        entry: _entry,
        revision: rev,
        targetFile: targetFile,
        onProgress: (done, total) {
          if (!mounted) return;
          setState(() {
            _progress = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _busyAction = false;
        _busyLabel = null;
        _progress = null;
        _statusMessage = 'Versión guardada en: ${saved.path}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyAction = false;
        _busyLabel = null;
        _progress = null;
        _error = 'Error al descargar versión: ${'$e'.replaceFirst('Exception: ', '')}';
      });
    }
  }

  Future<void> _restoreRevision(DriveFileRevision rev) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restaurar versión anterior'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 430),
          child: Text(
            '¿Restaurar la versión de «${_entry.name}» del ${_formatDateTime(rev.modifiedAt)} '
            '(${formatBytes(rev.size)})?\n\n'
            'Se reemplazará el archivo actual en Google Drive y en tu carpeta local sincronizada. '
            'La versión actual permanecerá igualmente guardada en el historial de Google Drive.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            key: const Key('rev_restore_confirm_btn'),
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.restore_rounded, size: 17),
            label: const Text('Restaurar versión'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _busyAction = true;
      _busyLabel = 'Restaurando versión del ${_formatDateTime(rev.modifiedAt)}…';
      _progress = 0;
      _error = null;
      _statusMessage = null;
    });

    try {
      final updated = await widget.state.restoreDriveFileRevision(
        entry: _entry,
        revision: rev,
        onProgress: (done, total) {
          if (!mounted) return;
          setState(() {
            _progress = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
          });
        },
      );
      if (!mounted) return;
      _entry = updated;
      _restoredEntry = updated;
      final refreshed = await widget.state.listDriveFileRevisions(_entry);
      if (!mounted) return;
      setState(() {
        _revisions = refreshed;
        _busyAction = false;
        _busyLabel = null;
        _progress = null;
        _statusMessage =
            'Versión del ${_formatDateTime(rev.modifiedAt)} restaurada correctamente como versión actual.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyAction = false;
        _busyLabel = null;
        _progress = null;
        _error = 'Error restaurando versión: ${'$e'.replaceFirst('Exception: ', '')}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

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
            child: const Icon(Icons.history_rounded, color: cucuBlue, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Historial de versiones (Google Drive)',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  _entry.relativePath,
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(Icons.info_outline_rounded, size: 16, color: scheme.onSurfaceVariant),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Google Drive conserva revisiones anteriores hasta 30 días (o permanentemente si están fijadas). '
                        'Puedes descargar una copia o restaurar una versión anterior sin abrir el navegador.',
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.3),
                      ),
                    ),
                  ],
                ),
              ),
              if (_busyAction) ...[
                const SizedBox(height: 10),
                LinearProgressIndicator(value: _progress),
                if (_busyLabel != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    _busyLabel!,
                    style: t.bodySmall?.copyWith(color: cucuBlue, fontWeight: FontWeight.w600),
                  ),
                ],
              ],
              if (_statusMessage != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF22C55E).withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFF22C55E).withValues(alpha: 0.4)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.check_circle_outline_rounded,
                          size: 18, color: Color(0xFF16A34A)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _statusMessage!,
                          style: t.bodySmall?.copyWith(color: scheme.onSurface),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: scheme.error.withValues(alpha: 0.5)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.error_outline_rounded, size: 18, color: scheme.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _error!,
                          style: t.bodySmall?.copyWith(color: scheme.error),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 36),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(strokeWidth: 2.5),
                      SizedBox(height: 12),
                      Text('Consultando versiones en Google Drive…'),
                    ],
                  ),
                )
              else if (_revisions.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.history_toggle_off_rounded,
                        size: 38,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'No hay versiones anteriores disponibles en Google Drive.',
                        style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: _revisions.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.35),
                    ),
                    itemBuilder: (ctx, idx) {
                      final rev = _revisions[idx];
                      final isCurrent = idx == 0;
                      final author = rev.lastModifyingUserName ?? rev.lastModifyingUserEmail;
                      return Padding(
                        key: Key('rev_row_${rev.id}'),
                        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: (isCurrent
                                        ? const Color(0xFF22C55E)
                                        : scheme.onSurfaceVariant)
                                    .withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(9),
                              ),
                              child: Icon(
                                isCurrent
                                    ? Icons.check_circle_outline_rounded
                                    : Icons.history_rounded,
                                size: 18,
                                color: isCurrent
                                    ? const Color(0xFF16A34A)
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        _formatDateTime(rev.modifiedAt),
                                        style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                                      ),
                                      if (isCurrent)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 1),
                                          decoration: BoxDecoration(
                                            color:
                                                const Color(0xFF22C55E).withValues(alpha: 0.15),
                                            borderRadius: BorderRadius.circular(999),
                                          ),
                                          child: Text(
                                            'Actual',
                                            style: t.labelSmall?.copyWith(
                                              color: const Color(0xFF16A34A),
                                              fontWeight: FontWeight.w700,
                                              fontSize: 10.5,
                                            ),
                                          ),
                                        ),
                                      if (rev.keepForever)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 6, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: cucuBlue.withValues(alpha: 0.14),
                                            borderRadius: BorderRadius.circular(999),
                                          ),
                                          child: Text(
                                            'Permanente',
                                            style: t.labelSmall?.copyWith(
                                              color: cucuBlue,
                                              fontWeight: FontWeight.w700,
                                              fontSize: 10.5,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${formatBytes(rev.size)}'
                                    '${author != null && author.isNotEmpty ? ' · $author' : ''}',
                                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                OutlinedButton.icon(
                                  key: Key('rev_download_${rev.id}'),
                                  onPressed: _busyAction ? null : () => _downloadRevision(rev),
                                  icon: const Icon(Icons.download_rounded, size: 16),
                                  label: const Text('Descargar'),
                                ),
                                if (!isCurrent)
                                  FilledButton.tonalIcon(
                                    key: Key('rev_restore_${rev.id}'),
                                    onPressed: _busyAction ? null : () => _restoreRevision(rev),
                                    icon: const Icon(Icons.restore_rounded, size: 16),
                                    label: const Text('Restaurar'),
                                  ),
                              ],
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
      ),
      actions: [
        TextButton.icon(
          onPressed: (_loading || _busyAction) ? null : _loadRevisions,
          icon: const Icon(Icons.refresh_rounded, size: 17),
          label: const Text('Actualizar'),
        ),
        FilledButton(
          onPressed: _busyAction ? null : () => Navigator.of(context).pop(_restoredEntry),
          child: const Text('Cerrar'),
        ),
      ],
    );
  }
}
