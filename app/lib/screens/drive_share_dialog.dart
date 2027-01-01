import 'package:material_ui/material_ui.dart';

import '../models.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../window_bar.dart';

/// Abre el gestor de compartir y permisos de Google Drive para un archivo o carpeta.
Future<void> showDriveShareDialog(
  BuildContext context, {
  required AppState state,
  required SyncEntry entry,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => DriveShareDialog(state: state, entry: entry),
  );
}

class DriveShareDialog extends StatefulWidget {
  const DriveShareDialog({
    super.key,
    required this.state,
    required this.entry,
  });

  final AppState state;
  final SyncEntry entry;

  @override
  State<DriveShareDialog> createState() => _DriveShareDialogState();
}

class _DriveShareDialogState extends State<DriveShareDialog> {
  bool _loading = true;
  bool _busy = false;
  bool _allowEdit = false;
  String? _activeLink;
  String? _statusMsg;
  String? _error;
  List<DrivePermissionItem> _permissions = const [];

  @override
  void initState() {
    super.initState();
    _loadPermissions();
  }

  Future<void> _loadPermissions() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final perms = await widget.state.listPermissionsForEntry(widget.entry);
      if (!mounted) return;
      final anyone = perms.where((p) => p.isAnyoneLink).firstOrNull;
      final webUri = widget.state.driveWebUriForEntry(widget.entry);
      setState(() {
        _permissions = perms;
        if (anyone != null) {
          _allowEdit = anyone.canEdit;
          _activeLink ??= webUri?.toString();
        } else {
          _activeLink = null;
        }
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

  Future<void> _createAndCopyLink() async {
    setState(() {
      _busy = true;
      _error = null;
      _statusMsg = null;
    });
    try {
      final res = await widget.state.createOrGetShareLinkForEntry(
        widget.entry,
        allowEdit: _allowEdit,
      );
      await copyTextToDesktopClipboard(res.url);
      final refreshed = await widget.state.listPermissionsForEntry(widget.entry);
      if (!mounted) return;
      setState(() {
        _permissions = refreshed;
        _activeLink = res.url;
        _busy = false;
        _statusMsg = res.publicShared
            ? 'Enlace compartido (${_allowEdit ? 'Edición' : 'Solo lectura'}) creado y copiado al portapapeles.'
            : 'Enlace copiado (tu cuenta restringe enlaces públicos «Cualquiera con el enlace»).';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'No se pudo crear el enlace: ${'$e'.replaceFirst('Exception: ', '')}';
      });
    }
  }

  Future<void> _revokePermission(DrivePermissionItem perm) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Revocar acceso'),
        content: Text(
          '¿Seguro que deseas revocar el acceso de «${perm.targetLabel}» (${perm.roleLabel}) '
          'sobre «${widget.entry.name}»?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            key: const Key('confirm_revoke_perm_btn'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Revocar'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _busy = true;
      _error = null;
      _statusMsg = null;
    });
    try {
      await widget.state.revokePermissionForEntry(
        entry: widget.entry,
        permissionId: perm.id,
      );
      final refreshed = await widget.state.listPermissionsForEntry(widget.entry);
      if (!mounted) return;
      final stillAnyone = refreshed.any((p) => p.isAnyoneLink);
      setState(() {
        _permissions = refreshed;
        if (!stillAnyone) _activeLink = null;
        _busy = false;
        _statusMsg = 'Acceso revocado para «${perm.targetLabel}».';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Error revocando permiso: ${'$e'.replaceFirst('Exception: ', '')}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final anyonePerm = _permissions.where((p) => p.isAnyoneLink).firstOrNull;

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
            child: const Icon(Icons.share_outlined, color: cucuBlue, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Compartir en Google Drive',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  widget.entry.relativePath,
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
        width: 540,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 480),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Enlace público («Cualquiera con el enlace»)',
                      style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        SegmentedButton<bool>(
                          segments: const [
                            ButtonSegment<bool>(
                              value: false,
                              icon: Icon(Icons.visibility_outlined, size: 16),
                              label: Text('Solo lectura'),
                            ),
                            ButtonSegment<bool>(
                              value: true,
                              icon: Icon(Icons.edit_outlined, size: 16),
                              label: Text('Edición'),
                            ),
                          ],
                          selected: {_allowEdit},
                          onSelectionChanged: _busy
                              ? null
                              : (sel) => setState(() => _allowEdit = sel.first),
                        ),
                        FilledButton.icon(
                          key: const Key('btn_create_share_link'),
                          onPressed: _busy ? null : _createAndCopyLink,
                          icon: const Icon(Icons.link_rounded, size: 17),
                          label: Text(
                            anyonePerm == null ? 'Crear y copiar enlace' : 'Actualizar y copiar',
                          ),
                        ),
                      ],
                    ),
                    if (_activeLink != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: SelectableText(
                                _activeLink!,
                                style: t.bodySmall?.copyWith(fontFamily: 'monospace'),
                                maxLines: 1,
                              ),
                            ),
                            IconButton(
                              tooltip: 'Copiar enlace',
                              icon: const Icon(Icons.copy_rounded, size: 17),
                              onPressed: () async {
                                await copyTextToDesktopClipboard(_activeLink!);
                                if (mounted) {
                                  setState(() => _statusMsg = 'Enlace copiado al portapapeles.');
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (_busy) ...[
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
              const SizedBox(height: 12),
              Text(
                'Permisos y accesos activos',
                style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
                )
              else if (_permissions.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Text(
                    'No hay permisos externos activos.',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: _permissions.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.35),
                    ),
                    itemBuilder: (ctx, i) {
                      final perm = _permissions[i];
                      return ListTile(
                        key: Key('perm_row_${perm.id}'),
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          perm.isAnyoneLink
                              ? Icons.public_rounded
                              : (perm.isOwner ? Icons.verified_user_outlined : Icons.person_outline),
                          size: 20,
                          color: perm.isAnyoneLink ? cucuBlue : scheme.onSurfaceVariant,
                        ),
                        title: Text(
                          perm.targetLabel,
                          style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          perm.roleLabel,
                          style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        trailing: perm.isOwner
                            ? null
                            : OutlinedButton(
                                key: Key('btn_revoke_perm_${perm.id}'),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: scheme.error,
                                  side: BorderSide(color: scheme.error.withValues(alpha: 0.45)),
                                  visualDensity: VisualDensity.compact,
                                ),
                                onPressed: _busy ? null : () => _revokePermission(perm),
                                child: const Text('Revocar'),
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
          onPressed: (_loading || _busy) ? null : _loadPermissions,
          icon: const Icon(Icons.refresh_rounded, size: 17),
          label: const Text('Actualizar'),
        ),
        FilledButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Cerrar'),
        ),
      ],
    );
  }
}
