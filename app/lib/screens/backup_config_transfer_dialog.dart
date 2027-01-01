import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../backup/backup_engine.dart';
import '../backup/backup_models.dart';
import '../theme.dart';

/// Diálogo para exportar la configuración de planes de backup a un archivo JSON portable
/// (sin contraseñas ni secretos en claro).
Future<({File file, int plansCount, int customPoliciesCount})?> showExportBackupPlansDialog(
  BuildContext context, {
  required BackupManager backupManager,
  Future<String?> Function()? pickDirectoryOverride,
}) {
  return showDialog<({File file, int plansCount, int customPoliciesCount})>(
    context: context,
    builder: (_) => _ExportBackupPlansDialog(
      backupManager: backupManager,
      pickDirectoryOverride: pickDirectoryOverride,
    ),
  );
}

/// Diálogo de vista previa e importación de planes de backup desde un [BackupConfigBundle].
Future<BackupConfigImportResult?> showImportBackupPlansDialog(
  BuildContext context, {
  required BackupManager backupManager,
  required BackupConfigBundle bundle,
}) {
  return showDialog<BackupConfigImportResult>(
    context: context,
    builder: (_) => _ImportBackupPlansDialog(
      backupManager: backupManager,
      bundle: bundle,
    ),
  );
}

class _ExportBackupPlansDialog extends StatefulWidget {
  const _ExportBackupPlansDialog({
    required this.backupManager,
    this.pickDirectoryOverride,
  });

  final BackupManager backupManager;
  final Future<String?> Function()? pickDirectoryOverride;

  @override
  State<_ExportBackupPlansDialog> createState() => _ExportBackupPlansDialogState();
}

class _ExportBackupPlansDialogState extends State<_ExportBackupPlansDialog> {
  late Set<String> _selectedIds;
  bool _includeRetired = false;
  bool _saving = false;
  String? _error;

  BackupManager get bm => widget.backupManager;

  List<BackupPlan> get _visiblePlans => _includeRetired ? bm.plans : bm.activePlans;

  @override
  void initState() {
    super.initState();
    _selectedIds = bm.activePlans.map((p) => p.id).toSet();
    if (_selectedIds.isEmpty && bm.retiredPlans.isNotEmpty) {
      _includeRetired = true;
      _selectedIds = bm.retiredPlans.map((p) => p.id).toSet();
    }
  }

  String _suggestedFileName() {
    final now = DateTime.now();
    final stamp =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}';
    return 'cucudrive-backup-planes-$stamp.json';
  }

  File _uniqueTarget(String dirPath, String fileName) {
    var candidate = File(p.join(dirPath, fileName));
    if (!candidate.existsSync()) return candidate;
    final stem = fileName.substring(0, fileName.length - 5);
    for (var i = 2; i < 1000; i++) {
      candidate = File(p.join(dirPath, '${stem}_$i.json'));
      if (!candidate.existsSync()) return candidate;
    }
    return File(p.join(dirPath, '${stem}_${DateTime.now().millisecondsSinceEpoch}.json'));
  }

  Future<void> _exportNow() async {
    if (_selectedIds.isEmpty) return;
    final String? dirPath;
    if (widget.pickDirectoryOverride != null) {
      dirPath = await widget.pickDirectoryOverride!();
    } else {
      dirPath = await FilePicker.getDirectoryPath(
        dialogTitle: 'Elige la carpeta donde guardar la configuración de planes',
      );
    }
    if (dirPath == null || dirPath.trim().isEmpty || !mounted) return;

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final target = _uniqueTarget(dirPath, _suggestedFileName());
      final res = await bm.exportPlansConfigToFile(
        target,
        planIds: _selectedIds,
        includeRetired: _includeRetired,
      );
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = 'Error exportando configuración: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final plans = _visiblePlans;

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
            child: const Icon(Icons.file_upload_outlined, color: cucuBlue, size: 20),
          ),
          const SizedBox(width: 12),
          const Expanded(child: Text('Exportar planes de backup')),
        ],
      ),
      content: SizedBox(
        width: 500,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.shield_outlined, size: 17, color: cucuBlue),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Se exportan rutas, patrones de exclusión, políticas de retención personalizadas, '
                        'hooks pre/post y configuración SFTP. Nunca se incluyen contraseñas en claro ni claves del llavero.',
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
                      ),
                    ),
                  ],
                ),
              ),
              if (bm.retiredPlans.isNotEmpty)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _includeRetired,
                  onChanged: _saving
                      ? null
                      : (v) {
                          final next = v ?? false;
                          setState(() {
                            _includeRetired = next;
                            if (!next) {
                              _selectedIds.removeWhere(
                                (id) => bm.retiredPlans.any((r) => r.id == id),
                              );
                            }
                          });
                        },
                  title: Text('Incluir planes retirados en Histórico (${bm.retiredPlans.length})'),
                ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
              ],
              const SizedBox(height: 8),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: plans.length,
                  separatorBuilder: (_, _) => Divider(
                    height: 1,
                    color: scheme.outlineVariant.withValues(alpha: 0.3),
                  ),
                  itemBuilder: (ctx, i) {
                    final plan = plans[i];
                    final checked = _selectedIds.contains(plan.id);
                    final pol = bm.policyById(plan.retentionPolicyId);
                    final tags = <String>[
                      plan.isSftpPlan ? 'SFTP' : 'Local',
                      '${plan.sourcePaths.length} ${plan.sourcePaths.length == 1 ? 'ruta' : 'rutas'}',
                      pol.name,
                      if (plan.enableEncryption) 'AES-256',
                      if (plan.hasBackupHooks) 'Hooks',
                      if (plan.isRetired) 'Histórico',
                    ];
                    return CheckboxListTile(
                      key: Key('export_plan_cb_${plan.id}'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: checked,
                      onChanged: _saving
                          ? null
                          : (v) {
                              setState(() {
                                if (v == true) {
                                  _selectedIds.add(plan.id);
                                } else {
                                  _selectedIds.remove(plan.id);
                                }
                              });
                            },
                      title: Text(
                        plan.name,
                        style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        tags.join(' · '),
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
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
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(null),
          child: const Text('Cancelar'),
        ),
        FilledButton.icon(
          key: const Key('export_plans_confirm_btn'),
          onPressed: (_saving || _selectedIds.isEmpty) ? null : _exportNow,
          icon: _saving
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.save_alt_rounded, size: 17),
          label: Text(
            'Exportar (${_selectedIds.length})',
          ),
        ),
      ],
    );
  }
}

class _ImportBackupPlansDialog extends StatefulWidget {
  const _ImportBackupPlansDialog({
    required this.backupManager,
    required this.bundle,
  });

  final BackupManager backupManager;
  final BackupConfigBundle bundle;

  @override
  State<_ImportBackupPlansDialog> createState() => _ImportBackupPlansDialogState();
}

class _ImportBackupPlansDialogState extends State<_ImportBackupPlansDialog> {
  late Set<String> _selectedIds;
  bool _forceManual = true;
  bool _overwriteExisting = false;
  bool _importing = false;
  String? _error;

  BackupManager get bm => widget.backupManager;
  BackupConfigBundle get bundle => widget.bundle;

  @override
  void initState() {
    super.initState();
    _selectedIds = bundle.plans.map((p) => p.id).toSet();
  }

  String _formatDate(DateTime dt) {
    final l = dt.toLocal();
    return '${l.day.toString().padLeft(2, '0')}/${l.month.toString().padLeft(2, '0')}/${l.year}';
  }

  Future<void> _importNow() async {
    if (_selectedIds.isEmpty) return;
    setState(() {
      _importing = true;
      _error = null;
    });
    try {
      final res = await bm.importPlansConfig(
        bundle,
        selectedPlanIds: _selectedIds,
        overwriteExisting: _overwriteExisting,
        forceManualSchedule: _forceManual,
      );
      if (!mounted) return;
      Navigator.of(context).pop(res);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _importing = false;
        _error = 'Error importando planes: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final hasConflicts = bundle.plans.any((p) => bm.planById(p.id) != null);
    final selectedPlans = bundle.plans.where((p) => _selectedIds.contains(p.id)).toList();
    final hasSecretsNeeded = selectedPlans.any(
      (p) => p.enableEncryption || (p.isSftpPlan && p.sftpSource!.authType == SftpAuthType.password),
    );
    final hasHooks = selectedPlans.any((p) => p.hasBackupHooks);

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
            child: const Icon(Icons.file_download_outlined, color: cucuBlue, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Importar planes de backup',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  'Origen: ${bundle.sourceDeviceName} · ${_formatDate(bundle.exportedAt)} · '
                  '${bundle.plans.length} ${bundle.plans.length == 1 ? 'plan' : 'planes'}'
                  '${bundle.customPolicies.isNotEmpty ? ' · ${bundle.customPolicies.length} políticas' : ''}',
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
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
              if (bundle.plans.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Text('El archivo seleccionado no contiene ningún plan de backup.'),
                )
              else ...[
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: bundle.plans.length,
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.3),
                    ),
                    itemBuilder: (ctx, i) {
                      final plan = bundle.plans[i];
                      final checked = _selectedIds.contains(plan.id);
                      final exists = bm.planById(plan.id) != null;
                      final polName = bundle.policyById(plan.retentionPolicyId)?.name ??
                          bm.policyById(plan.retentionPolicyId).name;
                      final meta = <String>[
                        plan.isSftpPlan ? 'SFTP (${plan.sftpSource!.endpointLabel})' : 'Local',
                        '${plan.sourcePaths.length} ${plan.sourcePaths.length == 1 ? 'ruta' : 'rutas'}',
                        polName,
                        if (plan.enableEncryption) 'Cifrado AES-256',
                        if (plan.hasBackupHooks) 'Hooks pre/post',
                      ];
                      return CheckboxListTile(
                        key: Key('import_plan_cb_${plan.id}'),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        value: checked,
                        onChanged: _importing
                            ? null
                            : (v) {
                                setState(() {
                                  if (v == true) {
                                    _selectedIds.add(plan.id);
                                  } else {
                                    _selectedIds.remove(plan.id);
                                  }
                                });
                              },
                        title: Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              plan.name,
                              style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            if (exists)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                decoration: BoxDecoration(
                                  color: cucuBeak.withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  'Ya existe',
                                  style: t.labelSmall?.copyWith(
                                    color: cucuBeak,
                                    fontWeight: FontWeight.w700,
                                    fontSize: 10.5,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        subtitle: Text(
                          meta.join(' · '),
                          style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      );
                    },
                  ),
                ),
                const Divider(height: 16),
                CheckboxListTile(
                  key: const Key('import_force_manual_cb'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _forceManual,
                  onChanged: _importing ? null : (v) => setState(() => _forceManual = v ?? true),
                  title: const Text('Importar en programación Manual (recomendado)'),
                  subtitle: const Text(
                    'Evita copias automáticas hasta que revises las rutas y credenciales en este equipo.',
                  ),
                ),
                if (hasConflicts)
                  CheckboxListTile(
                    key: const Key('import_overwrite_existing_cb'),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    value: _overwriteExisting,
                    onChanged:
                        _importing ? null : (v) => setState(() => _overwriteExisting = v ?? false),
                    title: const Text('Actualizar configuración de planes que ya existen'),
                    subtitle: const Text(
                      'Si no lo marcas, los planes ya presentes en este equipo se omitirán.',
                    ),
                  ),
                if (hasSecretsNeeded || hasHooks) ...[
                  const SizedBox(height: 6),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: cucuBeak.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: cucuBeak.withValues(alpha: 0.35)),
                    ),
                    child: Text(
                      [
                        if (hasSecretsNeeded)
                          'Las contraseñas de cifrado y SFTP no viajan en el archivo: deberás introducirlas al ejecutar o desbloquear esos planes.',
                        if (hasHooks)
                          'Algunos planes incluyen scripts/comandos pre o post backup: revísalos antes de lanzarlos.',
                      ].join('\n'),
                      style: t.bodySmall?.copyWith(color: scheme.onSurface, height: 1.35),
                    ),
                  ),
                ],
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _importing ? null : () => Navigator.of(context).pop(null),
          child: const Text('Cancelar'),
        ),
        FilledButton.icon(
          key: const Key('import_plans_confirm_btn'),
          onPressed: (_importing || _selectedIds.isEmpty) ? null : _importNow,
          icon: _importing
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.file_download_done_rounded, size: 17),
          label: Text('Importar (${_selectedIds.length})'),
        ),
      ],
    );
  }
}
