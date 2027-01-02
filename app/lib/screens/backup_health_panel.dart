import 'package:material_ui/material_ui.dart';

import '../backup/backup_engine.dart';
import '../backup/backup_models.dart';
import '../theme.dart';
import '../widgets.dart';

/// Panel de salud del backup: muestra de un vistazo si los datos están protegidos
/// o si algún plan presenta problemas, atrasos, bloqueos o alertas de integridad.
class BackupHealthPanel extends StatefulWidget {
  const BackupHealthPanel({
    super.key,
    required this.backupManager,
    required this.onRunPlan,
    required this.onVerifyPlan,
    required this.onResumePlan,
    required this.onUnlockPlan,
    this.onEditPlan,
  });

  final BackupManager backupManager;
  final ValueChanged<BackupPlan> onRunPlan;
  final ValueChanged<BackupPlan> onVerifyPlan;
  final ValueChanged<BackupPlan> onResumePlan;
  final ValueChanged<BackupPlan> onUnlockPlan;
  final ValueChanged<BackupPlan>? onEditPlan;

  @override
  State<BackupHealthPanel> createState() => _BackupHealthPanelState();
}

class _BackupHealthPanelState extends State<BackupHealthPanel> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final bm = widget.backupManager;
    final health = bm.computeHealthReport();
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    final Color accent;
    final IconData icon;
    final String badgeLabel;
    switch (health.overallLevel) {
      case BackupHealthLevel.healthy:
        accent = const Color(0xFF22C55E);
        icon = Icons.verified_user_rounded;
        badgeLabel = 'Protegido';
      case BackupHealthLevel.warning:
        accent = cucuBeak;
        icon = Icons.health_and_safety_outlined;
        badgeLabel = 'Atención';
      case BackupHealthLevel.critical:
        accent = scheme.error;
        icon = Icons.gpp_bad_rounded;
        badgeLabel = 'En riesgo';
    }

    final issuePlans = health.planStatuses
        .where((s) => s.level != BackupHealthLevel.healthy)
        .toList();
    final showDetails = _expanded && issuePlans.isNotEmpty;

    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: accent.withValues(alpha: health.overallLevel == BackupHealthLevel.healthy ? 0.35 : 0.6),
          width: health.overallLevel == BackupHealthLevel.critical ? 1.5 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(icon, color: accent, size: 24),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            health.headline,
                            style: t.titleSmall?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          StatusPill(
                            label: badgeLabel,
                            icon: icon,
                            color: accent,
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        health.summary,
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                if (issuePlans.isNotEmpty)
                  TextButton.icon(
                    onPressed: () => setState(() => _expanded = !_expanded),
                    icon: Icon(
                      _expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                      size: 18,
                    ),
                    label: Text(
                      _expanded
                          ? 'Ocultar alertas'
                          : 'Ver alertas (${issuePlans.length})',
                    ),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  ),
              ],
            ),
          ),
          if (health.planStatuses.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  _healthCountChip(
                    context,
                    icon: Icons.check_circle_outline_rounded,
                    label: '${health.protectedPlansCount} protegidos',
                    color: const Color(0xFF22C55E),
                  ),
                  if (health.warningPlansCount > 0)
                    _healthCountChip(
                      context,
                      icon: Icons.warning_amber_rounded,
                      label: '${health.warningPlansCount} con avisos',
                      color: cucuBeak,
                    ),
                  if (health.criticalPlansCount > 0)
                    _healthCountChip(
                      context,
                      icon: Icons.error_outline_rounded,
                      label: '${health.criticalPlansCount} en riesgo',
                      color: scheme.error,
                    ),
                ],
              ),
            ),
          ],
          if (showDetails) ...[
            Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.3)),
            for (final st in issuePlans)
              _buildPlanHealthRow(context, st),
          ],
        ],
      ),
    );
  }

  Widget _healthCountChip(
    BuildContext context, {
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 5),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w700,
                ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlanHealthRow(BuildContext context, PlanHealthStatus st) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final bm = widget.backupManager;

    final Color color;
    final IconData icon;
    switch (st.level) {
      case BackupHealthLevel.healthy:
        color = const Color(0xFF22C55E);
        icon = Icons.check_circle_rounded;
      case BackupHealthLevel.warning:
        color = cucuBeak;
        icon = Icons.warning_amber_rounded;
      case BackupHealthLevel.critical:
        color = scheme.error;
        icon = Icons.error_rounded;
    }

    final verifyLabel = st.plan.lastVerifiedAt == null
        ? 'Sin verificar'
        : (st.plan.lastVerifyOk == true
            ? 'Integridad OK · ${formatShortTime(st.plan.lastVerifiedAt!.toLocal())}'
            : 'Integridad con errores');

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 18, color: color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      st.plan.name,
                      style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      '· ${st.snapshotsCount} puntos · ${formatBytes(st.storedBytes)} en Drive · $verifyLabel',
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  st.headline,
                  style: t.bodySmall?.copyWith(
                    color: st.level == BackupHealthLevel.healthy ? const Color(0xFF22C55E) : color,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (st.recommendations.isNotEmpty)
                  Text(
                    st.recommendations.first,
                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Builder(
            builder: (context) {
              final hasPendingShield = bm.pendingMissingFilesWarningFor(st.plan.id) != null;
              final showEdit =
                  widget.onEditPlan != null && (hasPendingShield || st.missingSources.isNotEmpty);
              return Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (showEdit)
                    OutlinedButton.icon(
                      onPressed: bm.isRunning ? null : () => widget.onEditPlan!(st.plan),
                      icon: const Icon(Icons.edit_outlined, size: 15),
                      label: const Text('Editar plan'),
                      style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                    ),
                  if (st.isLocked)
                    FilledButton.tonalIcon(
                      onPressed: bm.isRunning ? null : () => widget.onUnlockPlan(st.plan),
                      icon: const Icon(Icons.lock_open_rounded, size: 15),
                      label: const Text('Desbloquear'),
                      style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                    )
                  else if (st.isPaused)
                    FilledButton.tonalIcon(
                      onPressed: bm.isRunning ? null : () => widget.onResumePlan(st.plan),
                      icon: const Icon(Icons.play_arrow_rounded, size: 15),
                      label: const Text('Reanudar'),
                      style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                    )
                  else if (hasPendingShield)
                    FilledButton.tonalIcon(
                      onPressed: bm.isRunning ? null : () => widget.onRunPlan(st.plan),
                      icon: const Icon(Icons.shield_rounded, size: 15),
                      label: const Text('Resolver'),
                      style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                    )
                  else if (st.neverRun || st.isOverdue || st.plan.lastError != null)
                    FilledButton.tonalIcon(
                      onPressed: bm.isRunning ? null : () => widget.onRunPlan(st.plan),
                      icon: const Icon(Icons.backup_rounded, size: 15),
                      label: const Text('Ejecutar'),
                      style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                    ),
                  if (st.snapshotsCount > 0)
                    OutlinedButton.icon(
                      onPressed: bm.isRunning ? null : () => widget.onVerifyPlan(st.plan),
                      icon: const Icon(Icons.verified_outlined, size: 15),
                      label: const Text('Verificar'),
                      style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
