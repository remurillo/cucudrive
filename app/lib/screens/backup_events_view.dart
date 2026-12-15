import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../backup/backup_audit.dart';
import '../backup/backup_engine.dart';
import '../backup/backup_models.dart';
import '../i18n.dart';
import '../theme.dart';
import '../widgets.dart';

/// Diálogo reutilizable para cambiar el nombre visible de este equipo en Backups.
Future<String?> showRenameBackupDeviceDialog(
  BuildContext context,
  BackupManager bm,
) async {
  final ctrl = TextEditingController(text: bm.deviceName);
  final result = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.computer_rounded, color: cucuBlue),
          const SizedBox(width: 10),
          Flexible(child: Text(tr('backup.rename_device_title'))),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('backup.rename_device_desc'),
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: 14),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: tr('backup.rename_device_label'),
                hintText: tr('backup.rename_device_hint'),
                prefixIcon: const Icon(Icons.badge_outlined),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onSubmitted: (v) {
                if (v.trim().isNotEmpty) Navigator.of(ctx).pop(v.trim());
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: Text(tr('common.cancel')),
        ),
        FilledButton(
          onPressed: () {
            final clean = ctrl.text.trim();
            if (clean.isNotEmpty) Navigator.of(ctx).pop(clean);
          },
          child: Text(tr('backup.rename_save')),
        ),
      ],
    ),
  );
  ctrl.dispose();
  if (result != null && result.isNotEmpty) {
    await bm.setDeviceName(result);
    return result;
  }
  return null;
}

String formatBackupEventDateTime(DateTime dt) {
  final l = dt.toLocal();
  final d = '${l.day.toString().padLeft(2, '0')}/${l.month.toString().padLeft(2, '0')}/${l.year}';
  final h =
      '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}:${l.second.toString().padLeft(2, '0')}';
  return '$d · $h';
}

/// Fila reutilizable para mostrar una ejecución de backup (en Actividad → Todo y Actividad → Backups).
class BackupEventTile extends StatelessWidget {
  const BackupEventTile({
    super.key,
    required this.event,
    required this.backupManager,
    this.showSourceBadge = false,
    this.showDeviceBadge = false,
  });

  final BackupExecutionEvent event;
  final BackupManager backupManager;
  final bool showSourceBadge;
  final bool showDeviceBadge;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final linkedPlan = backupManager.planById(event.planId);
    final deviceLabel = linkedPlan != null ? backupManager.deviceLabelForPlan(linkedPlan) : null;

    final Color statusColor;
    final IconData statusIcon;
    switch (event.status) {
      case BackupEventStatus.success:
        statusColor = const Color(0xFF22C55E);
        statusIcon = Icons.check_circle_outline_rounded;
      case BackupEventStatus.warning:
        statusColor = cucuBeak;
        statusIcon = Icons.warning_amber_rounded;
      case BackupEventStatus.failed:
        statusColor = scheme.error;
        statusIcon = Icons.error_outline_rounded;
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: statusColor.withValues(alpha: 0.14),
              shape: BoxShape.circle,
            ),
            child: Icon(statusIcon, color: statusColor, size: 19),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (showSourceBadge)
                      StatusPill(
                        label: deviceLabel != null
                            ? tr('activity.badge_backup_device', {'device': deviceLabel})
                            : tr('activity.badge_backup'),
                        icon: Icons.backup_rounded,
                        color: const Color(0xFF8B5CF6),
                      ),
                    Text(
                      event.planName,
                      style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    if (!showSourceBadge && showDeviceBadge && deviceLabel != null)
                      StatusPill(
                        label: deviceLabel,
                        icon: Icons.computer_rounded,
                        color: const Color(0xFF8B5CF6),
                      ),
                    Text(
                      '· ${event.kind.label}',
                      style: t.bodySmall?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    StatusPill(
                      label: event.status.label,
                      icon: statusIcon,
                      color: statusColor,
                    ),
                    if (event.isAlert && event.reviewed)
                      StatusPill(
                        label: 'Revisado',
                        icon: Icons.done_all_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                    if (event.hasAuditLog)
                      TextButton.icon(
                        onPressed: () => showBackupAuditLogDialog(
                          context,
                          backupManager: backupManager,
                          event: event,
                        ),
                        icon: const Icon(Icons.article_outlined, size: 15),
                        label: Text(
                          event.auditEntriesCount > 0
                              ? 'Ver log (${event.auditEntriesCount})'
                              : 'Ver log',
                        ),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    if (event.isUnreviewedAlert)
                      TextButton.icon(
                        onPressed: () => backupManager.markEventReviewed(event.id),
                        icon: const Icon(Icons.done_rounded, size: 15),
                        label: const Text('Marcar revisado'),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    if (event.isAlert)
                      Tooltip(
                        message: 'Descartar notificación',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => backupManager.deleteEvent(event.id),
                          child: Padding(
                            padding: const EdgeInsets.all(3),
                            child: Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 12,
                  runSpacing: 3,
                  children: [
                    Text(
                      tr('backup.events_start', {'date': formatBackupEventDateTime(event.startedAt)}),
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    Text(
                      tr('backup.events_duration', {'duration': event.formattedDuration}),
                      style: t.labelSmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (event.transferredBytes > 0)
                      Text(
                        tr('backup.events_transferred', {'bytes': formatBytes(event.transferredBytes)}),
                        style: t.labelSmall?.copyWith(color: cucuBlue, fontWeight: FontWeight.w600),
                      ),
                    if (event.savedBytes > 0)
                      Text(
                        tr('backup.events_saved', {'bytes': formatBytes(event.savedBytes)}),
                        style: t.labelSmall?.copyWith(color: cucuBeak, fontWeight: FontWeight.w600),
                      ),
                  ],
                ),
                if (event.summary.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    event.summary,
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
                if (event.errorDetail != null && event.errorDetail!.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    event.errorDetail!,
                    style: t.labelSmall?.copyWith(
                      color: event.reviewed
                          ? scheme.onSurfaceVariant
                          : (event.status == BackupEventStatus.warning ? cucuBeak : scheme.error),
                    ),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Sección filtrable de eventos y ejecuciones de Backup (mostrada en Actividad → Backups).
class BackupEventsSection extends StatefulWidget {
  const BackupEventsSection({
    super.key,
    required this.backupManager,
  });

  final BackupManager backupManager;

  @override
  State<BackupEventsSection> createState() => _BackupEventsSectionState();
}

class _BackupEventsSectionState extends State<BackupEventsSection> {
  BackupEventStatus? _statusFilter;
  String? _planFilter;

  BackupManager get bm => widget.backupManager;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final allEvents = bm.events;
    final hasMultipleDevices = bm.plansGroupedByDevice.length > 1;

    final filtered = allEvents.where((ev) {
      if (_statusFilter != null && ev.status != _statusFilter) return false;
      if (_planFilter != null && ev.planId != _planFilter) return false;
      return true;
    }).toList();

    return SectionCard(
      title: tr('backup.events_title'),
      subtitle: tr('backup.events_subtitle'),
      trailing: allEvents.isEmpty
          ? null
          : Wrap(
              spacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (bm.unreviewedAlertCount > 0)
                  TextButton.icon(
                    onPressed: () => bm.markAllAlertsReviewed(),
                    icon: const Icon(Icons.done_all_rounded, size: 17),
                    label: const Text('Marcar revisados'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                TextButton.icon(
                  onPressed: () => bm.clearEvents(),
                  icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                  label: Text(tr('backup.events_clear')),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
      children: [
        if (allEvents.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ChoiceChip(
                  label: Text(tr('backup.events_all', {'count': allEvents.length})),
                  selected: _statusFilter == null,
                  onSelected: (_) => setState(() => _statusFilter = null),
                ),
                ChoiceChip(
                  label: Text(tr('backup.events_ok')),
                  selected: _statusFilter == BackupEventStatus.success,
                  onSelected: (_) => setState(() => _statusFilter = BackupEventStatus.success),
                ),
                ChoiceChip(
                  label: Text(tr('backup.events_warn')),
                  selected: _statusFilter == BackupEventStatus.warning,
                  onSelected: (_) => setState(() => _statusFilter = BackupEventStatus.warning),
                ),
                ChoiceChip(
                  label: Text(tr('backup.events_err')),
                  selected: _statusFilter == BackupEventStatus.failed,
                  onSelected: (_) => setState(() => _statusFilter = BackupEventStatus.failed),
                ),
                if (bm.plans.length > 1)
                  DropdownButton<String?>(
                    value: bm.plans.any((p) => p.id == _planFilter) ? _planFilter : null,
                    underline: const SizedBox.shrink(),
                    isDense: true,
                    items: [
                      DropdownMenuItem<String?>(
                        value: null,
                        child: Text(tr('backup.events_all_plans')),
                      ),
                      for (final p in bm.plans)
                        DropdownMenuItem<String?>(
                          value: p.id,
                          child: Text(
                            hasMultipleDevices ? '${bm.deviceLabelForPlan(p)} · ${p.name}' : p.name,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) => setState(() => _planFilter = v),
                  ),
              ],
            ),
          ),
        if (filtered.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Center(
              child: Text(
                allEvents.isEmpty
                    ? tr('backup.events_empty')
                    : tr('backup.events_empty_filter'),
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            ),
          )
        else
          for (var i = 0; i < filtered.length && i < 100; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.25),
              ),
            BackupEventTile(
              event: filtered[i],
              backupManager: bm,
              showDeviceBadge: hasMultipleDevices,
            ),
          ],
      ],
    );
  }
}

/// Abre el visor completo del registro de auditoría de una ejecución de plan.
Future<void> showBackupAuditLogDialog(
  BuildContext context, {
  required BackupManager backupManager,
  required BackupExecutionEvent event,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _BackupAuditLogDialog(
      backupManager: backupManager,
      event: event,
    ),
  );
}

enum _AuditFilter { all, transferred, skipped, removed, alerts }

class _BackupAuditLogDialog extends StatefulWidget {
  const _BackupAuditLogDialog({
    required this.backupManager,
    required this.event,
  });

  final BackupManager backupManager;
  final BackupExecutionEvent event;

  @override
  State<_BackupAuditLogDialog> createState() => _BackupAuditLogDialogState();
}

class _BackupAuditLogDialogState extends State<_BackupAuditLogDialog> {
  final TextEditingController _searchCtrl = TextEditingController();
  _AuditFilter _filter = _AuditFilter.all;
  bool _loading = true;
  bool _reviewed = false;
  List<BackupAuditEntry> _entries = const [];
  String? _statusMsg;

  @override
  void initState() {
    super.initState();
    _reviewed = widget.event.reviewed;
    _load();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final loaded = await widget.backupManager.loadAuditEntries(widget.event.id);
    if (mounted) {
      setState(() {
        _entries = loaded;
        _loading = false;
      });
    }
  }

  bool _matchesFilter(BackupAuditEntry e) {
    switch (_filter) {
      case _AuditFilter.all:
        return true;
      case _AuditFilter.transferred:
        return e.action == AuditEntryAction.uploaded ||
            e.action == AuditEntryAction.restored ||
            e.action == AuditEntryAction.symlink ||
            e.action == AuditEntryAction.hardlink ||
            e.action == AuditEntryAction.verifiedOk;
      case _AuditFilter.skipped:
        return e.action == AuditEntryAction.skippedUnchanged ||
            e.action == AuditEntryAction.skippedExisting ||
            e.action == AuditEntryAction.excluded;
      case _AuditFilter.removed:
        return e.action == AuditEntryAction.deleted || e.action == AuditEntryAction.keptMissing;
      case _AuditFilter.alerts:
        return e.action == AuditEntryAction.warning ||
            e.action == AuditEntryAction.error ||
            e.action == AuditEntryAction.verifiedError;
    }
  }

  Color _actionColor(AuditEntryAction a, ColorScheme scheme) {
    switch (a) {
      case AuditEntryAction.uploaded:
      case AuditEntryAction.restored:
      case AuditEntryAction.verifiedOk:
        return const Color(0xFF22C55E);
      case AuditEntryAction.symlink:
      case AuditEntryAction.hardlink:
      case AuditEntryAction.metadata:
        return cucuBlue;
      case AuditEntryAction.skippedUnchanged:
      case AuditEntryAction.skippedExisting:
      case AuditEntryAction.excluded:
        return scheme.onSurfaceVariant;
      case AuditEntryAction.deleted:
      case AuditEntryAction.warning:
      case AuditEntryAction.paused:
        return cucuBeak;
      case AuditEntryAction.error:
      case AuditEntryAction.verifiedError:
        return scheme.error;
      case AuditEntryAction.keptMissing:
      case AuditEntryAction.resumed:
      case AuditEntryAction.info:
        return scheme.primary;
    }
  }

  Future<void> _copyLog() async {
    final text = await widget.backupManager.exportAuditLogText(widget.event);
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      setState(() => _statusMsg = 'Log completo copiado al portapapeles.');
    }
  }

  Future<void> _exportLog() async {
    final safeName = widget.event.planName.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final text = await widget.backupManager.exportAuditLogText(widget.event);
    final savedUri = await FilePicker.saveFile(
      dialogTitle: 'Exportar log de auditoría',
      fileName: 'cucudrive_audit_${safeName}_${widget.event.id}.log',
      bytes: Uint8List.fromList(utf8.encode(text)),
    );
    if (savedUri == null) return;
    final savedPath = savedUri.isScheme('file') ? savedUri.toFilePath() : savedUri.toString();
    if (mounted) {
      setState(() => _statusMsg = 'Log exportado en $savedPath');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final query = _searchCtrl.text.trim().toLowerCase();

    final visible = _entries.where((e) {
      if (!_matchesFilter(e)) return false;
      if (query.isEmpty) return true;
      return (e.path?.toLowerCase().contains(query) ?? false) ||
          e.message.toLowerCase().contains(query) ||
          e.action.tag.toLowerCase().contains(query);
    }).toList();

    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.article_outlined, color: cucuBlue),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Registro de auditoría · ${widget.event.planName}',
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  '${widget.event.kind.label} · ${formatBackupEventDateTime(widget.event.startedAt)} · ${widget.event.formattedDuration}',
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 780,
        height: 490,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ChoiceChip(
                  label: Text('Todo (${_entries.length})'),
                  selected: _filter == _AuditFilter.all,
                  onSelected: (_) => setState(() => _filter = _AuditFilter.all),
                ),
                ChoiceChip(
                  label: const Text('Subidos / Restaurados'),
                  selected: _filter == _AuditFilter.transferred,
                  onSelected: (_) => setState(() => _filter = _AuditFilter.transferred),
                ),
                ChoiceChip(
                  label: const Text('Omitidos / Excluidos'),
                  selected: _filter == _AuditFilter.skipped,
                  onSelected: (_) => setState(() => _filter = _AuditFilter.skipped),
                ),
                ChoiceChip(
                  label: const Text('Inactivados'),
                  selected: _filter == _AuditFilter.removed,
                  onSelected: (_) => setState(() => _filter = _AuditFilter.removed),
                ),
                ChoiceChip(
                  label: const Text('Avisos y errores'),
                  selected: _filter == _AuditFilter.alerts,
                  onSelected: (_) => setState(() => _filter = _AuditFilter.alerts),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                hintText: 'Filtrar por ruta de archivo, etiqueta o mensaje…',
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                suffixIcon: query.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear_rounded, size: 17),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() {});
                        },
                      ),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
            if (_statusMsg != null) ...[
              const SizedBox(height: 6),
              Text(
                _statusMsg!,
                style: t.labelSmall?.copyWith(color: const Color(0xFF22C55E), fontWeight: FontWeight.w600),
              ),
            ],
            const SizedBox(height: 10),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLowest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
                ),
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : visible.isEmpty
                        ? Center(
                            child: Text(
                              _entries.isEmpty
                                  ? 'No hay líneas detalladas guardadas para esta ejecución.'
                                  : 'Ninguna entrada coincide con el filtro actual.',
                              style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.all(10),
                            itemCount: visible.length,
                            separatorBuilder: (_, _) => Divider(
                              height: 1,
                              color: scheme.outlineVariant.withValues(alpha: 0.2),
                            ),
                            itemBuilder: (_, i) {
                              final entry = visible[i];
                              final color = _actionColor(entry.action, scheme);
                              final lt = entry.timestamp.toLocal();
                              final hms =
                                  '${lt.hour.toString().padLeft(2, '0')}:${lt.minute.toString().padLeft(2, '0')}:${lt.second.toString().padLeft(2, '0')}';
                              return Padding(
                                padding: const EdgeInsets.symmetric(vertical: 5),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      hms,
                                      style: t.labelSmall?.copyWith(
                                        fontFamily: 'monospace',
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: color.withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        entry.action.tag,
                                        style: t.labelSmall?.copyWith(
                                          fontFamily: 'monospace',
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          color: color,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: SelectableText.rich(
                                        TextSpan(
                                          style: t.bodySmall?.copyWith(
                                            fontFamily: 'monospace',
                                            fontSize: 12,
                                          ),
                                          children: [
                                            if (entry.path != null && entry.path!.isNotEmpty)
                                              TextSpan(
                                                text: '${entry.path}  ',
                                                style: TextStyle(
                                                  fontWeight: FontWeight.w700,
                                                  color: scheme.onSurface,
                                                ),
                                              ),
                                            TextSpan(
                                              text: entry.message,
                                              style: TextStyle(color: scheme.onSurfaceVariant),
                                            ),
                                            if (entry.bytes != null && entry.bytes! > 0)
                                              TextSpan(
                                                text: ' (${formatBytes(entry.bytes!)})',
                                                style: const TextStyle(
                                                  color: cucuBlue,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (widget.event.isAlert && !_reviewed)
          FilledButton.tonalIcon(
            onPressed: () async {
              await widget.backupManager.markEventReviewed(widget.event.id);
              if (mounted) {
                setState(() {
                  _reviewed = true;
                  _statusMsg = 'Evento marcado como revisado.';
                });
              }
            },
            icon: const Icon(Icons.done_rounded, size: 16),
            label: const Text('Marcar revisado'),
          ),
        OutlinedButton.icon(
          onPressed: _entries.isEmpty ? null : _copyLog,
          icon: const Icon(Icons.copy_rounded, size: 16),
          label: const Text('Copiar log'),
        ),
        OutlinedButton.icon(
          onPressed: _entries.isEmpty ? null : _exportLog,
          icon: const Icon(Icons.download_rounded, size: 16),
          label: const Text('Exportar .log'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cerrar'),
        ),
      ],
    );
  }
}
