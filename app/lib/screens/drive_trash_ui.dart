import 'package:material_ui/material_ui.dart';

import '../backup/backup_engine.dart';
import '../i18n.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../widgets.dart';

/// Abre un diálogo de confirmación clara antes de vaciar permanentemente la Papelera de Google Drive.
Future<void> showEmptyDriveTrashDialog(
  BuildContext context,
  AppState appState,
) async {
  if (appState.isEmptyingDriveTrash) return;
  final trashBytes = appState.storageTrashBytes;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final scheme = Theme.of(ctx).colorScheme;
      final t = Theme.of(ctx).textTheme;
      return AlertDialog(
        title: Row(
          children: [
            Icon(Icons.delete_forever_rounded, color: scheme.error),
            const SizedBox(width: 10),
            const Flexible(child: Text('Vaciar papelera de Google Drive')),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                trashBytes > 0
                    ? 'Actualmente la papelera de Google Drive ocupa ${formatBytes(trashBytes)} de tu cuota.'
                    : 'Se enviará la orden de vaciar todos los elementos presentes en la papelera de Google Drive.',
                style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.error.withValues(alpha: 0.5)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.warning_amber_rounded, color: scheme.error, size: 19),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Esta acción es permanente e irreversible: eliminará definitivamente TODOS los archivos de la papelera de tu cuenta de Google Drive (incluidos los que hayas borrado fuera de CucuDrive).',
                        style: t.bodySmall?.copyWith(color: scheme.onSurface),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: scheme.error),
            icon: const Icon(Icons.delete_forever_rounded, size: 17),
            label: Text(
              trashBytes > 0
                  ? 'Liberar ${formatBytes(trashBytes)}'
                  : 'Vaciar papelera',
            ),
          ),
        ],
      );
    },
  );
  if (confirmed != true || !context.mounted) return;

  try {
    final freed = await appState.emptyDriveTrash();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            freed > 0
                ? 'Vaciado de papelera enviado a Google Drive (${formatBytes(freed)}). La cuota se actualizará en unos segundos.'
                : 'Papelera de Google Drive vaciada correctamente.',
          ),
        ),
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo vaciar la papelera de Drive: $e')),
      );
    }
  }
}

/// Abre un diálogo de confirmación antes de vaciar permanentemente la papelera local de seguridad
/// (`~/.local/share/cucudrive/papelera_local/`).
Future<void> showEmptyLocalTrashDialog(
  BuildContext context,
  AppState appState,
) async {
  if (appState.isEmptyingLocalTrash) return;

  final trashBytes = appState.localTrashBytes;
  final fileCount = appState.localTrashFileCount;
  final fileWord = CucuI18n.instance.isSpanish
      ? (fileCount == 1 ? 'archivo' : 'archivos')
      : (fileCount == 1 ? 'file' : 'files');

  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final scheme = Theme.of(ctx).colorScheme;
      final t = Theme.of(ctx).textTheme;
      return AlertDialog(
        title: Row(
          children: [
            Icon(Icons.folder_delete_outlined, color: scheme.error),
            const SizedBox(width: 10),
            Flexible(child: Text(tr('settings.local_trash_dialog_title'))),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                trashBytes > 0 || fileCount > 0
                    ? tr('settings.local_trash_dialog_size', {
                        'size': formatBytes(trashBytes),
                        'count': fileCount,
                        'fileWord': fileWord,
                      })
                    : tr('settings.local_trash_dialog_empty_msg'),
                style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.errorContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.error.withValues(alpha: 0.5)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.info_outline_rounded, color: scheme.error, size: 19),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        tr('settings.local_trash_dialog_warning', {
                          'path': appState.localTrashDir.path,
                        }),
                        style: t.bodySmall?.copyWith(color: scheme.onSurface),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(tr('common.cancel')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: scheme.error),
            icon: const Icon(Icons.delete_forever_rounded, size: 17),
            label: Text(
              trashBytes > 0
                  ? tr('settings.local_trash_dialog_confirm', {'size': formatBytes(trashBytes)})
                  : tr('sidebar.trash_empty_action'),
            ),
          ),
        ],
      );
    },
  );
  if (confirmed != true || !context.mounted) return;

  try {
    final freed = await appState.emptyLocalTrash();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            freed > 0
                ? tr('settings.local_trash_dialog_freed_snack', {'size': formatBytes(freed)})
                : tr('settings.local_trash_dialog_done_snack'),
          ),
        ),
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr('settings.local_trash_dialog_err_snack', {'error': '$e'})),
        ),
      );
    }
  }
}

/// Franja discreta y no bloqueante que informa en vivo de la limpieza silenciosa de
/// contenedores `.cucupack` y snapshots huérfanos en Google Drive en segundo plano.
class BackgroundCleanupBanner extends StatelessWidget {
  const BackgroundCleanupBanner({
    super.key,
    required this.backupManager,
    this.padding = EdgeInsets.zero,
  });

  final BackupManager backupManager;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final st = backupManager.backgroundCleanupStatus;
    if (!st.hasWork) return const SizedBox.shrink();

    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final accent = st.paused ? cucuBeak : cucuBlue;
    final pct = (st.fraction * 100).toStringAsFixed(0);

    return Padding(
      padding: padding,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: accent.withValues(alpha: 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  st.paused
                      ? Icons.pause_circle_outline_rounded
                      : Icons.cleaning_services_rounded,
                  size: 17,
                  color: accent,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    st.paused
                        ? 'Limpieza en segundo plano en pausa · ${st.pendingCount} pendientes (no bloquea otras funciones)'
                        : 'Limpiando Google Drive en segundo plano · ${st.completedCount} / ${st.totalCount}'
                            '${st.reclaimedBytes > 0 ? ' (${formatBytes(st.reclaimedBytes)} enviados a papelera)' : ''}',
                    style: t.bodySmall?.copyWith(fontWeight: FontWeight.w700),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                TextButton.icon(
                  onPressed: st.paused
                      ? backupManager.resumeBackgroundCleanup
                      : backupManager.pauseBackgroundCleanup,
                  icon: Icon(
                    st.paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                    size: 15,
                  ),
                  label: Text(st.paused ? 'Reanudar' : 'Pausar'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
                const SizedBox(width: 6),
                StatusPill(
                  label: st.paused ? 'Pausado' : '$pct%',
                  icon: st.paused ? Icons.pause_rounded : Icons.auto_delete_outlined,
                  color: accent,
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: st.totalCount > 0 ? st.fraction : (st.paused ? 0.0 : null),
                minHeight: 4,
                color: accent,
                backgroundColor: scheme.surfaceContainerLow,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
