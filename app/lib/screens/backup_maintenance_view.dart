import 'package:material_ui/material_ui.dart';

import '../backup/backup_engine.dart';
import '../backup/backup_models.dart';
import '../i18n.dart';
import '../theme.dart';
import '../widgets.dart';

/// Vista integrada de la sub-pestaña «Antiguos y limpieza»:
/// permite elegir cualquier equipo/plan, listar versiones más antiguas o grandes,
/// filtrar por fecha de corte hacia atrás, pasar activos a inactivos o forzar eliminación.
class BackupMaintenanceView extends StatefulWidget {
  const BackupMaintenanceView({
    super.key,
    required this.backupManager,
    required this.selectedPlanId,
    required this.onPlanSelected,
    required this.onUnlockPlan,
    required this.onGoToPlans,
  });

  final BackupManager backupManager;
  final String? selectedPlanId;
  final ValueChanged<String?> onPlanSelected;
  final Future<String?> Function(BackupPlan plan) onUnlockPlan;
  final VoidCallback onGoToPlans;

  @override
  State<BackupMaintenanceView> createState() => _BackupMaintenanceViewState();
}

class _BackupMaintenanceViewState extends State<BackupMaintenanceView> {
  final TextEditingController _searchCtrl = TextEditingController();
  DateTime? _cutoffDate;
  bool? _onlyActiveFilter; // null = todos, true = activos, false = inactivos
  bool _sortBySize = false;
  bool _loading = false;
  bool _busy = false;
  String? _error;
  String? _statusNote;
  String? _loadedPlanId;
  List<FileVersionRecord> _versions = const [];

  BackupManager get bm => widget.backupManager;

  BackupPlan? _resolveEffectivePlan() {
    final plans = bm.plans;
    if (plans.isEmpty) return null;
    if (widget.selectedPlanId != null) {
      for (final p in plans) {
        if (p.id == widget.selectedPlanId) return p;
      }
    }
    for (final p in plans) {
      if ((bm.catalogForPlan(p.id)?.snapshots.length ?? 0) > 0) return p;
    }
    return plans.first;
  }

  @override
  void initState() {
    super.initState();
    _syncPlanAndReload();
  }

  @override
  void didUpdateWidget(covariant BackupMaintenanceView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final effective = _resolveEffectivePlan();
    if (effective?.id != _loadedPlanId) {
      _statusNote = null;
      _error = null;
      _syncPlanAndReload();
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _syncPlanAndReload() {
    final plan = _resolveEffectivePlan();
    _loadedPlanId = plan?.id;
    if (plan == null) {
      _versions = const [];
      _loading = false;
      return;
    }
    final snapCount = bm.catalogForPlan(plan.id)?.snapshots.length ?? 0;
    if (snapCount == 0 || (plan.enableEncryption && !bm.isPlanUnlocked(plan.id))) {
      _versions = const [];
      _loading = false;
      return;
    }
    _reload(plan);
  }

  String _formatDateOnly(DateTime d) {
    final l = d.toLocal();
    return '${l.day.toString().padLeft(2, '0')}/${l.month.toString().padLeft(2, '0')}/${l.year}';
  }

  Future<void> _reload([BackupPlan? targetPlan]) async {
    final plan = targetPlan ?? _resolveEffectivePlan();
    if (plan == null) return;
    final snapCount = bm.catalogForPlan(plan.id)?.snapshots.length ?? 0;
    if (snapCount == 0 || (plan.enableEncryption && !bm.isPlanUnlocked(plan.id))) {
      if (mounted) {
        setState(() {
          _versions = const [];
          _loading = false;
        });
      }
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await bm.listVersionsForMaintenance(
        plan.id,
        query: _searchCtrl.text,
        beforeDate: _cutoffDate,
        onlyActive: _onlyActiveFilter,
        sortBySizeDesc: _sortBySize,
      );
      if (mounted && _resolveEffectivePlan()?.id == plan.id) {
        setState(() {
          _versions = list;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _pickCutoffDate(BackupPlan plan) async {
    final now = DateTime.now();
    final initial = _cutoffDate?.toLocal() ?? now.subtract(const Duration(days: 30));
    final picked = await showDatePicker(
      context: context,
      initialDate: initial.isAfter(now) ? now : initial,
      firstDate: DateTime(2015),
      lastDate: now,
      helpText: 'Seleccionar fecha de corte (hacia atrás)',
    );
    if (picked != null) {
      setState(() {
        _cutoffDate = DateTime(picked.year, picked.month, picked.day, 23, 59, 59);
      });
      await _reload(plan);
    }
  }

  void _setQuickCutoffDays(BackupPlan plan, int days) {
    final d = DateTime.now().subtract(Duration(days: days));
    setState(() {
      _cutoffDate = DateTime(d.year, d.month, d.day, 23, 59, 59);
    });
    _reload(plan);
  }

  Future<void> _deactivateFiltered(BackupPlan plan) async {
    final activeTargets = _versions.where((v) => v.isActive).toList();
    if (activeTargets.isEmpty) {
      setState(() => _statusNote = 'No hay versiones activas que coincidan con el filtro actual.');
      return;
    }

    final pol = bm.policyById(plan.retentionPolicyId);
    final retentionInfo = pol.retainOnlyDays == null
        ? 'tu política «${pol.name}» es ilimitada (no caducarán automáticamente hasta que las purges)'
        : 'se conservarán ${pol.retainOnlyDays} días desde hoy según tu política «${pol.name}» antes de eliminarse';

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Pasar versiones a INACTIVAS'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Text(
            'Se marcarán ${activeTargets.length} versiones activas como INACTIVAS'
            '${_cutoffDate != null ? ' (anteriores al ${_formatDateOnly(_cutoffDate!)})' : ''}.\n\n'
            'No se borran tus archivos del PC ni se eliminan todavía de Drive: $retentionInfo.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Pasar a inactivas'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    setState(() {
      _busy = true;
      _error = null;
      _statusNote = null;
    });
    try {
      final count = await bm.deactivateVersions(
        plan.id,
        versionIds: activeTargets.map((v) => v.versionId).toSet(),
      );
      if (mounted) {
        setState(() {
          _busy = false;
          _statusNote = '$count versiones pasadas a INACTIVAS correctamente.';
        });
        await _reload(plan);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Error desactivando: $e';
        });
      }
    }
  }

  Future<void> _purgeFiltered(BackupPlan plan, {Set<String>? singleVersionId}) async {
    final targets = singleVersionId != null
        ? _versions.where((v) => singleVersionId.contains(v.versionId)).toList()
        : _versions;
    if (targets.isEmpty) return;

    final hasActive = targets.any((v) => v.isActive);
    var includeActive = singleVersionId != null && hasActive;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) {
          final countToDelete = includeActive
              ? targets.length
              : targets.where((v) => !v.isActive).length;
          return AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.delete_forever_rounded, color: Color(0xFFEF4444)),
                SizedBox(width: 8),
                Flexible(child: Text('Forzar eliminación en el backup')),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Esta acción elimina permanentemente del backup las versiones seleccionadas y compacta los contenedores (Reclamation) para liberar espacio en Google Drive de inmediato. Tus archivos locales del PC no se tocan.',
                    style: Theme.of(ctx).textTheme.bodySmall,
                  ),
                  if (hasActive && singleVersionId == null) ...[
                    const SizedBox(height: 10),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: includeActive,
                      onChanged: (v) => setDlg(() => includeActive = v ?? false),
                      title: const Text('Incluir también versiones ACTIVAS del filtro'),
                      subtitle: const Text(
                        'Si no lo marcas, solo se purgarán las versiones que ya estén INACTIVAS.',
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Text(
                    'Versiones a eliminar ahora: $countToDelete',
                    style: Theme.of(ctx).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Cancelar'),
              ),
              FilledButton(
                onPressed: countToDelete == 0 ? null : () => Navigator.of(ctx).pop(true),
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                ),
                child: const Text('Eliminar ahora'),
              ),
            ],
          );
        },
      ),
    );
    if (confirmed != true) return;

    setState(() {
      _busy = true;
      _error = null;
      _statusNote = null;
    });
    try {
      final res = await bm.purgeVersionsNow(
        plan.id,
        versionIds: targets.map((v) => v.versionId).toSet(),
        includeActive: includeActive,
      );
      if (mounted) {
        setState(() {
          _busy = false;
          _statusNote = bm.hasBackgroundCleanup
              ? 'Eliminadas ${res.expiredVersionsCount} versiones (${formatBytes(res.reclaimedBytes)} marcados para liberar). '
                  'Los contenedores antiguos se están enviando a la papelera de Google Drive en segundo plano sin bloquear la app.'
              : 'Eliminadas ${res.expiredVersionsCount} versiones y liberados ${formatBytes(res.reclaimedBytes)} en Google Drive.';
        });
        await _reload(plan);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Error eliminando versiones: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final plan = _resolveEffectivePlan();

    if (plan == null) {
      return SectionCard(
        margin: const EdgeInsets.symmetric(vertical: 6),
        title: tr('backup.maint_title'),
        subtitle: tr('backup.maint_subtitle'),
        children: [
          Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              children: [
                Icon(
                  Icons.manage_search_rounded,
                  size: 40,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('backup.maint_no_plans'),
                  style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 14),
                FilledButton.tonalIcon(
                  onPressed: widget.onGoToPlans,
                  icon: const Icon(Icons.layers_rounded, size: 17),
                  label: Text(tr('backup.maint_go_plans')),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final snapCount = bm.catalogForPlan(plan.id)?.snapshots.length ?? 0;
    final locked = plan.enableEncryption && !bm.isPlanUnlocked(plan.id);
    final totalBytes = _versions.fold<int>(0, (s, v) => s + v.size);
    final activeCount = _versions.where((v) => v.isActive).length;
    final inactiveCount = _versions.length - activeCount;

    return SectionCard(
      margin: const EdgeInsets.symmetric(vertical: 6),
      title: tr('backup.maint_title'),
      subtitle: tr('backup.maint_subtitle'),
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Selector de Equipo · Plan
              DropdownButtonFormField<String>(
                initialValue: plan.id,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: tr('backup.maint_plan_label'),
                  prefixIcon: const Icon(Icons.computer_rounded, size: 19),
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
                items: [
                  for (final p in bm.plans)
                    DropdownMenuItem(
                      value: p.id,
                      child: Text(
                        '${bm.deviceLabelForPlan(p)} · ${p.name}${p.isRetired ? ' [Histórico]' : ''} (${bm.catalogForPlan(p.id)?.snapshots.length ?? 0} copias)',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (v) {
                  if (v != null && v != plan.id) {
                    _statusNote = null;
                    _error = null;
                    widget.onPlanSelected(v);
                    final next = bm.planById(v);
                    if (next != null) {
                      _loadedPlanId = next.id;
                      _reload(next);
                    }
                  }
                },
              ),
              const SizedBox(height: 12),

              if (snapCount == 0)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: Text(
                      'El plan «${plan.name}» todavía no tiene ningún backup ejecutado.',
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              else if (locked)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: cucuBeak.withValues(alpha: 0.45)),
                  ),
                  child: Column(
                    children: [
                      const Icon(Icons.lock_outline_rounded, color: cucuBeak, size: 32),
                      const SizedBox(height: 8),
                      Text(
                        'Plan cifrado con AES-256-GCM',
                        style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Desbloquea «${plan.name}» con su contraseña para consultar sus archivos antiguos o realizar limpiezas.',
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: () async {
                          final pwd = await widget.onUnlockPlan(plan);
                          if (pwd != null && mounted) {
                            await _reload(plan);
                          }
                        },
                        icon: const Icon(Icons.lock_open_rounded, size: 17),
                        label: const Text('Desbloquear plan'),
                      ),
                    ],
                  ),
                )
              else ...[
                // Buscador y orden
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        onChanged: (_) => _reload(plan),
                        decoration: InputDecoration(
                          hintText: tr('backup.maint_search_hint'),
                          prefixIcon: const Icon(Icons.search_rounded, size: 19),
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: Text(
                        _sortBySize
                            ? tr('backup.maint_sort_largest')
                            : tr('backup.maint_sort_oldest'),
                      ),
                      selected: true,
                      avatar: Icon(
                        _sortBySize ? Icons.data_usage_rounded : Icons.schedule_rounded,
                        size: 16,
                      ),
                      onSelected: (_) {
                        setState(() => _sortBySize = !_sortBySize);
                        _reload(plan);
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 10),

                // Fecha de corte hacia atrás + atajos rápidos
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => _pickCutoffDate(plan),
                      icon: const Icon(Icons.calendar_today_rounded, size: 15),
                      label: Text(
                        _cutoffDate == null
                            ? tr('backup.maint_cutoff_btn')
                            : tr('backup.maint_cutoff_until', {
                                'date': _formatDateOnly(_cutoffDate!),
                              }),
                      ),
                    ),
                    ActionChip(
                      label: const Text('> 30 d'),
                      onPressed: () => _setQuickCutoffDays(plan, 30),
                    ),
                    ActionChip(
                      label: const Text('> 90 d'),
                      onPressed: () => _setQuickCutoffDays(plan, 90),
                    ),
                    ActionChip(
                      label: const Text('> 6 m'),
                      onPressed: () => _setQuickCutoffDays(plan, 180),
                    ),
                    ActionChip(
                      label: const Text('> 1 y'),
                      onPressed: () => _setQuickCutoffDays(plan, 365),
                    ),
                    if (_cutoffDate != null)
                      IconButton(
                        tooltip: tr('common.clear'),
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () {
                          setState(() => _cutoffDate = null);
                          _reload(plan);
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),

                // Filtros por estado + resumen
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ChoiceChip(
                      label: Text(tr('common.all')),
                      selected: _onlyActiveFilter == null,
                      onSelected: (_) {
                        setState(() => _onlyActiveFilter = null);
                        _reload(plan);
                      },
                    ),
                    ChoiceChip(
                      label: Text(tr('backup.maint_only_active')),
                      selected: _onlyActiveFilter == true,
                      onSelected: (_) {
                        setState(() => _onlyActiveFilter = true);
                        _reload(plan);
                      },
                    ),
                    ChoiceChip(
                      label: Text(tr('backup.maint_only_inactive')),
                      selected: _onlyActiveFilter == false,
                      onSelected: (_) {
                        setState(() => _onlyActiveFilter = false);
                        _reload(plan);
                      },
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${_versions.length} ($activeCount act · $inactiveCount inact · ${formatBytes(totalBytes)})',
                      style: t.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),

                // Acciones por lote
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: (_busy || activeCount == 0) ? null : () => _deactivateFiltered(plan),
                      icon: const Icon(Icons.pause_circle_outline_rounded, size: 17),
                      label: Text(tr('backup.maint_deactivate_btn', {'count': activeCount})),
                    ),
                    OutlinedButton.icon(
                      onPressed: (_busy || _versions.isEmpty) ? null : () => _purgeFiltered(plan),
                      icon: Icon(Icons.delete_forever_outlined, size: 17, color: scheme.error),
                      label: Text(
                        tr('backup.maint_purge_btn', {'count': _versions.length}),
                        style: TextStyle(color: scheme.error),
                      ),
                    ),
                  ],
                ),

                if (_statusNote != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF22C55E).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(_statusNote!, style: t.bodySmall),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 8),
                  Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
                ],
                const SizedBox(height: 12),

                // Resultados
                if (_loading || _busy)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 28),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (_versions.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Center(
                      child: Text(
                        tr('backup.maint_empty'),
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                  )
                else
                  Container(
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Column(
                      children: [
                        for (var i = 0; i < _versions.length && i < 200; i++) ...[
                          if (i > 0)
                            Divider(
                              height: 1,
                              color: scheme.outlineVariant.withValues(alpha: 0.25),
                            ),
                          Builder(
                            builder: (_) {
                              final v = _versions[i];
                              final badgeColor = v.isActive
                                  ? const Color(0xFF22C55E)
                                  : (v.deletedInSource ? scheme.error : cucuBeak);
                              final stateLabel = v.isActive
                                  ? 'ACTIVO'
                                  : (v.deletedInSource
                                      ? 'INACTIVO · Borrado ${_formatDateOnly(v.deactivatedAt!)}'
                                      : 'INACTIVO · Sustituido ${_formatDateOnly(v.deactivatedAt!)}');
                              return ListTile(
                                dense: true,
                                leading: Icon(
                                  v.isActive
                                      ? Icons.check_circle_outline_rounded
                                      : Icons.history_rounded,
                                  color: badgeColor,
                                  size: 20,
                                ),
                                title: Text(
                                  v.relativePath,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  'Copia: ${_formatDateOnly(v.backedUpAt)} · ${formatBytes(v.size)} · $stateLabel',
                                ),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (v.isActive)
                                      Tooltip(
                                        message: 'Pasar esta versión a INACTIVA',
                                        child: IconButton(
                                          icon: const Icon(
                                            Icons.pause_circle_outline_rounded,
                                            size: 19,
                                          ),
                                          onPressed: () async {
                                            await bm.deactivateVersions(
                                              plan.id,
                                              versionIds: {v.versionId},
                                            );
                                            await _reload(plan);
                                          },
                                        ),
                                      ),
                                    Tooltip(
                                      message: 'Forzar eliminación ahora',
                                      child: IconButton(
                                        icon: Icon(
                                          Icons.delete_outline_rounded,
                                          size: 19,
                                          color: scheme.error,
                                        ),
                                        onPressed: () => _purgeFiltered(
                                          plan,
                                          singleVersionId: {v.versionId},
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
