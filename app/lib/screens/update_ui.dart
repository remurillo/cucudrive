import 'package:material_ui/material_ui.dart';

import '../i18n.dart';
import '../models.dart' show appVersion;
import '../update.dart';
import '../widgets.dart';

String _mb(int bytes) => '${(bytes / (1 << 20)).toStringAsFixed(0)} MB';

String _hora(DateTime d) => '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

/// Aviso de versión nueva, encima del contenido de la pantalla principal.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key});

  Future<void> _install(BuildContext context, Updater u) async {
    try {
      await u.install();
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Actualización: ${'$e'.replaceFirst('Exception: ', '')}')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (isPlayStoreBuild) return const SizedBox.shrink();
    final u = appUpdater;
    if (u == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: u,
      builder: (context, _) {
        final info = u.available;
        if (info == null) return const SizedBox.shrink();
        final scheme = Theme.of(context).colorScheme;
        final detalle = u.progress != null
            ? 'Descargando… ${(u.progress! * 100).floor()} %'
            : (info.notes.isEmpty ? _mb(info.size) : info.notes);
        final isCompact = MediaQuery.sizeOf(context).width < 520;
        final actionBtn = u.installing
            ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
            : FilledButton(
                onPressed: () => _install(context, u),
                child: Text(tr('update.install_now')),
              );

        return Card(
          margin: EdgeInsets.fromLTRB(isCompact ? 12 : 16, 10, isCompact ? 12 : 16, 4),
          color: scheme.primaryContainer,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 14, 12),
            child: isCompact
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.system_update_rounded, color: scheme.onPrimaryContainer),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              tr('update.available_banner', {'version': info.version}),
                              style: TextStyle(fontWeight: FontWeight.w700, color: scheme.onPrimaryContainer),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        detalle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: scheme.onPrimaryContainer),
                      ),
                      const SizedBox(height: 10),
                      Align(alignment: Alignment.centerRight, child: actionBtn),
                    ],
                  )
                : Row(
                    children: [
                      Icon(Icons.system_update_rounded, color: scheme.onPrimaryContainer),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              tr('update.available_banner', {'version': info.version}),
                              style: TextStyle(fontWeight: FontWeight.w700, color: scheme.onPrimaryContainer),
                            ),
                            Text(
                              detalle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: scheme.onPrimaryContainer),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      actionBtn,
                    ],
                  ),
          ),
        );
      },
    );
  }
}

/// Sección de Ajustes: activar o no la búsqueda de versiones y buscar ahora.
class UpdateSettingsCard extends StatefulWidget {
  const UpdateSettingsCard({super.key});

  @override
  State<UpdateSettingsCard> createState() => _UpdateSettingsCardState();
}

class _UpdateSettingsCardState extends State<UpdateSettingsCard> {
  bool _checking = false;

  Future<void> _checkNow(Updater u) async {
    setState(() => _checking = true);
    try {
      final r = await u.check();
      if (mounted && r == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('update.up_to_date', {'version': appVersion}))),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${tr('common.error')}: ${'$e'.replaceFirst('Exception: ', '')}')),
        );
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (isPlayStoreBuild) return const SizedBox.shrink();
    final u = appUpdater;
    if (u == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([u, CucuI18n.instance]),
      builder: (context, _) {
        final String estado;
        if (!u.supported) {
          estado = tr('update.have_version', {'version': appVersion});
        } else if (u.available != null) {
          estado = tr('update.available_banner', {'version': u.available!.version});
        } else if (u.lastError != null) {
          estado = '${tr('common.error')} (${_hora(u.lastCheck!)})';
        } else if (u.lastCheck != null) {
          estado = '${tr('sync.up_to_date')} · ${_hora(u.lastCheck!)}';
        } else {
          estado = tr('update.have_version', {'version': appVersion});
        }
        return SectionCard(
          title: tr('settings.updates_section'),
          subtitle: tr('update.have_version', {'version': appVersion}),
          children: [
            SwitchListTile(
              secondary: Icon(Icons.system_update_rounded, color: scheme.primary),
              title: Text(tr('settings.updates_section')),
              subtitle: Text(tr('update.have_version', {'version': appVersion})),
              value: u.supported && u.enabled,
              onChanged: u.supported ? u.setEnabled : null,
            ),
            ResponsiveActionTile(
              leading: Icon(Icons.info_outline_rounded, color: scheme.primary),
              title: Text(tr('update.version_label', {'version': appVersion})),
              subtitle: Text(estado),
              action: _checking
                  ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5))
                  : OutlinedButton(
                      onPressed: u.supported ? () => _checkNow(u) : null,
                      child: Text(tr('update.check_now')),
                    ),
            ),
          ],
        );
      },
    );
  }
}
