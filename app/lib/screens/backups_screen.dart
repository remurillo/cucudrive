import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../backup/backup_crypto.dart';
import '../backup/backup_engine.dart';
import '../backup/backup_journal.dart';
import '../backup/backup_models.dart';
import '../backup/sftp_client.dart';
import '../i18n.dart';
import '../models.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../widgets.dart';
import 'backup_config_transfer_dialog.dart';
import 'backup_events_view.dart';
import 'backup_health_panel.dart';
import 'backup_maintenance_view.dart';
import 'backup_snapshot_diff_dialog.dart';
import 'offline_recovery_dialogs.dart';
import 'drive_trash_ui.dart';

enum _BackupSubTab {
  plans,
  policies,
  maintenance,
  history,
}

enum _DeletePlanChoice {
  retireToHistory,
  unlinkLocalOnly,
  deleteRemoteToTrash,
}

/// Pantalla integrada de Backups para el cliente de escritorio de CucuDrive.
class BackupsScreen extends StatefulWidget {
  const BackupsScreen({
    super.key,
    required this.appState,
    required this.backupManager,
    this.isWide = true,
  });

  final AppState appState;
  final BackupManager backupManager;
  final bool isWide;

  @override
  State<BackupsScreen> createState() => _BackupsScreenState();
}

class _BackupsScreenState extends State<BackupsScreen> {
  BackupManager get bm => widget.backupManager;
  AppState get appState => widget.appState;

  _BackupSubTab _subTab = _BackupSubTab.plans;
  String? _maintenancePlanId;
  String? _restorePlanId;

  Future<void> _promptRenameDevice() async {
    final updated = await showRenameBackupDeviceDialog(context, bm);
    if (updated != null) {
      _showSnack('Nombre de este equipo actualizado a «$updated».');
    }
  }

  Future<void> _promptRenameRemoteDevice(BackupPlan plan) async {
    final remoteHost = plan.remoteHostOverride;
    if (remoteHost == null || remoteHost.isEmpty) {
      await _promptRenameDevice();
      return;
    }
    final ctrl = TextEditingController(text: bm.deviceLabelForPlan(plan));
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.devices_other_rounded, color: cucuBlue),
            SizedBox(width: 10),
            Flexible(child: Text('Renombrar equipo importado')),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Cambia el nombre visible con el que se agrupan los planes importados del equipo «$remoteHost».',
                style: Theme.of(ctx).textTheme.bodySmall,
              ),
              const SizedBox(height: 14),
              TextField(
                controller: ctrl,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'Nombre del equipo',
                  hintText: 'Ej: Portátil de mi hija',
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
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () {
              final clean = ctrl.text.trim();
              if (clean.isNotEmpty) Navigator.of(ctx).pop(clean);
            },
            child: const Text('Guardar nombre'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (result != null && result.isNotEmpty) {
      await bm.setRemoteDeviceName(remoteHost, result);
      _showSnack('Equipo renombrado a «$result».');
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    if (!mounted) return;
    final scheme = Theme.of(context).colorScheme;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: isError ? scheme.error : null,
      ),
    );
  }

  Future<({String password, bool remember})?> _promptPasswordDialog({
    required String title,
    required String subtitle,
    bool defaultRemember = false,
  }) async {
    final ctrl = TextEditingController();
    var obscure = true;
    var remember = defaultRemember && bm.isKeyringAvailable;
    final result = await showDialog<({String password, bool remember})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.lock_outline_rounded),
              const SizedBox(width: 8),
              Flexible(child: Text(title)),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(subtitle, style: Theme.of(ctx).textTheme.bodySmall),
                const SizedBox(height: 14),
                TextField(
                  controller: ctrl,
                  obscureText: obscure,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: 'Contraseña de cifrado AES-256',
                    prefixIcon: const Icon(Icons.key_rounded),
                    suffixIcon: IconButton(
                      icon: Icon(
                        obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                      ),
                      onPressed: () => setDlg(() => obscure = !obscure),
                    ),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onSubmitted: (v) {
                    if (v.isNotEmpty) {
                      Navigator.of(ctx).pop((password: v, remember: remember));
                    }
                  },
                ),
                if (bm.isKeyringAvailable) ...[
                  const SizedBox(height: 10),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    dense: true,
                    value: remember,
                    onChanged: (v) => setDlg(() => remember = v ?? false),
                    title: const Text('Recordar clave en el llavero de este PC'),
                    subtitle: const Text(
                      'Permite ejecutar backups automáticos tras reiniciar sin pedir la contraseña de nuevo.',
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop((password: ctrl.text, remember: remember)),
              child: const Text('Desbloquear'),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    return result;
  }

  Future<String?> _ensurePlanUnlockedIfNeeded(BackupPlan plan) async {
    if (!plan.enableEncryption || bm.isPlanUnlocked(plan.id)) return null;
    final res = await _promptPasswordDialog(
      title: 'Plan cifrado: ${plan.name}',
      subtitle: 'Introduce la contraseña AES-256-GCM de este plan para desbloquearlo en esta sesión.',
      defaultRemember: plan.schedule != BackupSchedule.manual,
    );
    if (res == null || res.password.isEmpty) return null;
    try {
      await bm.unlockPlan(plan.id, res.password, rememberInKeyring: res.remember);
      if (res.remember && bm.isKeyRememberedInKeyring(plan.id)) {
        _showSnack('Plan desbloqueado y clave guardada en el llavero de este PC.');
      }
      return res.password;
    } on BackupDecryptionException catch (e) {
      _showSnack(e.message, isError: true);
      return null;
    }
  }

  Future<MissingFilesBehavior?> _askMissingFilesBehavior(
    BackupMissingFilesWarning warning,
  ) async {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final retentionText = warning.retainOnlyDays == null
        ? 'de forma ilimitada (según tu política «${warning.policyName}»)'
        : 'durante ${warning.retainOnlyDays} días desde hoy (según tu política «${warning.policyName}»)';

    return showDialog<MissingFilesBehavior>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.shield_outlined, color: cucuBeak),
            SizedBox(width: 10),
            Flexible(child: Text('Faltan archivos activos en este PC')),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                warning.allSourcesEmpty
                    ? 'No se encontró ningún archivo local en las carpetas de «${warning.planName}» (faltan los ${warning.totalActiveCount} archivos activos). Esto ocurre si acabas de formatear, aún no has restaurado, renombraste la carpeta o el disco está desconectado.'
                    : 'Faltan ${warning.missingCount} de ${warning.totalActiveCount} archivos activos en «${warning.planName}». Esto ocurre si restauraste solo una parte tras formatear, renombraste una carpeta o eliminaste muchos archivos.',
                style: t.bodySmall?.copyWith(color: scheme.onSurface),
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '¿Qué ocurrirá según tu elección?',
                      style: t.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '• Conservar ausentes como ACTIVOS: sube solo archivos nuevos o editados de este PC; los que no hayas restaurado seguirán ACTIVOS en Google Drive y nunca caducarán.\n'
                      '• Pasar ausentes a INACTIVOS: marca esos ${warning.missingCount} archivos como eliminados del PC; se conservarán $retentionText antes de expirar.\n'
                      '• Cancelar: no se cambia nada en el backup.',
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancelar'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.of(ctx).pop(MissingFilesBehavior.deactivateMissing),
            child: const Text('Pasar ausentes a inactivos'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(MissingFilesBehavior.keepMissingActive),
            child: const Text('Conservar ausentes activos'),
          ),
        ],
      ),
    );
  }

  Future<({String secret, bool remember})?> _promptSftpSecretDialog({
    required BackupPlan plan,
    required bool isPassphrase,
  }) async {
    final ctrl = TextEditingController();
    var obscure = true;
    var remember = bm.isKeyringAvailable && plan.schedule != BackupSchedule.manual;
    final endpoint = plan.sftpSource?.endpointLabel ?? '';
    final result = await showDialog<({String secret, bool remember})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.dns_rounded, color: cucuBlue),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  isPassphrase
                      ? 'Passphrase SSH: ${plan.name}'
                      : 'Contraseña SFTP: ${plan.name}',
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isPassphrase
                      ? 'Introduce la frase de paso (passphrase) de tu clave privada SSH para conectar a $endpoint.'
                      : 'Introduce la contraseña SFTP para conectar a $endpoint.',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: ctrl,
                  obscureText: obscure,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: isPassphrase ? 'Passphrase de la clave SSH' : 'Contraseña SFTP',
                    prefixIcon: const Icon(Icons.password_rounded),
                    suffixIcon: IconButton(
                      icon: Icon(
                        obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                      ),
                      onPressed: () => setDlg(() => obscure = !obscure),
                    ),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onSubmitted: (v) {
                    if (v.isNotEmpty) {
                      Navigator.of(ctx).pop((secret: v, remember: remember));
                    }
                  },
                ),
                if (bm.isKeyringAvailable) ...[
                  const SizedBox(height: 10),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    dense: true,
                    value: remember,
                    onChanged: (v) => setDlg(() => remember = v ?? false),
                    title: const Text('Recordar en el llavero de este PC'),
                    subtitle: const Text(
                      'Se guarda cifrada en el llavero del sistema para copias automáticas y futuras restauraciones.',
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () {
                if (ctrl.text.isNotEmpty) {
                  Navigator.of(ctx).pop((secret: ctrl.text, remember: remember));
                }
              },
              child: const Text('Continuar'),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    return result;
  }

  Future<void> _runAllPlansSequentially() async {
    if (bm.isRunning || bm.isBatchRunning) return;
    if (appState.connectionMode == ConnectionMode.unconfigured) {
      _showSnack(
        'Conecta primero tu cuenta de Google Drive en la pestaña Cuenta Drive.',
        isError: true,
      );
      return;
    }
    final localPlans = bm.activePlans.where(bm.isLocalPlan).toList();
    if (localPlans.isEmpty) {
      _showSnack('No hay planes de backup activos configurados en este equipo.', isError: true);
      return;
    }

    // Desbloquear previamente planes cifrados o SFTP con contraseña que no estén pausados
    for (final plan in localPlans) {
      if (!plan.enabled || plan.isCurrentlyPaused) continue;
      if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id)) {
        await _ensurePlanUnlockedIfNeeded(plan);
        if (!mounted) return;
      }
      if (bm.needsSftpPasswordPrompt(plan)) {
        final res = await _promptSftpSecretDialog(plan: plan, isPassphrase: false);
        if (!mounted) return;
        if (res != null) {
          await bm.setSftpCredentials(
            plan.id,
            password: res.secret,
            rememberInKeyring: res.remember,
          );
        }
      }
    }

    try {
      final result = await bm.runAllPlansSequentially();
      if (!mounted) return;
      if (result.cancelled) {
        _showSnack('Ejecución secuencial cancelada.');
      } else if (result.failedCount > 0) {
        _showSnack(
          'Cola finalizada: ${result.completedCount} completados, ${result.failedCount} con errores'
          '${result.warningCount > 0 ? ', ${result.warningCount} con avisos' : ''}.',
          isError: true,
        );
      } else if (result.warningCount > 0) {
        _showSnack(
          'Cola finalizada: ${result.completedCount} completados, ${result.warningCount} con avisos.',
        );
      } else {
        _showSnack(
          'Todos los backups finalizaron (${result.completedCount} completados'
          '${result.skippedCount > 0 ? ', ${result.skippedCount} omitidos' : ''}).',
        );
      }
    } catch (e) {
      if (mounted) _showSnack('$e', isError: true);
    }
  }

  Future<void> _runBackupForPlan(
    BackupPlan plan, {
    MissingFilesBehavior behavior = MissingFilesBehavior.askIfMassive,
    bool forceFullScan = false,
  }) async {
    if (appState.connectionMode == ConnectionMode.unconfigured) {
      _showSnack('Conecta primero tu cuenta de Google Drive en la pestaña Cuenta Drive.', isError: true);
      return;
    }
    if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id)) {
      final pwd = await _ensurePlanUnlockedIfNeeded(plan);
      if (pwd == null) return;
    }
    String? sftpPwd;
    String? sftpPassphrase;
    if (bm.needsSftpPasswordPrompt(plan)) {
      final res = await _promptSftpSecretDialog(plan: plan, isPassphrase: false);
      if (res == null) return;
      sftpPwd = res.secret;
      await bm.setSftpCredentials(
        plan.id,
        password: res.secret,
        rememberInKeyring: res.remember,
      );
    }
    try {
      final snap = await bm.runBackup(
        plan.id,
        sftpPassword: sftpPwd,
        sftpPassphrase: sftpPassphrase,
        missingFilesBehavior: behavior,
        forceFullScan: forceFullScan,
      );
      final modeLabel = snap.isFull
          ? 'Backup inicial (FULL)'
          : (bm.lastRunUsedJournal
              ? 'Backup incremental (Diario)'
              : (forceFullScan ? 'Escaneo completo (Diario reconciliado)' : 'Backup incremental'));
      _showSnack(
        '$modeLabel completado: ${snap.totalFiles} archivos (${formatBytes(snap.newStoredBytes)} subidos, ${formatBytes(snap.deduplicatedBytes)} deduplicados).',
      );
    } on SftpAuthRequiredException catch (authErr) {
      if (!mounted) return;
      final res = await _promptSftpSecretDialog(
        plan: plan,
        isPassphrase: authErr.needsPassphrase,
      );
      if (res != null && mounted) {
        await bm.setSftpCredentials(
          plan.id,
          password: authErr.needsPassphrase ? null : res.secret,
          passphrase: authErr.needsPassphrase ? res.secret : null,
          rememberInKeyring: res.remember,
        );
        await _runBackupForPlan(plan, behavior: behavior, forceFullScan: forceFullScan);
      }
    } on BackupCancelledException {
      if (!mounted) return;
      _showSnack('Backup cancelado por el usuario.');
    } on BackupMissingFilesWarning catch (warning) {
      if (!mounted) return;
      final choice = await _askMissingFilesBehavior(warning);
      if (choice != null && mounted) {
        await _runBackupForPlan(plan, behavior: choice, forceFullScan: forceFullScan);
      }
    } catch (e) {
      _showSnack('Error en backup: $e', isError: true);
    }
  }

  Future<void> _applyRetentionForPlan(BackupPlan plan) async {
    if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id)) {
      final pwd = await _ensurePlanUnlockedIfNeeded(plan);
      if (pwd == null) return;
    }
    try {
      final res = await bm.applyRetentionAndReclaim(plan.id);
      if (bm.planById(plan.id) == null) {
        if (_maintenancePlanId == plan.id) _maintenancePlanId = null;
        if (_restorePlanId == plan.id) _restorePlanId = null;
        _showSnack(
          'Plan histórico «${plan.name}» expirado completamente: datos enviados a la papelera de Drive y plan eliminado.',
        );
      } else if (res.expiredVersionsCount == 0) {
        _showSnack(
          'Retención evaluada: todas las versiones (${res.keptVersionsCount}) siguen vigentes (los archivos activos nunca caducan).',
        );
      } else {
        _showSnack(
          'Retención aplicada: ${res.expiredVersionsCount} versiones inactivas caducadas, ${res.removedPackIds.length + res.compactedPackIds.length} contenedores reclamados (${formatBytes(res.reclaimedBytes)} liberados).',
        );
      }
    } catch (e) {
      _showSnack('Error aplicando retención: $e', isError: true);
    }
  }

  Future<void> _openRestoreDialog(BackupPlan plan) async {
    if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id)) {
      final pwd = await _ensurePlanUnlockedIfNeeded(plan);
      if (pwd == null) return;
    }
    if (!mounted) return;
    setState(() => _restorePlanId = plan.id);
  }

  Future<void> _openSnapshotDiffForPlan(BackupPlan plan) async {
    if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id)) {
      final pwd = await _ensurePlanUnlockedIfNeeded(plan);
      if (pwd == null) return;
    }
    if (!mounted) return;
    await showBackupSnapshotDiffDialog(
      context,
      backupManager: bm,
      plan: plan,
    );
  }

  Future<void> _openMaintenanceForPlan(BackupPlan plan) async {
    if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id)) {
      final pwd = await _ensurePlanUnlockedIfNeeded(plan);
      if (pwd == null) return;
    }
    if (!mounted) return;
    setState(() {
      _maintenancePlanId = plan.id;
      _subTab = _BackupSubTab.maintenance;
    });
  }

  Future<void> _openExportPlansConfigDialog() async {
    if (bm.plans.isEmpty) {
      _showSnack('No hay planes de backup configurados para exportar.', isError: true);
      return;
    }
    final res = await showExportBackupPlansDialog(context, backupManager: bm);
    if (res != null && mounted) {
      _showSnack(
        'Configuración exportada (${res.plansCount} ${res.plansCount == 1 ? 'plan' : 'planes'}'
        '${res.customPoliciesCount > 0 ? ', ${res.customPoliciesCount} políticas' : ''}) en ${res.file.path}',
      );
    }
  }

  Future<void> _openImportPlansConfigFlow() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: 'Selecciona el archivo JSON de configuración de planes de CucuDrive',
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    final filePath = picked.isNotEmpty ? picked.first.path : null;
    if (filePath == null || filePath.trim().isEmpty || !mounted) return;

    BackupConfigBundle bundle;
    try {
      bundle = await BackupManager.parsePlansConfigFile(File(filePath));
    } catch (e) {
      if (mounted) {
        _showSnack('No se pudo leer el archivo de configuración: $e', isError: true);
      }
      return;
    }
    if (!mounted) return;

    final res = await showImportBackupPlansDialog(
      context,
      backupManager: bm,
      bundle: bundle,
    );
    if (res != null && mounted) {
      final parts = <String>[];
      if (res.importedCount > 0) {
        parts.add('${res.importedCount} ${res.importedCount == 1 ? 'nuevo' : 'nuevos'}');
      }
      if (res.updatedCount > 0) {
        parts.add('${res.updatedCount} ${res.updatedCount == 1 ? 'actualizado' : 'actualizados'}');
      }
      if (res.skippedCount > 0) {
        parts.add('${res.skippedCount} ${res.skippedCount == 1 ? 'omitido' : 'omitidos'}');
      }
      if (res.importedPoliciesCount > 0) {
        parts.add(
          '${res.importedPoliciesCount} ${res.importedPoliciesCount == 1 ? 'política nueva' : 'políticas nuevas'}',
        );
      }
      _showSnack(
        parts.isEmpty
            ? 'No se aplicaron cambios en los planes.'
            : 'Importación completada: ${parts.join(' · ')}.',
      );
    }
  }

  Future<void> _openDiscoverDialog() async {
    if (appState.connectionMode == ConnectionMode.unconfigured) {
      _showSnack('Conecta primero tu cuenta de Google Drive en la pestaña Cuenta Drive.', isError: true);
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (_) => _DiscoverRemoteBackupsDialog(
        backupManager: bm,
        onImported: (plan) => _showSnack('Backup «${plan.name}» importado y listo para restaurar.'),
      ),
    );
  }

  Future<RetentionPolicy?> _openPolicyEditorDialog({RetentionPolicy? existing}) async {
    return showDialog<RetentionPolicy>(
      context: context,
      builder: (_) => _CustomRetentionPolicyDialog(
        backupManager: bm,
        existing: existing,
      ),
    );
  }

  Future<void> _openPlanEditorDialog({BackupPlan? existing}) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _BackupPlanEditorScreen(
          backupManager: bm,
          existing: existing,
          onCreateCustomPolicy: () => _openPolicyEditorDialog(),
        ),
      ),
    );
  }

  Future<void> _reactivatePlan(BackupPlan plan) async {
    try {
      await bm.reactivatePlan(plan.id);
      _showSnack('Plan «${plan.name}» reactivado en modo Manual.');
    } catch (e) {
      _showSnack('Error reactivando el plan: $e', isError: true);
    }
  }

  Future<void> _confirmDeletePlan(BackupPlan plan) async {
    final catalog = bm.catalogForPlan(plan.id);
    final hasSnapshots = (catalog?.snapshots.length ?? 0) > 0 || plan.lastSnapshotId != null;
    final canRetire = !plan.isRetired && hasSnapshots;
    final policy = bm.policyById(plan.retentionPolicyId);
    var selected = canRetire
        ? _DeletePlanChoice.retireToHistory
        : _DeletePlanChoice.unlinkLocalOnly;

    final retireSubtitle = policy.isUnlimited
        ? 'Detiene las copias, pasa las versiones activas a inactivas y oculta el plan en «Histórico» (solo lectura y restauración). Aviso: la política «${policy.name}» es ilimitada y no caducará automáticamente.'
        : (policy.retainOnlyDays != null
            ? 'Detiene las copias, pasa las versiones activas a inactivas y oculta el plan en «Histórico» (solo lectura y restauración). Se purgará automáticamente tras ${policy.retainOnlyDays} días según «${policy.name}».'
            : 'Detiene las copias, pasa las versiones activas a inactivas y oculta el plan en «Histórico» (solo lectura y restauración) aplicando la política «${policy.name}».');

    final choice = await showDialog<_DeletePlanChoice>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) {
          final scheme = Theme.of(ctx).colorScheme;
          final t = Theme.of(ctx).textTheme;

          Widget optionTile({
            required Key key,
            required _DeletePlanChoice value,
            required IconData icon,
            required Color accent,
            required String title,
            required String subtitle,
            String? badge,
          }) {
            final isSelected = selected == value;
            return InkWell(
              key: key,
              borderRadius: BorderRadius.circular(12),
              onTap: () => setDlg(() => selected = value),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isSelected
                      ? accent.withValues(alpha: 0.08)
                      : scheme.surfaceContainerLowest,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: isSelected
                        ? accent.withValues(alpha: 0.65)
                        : scheme.outlineVariant.withValues(alpha: 0.45),
                    width: isSelected ? 1.5 : 1,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(
                        isSelected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_off_rounded,
                        size: 20,
                        color: isSelected ? accent : scheme.onSurfaceVariant,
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
                              Icon(icon, size: 17, color: accent),
                              Text(
                                title,
                                style: t.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: value == _DeletePlanChoice.deleteRemoteToTrash
                                      ? scheme.error
                                      : scheme.onSurface,
                                ),
                              ),
                              if (badge != null)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: accent.withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    badge,
                                    style: t.labelSmall?.copyWith(
                                      color: accent,
                                      fontWeight: FontWeight.w700,
                                      fontSize: 10.5,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            subtitle,
                            style: t.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          }

          final confirmLabel = switch (selected) {
            _DeletePlanChoice.retireToHistory => 'Retirar a histórico',
            _DeletePlanChoice.unlinkLocalOnly => 'Quitar de este PC',
            _DeletePlanChoice.deleteRemoteToTrash => 'Eliminar y enviar a papelera',
          };

          return AlertDialog(
            title: Text(
              plan.isRetired
                  ? 'Eliminar plan del histórico'
                  : 'Eliminar plan de backup',
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      plan.isRetired
                          ? '¿Qué deseas hacer con el plan histórico «${plan.name}»?'
                          : 'Elige qué hacer con el plan «${plan.name}» y sus copias en Google Drive:',
                    ),
                    const SizedBox(height: 12),
                    if (canRetire) ...[
                      optionTile(
                        key: const Key('delete_plan_option_retire'),
                        value: _DeletePlanChoice.retireToHistory,
                        icon: Icons.history_rounded,
                        accent: cucuBlue,
                        title: 'Retirar a histórico',
                        badge: 'Recomendado',
                        subtitle: retireSubtitle,
                      ),
                      const SizedBox(height: 8),
                    ],
                    optionTile(
                      key: const Key('delete_plan_option_unlink'),
                      value: _DeletePlanChoice.unlinkLocalOnly,
                      icon: Icons.link_off_rounded,
                      accent: scheme.secondary,
                      title: 'Quitar solo de este PC (conservar en Drive)',
                      subtitle:
                          'Elimina el plan y su caché local, pero deja las copias intactas en «CucuDrive Backups» sin caducidad automática (recuperables con «Recuperar de Drive»).',
                    ),
                    const SizedBox(height: 8),
                    optionTile(
                      key: const Key('delete_plan_option_trash'),
                      value: _DeletePlanChoice.deleteRemoteToTrash,
                      icon: Icons.delete_sweep_outlined,
                      accent: scheme.error,
                      title: 'Eliminar ahora y enviar a la papelera de Drive',
                      subtitle:
                          'Ignora la política de retención y envía inmediatamente todos los snapshots, packs y metadatos a la papelera de Google Drive.',
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                child: const Text('Cancelar'),
              ),
              FilledButton(
                key: const Key('delete_plan_confirm_btn'),
                style: selected == _DeletePlanChoice.deleteRemoteToTrash
                    ? FilledButton.styleFrom(
                        backgroundColor: scheme.error,
                        foregroundColor: scheme.onError,
                      )
                    : null,
                onPressed: () => Navigator.of(ctx).pop(selected),
                child: Text(confirmLabel),
              ),
            ],
          );
        },
      ),
    );

    if (choice == null || !mounted) return;

    if (choice == _DeletePlanChoice.retireToHistory) {
      if (appState.connectionMode == ConnectionMode.unconfigured) {
        _showSnack(
          'Conecta primero tu cuenta de Google Drive para retirar el plan al histórico.',
          isError: true,
        );
        return;
      }
      if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id)) {
        final pwd = await _ensurePlanUnlockedIfNeeded(plan);
        if (pwd == null || !mounted) return;
      }
      try {
        final deactivated = await bm.retirePlan(plan.id);
        if (!mounted) return;
        _showSnack(
          deactivated > 0
              ? 'Plan «${plan.name}» retirado a la pestaña Histórico ($deactivated versiones pasadas a inactivas).'
              : 'Plan «${plan.name}» retirado a la pestaña Histórico.',
        );
      } catch (e) {
        if (mounted) {
          _showSnack('Error retirando el plan al histórico: $e', isError: true);
        }
      }
      return;
    }

    final deleteRemote = choice == _DeletePlanChoice.deleteRemoteToTrash;
    await bm.deletePlan(plan.id, deleteRemoteData: deleteRemote);
    if (_maintenancePlanId == plan.id) {
      _maintenancePlanId = null;
    }
    if (_restorePlanId == plan.id) {
      _restorePlanId = null;
    }
    if (mounted) {
      _showSnack(
        deleteRemote
            ? 'Plan «${plan.name}» eliminado y datos enviados a la papelera de Google Drive.'
            : 'Plan «${plan.name}» quitado de este PC (sus copias siguen en Google Drive).',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([bm, appState, CucuI18n.instance]),
      builder: (context, _) {
        final restorePlan = _restorePlanId == null ? null : bm.planById(_restorePlanId!);
        if (restorePlan != null) {
          return _BackupRestoreView(
            key: ValueKey('restore_${restorePlan.id}'),
            backupManager: bm,
            plan: restorePlan,
            isWide: widget.isWide,
            onBack: () => setState(() => _restorePlanId = null),
          );
        }

        final isCompact = MediaQuery.sizeOf(context).width < 680;

        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1480),
            child: ListView(
              padding: EdgeInsets.symmetric(
                horizontal: widget.isWide ? 24 : 12,
                vertical: 14,
              ),
              children: [
                // Barra limpia de 3 sub-pestañas (sin doble cabecera: la cabecera principal está en la barra superior)
                _buildSubTabBar(context),

                // Progreso en vivo (siempre visible en cualquier sub-pestaña)
                if (bm.progress != null) ...[
                  const SizedBox(height: 12),
                  _buildProgressCard(context, bm.progress!),
                ],

                // Estado de la cola secuencial «Ejecutar todos los backups»
                if (bm.batchState != null) ...[
                  const SizedBox(height: 10),
                  _buildBatchCard(context, bm.batchState!),
                ],

                // Estado discreto de limpieza silenciosa en segundo plano (no bloqueante)
                if (bm.hasBackgroundCleanup) ...[
                  const SizedBox(height: 10),
                  BackgroundCleanupBanner(backupManager: bm),
                ],

                const SizedBox(height: 12),

                // Contenido de la sub-pestaña seleccionada
                switch (_subTab) {
                  _BackupSubTab.plans => _buildPlansTab(context, isCompact: isCompact),
                  _BackupSubTab.policies => _buildPoliciesTab(context),
                  _BackupSubTab.maintenance => BackupMaintenanceView(
                      backupManager: bm,
                      selectedPlanId: _maintenancePlanId,
                      onPlanSelected: (id) => setState(() => _maintenancePlanId = id),
                      onUnlockPlan: _ensurePlanUnlockedIfNeeded,
                      onGoToPlans: () => setState(() => _subTab = _BackupSubTab.plans),
                    ),
                  _BackupSubTab.history => _buildHistoryTab(context),
                },
                const SizedBox(height: 24),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSubTabBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    Widget tabButton({
      Key? key,
      required _BackupSubTab tab,
      required IconData icon,
      required String label,
      String? badge,
    }) {
      final selected = _subTab == tab;
      return InkWell(
        key: key,
        borderRadius: BorderRadius.circular(11),
        onTap: () => setState(() => _subTab = tab),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
          decoration: BoxDecoration(
            color: selected
                ? scheme.primary.withValues(alpha: 0.16)
                : scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(
              color: selected
                  ? scheme.primary.withValues(alpha: 0.55)
                  : scheme.outlineVariant.withValues(alpha: 0.4),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: t.labelMedium?.copyWith(
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                  color: selected ? scheme.primary : scheme.onSurface,
                ),
              ),
              if (badge != null) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: (selected ? scheme.primary : scheme.onSurfaceVariant)
                        .withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    badge,
                    style: t.labelSmall?.copyWith(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: selected ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        tabButton(
          tab: _BackupSubTab.plans,
          icon: Icons.layers_rounded,
          label: tr('backup.tab_plans'),
          badge: bm.activePlans.isNotEmpty ? '${bm.activePlans.length}' : null,
        ),
        tabButton(
          tab: _BackupSubTab.policies,
          icon: Icons.policy_outlined,
          label: tr('backup.tab_policies'),
          badge: '${bm.allPolicies.length}',
        ),
        tabButton(
          tab: _BackupSubTab.maintenance,
          icon: Icons.manage_search_rounded,
          label: tr('backup.tab_maintenance'),
        ),
        tabButton(
          key: const Key('backup_tab_history'),
          tab: _BackupSubTab.history,
          icon: Icons.history_rounded,
          label: 'Histórico',
          badge: bm.retiredPlans.isNotEmpty ? '${bm.retiredPlans.length}' : null,
        ),
      ],
    );
  }

  Widget _buildPlansTab(BuildContext context, {required bool isCompact}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final stats = bm.globalStats;
    final pctSaved = (stats.savingsRatio * 100).toStringAsFixed(0);
    final groups = bm.plansGroupedByDevice;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        BackupHealthPanel(
          backupManager: bm,
          onRunPlan: (plan) => _runBackupForPlan(plan),
          onVerifyPlan: (plan) => _verifyPlanIntegrity(plan),
          onResumePlan: (plan) => _resumePlan(plan),
          onUnlockPlan: (plan) async {
            await _ensurePlanUnlockedIfNeeded(plan);
          },
          onEditPlan: (plan) => _openPlanEditorDialog(existing: plan),
        ),
        const SizedBox(height: 12),
        _buildStatsRow(
          context,
          isCompact: isCompact,
          logicalBytes: stats.totalLogical,
          storedBytes: stats.totalStored,
          totalSnapshots: stats.totalSnapshots,
          pctSaved: pctSaved,
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: () => _openPlanEditorDialog(),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(tr('backup.btn_new_plan')),
            ),
            if (bm.activePlans.any(bm.isLocalPlan))
              FilledButton.tonalIcon(
                key: const Key('btn_run_all_backups'),
                onPressed: (bm.isRunning || bm.isBatchRunning) ? null : _runAllPlansSequentially,
                icon: bm.isBatchRunning
                    ? SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                      )
                    : const Icon(Icons.playlist_play_rounded, size: 19),
                label: Text(
                  bm.isBatchRunning && bm.batchState != null
                      ? 'Ejecutando todos (${bm.batchState!.finishedCount}/${bm.batchState!.totalCount})…'
                      : 'Ejecutar todos los backups',
                ),
              ),
            OutlinedButton.icon(
              onPressed: (bm.isRunning || bm.isBatchRunning) ? null : _openDiscoverDialog,
              icon: const Icon(Icons.cloud_download_outlined, size: 18),
              label: Text(tr('backup.btn_discover')),
            ),
            OutlinedButton.icon(
              key: const Key('btn_backup_offline_recovery'),
              onPressed: (bm.isRunning || bm.isBatchRunning)
                  ? null
                  : () => showOfflineBackupRecoveryDialog(context),
              icon: const Icon(Icons.folder_zip_outlined, size: 18),
              label: const Text('Recuperar offline (Takeout)'),
            ),
            if (bm.plans.isNotEmpty)
              OutlinedButton.icon(
                key: const Key('btn_export_backup_plans'),
                onPressed:
                    (bm.isRunning || bm.isBatchRunning) ? null : _openExportPlansConfigDialog,
                icon: const Icon(Icons.file_upload_outlined, size: 18),
                label: const Text('Exportar planes'),
              ),
            OutlinedButton.icon(
              key: const Key('btn_import_backup_plans'),
              onPressed: (bm.isRunning || bm.isBatchRunning) ? null : _openImportPlansConfigFlow,
              icon: const Icon(Icons.file_download_outlined, size: 18),
              label: const Text('Importar planes'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (bm.lockedDueScheduledPlans().isNotEmpty) ...[
          Builder(
            builder: (context) {
              final lockedDue = bm.lockedDueScheduledPlans();
              final names = lockedDue.map((p) => p.name).join(', ');
              return Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: cucuBeak.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: cucuBeak.withValues(alpha: 0.45)),
                ),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.lock_clock_rounded, color: cucuBeak, size: 22),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                lockedDue.length == 1
                                    ? 'Copia programada cifrada esperando desbloqueo'
                                    : '${lockedDue.length} copias programadas cifradas esperando desbloqueo',
                                style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              Text(
                                '$names · Desbloquea el plan (y opcionalmente guarda la clave en el llavero) para reanudar sus copias automáticas.',
                                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    FilledButton.tonalIcon(
                      onPressed: bm.isRunning
                          ? null
                          : () async {
                              final pwd = await _ensurePlanUnlockedIfNeeded(lockedDue.first);
                              if (pwd != null) {
                                await bm.checkScheduledBackups();
                              }
                            },
                      icon: const Icon(Icons.lock_open_rounded, size: 17),
                      label: const Text('Desbloquear'),
                    ),
                  ],
                ),
              );
            },
          ),
        ],
        if (bm.pendingMissingFilesWarnings.isNotEmpty) ...[
          for (final w in bm.pendingMissingFilesWarnings)
            Builder(
              builder: (context) {
                final plan = bm.planById(w.planId);
                return Container(
                  key: Key('backup_shield_banner_${w.planId}'),
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: cucuBeak.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: cucuBeak.withValues(alpha: 0.45)),
                  ),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 10,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.shield_outlined, color: cucuBeak, size: 22),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Escudo de seguridad · ${w.planName}',
                                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                                ),
                                Text(
                                  'Faltan ${w.missingCount} de ${w.totalActiveCount} archivos activos. '
                                  'Las copias automáticas de este plan están en pausa para no repetir avisos hasta que edites las carpetas o confirmes cómo proceder.',
                                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      if (plan != null)
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            OutlinedButton.icon(
                              onPressed: bm.isRunning
                                  ? null
                                  : () => _openPlanEditorDialog(existing: plan),
                              icon: const Icon(Icons.edit_outlined, size: 17),
                              label: const Text('Editar plan'),
                            ),
                            FilledButton.tonalIcon(
                              onPressed: bm.isRunning ? null : () => _runBackupForPlan(plan),
                              icon: const Icon(Icons.shield_rounded, size: 17),
                              label: const Text('Resolver ahora'),
                            ),
                          ],
                        ),
                    ],
                  ),
                );
              },
            ),
        ],
        if (bm.activePlans.isEmpty)
          SectionCard(
            margin: const EdgeInsets.symmetric(vertical: 6),
            title: tr('backup.group_this_device', {'device': bm.deviceName.toUpperCase()}),
            subtitle: tr('backup.group_empty_subtitle'),
            trailing: TextButton.icon(
              onPressed: _promptRenameDevice,
              icon: const Icon(Icons.edit_outlined, size: 16),
              label: Text(tr('backup.btn_rename_device')),
            ),
            children: [
              Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  children: [
                    Icon(
                      Icons.inventory_2_outlined,
                      size: 42,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      tr('backup.empty_title'),
                      style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      tr('backup.empty_desc', {'device': bm.deviceName}),
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: () => _openPlanEditorDialog(),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text(tr('backup.btn_create_first')),
                        ),
                        OutlinedButton.icon(
                          onPressed: _openDiscoverDialog,
                          icon: const Icon(Icons.cloud_download_outlined, size: 18),
                          label: Text(tr('backup.btn_recover_drive')),
                        ),
                        OutlinedButton.icon(
                          onPressed: _openImportPlansConfigFlow,
                          icon: const Icon(Icons.file_download_outlined, size: 18),
                          label: const Text('Importar planes'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          )
        else
          for (final group in groups)
            SectionCard(
              margin: const EdgeInsets.symmetric(vertical: 6),
              title: group.isThisDevice
                  ? tr('backup.group_this_device', {'device': group.deviceLabel.toUpperCase()})
                  : tr('backup.group_other_device', {'device': group.deviceLabel.toUpperCase()}),
              subtitle: group.isThisDevice
                  ? tr('backup.group_local_subtitle', {
                      'count': group.plans.length,
                      'word': group.plans.length == 1
                          ? tr('backup.plan_configured_one')
                          : tr('backup.plan_configured_many'),
                    })
                  : tr('backup.group_remote_subtitle', {
                      'count': group.plans.length,
                      'word': group.plans.length == 1
                          ? tr('backup.plan_imported_one')
                          : tr('backup.plan_imported_many'),
                    }),
              trailing: TextButton.icon(
                onPressed: group.isThisDevice
                    ? _promptRenameDevice
                    : () => _promptRenameRemoteDevice(group.plans.first),
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: Text(tr('backup.btn_rename_device')),
              ),
              children: [
                for (var i = 0; i < group.plans.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.28),
                    ),
                  _buildPlanTile(context, group.plans[i]),
                ],
              ],
            ),
      ],
    );
  }

  String _formatShortDate(DateTime dt) {
    final l = dt.toLocal();
    final dd = l.day.toString().padLeft(2, '0');
    final mm = l.month.toString().padLeft(2, '0');
    return '$dd/$mm/${l.year}';
  }

  Widget _buildHistoryTab(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final retired = bm.retiredPlans;
    final lockedExpired = bm.lockedRetiredPlansDueForRetention();
    final totalRetiredBytes = retired.fold<int>(
      0,
      (sum, p) => sum + (bm.catalogForPlan(p.id)?.totalStoredBytes ?? 0),
    );

    return SectionCard(
      margin: const EdgeInsets.symmetric(vertical: 6),
      title: 'Planes retirados (Histórico)',
      subtitle: retired.isEmpty
          ? 'Copias en modo solo lectura que se conservan hasta cumplir su política de retención.'
          : '${retired.length} ${retired.length == 1 ? 'plan en histórico' : 'planes en histórico'} · '
              '${formatBytes(totalRetiredBytes)} en Drive · Solo lectura y restauración hasta que expire su retención.',
      trailing: retired.isNotEmpty
          ? TextButton.icon(
              onPressed: () => setState(() => _subTab = _BackupSubTab.plans),
              icon: const Icon(Icons.layers_outlined, size: 16),
              label: const Text('Ver planes activos'),
            )
          : null,
      children: [
        if (retired.isEmpty)
          Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              children: [
                Icon(
                  Icons.history_rounded,
                  size: 42,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
                ),
                const SizedBox(height: 10),
                Text(
                  'No hay planes retirados en el histórico',
                  style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: Text(
                    'Cuando elijas «Eliminar plan → Retirar a histórico», el plan dejará de hacer copias nuevas, '
                    'sus versiones pasarán a inactivas y aparecerá aquí para poder restaurarlo hasta que caduque su política de retención.',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  onPressed: () => setState(() => _subTab = _BackupSubTab.plans),
                  icon: const Icon(Icons.arrow_back_rounded, size: 17),
                  label: const Text('Volver a Planes'),
                ),
              ],
            ),
          )
        else ...[
          if (lockedExpired.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cucuBeak.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: cucuBeak.withValues(alpha: 0.35)),
                ),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '${lockedExpired.map((p) => p.name).join(', ')} ya cumplió su retención y necesita desbloqueo para limpiar sus packs.',
                      style: t.bodySmall?.copyWith(color: scheme.onSurface),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: bm.isRunning
                          ? null
                          : () => _applyRetentionForPlan(lockedExpired.first),
                      icon: const Icon(Icons.lock_open_rounded, size: 16),
                      label: const Text('Desbloquear y purgar'),
                    ),
                  ],
                ),
              ),
            ),
          for (var i = 0; i < retired.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.28),
              ),
            _buildRetiredPlanTile(context, retired[i]),
          ],
        ],
      ],
    );
  }

  Widget _buildRetiredPlanTile(BuildContext context, BackupPlan plan) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final policy = bm.policyById(plan.retentionPolicyId);
    final catalog = bm.catalogForPlan(plan.id);
    final snapCount = catalog?.snapshots.length ?? 0;
    final inactiveVers = catalog?.inactiveVersionsCount ?? 0;
    final stored = catalog?.totalStoredBytes ?? 0;
    final busy = bm.isRunning || bm.isBatchRunning;
    final nowUtc = DateTime.now().toUtc();
    final expiry = plan.estimatedRetirementExpiry(policy);
    final isExpiredPending = expiry != null && !nowUtc.isBefore(expiry);
    final deviceLabel = bm.deviceLabelForPlan(plan);

    final String expiryLabel;
    final Color expiryColor;
    if (expiry == null) {
      expiryLabel = 'Sin caducidad automática (${policy.name})';
      expiryColor = scheme.onSurfaceVariant;
    } else if (isExpiredPending) {
      expiryLabel = 'Plazo cumplido (${_formatShortDate(expiry)}) · Pendiente de purga';
      expiryColor = cucuBeak;
    } else {
      expiryLabel = 'Expira aprox. ${_formatShortDate(expiry)} · ${policy.name}';
      expiryColor = cucuBlue;
    }

    return Padding(
      key: Key('retired_plan_tile_${plan.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: scheme.onSurfaceVariant.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              plan.enableEncryption ? Icons.enhanced_encryption_rounded : Icons.history_rounded,
              size: 20,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 12),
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
                      plan.name,
                      style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        'Histórico',
                        style: t.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w700,
                          fontSize: 10.5,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: expiryColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        expiryLabel,
                        style: t.labelSmall?.copyWith(
                          color: expiryColor,
                          fontWeight: FontWeight.w600,
                          fontSize: 10.5,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'Equipo: $deviceLabel'
                  '${plan.retiredAt != null ? ' · Retirado el ${_formatShortDate(plan.retiredAt!)}' : ''}'
                  ' · $snapCount ${snapCount == 1 ? 'snapshot' : 'snapshots'}'
                  ' · $inactiveVers inactivas · ${formatBytes(stored)} en Drive',
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonalIcon(
                key: Key('retired_plan_restore_${plan.id}'),
                onPressed: busy ? null : () => _openRestoreDialog(plan),
                icon: const Icon(Icons.restore_rounded, size: 17),
                label: Text(tr('backup.btn_restore')),
              ),
              PopupMenuButton<String>(
                key: Key('retired_plan_menu_${plan.id}'),
                tooltip: tr('backup.menu_more'),
                enabled: !busy,
                icon: const Icon(Icons.more_vert_rounded),
                onSelected: (value) {
                  switch (value) {
                    case 'restore':
                      _openRestoreDialog(plan);
                    case 'diff':
                      _openSnapshotDiffForPlan(plan);
                    case 'maintenance':
                      _openMaintenanceForPlan(plan);
                    case 'retention':
                      _applyRetentionForPlan(plan);
                    case 'reactivate':
                      _reactivatePlan(plan);
                    case 'delete':
                      _confirmDeletePlan(plan);
                  }
                },
                itemBuilder: (ctx) => [
                  PopupMenuItem<String>(
                    value: 'restore',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.restore_rounded, size: 19),
                      title: Text(tr('backup.btn_restore')),
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'diff',
                    enabled: snapCount >= 2,
                    child: const ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.compare_arrows_rounded, size: 19),
                      title: Text('Comparar snapshots (Diff)'),
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'maintenance',
                    enabled: snapCount > 0,
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.manage_search_rounded, size: 19),
                      title: Text(tr('backup.btn_maintenance')),
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'retention',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.auto_delete_outlined, size: 19),
                      title: Text(tr('backup.menu_apply_retention')),
                    ),
                  ),
                  const PopupMenuItem<String>(
                    value: 'reactivate',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.unarchive_outlined, size: 19),
                      title: Text('Reactivar plan'),
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.delete_outline_rounded, size: 19, color: scheme.error),
                      title: Text(
                        'Eliminar definitivamente',
                        style: TextStyle(color: scheme.error),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPoliciesTab(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final policies = bm.allPolicies;

    return SectionCard(
      margin: const EdgeInsets.symmetric(vertical: 6),
      title: tr('backup.policies_title'),
      subtitle: tr('backup.policies_subtitle'),
      trailing: FilledButton.icon(
        onPressed: () => _openPolicyEditorDialog(),
        icon: const Icon(Icons.add_rounded, size: 18),
        label: Text(tr('backup.btn_new_policy')),
      ),
      children: [
        for (var i = 0; i < policies.length; i++) ...[
          if (i > 0)
            Divider(
              height: 1,
              color: scheme.outlineVariant.withValues(alpha: 0.25),
            ),
          Builder(
            builder: (_) {
              final pol = policies[i];
              final usedByCount = bm.plans.where((p) => p.retentionPolicyId == pol.id).length;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: (pol.isBuiltIn ? cucuBlue : cucuBeak).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(
                        pol.isUnlimited ? Icons.all_inclusive_rounded : Icons.policy_outlined,
                        color: pol.isBuiltIn ? cucuBlue : cucuBeak,
                        size: 20,
                      ),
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
                              Text(
                                pol.name,
                                style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              StatusPill(
                                label: pol.isBuiltIn
                                    ? tr('backup.policy_builtin')
                                    : tr('backup.policy_custom'),
                                icon: pol.isBuiltIn ? Icons.verified_outlined : Icons.tune_rounded,
                                color: pol.isBuiltIn ? cucuBlue : cucuBeak,
                              ),
                              if (usedByCount > 0)
                                Text(
                                  tr('backup.policy_used_in', {
                                    'count': usedByCount,
                                    'word': usedByCount == 1
                                        ? tr('backup.plan_singular')
                                        : tr('backup.plan_plural'),
                                  }),
                                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            pol.summary,
                            style: t.bodySmall?.copyWith(
                              color: scheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (pol.description.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              pol.description,
                              style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (!pol.isBuiltIn) ...[
                      IconButton(
                        tooltip: 'Editar política',
                        icon: const Icon(Icons.edit_outlined, size: 20),
                        onPressed: () => _openPolicyEditorDialog(existing: pol),
                      ),
                      IconButton(
                        tooltip: 'Eliminar política',
                        icon: Icon(Icons.delete_outline_rounded, size: 20, color: scheme.error),
                        onPressed: () async {
                          await bm.deleteCustomPolicy(pol.id);
                          _showSnack('Política «${pol.name}» eliminada.');
                        },
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        ],
      ],
    );
  }

  Widget _buildBatchCard(BuildContext context, BackupBatchState batch) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    (IconData icon, Color color) styleFor(BatchPlanRunStatus st) {
      return switch (st) {
        BatchPlanRunStatus.pending => (Icons.schedule_rounded, scheme.onSurfaceVariant),
        BatchPlanRunStatus.running => (Icons.sync_rounded, cucuBlue),
        BatchPlanRunStatus.completed => (Icons.check_circle_outline_rounded, const Color(0xFF22C55E)),
        BatchPlanRunStatus.warning => (Icons.warning_amber_rounded, cucuBeak),
        BatchPlanRunStatus.failed => (Icons.error_outline_rounded, scheme.error),
        BatchPlanRunStatus.skipped => (Icons.skip_next_rounded, scheme.onSurfaceVariant),
        BatchPlanRunStatus.cancelled => (Icons.cancel_outlined, scheme.onSurfaceVariant),
      };
    }

    final borderColor = batch.active
        ? cucuBlue.withValues(alpha: 0.5)
        : (batch.failedCount > 0
            ? scheme.error.withValues(alpha: 0.5)
            : (batch.warningCount > 0
                ? cucuBeak.withValues(alpha: 0.5)
                : const Color(0xFF22C55E).withValues(alpha: 0.45)));

    return Container(
      key: const Key('backup_batch_status_card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                batch.active ? Icons.playlist_play_rounded : Icons.playlist_add_check_rounded,
                size: 20,
                color: batch.active
                    ? cucuBlue
                    : (batch.failedCount > 0 ? scheme.error : const Color(0xFF22C55E)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  batch.active
                      ? 'Ejecución secuencial en curso · ${batch.finishedCount} de ${batch.totalCount} planes'
                      : batch.cancelled
                          ? 'Ejecución secuencial cancelada · ${batch.completedCount} completados'
                          : 'Ejecución secuencial finalizada · ${batch.completedCount} completados'
                              '${batch.warningCount > 0 ? ', ${batch.warningCount} con avisos' : ''}'
                              '${batch.failedCount > 0 ? ', ${batch.failedCount} con errores' : ''}'
                              '${batch.skippedCount > 0 ? ', ${batch.skippedCount} omitidos' : ''}',
                  style: t.bodySmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (batch.active)
                OutlinedButton.icon(
                  onPressed: bm.cancelBatchRun,
                  icon: Icon(Icons.stop_rounded, size: 15, color: scheme.error),
                  label: Text('Cancelar cola', style: TextStyle(color: scheme.error)),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                  ),
                )
              else
                IconButton(
                  tooltip: 'Cerrar resumen',
                  visualDensity: VisualDensity.compact,
                  onPressed: bm.dismissBatchSummary,
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final item in batch.items)
                Builder(
                  builder: (_) {
                    final (icon, color) = styleFor(item.status);
                    return StatusPill(
                      key: Key('batch_item_${item.planId}_${item.status.name}'),
                      label: '${item.planName}: ${item.status.label}',
                      icon: icon,
                      color: color,
                      tooltip: item.detail,
                    );
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildProgressCard(BuildContext context, BackupProgress prog) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final pct = (prog.fraction * 100).toStringAsFixed(0);
    final isPaused = prog.isPaused || bm.isRunPaused;
    final runningPlan = bm.planById(prog.planId);
    final opLabel = bm.activeRunOperationLabel;
    final planPrefix = runningPlan != null
        ? (opLabel != null ? '${runningPlan.name} · $opLabel · ' : '${runningPlan.name} · ')
        : '';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: (isPaused ? cucuBeak : scheme.primary).withValues(alpha: 0.55),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (isPaused)
                const Icon(Icons.pause_circle_filled_rounded, size: 18, color: cucuBeak)
              else
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2.2, color: scheme.primary),
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  isPaused
                      ? (prog.currentFile != null
                          ? '${planPrefix}En pausa · ${prog.currentFile}'
                          : '${planPrefix}Operación en pausa · pulsa Reanudar para continuar')
                      : (prog.currentFile != null
                          ? '$planPrefix${prog.phase} ${prog.currentFile}'
                          : '$planPrefix${prog.phase}'),
                  style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              if (prog.canPause) ...[
                FilledButton.tonalIcon(
                  onPressed: isPaused ? bm.resumeCurrentRun : bm.pauseCurrentRun,
                  icon: Icon(
                    isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                    size: 16,
                  ),
                  label: Text(isPaused ? 'Reanudar' : 'Pausar'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              if (prog.canCancel) ...[
                OutlinedButton.icon(
                  onPressed: bm.isRunCancelRequested ? null : bm.cancelCurrentRun,
                  icon: Icon(Icons.stop_rounded, size: 16, color: scheme.error),
                  label: Text(
                    bm.isRunCancelRequested ? 'Cancelando…' : 'Cancelar',
                    style: TextStyle(color: scheme.error),
                  ),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              StatusPill(
                label: isPaused ? 'Pausado · $pct%' : '$pct%',
                icon: isPaused ? Icons.pause_rounded : Icons.trending_up_rounded,
                color: isPaused ? cucuBeak : cucuBlue,
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: prog.fraction > 0 ? prog.fraction : (isPaused ? 0.0 : null),
              minHeight: 7,
              backgroundColor: scheme.surfaceContainerLow,
              color: isPaused ? cucuBeak : null,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 14,
            runSpacing: 4,
            children: [
              if (prog.totalFiles > 0)
                Text(
                  '${prog.processedFiles} / ${prog.totalFiles} ${prog.unitLabel}',
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              if (prog.deduplicatedBytes > 0)
                Text(
                  'Deduplicados: ${formatBytes(prog.deduplicatedBytes)}',
                  style: t.labelSmall?.copyWith(color: cucuBeak, fontWeight: FontWeight.w600),
                ),
              if (prog.storedBytes > 0)
                Text(
                  'Subidos: ${formatBytes(prog.storedBytes)}',
                  style: t.labelSmall?.copyWith(color: cucuBlue, fontWeight: FontWeight.w600),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStatsRow(
    BuildContext context, {
    required bool isCompact,
    required int logicalBytes,
    required int storedBytes,
    required int totalSnapshots,
    required String pctSaved,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    Widget card(IconData icon, Color color, String value, String label, String sub) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.14),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: color, size: 18),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    value,
                    style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    label,
                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    sub,
                    style: t.labelSmall?.copyWith(
                      color: color,
                      fontWeight: FontWeight.w600,
                      fontSize: 11,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final deviceCount = bm.plansGroupedByDevice.length;
    final activeCount = bm.activePlans.length;
    final retiredCount = bm.retiredPlans.length;
    final plansSub =
        '$activeCount ${activeCount == 1 ? tr('backup.plan_singular') : tr('backup.plan_plural')}'
        '${deviceCount > 1 ? ' · $deviceCount ${tr('backup.device_plural')}' : ''}'
        '${retiredCount > 0 ? ' · $retiredCount histórico' : ''}';
    final c1 = card(
      Icons.folder_copy_outlined,
      cucuBlue,
      formatBytes(logicalBytes),
      tr('backup.stat_protected'),
      plansSub,
    );
    final c2 = card(
      Icons.cloud_done_outlined,
      const Color(0xFF22C55E),
      formatBytes(storedBytes),
      tr('backup.stat_drive'),
      '$totalSnapshots ${totalSnapshots == 1 ? tr('backup.point_singular') : tr('backup.point_plural')}',
    );
    final c3 = card(
      Icons.bolt_rounded,
      cucuBeak,
      '$pctSaved%',
      tr('backup.stat_savings'),
      tr('backup.stat_over_versions'),
    );

    if (isCompact) {
      return Column(
        children: [
          c1,
          const SizedBox(height: 8),
          c2,
          const SizedBox(height: 8),
          c3,
        ],
      );
    }

    return Row(
      children: [
        Expanded(child: c1),
        const SizedBox(width: 10),
        Expanded(child: c2),
        const SizedBox(width: 10),
        Expanded(child: c3),
      ],
    );
  }

  static String _formatInt(int value) {
    final s = value.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      final fromEnd = s.length - i;
      if (i > 0 && fromEnd % 3 == 0) buf.write('.');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  Future<void> _showJournalInotifyHelpDialog(
    BackupPlan plan, {
    int? folderCount,
    int? safeBudget,
    int? systemMax,
  }) async {
    final suggestedMax = folderCount != null && folderCount > 524288
        ? 1048576
        : (folderCount != null && folderCount > 200000 ? 1048576 : 524288);
    final sysctlCmd =
        'echo "fs.inotify.max_user_watches=$suggestedMax" | sudo tee /etc/sysctl.d/99-cucudrive-inotify.conf && sudo sysctl --system';

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final t = Theme.of(ctx).textTheme;
        return AlertDialog(
          title: Row(
            children: [
              Icon(Icons.bolt_outlined, color: cucuBeak, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Diario (Journal) y límite inotify · ${plan.name}',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    folderCount != null && safeBudget != null
                        ? 'El diario en tiempo real necesita 1 vigilante (watch) de Linux por cada subcarpeta. Este plan tiene ${_formatInt(folderCount)} carpetas y supera el límite seguro actual (${_formatInt(safeBudget)}${systemMax != null ? ' de ${_formatInt(systemMax)} del sistema' : ''}).'
                        : 'El diario en tiempo real necesita 1 vigilante (watch) de Linux por cada subcarpeta y este plan supera el límite inotify del sistema.',
                    style: t.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Tus copias siguen funcionando con normalidad mediante escaneo incremental estándar, pero sin la aceleración del diario.',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Opción 1 (recomendada): excluir o separar carpetas masivas',
                    style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Revisa si alguna subcarpeta (cachés, metadatos de Jellyfin/Emby, librerías, etc.) concentra decenas de miles de subdirectorios. Puedes excluirla en este plan o moverla a un plan independiente sin diario.',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Opción 2: ampliar fs.inotify.max_user_watches en Linux',
                    style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Ejecuta este comando en una terminal y después sal completamente de CucuDrive (desde la bandeja) y vuelve a abrirlo:',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.45),
                      ),
                    ),
                    child: SelectableText(
                      sysctlCmd,
                      style: t.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Nota: vigilar cientos de miles de carpetas con inotify consume más RAM del kernel (~1 KB por carpeta).',
                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: sysctlCmd));
                Navigator.of(ctx).pop();
                _showSnack('Comando sysctl copiado al portapapeles.');
              },
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: const Text('Copiar comando'),
            ),
            if (!bm.isRunning)
              TextButton(
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _openPlanEditorDialog(existing: plan);
                },
                child: const Text('Editar plan'),
              ),
            FilledButton.tonal(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Entendido'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildPlanTile(BuildContext context, BackupPlan plan) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final policy = bm.policyById(plan.retentionPolicyId);
    final catalog = bm.catalogForPlan(plan.id);
    final snapCount = catalog?.snapshots.length ?? 0;
    final activeFiles = catalog?.activeFilesCount ?? 0;
    final inactiveVers = catalog?.inactiveVersionsCount ?? 0;
    final stored = catalog?.totalStoredBytes ?? 0;
    final logical = catalog?.latestLogicalBytes ?? 0;
    final unlocked = bm.isPlanUnlocked(plan.id);

    final isPaused = plan.isCurrentlyPaused;
    final busy = bm.isRunning || bm.isBatchRunning;
    final isThisPlanRunning = bm.isPlanRunning(plan.id);
    final batchItem = bm.batchItemForPlan(plan.id);
    final activeOpLabel = isThisPlanRunning ? bm.activeRunOperationLabel : null;
    final isRunPausedHere = isThisPlanRunning && bm.isRunPaused;
    final isRunCancelingHere = isThisPlanRunning && bm.isRunCancelRequested;

    String runningStatusPillLabel() {
      if (isRunCancelingHere) return 'Cancelando…';
      if (isRunPausedHere) {
        return activeOpLabel != null ? 'En pausa · $activeOpLabel' : 'Backup en pausa';
      }
      if (activeOpLabel == 'Backup FULL') return 'Backup en curso · FULL';
      if (activeOpLabel == 'Backup incremental') return 'Backup en curso · Incremental';
      if (activeOpLabel != null && activeOpLabel.isNotEmpty) return '$activeOpLabel en curso';
      return 'Backup en curso';
    }

    String runningButtonLabel() {
      if (isRunCancelingHere) return 'Cancelando…';
      if (isRunPausedHere) return 'En pausa';
      if (activeOpLabel == 'Backup FULL') return 'Ejecutando FULL…';
      if (activeOpLabel == 'Backup incremental') return 'Ejecutando incremental…';
      if (activeOpLabel != null && activeOpLabel.isNotEmpty) return '$activeOpLabel…';
      return 'En ejecución…';
    }

    final jState = plan.enableJournal ? bm.journalStateForPlan(plan.id) : null;
    final lastSnapFolders =
        (catalog != null && catalog.snapshots.isNotEmpty) ? catalog.snapshots.last.totalFolders : null;
    final safeBudget = jState?.safeWatchBudget ?? bm.linuxInotifySafeWatchBudget;
    final knownFolderCount = jState?.requiredDirectories ?? lastSnapFolders;
    final exceedsInotifyLimit = plan.enableJournal &&
        jState != null &&
        (jState.watchLimitReached ||
            (jState.status != BackupJournalStatus.active &&
                knownFolderCount != null &&
                safeBudget != null &&
                knownFolderCount > safeBudget));

    String formatPauseUntil(DateTime dt) {
      final l = dt.toLocal();
      final dd = l.day.toString().padLeft(2, '0');
      final mm = l.month.toString().padLeft(2, '0');
      final hh = l.hour.toString().padLeft(2, '0');
      final mi = l.minute.toString().padLeft(2, '0');
      return '$dd/$mm · $hh:$mi';
    }

    final iconBox = Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: (isThisPlanRunning
                ? (isRunPausedHere ? cucuBeak : cucuBlue)
                : (isPaused ? const Color(0xFFF59E0B) : scheme.primary))
            .withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(11),
      ),
      child: isThisPlanRunning && !isRunPausedHere
          ? Center(
              child: SizedBox(
                width: 19,
                height: 19,
                child: CircularProgressIndicator(
                  strokeWidth: 2.3,
                  color: cucuBlue,
                ),
              ),
            )
          : Icon(
              isRunPausedHere
                  ? Icons.pause_circle_filled_rounded
                  : isPaused
                      ? Icons.pause_circle_outline_rounded
                      : (plan.enableEncryption
                          ? Icons.enhanced_encryption_rounded
                          : (plan.isSftpPlan ? Icons.dns_rounded : Icons.backup_table_rounded)),
              color: isRunPausedHere
                  ? cucuBeak
                  : (isPaused ? const Color(0xFFF59E0B) : scheme.primary),
              size: 21,
            ),
    );

    final infoColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              plan.name,
              style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (isThisPlanRunning)
              StatusPill(
                key: Key('plan_running_badge_${plan.id}'),
                label: runningStatusPillLabel(),
                icon: isRunPausedHere
                    ? Icons.pause_circle_outline_rounded
                    : Icons.sync_rounded,
                color: isRunPausedHere ? cucuBeak : cucuBlue,
              )
            else if (batchItem != null && batchItem.status != BatchPlanRunStatus.running)
              StatusPill(
                key: Key('plan_batch_badge_${plan.id}'),
                label: batchItem.status == BatchPlanRunStatus.pending
                    ? 'En cola · Pendiente'
                    : batchItem.status.label,
                icon: switch (batchItem.status) {
                  BatchPlanRunStatus.pending => Icons.schedule_rounded,
                  BatchPlanRunStatus.completed => Icons.check_circle_outline_rounded,
                  BatchPlanRunStatus.warning => Icons.warning_amber_rounded,
                  BatchPlanRunStatus.failed => Icons.error_outline_rounded,
                  BatchPlanRunStatus.skipped => Icons.skip_next_rounded,
                  BatchPlanRunStatus.cancelled => Icons.cancel_outlined,
                  BatchPlanRunStatus.running => Icons.sync_rounded,
                },
                color: switch (batchItem.status) {
                  BatchPlanRunStatus.pending => scheme.onSurfaceVariant,
                  BatchPlanRunStatus.completed => const Color(0xFF22C55E),
                  BatchPlanRunStatus.warning => cucuBeak,
                  BatchPlanRunStatus.failed => scheme.error,
                  BatchPlanRunStatus.skipped => scheme.onSurfaceVariant,
                  BatchPlanRunStatus.cancelled => scheme.onSurfaceVariant,
                  BatchPlanRunStatus.running => cucuBlue,
                },
                tooltip: batchItem.detail,
              ),
            if (isPaused)
              StatusPill(
                label: plan.pausedUntil == null
                    ? tr('backup.paused_indefinite')
                    : tr('backup.paused_until', {
                        'date': formatPauseUntil(plan.pausedUntil!),
                      }),
                icon: plan.pausedUntil == null
                    ? Icons.pause_circle_outline_rounded
                    : Icons.schedule_rounded,
                color: const Color(0xFFF59E0B),
              ),
            StatusPill(
              label: policy.name.replaceAll(
                RegExp(r'\s*\((?:Recomendada|Recommended)\)'),
                '',
              ),
              icon: Icons.policy_outlined,
              color: cucuBlue,
              tooltip: '${policy.name} · ${policy.summary}',
            ),
            if (plan.enableJournal && jState != null)
              Builder(
                builder: (_) {
                  if (exceedsInotifyLimit) {
                    return StatusPill(
                      label: 'Diario: límite inotify',
                      icon: Icons.info_outline_rounded,
                      color: cucuBeak,
                      tooltip: knownFolderCount != null && safeBudget != null
                          ? 'El plan tiene ${_formatInt(knownFolderCount)} carpetas y supera el límite seguro de inotify (${_formatInt(safeBudget)}). Pulsa para ver opciones.'
                          : 'El plan supera el límite inotify del sistema. Pulsa para ver opciones.',
                      onTap: () => _showJournalInotifyHelpDialog(
                        plan,
                        folderCount: knownFolderCount,
                        safeBudget: safeBudget,
                        systemMax: jState.systemMaxWatches,
                      ),
                    );
                  }
                  switch (jState.status) {
                    case BackupJournalStatus.active:
                      final baseName = plan.journalPersistAcrossRestarts
                          ? 'Diario persistente'
                          : 'Diario activo';
                      final label = jState.pendingChanges > 0
                          ? 'Diario · ${jState.pendingChanges} ${jState.pendingChanges == 1 ? 'cambio' : 'cambios'}'
                          : baseName;
                      final maxInfo = jState.systemMaxWatches != null
                          ? ' de ${_formatInt(jState.systemMaxWatches!)} máx.'
                          : '';
                      final persistNote = plan.journalPersistAcrossRestarts
                          ? ' Se mantiene tras reiniciar el PC (sin escaneo completo automático).'
                          : '';
                      return StatusPill(
                        label: label,
                        icon: Icons.bolt_rounded,
                        color: const Color(0xFF0EA5E9),
                        tooltip:
                            'Diario en tiempo real activo (${_formatInt(jState.watchedDirectories)} carpetas vigiladas$maxInfo).$persistNote La próxima copia incremental evitará recorrer todo el disco.',
                      );
                    case BackupJournalStatus.invalidated:
                      return StatusPill(
                        label: 'Diario: escaneo normal',
                        icon: Icons.info_outline_rounded,
                        color: cucuBeak,
                        tooltip: jState.reason ??
                            'La próxima copia hará escaneo completo y reactivará el diario.',
                      );
                    case BackupJournalStatus.pendingBaseline:
                    case BackupJournalStatus.arming:
                    case BackupJournalStatus.disabled:
                      return StatusPill(
                        label: 'Diario pendiente',
                        icon: Icons.bolt_outlined,
                        color: scheme.onSurfaceVariant,
                        tooltip: jState.reason ??
                            'Se activará automáticamente tras la próxima copia de esta sesión.',
                      );
                  }
                },
              ),
            if (plan.isSftpPlan)
              StatusPill(
                label: 'SFTP · ${plan.sftpSource!.endpointLabel}',
                icon: Icons.dns_rounded,
                color: cucuBlue,
                tooltip:
                    'Backup remoto por SFTP (${plan.sftpSource!.authType.label})'
                    '${plan.sftpSource!.hostKeyFingerprint != null ? '\nHuella: ${plan.sftpSource!.hostKeyFingerprint}' : ''}',
              ),
            if (plan.hasBackupHooks)
              StatusPill(
                label: plan.isSftpPlan && !plan.runHooksLocallyOnSftp
                    ? 'Scripts SSH'
                    : 'Scripts pre/post',
                icon: Icons.terminal_rounded,
                color: const Color(0xFF8B5CF6),
                tooltip: [
                  if (plan.hasPreBackupCommand) 'Previo: ${plan.preBackupCommand}',
                  if (plan.hasPostBackupCommand) 'Posterior: ${plan.postBackupCommand}',
                ].join('\n'),
              ),
            if (plan.enableEncryption)
              StatusPill(
                label: unlocked
                    ? (bm.isKeyRememberedInKeyring(plan.id)
                        ? '${tr('backup.aes_unlocked')} · Llavero'
                        : tr('backup.aes_unlocked'))
                    : tr('backup.aes_locked'),
                icon: unlocked
                    ? (bm.isKeyRememberedInKeyring(plan.id)
                        ? Icons.vpn_key_rounded
                        : Icons.lock_open_rounded)
                    : Icons.lock_rounded,
                color: unlocked ? const Color(0xFF22C55E) : cucuBeak,
                tooltip: unlocked
                    ? (bm.isKeyRememberedInKeyring(plan.id)
                        ? 'Clave recordada en el llavero cifrado de este PC para copias automáticas'
                        : 'Desbloqueado solo en esta sesión')
                    : 'Pulsa para introducir la contraseña AES-256',
                onTap: (!unlocked && !bm.isRunning)
                    ? () => _ensurePlanUnlockedIfNeeded(plan)
                    : null,
              ),
            if (snapCount > 0)
              StatusPill(
                label: plan.lastVerifyOk == true
                    ? 'Integridad OK'
                    : (plan.lastVerifyOk == false
                        ? 'Integridad: error'
                        : 'Sin verificar'),
                icon: plan.lastVerifyOk == true
                    ? Icons.verified_rounded
                    : (plan.lastVerifyOk == false
                        ? Icons.gpp_bad_outlined
                        : Icons.verified_outlined),
                color: plan.lastVerifyOk == true
                    ? const Color(0xFF22C55E)
                    : (plan.lastVerifyOk == false
                        ? scheme.error
                        : scheme.onSurfaceVariant),
                tooltip: plan.lastVerifySummary ??
                    (plan.lastVerifiedAt != null
                        ? 'Verificado el ${formatShortTime(plan.lastVerifiedAt!.toLocal())}'
                        : 'Pulsa para verificar la integridad de este plan'),
                onTap: bm.isRunning ? null : () => _verifyPlanIntegrity(plan),
              ),
          ],
        ),
        const SizedBox(height: 5),
        Text(
          plan.isSftpPlan
              ? 'SFTP: ${plan.sourcePaths.map((sp) => plan.sftpSource!.displayUriForPath(sp)).join(' · ')}'
              : tr('backup.folders_prefix', {'paths': plan.sourcePaths.join(' · ')}),
          style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            Text(
              tr('backup.schedule_prefix', {'schedule': plan.schedule.label}),
              style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            Text(
              tr('backup.plan_stats', {
                'active': activeFiles,
                'inactive': inactiveVers,
                'logical': formatBytes(logical),
                'stored': formatBytes(stored),
              }),
              style: t.labelSmall?.copyWith(
                color: scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (plan.lastRunAt != null)
              Text(
                tr('backup.last_run_prefix', {
                  'time': formatShortTime(plan.lastRunAt!.toLocal()),
                }),
                style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
          ],
        ),
        if (exceedsInotifyLimit) ...[
          const SizedBox(height: 6),
          InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () => _showJournalInotifyHelpDialog(
              plan,
              folderCount: knownFolderCount,
              safeBudget: safeBudget,
              systemMax: jState.systemMaxWatches,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.info_outline_rounded,
                      size: 14,
                      color: cucuBeak.withValues(alpha: 0.9),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        children: [
                          TextSpan(
                            text: knownFolderCount != null && safeBudget != null
                                ? 'Diario desactivado automáticamente: ${_formatInt(knownFolderCount)} carpetas superan el límite inotify (${_formatInt(safeBudget)}). Usa escaneo incremental normal. '
                                : 'Diario desactivado automáticamente por límite inotify del sistema. Usa escaneo incremental normal. ',
                          ),
                          TextSpan(
                            text: 'Ver opciones',
                            style: t.labelSmall?.copyWith(
                              color: scheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ] else if (jState != null &&
            jState.status == BackupJournalStatus.invalidated &&
            jState.reason != null) ...[
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.info_outline_rounded,
                  size: 14,
                  color: cucuBeak.withValues(alpha: 0.9),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  jState.reason!,
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ],
        if (plan.lastError != null) ...[
          const SizedBox(height: 6),
          Text(
            tr('backup.last_warning_prefix', {'error': plan.lastError!}),
            style: t.labelSmall?.copyWith(color: scheme.error),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );

    final menuButton = PopupMenuButton<String>(
      tooltip: tr('backup.menu_more'),
      enabled: !busy,
      icon: const Icon(Icons.more_vert_rounded),
      onSelected: (value) {
        switch (value) {
          case 'pause':
            _openPausePlanDialog(plan);
          case 'resume':
            _resumePlan(plan);
          case 'run_now':
            _runBackupForPlan(plan);
          case 'force_full_scan':
            _runBackupForPlan(plan, forceFullScan: true);
          case 'verify':
            _verifyPlanIntegrity(plan);
          case 'diff':
            _openSnapshotDiffForPlan(plan);
          case 'retention':
            _applyRetentionForPlan(plan);
          case 'maintenance':
            _openMaintenanceForPlan(plan);
          case 'forget_key':
            bm.forgetPlanKeyFromKeyring(plan.id).then((_) {
              if (mounted) {
                _showSnack('Clave eliminada del llavero de este PC.');
              }
            });
          case 'forget_sftp_secret':
            bm.clearSftpCredentials(plan.id).then((_) {
              if (mounted) {
                _showSnack('Credencial SFTP eliminada del llavero de este PC.');
              }
            });
          case 'edit':
            _openPlanEditorDialog(existing: plan);
          case 'delete':
            _confirmDeletePlan(plan);
        }
      },
      itemBuilder: (ctx) => [
        if (plan.enableJournal && snapCount > 0)
          const PopupMenuItem<String>(
            value: 'force_full_scan',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.manage_search_rounded, size: 19),
              title: Text('Escaneo completo (reconciliar diario)'),
            ),
          ),
        if (plan.enableEncryption && bm.isKeyRememberedInKeyring(plan.id))
          const PopupMenuItem<String>(
            value: 'forget_key',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.key_off_outlined, size: 19),
              title: Text('Olvidar clave del llavero'),
            ),
          ),
        if (plan.isSftpPlan && bm.isSftpSecretRememberedInKeyring(plan.id))
          const PopupMenuItem<String>(
            value: 'forget_sftp_secret',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.password_rounded, size: 19),
              title: Text('Olvidar credencial SFTP del llavero'),
            ),
          ),
        if (isPaused) ...[
          PopupMenuItem<String>(
            value: 'resume',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.play_arrow_rounded, size: 19),
              title: Text(tr('backup.btn_resume_plan')),
            ),
          ),
          PopupMenuItem<String>(
            value: 'pause',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.schedule_rounded, size: 19),
              title: Text(tr('backup.menu_change_pause')),
            ),
          ),
          PopupMenuItem<String>(
            value: 'run_now',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.backup_rounded, size: 19),
              title: Text(
                snapCount == 0
                    ? tr('backup.menu_run_anyway_full')
                    : tr('backup.menu_run_anyway_inc'),
              ),
            ),
          ),
        ] else
          PopupMenuItem<String>(
            value: 'pause',
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.pause_circle_outline_rounded, size: 19),
              title: Text(tr('backup.menu_pause')),
            ),
          ),
        PopupMenuItem<String>(
          value: 'verify',
          enabled: snapCount > 0,
          child: const ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.verified_outlined, size: 19),
            title: Text('Verificar integridad'),
          ),
        ),
        PopupMenuItem<String>(
          value: 'diff',
          enabled: snapCount >= 2,
          child: const ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.compare_arrows_rounded, size: 19),
            title: Text('Comparar snapshots (Diff)'),
          ),
        ),
        PopupMenuItem<String>(
          value: 'maintenance',
          enabled: snapCount > 0,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.manage_search_rounded, size: 19),
            title: Text(tr('backup.btn_maintenance')),
          ),
        ),
        PopupMenuItem<String>(
          value: 'retention',
          enabled: snapCount > 0,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.auto_delete_outlined, size: 19),
            title: Text(tr('backup.menu_apply_retention')),
          ),
        ),
        PopupMenuItem<String>(
          value: 'edit',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.edit_outlined, size: 19),
            title: Text(tr('backup.menu_edit_plan')),
          ),
        ),
        PopupMenuItem<String>(
          value: 'delete',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.delete_outline_rounded, size: 19, color: scheme.error),
            title: Text(
              tr('backup.menu_delete_plan'),
              style: TextStyle(color: scheme.error),
            ),
          ),
        ),
      ],
    );

    final primaryActionBtn = isThisPlanRunning
        ? FilledButton.tonalIcon(
            key: Key('plan_running_button_${plan.id}'),
            onPressed: null,
            icon: isRunPausedHere
                ? const Icon(Icons.pause_rounded, size: 16)
                : SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: scheme.primary,
                    ),
                  ),
            label: Text(runningButtonLabel()),
          )
        : isPaused
            ? FilledButton.icon(
                onPressed: busy ? null : () => _resumePlan(plan),
                icon: const Icon(Icons.play_arrow_rounded, size: 17),
                label: Text(tr('backup.btn_resume_plan')),
              )
            : FilledButton.icon(
                onPressed: busy ? null : () => _runBackupForPlan(plan),
                icon: const Icon(Icons.play_arrow_rounded, size: 17),
                label: Text(
                  snapCount == 0 ? tr('backup.btn_run_full') : tr('backup.btn_run_inc'),
                ),
              );

    final restoreBtn = FilledButton.tonalIcon(
      onPressed: (busy || snapCount == 0) ? null : () => _openRestoreDialog(plan),
      icon: const Icon(Icons.restore_rounded, size: 17),
      label: Text(tr('backup.btn_restore_versions')),
    );

    final pauseBtn = isPaused
        ? null
        : OutlinedButton.icon(
            onPressed: busy ? null : () => _openPausePlanDialog(plan),
            icon: const Icon(Icons.pause_circle_outline_rounded, size: 17),
            label: Text(tr('backup.btn_pause')),
          );

    return Container(
      decoration: isThisPlanRunning
          ? BoxDecoration(
              color: (isRunPausedHere ? cucuBeak : cucuBlue).withValues(alpha: 0.06),
              border: Border(
                left: BorderSide(
                  color: isRunPausedHere ? cucuBeak : cucuBlue,
                  width: 3.5,
                ),
              ),
            )
          : null,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= 1080) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                iconBox,
                const SizedBox(width: 12),
                Expanded(child: infoColumn),
                const SizedBox(width: 16),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    primaryActionBtn,
                    const SizedBox(width: 8),
                    restoreBtn,
                    if (pauseBtn != null) ...[
                      const SizedBox(width: 8),
                      pauseBtn,
                    ],
                    const SizedBox(width: 4),
                    menuButton,
                  ],
                ),
              ],
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  iconBox,
                  const SizedBox(width: 12),
                  Expanded(child: infoColumn),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        primaryActionBtn,
                        restoreBtn,
                        ?pauseBtn,
                      ],
                    ),
                  ),
                  menuButton,
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _resumePlan(BackupPlan plan) async {
    await bm.resumePlan(plan.id);
    _showSnack(tr('backup.snack_resumed', {'name': plan.name}));
  }

  Future<void> _verifyPlanIntegrity(BackupPlan plan) async {
    if (bm.isRunning) return;
    final unlockedPwd = await _ensurePlanUnlockedIfNeeded(plan);
    if (plan.enableEncryption && !bm.isPlanUnlocked(plan.id) && unlockedPwd == null) {
      return;
    }
    if (!mounted) return;

    final cat = bm.catalogForPlan(plan.id);
    final totalStoredBytes = cat?.totalStoredBytes ?? 0;
    final packsCount = cat?.packs.length ?? 0;
    final chunksCount = cat?.chunkIndex.length ?? 0;

    final mode = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final t = Theme.of(ctx).textTheme;
        return AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.verified_user_outlined, color: cucuBlue),
              const SizedBox(width: 10),
              Flexible(child: Text('Verificar integridad · ${plan.name}')),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Elige el nivel de comprobación sobre los datos almacenados en Google Drive:',
                ),
                const SizedBox(height: 12),
                const Text(
                  '• Verificación rápida (~1–2 s): comprueba en Google Drive que existen todos los packs y snapshots y que ninguna referencia del catálogo está rota (casi sin descarga).',
                ),
                const SizedBox(height: 8),
                const Text(
                  '• Verificación profunda (SHA-256): descarga los packs, valida el descifrado AES-256-GCM y comprueba el hash criptográfico SHA-256 de cada bloque vivo.',
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: cucuBeak.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: cucuBeak.withValues(alpha: 0.45)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.schedule_rounded, size: 18, color: cucuBeak),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          totalStoredBytes > 0
                              ? 'Aviso sobre la verificación profunda: descargará aprox. ${formatBytes(totalStoredBytes)} '
                                  '($packsCount contenedores · $chunksCount bloques) desde Google Drive. '
                                  'Dependiendo del número de ficheros y tu conexión, puede tardar desde varios minutos hasta más de una hora. '
                                  'Podrás pausarla o cancelarla en cualquier momento.'
                              : 'Aviso sobre la verificación profunda: puede tardar bastante tiempo dependiendo del tamaño total y el número de ficheros almacenados. Podrás pausarla o cancelarla en cualquier momento.',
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
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancelar'),
            ),
            OutlinedButton.icon(
              onPressed: () => Navigator.of(ctx).pop(false),
              icon: const Icon(Icons.bolt_rounded, size: 17),
              label: const Text('Verificación rápida'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.of(ctx).pop(true),
              icon: const Icon(Icons.verified_rounded, size: 17),
              label: const Text('Verificación profunda'),
            ),
          ],
        );
      },
    );
    if (mode == null || !mounted) return;

    try {
      final report = await bm.verifyPlanIntegrity(
        plan.id,
        deepVerify: mode,
        password: unlockedPwd,
      );
      if (!mounted) return;
      final latestVerifyEv = bm.events
          .where((e) => e.planId == plan.id && e.kind == BackupEventKind.verify)
          .firstOrNull;
      await showDialog<void>(
        context: context,
        builder: (ctx) {
          final scheme = Theme.of(ctx).colorScheme;
          final ok = report.isHealthy;
          return AlertDialog(
            title: Row(
              children: [
                Icon(
                  ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                  color: ok ? const Color(0xFF22C55E) : scheme.error,
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    ok ? 'Integridad verificada' : 'Incidencias detectadas',
                  ),
                ),
              ],
            ),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 500),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(report.summaryText),
                    const SizedBox(height: 12),
                    Text('• Puntos temporales presentes: ${report.snapshotsPresent} / ${report.totalSnapshots}'),
                    Text('• Packs presentes en Drive: ${report.packsPresent} / ${report.totalPacksExpected}'),
                    Text('• Bloques referenciados: ${report.totalChunksReferenced} (${report.missingChunksCount} ausentes)'),
                    if (report.deepVerify) ...[
                      Text('• Bloques SHA-256 íntegros: ${report.verifiedChunksCount} (${formatBytes(report.verifiedBytes)})'),
                      Text('• Bloques corruptos: ${report.corruptedChunksCount}'),
                    ],
                    if (report.issues.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        'Detalles:',
                        style: Theme.of(ctx).textTheme.labelLarge?.copyWith(color: scheme.error),
                      ),
                      const SizedBox(height: 4),
                      for (final issue in report.issues.take(12))
                        Text(
                          '– $issue',
                          style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: scheme.error),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              if (latestVerifyEv != null && latestVerifyEv.hasAuditLog)
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.of(ctx).pop();
                    showBackupAuditLogDialog(
                      context,
                      backupManager: bm,
                      event: latestVerifyEv,
                    );
                  },
                  icon: const Icon(Icons.article_outlined, size: 16),
                  label: const Text('Ver log'),
                ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Cerrar'),
              ),
            ],
          );
        },
      );
    } on BackupOperationCancelledException catch (c) {
      if (mounted) {
        _showSnack(c.message);
      }
    } catch (e) {
      if (mounted) {
        _showSnack('Error en verificación de integridad: $e');
      }
    }
  }

  Future<void> _openPausePlanDialog(BackupPlan plan) async {
    final result = await showDialog<({bool indefinite, Duration? duration})>(
      context: context,
      builder: (_) => _PausePlanDialog(plan: plan),
    );
    if (result == null) return;
    await bm.pausePlan(
      plan.id,
      duration: result.indefinite ? null : result.duration,
    );
    if (result.indefinite) {
      _showSnack(tr('backup.snack_paused_indefinite', {'name': plan.name}));
    } else if (result.duration != null) {
      final until = DateTime.now().add(result.duration!);
      final d = '${until.day.toString().padLeft(2, '0')}/${until.month.toString().padLeft(2, '0')}';
      final h = '${until.hour.toString().padLeft(2, '0')}:${until.minute.toString().padLeft(2, '0')}';
      _showSnack(tr('backup.snack_paused_until', {'name': plan.name, 'date': '$d · $h'}));
    }
  }
}

// =============================================================================
// Diálogo para Pausar un Plan de Backup (horas, días o sin límite)
// =============================================================================

enum _PauseMode { hours, days, indefinite }

class _PausePlanDialog extends StatefulWidget {
  const _PausePlanDialog({required this.plan});
  final BackupPlan plan;

  @override
  State<_PausePlanDialog> createState() => _PausePlanDialogState();
}

class _PausePlanDialogState extends State<_PausePlanDialog> {
  _PauseMode _mode = _PauseMode.hours;
  int _hours = 3;
  int _days = 2;
  late final TextEditingController _customCtrl;

  @override
  void initState() {
    super.initState();
    _customCtrl = TextEditingController(text: '$_hours');
  }

  @override
  void dispose() {
    _customCtrl.dispose();
    super.dispose();
  }

  Duration? get _selectedDuration {
    switch (_mode) {
      case _PauseMode.hours:
        final v = int.tryParse(_customCtrl.text.trim()) ?? _hours;
        return Duration(hours: v.clamp(1, 720));
      case _PauseMode.days:
        final v = int.tryParse(_customCtrl.text.trim()) ?? _days;
        return Duration(days: v.clamp(1, 365));
      case _PauseMode.indefinite:
        return null;
    }
  }

  String _formatDateTime(DateTime dt) {
    final l = dt.toLocal();
    final d = '${l.day.toString().padLeft(2, '0')}/${l.month.toString().padLeft(2, '0')}/${l.year}';
    final h = '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
    return '$d a las $h';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final dur = _selectedDuration;

    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.pause_circle_outline_rounded, color: Color(0xFFF59E0B)),
          const SizedBox(width: 10),
          Flexible(child: Text(tr('backup.pause_dialog_title', {'name': widget.plan.name}))),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr('backup.pause_dialog_desc'),
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    label: Text(tr('backup.pause_mode_hours')),
                    selected: _mode == _PauseMode.hours,
                    onSelected: (_) => setState(() {
                      _mode = _PauseMode.hours;
                      _customCtrl.text = '$_hours';
                    }),
                  ),
                  ChoiceChip(
                    label: Text(tr('backup.pause_mode_days')),
                    selected: _mode == _PauseMode.days,
                    onSelected: (_) => setState(() {
                      _mode = _PauseMode.days;
                      _customCtrl.text = '$_days';
                    }),
                  ),
                  ChoiceChip(
                    label: Text(tr('backup.pause_mode_indefinite')),
                    selected: _mode == _PauseMode.indefinite,
                    onSelected: (_) => setState(() => _mode = _PauseMode.indefinite),
                  ),
                ],
              ),
              if (_mode == _PauseMode.hours) ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final h in const [1, 3, 6, 12, 24])
                      ChoiceChip(
                        label: Text(
                          h == 1
                              ? tr('backup.pause_hour_one')
                              : tr('backup.pause_hour_many', {'count': h}),
                        ),
                        selected: _hours == h && _customCtrl.text.trim() == '$h',
                        onSelected: (_) => setState(() {
                          _hours = h;
                          _customCtrl.text = '$h';
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _customCtrl,
                  keyboardType: TextInputType.number,
                  onChanged: (v) {
                    final parsed = int.tryParse(v.trim());
                    if (parsed != null && parsed > 0) {
                      setState(() => _hours = parsed);
                    } else {
                      setState(() {});
                    }
                  },
                  decoration: InputDecoration(
                    labelText: tr('backup.pause_hours_label'),
                    suffixText: tr('backup.pause_hours_suffix'),
                    isDense: true,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
              ] else if (_mode == _PauseMode.days) ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final d in const [1, 2, 3, 7, 14, 30])
                      ChoiceChip(
                        label: Text(
                          d == 1
                              ? tr('backup.pause_day_one')
                              : tr('backup.pause_day_many', {'count': d}),
                        ),
                        selected: _days == d && _customCtrl.text.trim() == '$d',
                        onSelected: (_) => setState(() {
                          _days = d;
                          _customCtrl.text = '$d';
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _customCtrl,
                  keyboardType: TextInputType.number,
                  onChanged: (v) {
                    final parsed = int.tryParse(v.trim());
                    if (parsed != null && parsed > 0) {
                      setState(() => _days = parsed);
                    } else {
                      setState(() {});
                    }
                  },
                  decoration: InputDecoration(
                    labelText: tr('backup.pause_days_label'),
                    suffixText: tr('backup.pause_days_suffix'),
                    isDense: true,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.4),
                  ),
                ),
                child: Text(
                  dur == null
                      ? tr('backup.pause_preview_indefinite')
                      : tr('backup.pause_preview_until', {
                          'date': _formatDateTime(DateTime.now().add(dur)),
                        }),
                  style: t.bodySmall?.copyWith(color: scheme.onSurface),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('common.cancel')),
        ),
        FilledButton.icon(
          onPressed: () => Navigator.of(context).pop((
            indefinite: _mode == _PauseMode.indefinite,
            duration: dur,
          )),
          icon: const Icon(Icons.pause_rounded, size: 17),
          label: Text(tr('backup.btn_pause_plan')),
        ),
      ],
    );
  }
}

// =============================================================================
// Diálogo para Descubrir e Importar Backups desde Google Drive (Cambio de PC)
// =============================================================================

class _DiscoverRemoteBackupsDialog extends StatefulWidget {
  const _DiscoverRemoteBackupsDialog({
    required this.backupManager,
    required this.onImported,
  });

  final BackupManager backupManager;
  final void Function(BackupPlan imported) onImported;

  @override
  State<_DiscoverRemoteBackupsDialog> createState() => _DiscoverRemoteBackupsDialogState();
}

class _DiscoverRemoteBackupsDialogState extends State<_DiscoverRemoteBackupsDialog> {
  bool _loading = true;
  bool _importing = false;
  String? _error;
  List<DiscoveredRemoteBackup> _items = const [];

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.backupManager.discoverRemotePlans();
      if (mounted) {
        setState(() {
          _items = list;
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

  Future<void> _importItem(DiscoveredRemoteBackup item) async {
    setState(() => _importing = true);
    try {
      final imported = await widget.backupManager.importRemotePlan(item);
      widget.onImported(imported);
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _importing = false;
          _error = 'Error importando backup: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.cloud_download_outlined, color: cucuBlue),
          SizedBox(width: 10),
          Flexible(child: Text('Descubrir backups en Google Drive')),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Ideal tras formatear o cambiar de PC: detecta los planes guardados en «CucuDrive Backups» con su política y parámetros de cifrado listos para restaurar o continuar incrementales.',
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              if (_error != null) ...[
                Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
                const SizedBox(height: 8),
              ],
              if (_loading || _importing)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 32),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_items.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 28),
                  child: Center(
                    child: Text(
                      'No se encontraron backups previos en «CucuDrive Backups».',
                      style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              else
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < _items.length; i++) ...[
                          if (i > 0) const SizedBox(height: 8),
                          Builder(
                            builder: (_) {
                              final item = _items[i];
                              return Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerLow,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: scheme.outlineVariant.withValues(alpha: 0.4),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      item.plan.enableEncryption
                                          ? Icons.enhanced_encryption_rounded
                                          : Icons.backup_table_rounded,
                                      color: scheme.primary,
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Wrap(
                                            spacing: 6,
                                            crossAxisAlignment: WrapCrossAlignment.center,
                                            children: [
                                              Text(
                                                item.plan.name,
                                                style: t.bodyMedium?.copyWith(
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              StatusPill(
                                                label: item.deviceName,
                                                icon: Icons.computer_rounded,
                                                color: const Color(0xFF8B5CF6),
                                              ),
                                              if (item.deviceName != item.remoteHost)
                                                Text(
                                                  '(${item.remoteHost})',
                                                  style: t.labelSmall?.copyWith(
                                                    color: scheme.onSurfaceVariant,
                                                  ),
                                                ),
                                            ],
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            '${item.snapshotCount} copias · ${formatBytes(item.storedBytes)} en Drive · Política: ${item.policy.name}${item.plan.enableEncryption ? ' · Cifrado AES-256' : ''}',
                                            style: t.labelSmall?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    FilledButton.tonal(
                                      onPressed: () => _importItem(item),
                                      child: Text(
                                        item.alreadyImported ? 'Sincronizar' : 'Importar',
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
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: _loading ? null : _scan,
          icon: const Icon(Icons.refresh_rounded, size: 17),
          label: const Text('Volver a buscar'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cerrar'),
        ),
      ],
    );
  }
}

// =============================================================================
// Editor / Creador de Política de Retención Personalizada (Activo / Inactivo)
// =============================================================================

class _CustomRetentionPolicyDialog extends StatefulWidget {
  const _CustomRetentionPolicyDialog({
    required this.backupManager,
    this.existing,
  });

  final BackupManager backupManager;
  final RetentionPolicy? existing;

  @override
  State<_CustomRetentionPolicyDialog> createState() => _CustomRetentionPolicyDialogState();
}

class _CustomRetentionPolicyDialogState extends State<_CustomRetentionPolicyDialog> {
  final ScrollController _scrollCtrl = ScrollController();
  late final TextEditingController _nameCtrl;
  late final TextEditingController _descCtrl;
  late final TextEditingController _maxVerExistsCtrl;
  late final TextEditingController _extraDaysCtrl;
  late final TextEditingController _maxVerDeletedCtrl;
  late final TextEditingController _onlyDaysCtrl;
  late bool _unlimited;
  String? _error;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _descCtrl = TextEditingController(text: e?.description ?? '');
    _unlimited = e?.isUnlimited ?? false;
    _maxVerExistsCtrl = TextEditingController(text: (e?.maxVersionsExists ?? 10).toString());
    _extraDaysCtrl = TextEditingController(text: (e?.retainExtraDays ?? 45).toString());
    _maxVerDeletedCtrl = TextEditingController(text: (e?.maxVersionsDeleted ?? 2).toString());
    _onlyDaysCtrl = TextEditingController(text: (e?.retainOnlyDays ?? 60).toString());
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _maxVerExistsCtrl.dispose();
    _extraDaysCtrl.dispose();
    _maxVerDeletedCtrl.dispose();
    _onlyDaysCtrl.dispose();
    super.dispose();
  }

  int? _parsePositiveOrNull(String raw) {
    final v = int.tryParse(raw.trim());
    return (v != null && v > 0) ? v : null;
  }

  RetentionPolicy _buildPreviewPolicy() {
    if (_unlimited) {
      return RetentionPolicy(
        id: widget.existing?.id ?? 'preview',
        name: _nameCtrl.text.trim().isEmpty ? 'Política personalizada' : _nameCtrl.text.trim(),
        description: _descCtrl.text.trim(),
        isBuiltIn: false,
      );
    }
    return RetentionPolicy(
      id: widget.existing?.id ?? 'preview',
      name: _nameCtrl.text.trim().isEmpty ? 'Política personalizada' : _nameCtrl.text.trim(),
      description: _descCtrl.text.trim(),
      maxVersionsExists: _parsePositiveOrNull(_maxVerExistsCtrl.text),
      retainExtraDays: _parsePositiveOrNull(_extraDaysCtrl.text),
      maxVersionsDeleted: int.tryParse(_maxVerDeletedCtrl.text.trim()),
      retainOnlyDays: _parsePositiveOrNull(_onlyDaysCtrl.text),
      isBuiltIn: false,
    );
  }

  Future<void> _save() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Escribe un nombre para la política.');
      return;
    }
    final preview = _buildPreviewPolicy();
    try {
      RetentionPolicy saved;
      if (widget.existing != null) {
        saved = await widget.backupManager.updateCustomPolicy(preview);
      } else {
        saved = await widget.backupManager.createCustomPolicy(
          name: preview.name,
          description: preview.description,
          maxVersionsExists: preview.maxVersionsExists,
          retainExtraDays: preview.retainExtraDays,
          maxVersionsDeleted: preview.maxVersionsDeleted,
          retainOnlyDays: preview.retainOnlyDays,
        );
      }
      if (mounted) Navigator.of(context).pop(saved);
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final preview = _buildPreviewPolicy();

    return AlertDialog(
      title: Text(
        widget.existing == null
            ? 'Nueva política de retención'
            : 'Editar política de retención',
      ),
      contentPadding: const EdgeInsets.fromLTRB(24, 16, 10, 16),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 530),
        child: Scrollbar(
          controller: _scrollCtrl,
          thumbVisibility: true,
          child: SingleChildScrollView(
            controller: _scrollCtrl,
            padding: const EdgeInsets.only(right: 18, top: 4, bottom: 4),
            child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _nameCtrl,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: 'Nombre de la política',
                  hintText: 'Ej: Contabilidad 1 año, Desarrollo 14 días…',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _descCtrl,
                decoration: InputDecoration(
                  labelText: 'Descripción (opcional)',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Retención ilimitada (sin caducidad)'),
                subtitle: const Text('Nunca caduca ninguna versión inactiva ni archivo eliminado'),
                value: _unlimited,
                onChanged: (v) => setState(() => _unlimited = v),
              ),
              if (!_unlimited) ...[
                const SizedBox(height: 8),
                Text(
                  'Cuando el archivo existe en el PC (versión activa siempre protegida)',
                  style: t.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _maxVerExistsCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: 'Versiones máx.',
                          hintText: 'Vacío = ilimitadas',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _extraDaysCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: 'Días inactivas',
                          hintText: 'Desde modificación',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  'Cuando el archivo se borra del PC (pasa a inactivo por eliminación)',
                  style: t.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _maxVerDeletedCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: 'Versiones tras borrar',
                          hintText: 'Ej: 2 (vacío = todas)',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _onlyDaysCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: 'Días tras borrado',
                          hintText: 'Desde eliminación',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Vista previa de la regla:',
                      style: t.labelSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: scheme.primary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(preview.summary, style: t.bodySmall),
                  ],
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
              ],
            ],
          ),
        ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancelar'),
        ),
        FilledButton(
          onPressed: _save,
          child: const Text('Guardar política'),
        ),
      ],
    );
  }
}

// =============================================================================
// Editor / Creador de Plan de Backup
// =============================================================================

class _BackupPlanEditorScreen extends StatefulWidget {
  const _BackupPlanEditorScreen({
    required this.backupManager,
    this.existing,
    required this.onCreateCustomPolicy,
  });

  final BackupManager backupManager;
  final BackupPlan? existing;
  final Future<RetentionPolicy?> Function() onCreateCustomPolicy;

  @override
  State<_BackupPlanEditorScreen> createState() => _BackupPlanEditorScreenState();
}

class _BackupPlanEditorScreenState extends State<_BackupPlanEditorScreen> {
  final ScrollController _scrollCtrl = ScrollController();
  late final TextEditingController _nameCtrl;
  late final TextEditingController _manualPathCtrl;
  late final TextEditingController _excludesCtrl;
  late final TextEditingController _preCommandCtrl;
  late final TextEditingController _postCommandCtrl;
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _confirmPasswordCtrl = TextEditingController();

  // Controles de origen remoto SFTP
  late final TextEditingController _sftpUrlCtrl;
  late final TextEditingController _sftpHostCtrl;
  late final TextEditingController _sftpPortCtrl;
  late final TextEditingController _sftpUserCtrl;
  late final TextEditingController _sftpKeyPathCtrl;
  late final TextEditingController _sftpPasswordCtrl;
  late final TextEditingController _sftpPassphraseCtrl;

  late bool _isSftp;
  late SftpAuthType _sftpAuthType;
  late bool _rememberSftpSecret;
  bool _obscureSftpSecret = true;
  bool _testingSftp = false;
  SftpConnectionTestResult? _sftpTestResult;
  String? _pinnedHostFingerprint;
  late List<String> _detectedSshKeys;

  late List<String> _sourcePaths;
  late String _policyId;
  late BackupSchedule _schedule;
  late bool _compression;
  late bool _deduplication;
  late bool _encryption;
  late bool _rememberInKeyring;
  late bool _autoReclamation;
  late bool _autoVerifyAfterBackup;
  late bool _enableJournal;
  late bool _journalPersistAcrossRestarts;
  late bool _preservePermissions;
  late bool _preserveAcl;
  late bool _preserveXattrs;
  late bool _preserveLinks;
  late bool _ignoreVanishedFiles;
  late bool _runHooksLocallyOnSftp;
  bool _saving = false;
  String? _error;

  bool get _isEditing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    final sftp = e?.sftpSource;
    _detectedSshKeys = discoverDefaultSshKeyPaths();
    _isSftp = sftp != null;
    _sftpAuthType = sftp?.authType ?? SftpAuthType.sshKey;
    _pinnedHostFingerprint = sftp?.hostKeyFingerprint;

    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _manualPathCtrl = TextEditingController();
    _sftpUrlCtrl = TextEditingController();
    _sftpHostCtrl = TextEditingController(text: sftp?.host ?? '');
    _sftpPortCtrl = TextEditingController(text: '${sftp?.port ?? 22}');
    _sftpUserCtrl = TextEditingController(text: sftp?.username ?? 'root');
    _sftpKeyPathCtrl = TextEditingController(
      text: sftp?.privateKeyPath ?? (_detectedSshKeys.isNotEmpty ? _detectedSshKeys.first : ''),
    );
    _sftpPasswordCtrl = TextEditingController();
    _sftpPassphraseCtrl = TextEditingController();
    _rememberSftpSecret = widget.backupManager.isKeyringAvailable &&
        (e != null
            ? widget.backupManager.isSftpSecretRememberedInKeyring(e.id) ||
                e.schedule != BackupSchedule.manual
            : true);

    _sourcePaths = List<String>.from(e?.sourcePaths ?? const []);
    _excludesCtrl = TextEditingController(
      text: (e?.excludePatterns ?? BackupPlan.defaultExcludePatterns).join(', '),
    );
    _preCommandCtrl = TextEditingController(text: e?.preBackupCommand ?? '');
    _postCommandCtrl = TextEditingController(text: e?.postBackupCommand ?? '');
    _policyId = e?.retentionPolicyId ?? RetentionPolicy.preset30DaysId;
    _schedule = e?.schedule ?? BackupSchedule.daily;
    _compression = e?.enableCompression ?? true;
    _deduplication = e?.enableDeduplication ?? true;
    _encryption = e?.enableEncryption ?? false;
    _rememberInKeyring =
        widget.backupManager.isKeyringAvailable && _schedule != BackupSchedule.manual;
    _autoReclamation = e?.autoReclamation ?? true;
    _autoVerifyAfterBackup = e?.autoVerifyAfterBackup ?? true;
    _enableJournal = _isSftp ? false : (e?.enableJournal ?? false);
    _journalPersistAcrossRestarts = _isSftp ? false : (e?.journalPersistAcrossRestarts ?? false);
    _preservePermissions = e?.preservePermissions ?? true;
    _preserveAcl = _isSftp ? false : (e?.preserveAcl ?? true);
    _preserveXattrs = _isSftp ? false : (e?.preserveXattrs ?? true);
    _preserveLinks = e?.preserveLinks ?? true;
    _ignoreVanishedFiles = e?.ignoreVanishedFiles ?? false;
    _runHooksLocallyOnSftp = e?.runHooksLocallyOnSftp ?? false;
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    _nameCtrl.dispose();
    _manualPathCtrl.dispose();
    _excludesCtrl.dispose();
    _preCommandCtrl.dispose();
    _postCommandCtrl.dispose();
    _passwordCtrl.dispose();
    _confirmPasswordCtrl.dispose();
    _sftpUrlCtrl.dispose();
    _sftpHostCtrl.dispose();
    _sftpPortCtrl.dispose();
    _sftpUserCtrl.dispose();
    _sftpKeyPathCtrl.dispose();
    _sftpPasswordCtrl.dispose();
    _sftpPassphraseCtrl.dispose();
    super.dispose();
  }

  SftpSourceConfig _buildCurrentSftpConfig() {
    final host = _sftpHostCtrl.text.trim();
    final port = int.tryParse(_sftpPortCtrl.text.trim()) ?? 22;
    final user = _sftpUserCtrl.text.trim();
    final existing = widget.existing?.sftpSource;
    final sameServer = existing != null &&
        existing.host == host &&
        existing.port == port;
    return SftpSourceConfig(
      host: host,
      port: port,
      username: user,
      authType: _sftpAuthType,
      privateKeyPath: _sftpAuthType == SftpAuthType.sshKey &&
              _sftpKeyPathCtrl.text.trim().isNotEmpty
          ? _sftpKeyPathCtrl.text.trim()
          : null,
      hostKeyFingerprint: _pinnedHostFingerprint ?? (sameServer ? existing.hostKeyFingerprint : null),
    );
  }

  void _applyQuickSftpUrl() {
    final parsed = SftpSourceConfig.tryParseSftpUri(_sftpUrlCtrl.text);
    if (parsed == null) {
      setState(() {
        _error = 'Formato de URL no reconocido. Ejemplo: sftp://root@dominio-o-IP/var/www';
      });
      return;
    }
    setState(() {
      _error = null;
      _sftpTestResult = null;
      if (_sftpHostCtrl.text.trim() != parsed.host ||
          (int.tryParse(_sftpPortCtrl.text.trim()) ?? 22) != parsed.port) {
        _pinnedHostFingerprint = null;
      }
      _sftpHostCtrl.text = parsed.host;
      _sftpPortCtrl.text = '${parsed.port}';
      if (parsed.username != null && parsed.username!.isNotEmpty) {
        _sftpUserCtrl.text = parsed.username!;
      }
      if (parsed.remotePath != null && parsed.remotePath!.isNotEmpty) {
        if (!_sourcePaths.contains(parsed.remotePath)) {
          _sourcePaths.add(parsed.remotePath!);
        }
      }
      if (_nameCtrl.text.trim().isEmpty) {
        final suffix = parsed.remotePath != null && parsed.remotePath != '/'
            ? ' (${p.posix.basename(parsed.remotePath!)})'
            : '';
        _nameCtrl.text = 'SFTP ${parsed.host}$suffix';
      }
      _sftpUrlCtrl.clear();
    });
  }

  Future<void> _pickSshKeyFile() async {
    final home = Platform.environment['HOME'];
    final initialDir = (home != null && Directory(p.join(home, '.ssh')).existsSync())
        ? p.join(home, '.ssh')
        : null;
    final res = await FilePicker.pickFiles(
      dialogTitle: 'Selecciona tu clave privada SSH (id_rsa, id_ed25519…)',
      initialDirectory: initialDir,
    );
    final chosen = res.isNotEmpty ? res.first.path : null;
    if (chosen != null && chosen.trim().isNotEmpty) {
      setState(() {
        _sftpKeyPathCtrl.text = chosen.trim();
        _sftpTestResult = null;
      });
    }
  }

  Future<void> _testSftp() async {
    final cfg = _buildCurrentSftpConfig();
    if (cfg.host.isEmpty || cfg.username.isEmpty) {
      setState(() {
        _sftpTestResult = const SftpConnectionTestResult(
          ok: false,
          message: 'Completa el host/IP y el usuario antes de probar la conexión.',
        );
      });
      return;
    }
    // Si el usuario escribió una ruta en el campo manual pero aún no pulsó Añadir, incluirla en la prueba
    final pendingManual = _manualPathCtrl.text.trim();
    if (pendingManual.isNotEmpty) {
      final norm = SftpSourceConfig.normalizeRemotePath(pendingManual);
      if (!_sourcePaths.contains(norm)) {
        _sourcePaths.add(norm);
        _manualPathCtrl.clear();
      }
    }
    setState(() {
      _testingSftp = true;
      _sftpTestResult = null;
      _error = null;
    });
    final res = await widget.backupManager.testSftpConnection(
      config: cfg.copyWith(clearHostKeyFingerprint: true),
      checkPaths: _sourcePaths,
      password: _sftpAuthType == SftpAuthType.password ? _sftpPasswordCtrl.text : null,
      passphrase: _sftpAuthType == SftpAuthType.sshKey ? _sftpPassphraseCtrl.text : null,
      existingPlanId: widget.existing?.id,
    );
    if (!mounted) return;
    setState(() {
      _testingSftp = false;
      _sftpTestResult = res;
      if (res.hostKeyFingerprint != null && res.hostKeyFingerprint!.isNotEmpty) {
        _pinnedHostFingerprint = res.hostKeyFingerprint;
      }
    });
  }

  Future<void> _pickFolder() async {
    final chosen = await FilePicker.getDirectoryPath(
      dialogTitle: 'Elige una carpeta para incluir en el backup',
    );
    if (chosen != null && chosen.trim().isNotEmpty && !_sourcePaths.contains(chosen)) {
      setState(() => _sourcePaths.add(chosen));
    }
  }

  Future<void> _pickFiles() async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: 'Elige uno o varios archivos para incluir en el backup',
      type: FileType.any,
    );
    if (picked.isEmpty) return;
    setState(() {
      for (final f in picked) {
        final path = f.path?.trim();
        if (path != null && path.isNotEmpty && !_sourcePaths.contains(path)) {
          _sourcePaths.add(path);
        }
      }
    });
  }

  IconData _localSourceIcon(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    return switch (type) {
      FileSystemEntityType.file => Icons.insert_drive_file_outlined,
      FileSystemEntityType.link => Icons.link_rounded,
      _ => Icons.folder_outlined,
    };
  }

  Future<void> _pickLocalScript(TextEditingController targetCtrl, String dialogTitle) async {
    final res = await FilePicker.pickFiles(
      dialogTitle: dialogTitle,
      type: FileType.custom,
      allowedExtensions: const ['sh'],
    );
    final chosen = res.isNotEmpty ? res.first.path : null;
    if (chosen != null && chosen.trim().isNotEmpty) {
      setState(() => targetCtrl.text = chosen.trim());
    }
  }

  void _addManualPath() {
    final raw = _manualPathCtrl.text.trim();
    if (raw.isEmpty) return;
    if (_isSftp) {
      // Si el usuario pega una URL sftp:// completa aquí también, parsearla automáticamente
      if (raw.startsWith('sftp://') || raw.startsWith('ssh://')) {
        _sftpUrlCtrl.text = raw;
        _manualPathCtrl.clear();
        _applyQuickSftpUrl();
        return;
      }
      final norm = SftpSourceConfig.normalizeRemotePath(raw);
      if (!_sourcePaths.contains(norm)) {
        setState(() {
          _sourcePaths.add(norm);
          _manualPathCtrl.clear();
        });
      }
      return;
    }
    if (!_sourcePaths.contains(raw)) {
      setState(() {
        _sourcePaths.add(raw);
        _manualPathCtrl.clear();
      });
    }
  }

  Future<void> _save() async {
    // Si hay texto en la URL rápida SFTP sin aplicar, aplicarlo antes de validar
    if (_isSftp && _sftpUrlCtrl.text.trim().isNotEmpty) {
      _applyQuickSftpUrl();
    }
    if (_manualPathCtrl.text.trim().isNotEmpty) {
      _addManualPath();
    }

    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Introduce un nombre para el plan.');
      return;
    }
    SftpSourceConfig? sftpCfg;
    if (_isSftp) {
      final port = int.tryParse(_sftpPortCtrl.text.trim());
      if (_sftpHostCtrl.text.trim().isEmpty) {
        setState(() => _error = 'Introduce el dominio o IP del servidor SFTP.');
        return;
      }
      if (_sftpUserCtrl.text.trim().isEmpty) {
        setState(() => _error = 'Introduce el usuario SSH/SFTP (p. ej. root).');
        return;
      }
      if (port == null || port <= 0 || port > 65535) {
        setState(() => _error = 'El puerto SFTP debe ser un número entre 1 y 65535.');
        return;
      }
      if (_sftpAuthType == SftpAuthType.sshKey && _sftpKeyPathCtrl.text.trim().isEmpty) {
        setState(() => _error = 'Indica la ruta de tu clave privada SSH (p. ej. ~/.ssh/id_rsa) o cambia a contraseña.');
        return;
      }
      sftpCfg = _buildCurrentSftpConfig();
    }
    if (_sourcePaths.isEmpty) {
      setState(() {
        _error = _isSftp
            ? 'Añade al menos una ruta remota SFTP (carpeta o archivo) para respaldar (p. ej. /var/www).'
            : 'Añade al menos una carpeta o archivo local para respaldar.';
      });
      return;
    }
    if (!_isEditing && _encryption) {
      if (_passwordCtrl.text.length < 4) {
        setState(() => _error = 'La contraseña de cifrado debe tener al menos 4 caracteres.');
        return;
      }
      if (_passwordCtrl.text != _confirmPasswordCtrl.text) {
        setState(() => _error = 'Las contraseñas de cifrado no coinciden.');
        return;
      }
    }

    final excludes = _excludesCtrl.text
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final sftpPwd =
          (_isSftp && _sftpAuthType == SftpAuthType.password && _sftpPasswordCtrl.text.isNotEmpty)
              ? _sftpPasswordCtrl.text
              : null;
      final sftpPhrase =
          (_isSftp && _sftpAuthType == SftpAuthType.sshKey && _sftpPassphraseCtrl.text.isNotEmpty)
              ? _sftpPassphraseCtrl.text
              : null;

      final preCmd = _preCommandCtrl.text.trim();
      final postCmd = _postCommandCtrl.text.trim();

      if (_isEditing) {
        await widget.backupManager.updatePlan(
          widget.existing!.copyWith(
            name: name,
            sourcePaths: _sourcePaths,
            sftpSource: sftpCfg,
            clearSftpSource: !_isSftp,
            excludePatterns: excludes,
            retentionPolicyId: _policyId,
            schedule: _schedule,
            enableCompression: _compression,
            enableDeduplication: _deduplication,
            autoReclamation: _autoReclamation,
            autoVerifyAfterBackup: _autoVerifyAfterBackup,
            enableJournal: !_isSftp && _enableJournal,
            journalPersistAcrossRestarts:
                !_isSftp && _enableJournal && _journalPersistAcrossRestarts,
            preservePermissions: _preservePermissions,
            preserveAcl: !_isSftp && _preserveAcl,
            preserveXattrs: !_isSftp && _preserveXattrs,
            preserveLinks: _preserveLinks,
            ignoreVanishedFiles: _ignoreVanishedFiles,
            preBackupCommand: preCmd.isEmpty ? null : preCmd,
            clearPreBackupCommand: preCmd.isEmpty,
            postBackupCommand: postCmd.isEmpty ? null : postCmd,
            clearPostBackupCommand: postCmd.isEmpty,
            runHooksLocallyOnSftp: _isSftp && _runHooksLocallyOnSftp,
          ),
          sftpPassword: sftpPwd,
          sftpPassphrase: sftpPhrase,
          rememberSftpSecret: _rememberSftpSecret,
        );
      } else {
        await widget.backupManager.createPlan(
          name: name,
          sourcePaths: _sourcePaths,
          sftpSource: sftpCfg,
          sftpPassword: sftpPwd,
          sftpPassphrase: sftpPhrase,
          rememberSftpSecret: _rememberSftpSecret,
          excludePatterns: excludes,
          retentionPolicyId: _policyId,
          schedule: _schedule,
          enableCompression: _compression,
          enableDeduplication: _deduplication,
          enableEncryption: _encryption,
          encryptionPassword: _encryption ? _passwordCtrl.text : null,
          rememberInKeyring: _encryption && _rememberInKeyring,
          autoReclamation: _autoReclamation,
          autoVerifyAfterBackup: _autoVerifyAfterBackup,
          enableJournal: !_isSftp && _enableJournal,
          journalPersistAcrossRestarts:
              !_isSftp && _enableJournal && _journalPersistAcrossRestarts,
          preservePermissions: _preservePermissions,
          preserveAcl: !_isSftp && _preserveAcl,
          preserveXattrs: !_isSftp && _preserveXattrs,
          preserveLinks: _preserveLinks,
          ignoreVanishedFiles: _ignoreVanishedFiles,
          preBackupCommand: preCmd.isEmpty ? null : preCmd,
          postBackupCommand: postCmd.isEmpty ? null : postCmd,
          runHooksLocallyOnSftp: _isSftp && _runHooksLocallyOnSftp,
        );
      }
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      setState(() {
        _saving = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final policies = widget.backupManager.allPolicies;
    final validPolicyId = policies.any((p) => p.id == _policyId)
        ? _policyId
        : RetentionPolicy.preset30DaysId;
    final previewSftp = _isSftp ? _buildCurrentSftpConfig() : null;

    return Scaffold(
      key: const Key('backup_plan_editor_screen'),
      backgroundColor: scheme.surface,
      appBar: AppBar(
        backgroundColor: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        leading: IconButton(
          tooltip: 'Volver',
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          icon: const Icon(Icons.arrow_back_rounded),
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _isEditing ? 'Editar plan de backup' : 'Nuevo plan de backup',
              style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            Text(
              _isSftp
                  ? 'Copia remota por SSH / SFTP hacia Google Drive'
                  : 'Copia incremental cifrable con deduplicación FastCDC',
              style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      body: Scrollbar(
        controller: _scrollCtrl,
        thumbVisibility: true,
        child: SingleChildScrollView(
          controller: _scrollCtrl,
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 28),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Material(
                    color: scheme.surfaceContainerLow,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                      side: BorderSide(
                        color: scheme.outlineVariant.withValues(alpha: 0.45),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Tipo de origen',
                            style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                          ),
              const SizedBox(height: 6),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment<bool>(
                      value: false,
                      icon: Icon(Icons.folder_outlined, size: 17),
                      label: Text('Carpetas locales'),
                    ),
                    ButtonSegment<bool>(
                      value: true,
                      icon: Icon(Icons.dns_rounded, size: 17),
                      label: Text('Servidor remoto (SFTP)'),
                    ),
                  ],
                  selected: {_isSftp},
                  onSelectionChanged: _isEditing
                      ? null
                      : (sel) {
                          final next = sel.first;
                          if (next == _isSftp) return;
                          setState(() {
                            _isSftp = next;
                            _sourcePaths.clear();
                            _manualPathCtrl.clear();
                            _error = null;
                            _sftpTestResult = null;
                            if (next) {
                              _enableJournal = false;
                              _journalPersistAcrossRestarts = false;
                              _preserveAcl = false;
                              _preserveXattrs = false;
                            }
                          });
                        },
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _nameCtrl,
                decoration: InputDecoration(
                  labelText: 'Nombre del plan',
                  hintText: _isSftp
                      ? 'Ej: Servidor Web (/var/www), VPS Producción…'
                      : 'Ej: Documentos importantes, Proyectos…',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              const SizedBox(height: 14),
              if (_isSftp) ...[
                // Pegado rápido de URL tipo sftp://usuario@dominio-o-IP/var/www
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _sftpUrlCtrl,
                        decoration: InputDecoration(
                          labelText: 'Pegar URL SFTP (opcional, autocompleta)',
                          hintText: 'sftp://usuario@dominio-o-IP/var/www',
                          prefixIcon: const Icon(Icons.link_rounded),
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        onSubmitted: (_) => _applyQuickSftpUrl(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      onPressed: _applyQuickSftpUrl,
                      child: const Text('Aplicar URL'),
                    ),
                    const SizedBox(width: 2),
                    Tooltip(
                      message:
                          'Pega una dirección SFTP para rellenar host, puerto, usuario y carpeta automáticamente.\n'
                          'Ejemplos:\n'
                          '• sftp://usuario@dominio-o-IP/var/www\n'
                          '• sftp://root@dominio-o-IP/var/www\n'
                          '• sftp://root@dominio-o-IP:2222/var/www',
                      child: Icon(
                        Icons.help_outline_rounded,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Text(
                    'Ej: sftp://usuario@dominio-o-IP/var/www · sftp://root@dominio-o-IP/var/www (puerto opcional :2222)',
                    style: t.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                      fontSize: 11,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      flex: 4,
                      child: TextField(
                        controller: _sftpHostCtrl,
                        onChanged: (_) => setState(() {
                          _pinnedHostFingerprint = null;
                          _sftpTestResult = null;
                        }),
                        decoration: InputDecoration(
                          labelText: 'Dominio o IP',
                          hintText: 'mi-servidor.com o 192.168.1.50',
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 90,
                      child: TextField(
                        controller: _sftpPortCtrl,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() => _sftpTestResult = null),
                        decoration: InputDecoration(
                          labelText: 'Puerto',
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: _sftpUserCtrl,
                        onChanged: (_) => setState(() => _sftpTestResult = null),
                        decoration: InputDecoration(
                          labelText: 'Usuario',
                          hintText: 'root',
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  'Autenticación SSH / SFTP',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<SftpAuthType>(
                    segments: const [
                      ButtonSegment<SftpAuthType>(
                        value: SftpAuthType.sshKey,
                        icon: Icon(Icons.vpn_key_outlined, size: 16),
                        label: Text('Clave SSH (id_rsa)'),
                      ),
                      ButtonSegment<SftpAuthType>(
                        value: SftpAuthType.password,
                        icon: Icon(Icons.password_rounded, size: 16),
                        label: Text('Contraseña'),
                      ),
                    ],
                    selected: {_sftpAuthType},
                    onSelectionChanged: (sel) => setState(() {
                      _sftpAuthType = sel.first;
                      _sftpTestResult = null;
                    }),
                  ),
                ),
                const SizedBox(height: 10),
                if (_sftpAuthType == SftpAuthType.sshKey) ...[
                  if (_detectedSshKeys.isNotEmpty) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final kPath in _detectedSshKeys)
                          ChoiceChip(
                            label: Text('~/.ssh/${p.basename(kPath)}'),
                            selected: _sftpKeyPathCtrl.text.trim() == kPath,
                            onSelected: (_) => setState(() {
                              _sftpKeyPathCtrl.text = kPath;
                              _sftpTestResult = null;
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _sftpKeyPathCtrl,
                          onChanged: (_) => setState(() => _sftpTestResult = null),
                          decoration: InputDecoration(
                            labelText: 'Ruta de la clave privada SSH',
                            hintText: '/home/usuario/.ssh/id_rsa',
                            isDense: true,
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonalIcon(
                        onPressed: _pickSshKeyFile,
                        icon: const Icon(Icons.key_rounded, size: 16),
                        label: const Text('Elegir'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _sftpPassphraseCtrl,
                    obscureText: _obscureSftpSecret,
                    decoration: InputDecoration(
                      labelText: 'Passphrase de la clave (solo si tu id_rsa tiene contraseña)',
                      hintText: _isEditing &&
                              widget.backupManager.isSftpSecretRememberedInKeyring(widget.existing!.id)
                          ? 'Dejar vacío para conservar la guardada en el llavero'
                          : 'Opcional — déjalo vacío si tu clave no tiene passphrase',
                      isDense: true,
                      suffixIcon: IconButton(
                        icon: Icon(
                          _obscureSftpSecret
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                        ),
                        onPressed: () => setState(() => _obscureSftpSecret = !_obscureSftpSecret),
                      ),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                  if (widget.backupManager.isKeyringAvailable &&
                      _sftpPassphraseCtrl.text.isNotEmpty)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      value: _rememberSftpSecret,
                      onChanged: (v) => setState(() => _rememberSftpSecret = v ?? false),
                      title: const Text('Recordar passphrase en el llavero de este PC'),
                    ),
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.terminal_rounded, size: 15, color: cucuBlue),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                'Si aún no has autorizado tu clave en el servidor, ejecuta en Ubuntu:',
                                style: t.labelSmall?.copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: () {
                                final cmd = previewSftp?.sshCopyIdCommand ?? '';
                                Clipboard.setData(ClipboardData(text: cmd));
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('Comando ssh-copy-id copiado.')),
                                );
                              },
                              icon: const Icon(Icons.copy_rounded, size: 14),
                              label: const Text('Copiar'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        SelectableText(
                          previewSftp?.sshCopyIdCommand ?? '',
                          style: t.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else ...[
                  TextField(
                    controller: _sftpPasswordCtrl,
                    obscureText: _obscureSftpSecret,
                    decoration: InputDecoration(
                      labelText: 'Contraseña SSH / SFTP',
                      hintText: _isEditing &&
                              widget.backupManager.isSftpSecretRememberedInKeyring(widget.existing!.id)
                          ? 'Dejar vacío para conservar la guardada en el llavero'
                          : 'Introduce la contraseña del usuario remoto',
                      prefixIcon: const Icon(Icons.password_rounded),
                      isDense: true,
                      suffixIcon: IconButton(
                        icon: Icon(
                          _obscureSftpSecret
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                        ),
                        onPressed: () => setState(() => _obscureSftpSecret = !_obscureSftpSecret),
                      ),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                  if (widget.backupManager.isKeyringAvailable)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      value: _rememberSftpSecret,
                      onChanged: (v) => setState(() => _rememberSftpSecret = v ?? false),
                      title: const Text('Recordar contraseña en el llavero de este PC'),
                      subtitle: const Text(
                        'Se guarda cifrada en el llavero de Linux (nunca en texto plano ni en Drive).',
                      ),
                    ),
                ],
                const SizedBox(height: 14),
                Text(
                  'Carpetas o archivos remotos a respaldar',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                if (_sourcePaths.isNotEmpty)
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final path in _sourcePaths)
                        InputChip(
                          avatar: const Icon(Icons.cloud_queue_rounded, size: 16),
                          label: Text(path, overflow: TextOverflow.ellipsis),
                          onDeleted: () => setState(() => _sourcePaths.remove(path)),
                        ),
                    ],
                  ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _manualPathCtrl,
                        decoration: InputDecoration(
                          labelText: 'Ruta remota en el servidor (carpeta o archivo)',
                          hintText: '/var/www o /var/spool/cron/crontabs/root',
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        onSubmitted: (_) => _addManualPath(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _addManualPath,
                      child: const Text('Añadir'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: _testingSftp ? null : _testSftp,
                      icon: _testingSftp
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.network_check_rounded, size: 17),
                      label: Text(_testingSftp ? 'Probando conexión…' : 'Probar conexión SFTP'),
                    ),
                    if (_pinnedHostFingerprint != null) ...[
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Huella fijada: $_pinnedHostFingerprint',
                          style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ],
                ),
                if (_sftpTestResult != null) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: _sftpTestResult!.ok
                          ? const Color(0xFF22C55E).withValues(alpha: 0.12)
                          : scheme.errorContainer.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: _sftpTestResult!.ok
                            ? const Color(0xFF22C55E).withValues(alpha: 0.5)
                            : scheme.error.withValues(alpha: 0.6),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          _sftpTestResult!.ok
                              ? Icons.check_circle_outline_rounded
                              : Icons.error_outline_rounded,
                          size: 17,
                          color: _sftpTestResult!.ok ? const Color(0xFF16A34A) : scheme.error,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _sftpTestResult!.message,
                            style: t.bodySmall?.copyWith(
                              color: _sftpTestResult!.ok ? scheme.onSurface : scheme.error,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ] else ...[
                Text(
                  'Carpetas o archivos locales a respaldar',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                if (_sourcePaths.isNotEmpty)
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final path in _sourcePaths)
                        InputChip(
                          avatar: Icon(_localSourceIcon(path), size: 16),
                          label: Text(path, overflow: TextOverflow.ellipsis),
                          onDeleted: () => setState(() => _sourcePaths.remove(path)),
                        ),
                    ],
                  ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _manualPathCtrl,
                        decoration: InputDecoration(
                          labelText: 'Ruta de carpeta o archivo',
                          hintText: '/home/usuario/Documentos o /home/usuario/archivo.pdf',
                          isDense: true,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        onSubmitted: (_) => _addManualPath(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _addManualPath,
                      child: const Text('Añadir'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonalIcon(
                      key: const Key('btn_pick_backup_folder'),
                      onPressed: _pickFolder,
                      icon: const Icon(Icons.folder_open_rounded, size: 17),
                      label: const Text('Añadir carpeta'),
                    ),
                    FilledButton.tonalIcon(
                      key: const Key('btn_pick_backup_files'),
                      onPressed: _pickFiles,
                      icon: const Icon(Icons.note_add_outlined, size: 17),
                      label: const Text('Añadir archivos'),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      initialValue: validPolicyId,
                      decoration: InputDecoration(
                        labelText: 'Política de retención',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      items: [
                        for (final pol in policies)
                          DropdownMenuItem(
                            value: pol.id,
                            child: Text(pol.name, overflow: TextOverflow.ellipsis),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _policyId = v);
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Tooltip(
                    message: 'Crear política de retención personalizada',
                    child: FilledButton.tonalIcon(
                      onPressed: () async {
                        final created = await widget.onCreateCustomPolicy();
                        if (created != null && mounted) {
                          setState(() => _policyId = created.id);
                        }
                      },
                      icon: const Icon(Icons.add_rounded, size: 17),
                      label: const Text('Nueva'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<BackupSchedule>(
                initialValue: _schedule,
                decoration: InputDecoration(
                  labelText: 'Frecuencia automática',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
                items: [
                  for (final s in BackupSchedule.values)
                    DropdownMenuItem(value: s, child: Text(s.label)),
                ],
                onChanged: (v) {
                  if (v != null) setState(() => _schedule = v);
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _excludesCtrl,
                decoration: InputDecoration(
                  labelText: 'Patrones excluidos (separados por comas)',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              const SizedBox(height: 16),
              Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.45)),
              const SizedBox(height: 14),
              Row(
                children: [
                  Icon(Icons.terminal_rounded, size: 18, color: scheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Comandos o scripts previos y posteriores (opcional)',
                      style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                _isSftp
                    ? (_runHooksLocallyOnSftp
                        ? 'Se ejecutarán en este equipo Linux con /bin/sh (admite comandos y scripts .sh). Si el previo falla, el backup se detiene; el posterior se ejecuta siempre al terminar.'
                        : 'Se ejecutarán en el servidor remoto por SSH antes y después de la copia (admite comandos y scripts .sh). Si el previo falla, el backup se detiene; el posterior se ejecuta siempre al terminar.')
                    : 'Se ejecutarán localmente en Linux con /bin/sh (admite comandos y scripts .sh). Si el previo falla, el backup se detiene; el posterior se ejecuta siempre al terminar para reiniciar servicios.',
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              if (_isSftp) ...[
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment<bool>(
                        value: false,
                        icon: Icon(Icons.dns_rounded, size: 16),
                        label: Text('En el servidor remoto (SSH)'),
                      ),
                      ButtonSegment<bool>(
                        value: true,
                        icon: Icon(Icons.computer_rounded, size: 16),
                        label: Text('En este PC (local)'),
                      ),
                    ],
                    selected: {_runHooksLocallyOnSftp},
                    onSelectionChanged: (sel) =>
                        setState(() => _runHooksLocallyOnSftp = sel.first),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _preCommandCtrl,
                      decoration: InputDecoration(
                        labelText: 'Comando o script previo al backup',
                        hintText: _isSftp && !_runHooksLocallyOnSftp
                            ? 'Ej: /usr/local/bin/pre-backup.sh o systemctl stop mariadb'
                            : 'Ej: /home/usuario/scripts/pre-backup.sh',
                        prefixIcon: const Icon(Icons.play_arrow_outlined),
                        isDense: true,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                  if (!_isSftp || _runHooksLocallyOnSftp) ...[
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: () => _pickLocalScript(
                        _preCommandCtrl,
                        'Selecciona el script .sh previo al backup',
                      ),
                      icon: const Icon(Icons.description_outlined, size: 16),
                      label: const Text('Script .sh'),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _postCommandCtrl,
                      decoration: InputDecoration(
                        labelText: 'Comando o script posterior al backup',
                        hintText: _isSftp && !_runHooksLocallyOnSftp
                            ? 'Ej: /usr/local/bin/post-backup.sh o systemctl start mariadb'
                            : 'Ej: /home/usuario/scripts/post-backup.sh',
                        prefixIcon: const Icon(Icons.stop_circle_outlined),
                        isDense: true,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                  if (!_isSftp || _runHooksLocallyOnSftp) ...[
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: () => _pickLocalScript(
                        _postCommandCtrl,
                        'Selecciona el script .sh posterior al backup',
                      ),
                      icon: const Icon(Icons.description_outlined, size: 16),
                      label: const Text('Script .sh'),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 12),
              Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.45)),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Deduplicación por extensiones (FastCDC)'),
                subtitle: const Text('Evita subir y almacenar bloques repetidos entre archivos y versiones'),
                value: _deduplication,
                onChanged: (v) => setState(() => _deduplication = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Compresión inteligente (Zlib)'),
                subtitle: const Text('Comprime texto y documentos, omitiendo fotos/vídeos ya comprimidos'),
                value: _compression,
                onChanged: (v) => setState(() => _compression = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Compactación automática (Reclamation controlada)'),
                subtitle: const Text('Solo compacta packs con ≥ 50 % espacio muerto (máx. 4 por ciclo)'),
                value: _autoReclamation,
                onChanged: (v) => setState(() => _autoReclamation = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Verificación rápida de integridad tras cada backup'),
                subtitle: const Text(
                  'Comprueba en 1–2 s que todos los snapshots y contenedores estén presentes en Drive sin descargar datos',
                ),
                value: _autoVerifyAfterBackup,
                onChanged: (v) => setState(() => _autoVerifyAfterBackup = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Ignorar archivos desaparecidos o inexistentes durante el backup'),
                subtitle: const Text(
                  'Si un archivo temporal o ruta deja de existir al lanzarse o leerse la copia, se omite en silencio sin marcar el backup con aviso (Warning)',
                ),
                value: _ignoreVanishedFiles,
                onChanged: (v) => setState(() => _ignoreVanishedFiles = v),
              ),
              if (!_isSftp) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Acelerar incrementales con diario de cambios (Journal)'),
                  subtitle: Text(
                    widget.backupManager.linuxInotifyMaxWatches != null
                        ? 'Vigila cada subcarpeta con inotify para evitar recorrer todo el disco (límite seguro actual: ${widget.backupManager.linuxInotifySafeWatchBudget ?? widget.backupManager.linuxInotifyMaxWatches} de ${widget.backupManager.linuxInotifyMaxWatches} carpetas). Si un plan tiene más subcarpetas, usa automáticamente escaneo incremental estándar.'
                        : 'Vigila cambios en tiempo real para evitar recorrer todo el disco en cada incremental.',
                  ),
                  value: _enableJournal,
                  onChanged: (v) => setState(() {
                    _enableJournal = v;
                    if (!v) _journalPersistAcrossRestarts = false;
                  }),
                ),
                if (_enableJournal)
                  Padding(
                    padding: const EdgeInsets.only(left: 16),
                    child: SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Mantener diario tras reiniciar el PC'),
                      subtitle: const Text(
                        'Guarda el diario en disco para seguir usándolo aunque reinicies el equipo y evita escaneos completos automáticos. Ideal para carpetas que solo cambian cuando CucuDrive está abierto. Puedes lanzar un escaneo completo manual desde el menú ⋮.',
                      ),
                      value: _journalPersistAcrossRestarts,
                      onChanged: (v) => setState(() => _journalPersistAcrossRestarts = v),
                    ),
                  ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Preservar permisos POSIX'),
                subtitle: Text(
                  _isSftp
                      ? 'Guarda y restaura permisos (chmod) y propietario (uid/gid) por SFTP'
                      : 'Guarda y restaura bits de permisos (chmod, setuid/setgid/sticky)',
                ),
                value: _preservePermissions,
                onChanged: (v) => setState(() => _preservePermissions = v),
              ),
              if (!_isSftp) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Preservar ACL POSIX'),
                  subtitle: const Text('Respalda y restaura listas de control de acceso en Linux'),
                  value: _preserveAcl,
                  onChanged: (v) => setState(() => _preserveAcl = v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Preservar atributos extendidos (xattrs)'),
                  subtitle: const Text('Conserva etiquetas y metadatos extendidos (user.*, etc.)'),
                  value: _preserveXattrs,
                  onChanged: (v) => setState(() => _preserveXattrs = v),
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _isSftp
                      ? 'Preservar enlaces simbólicos (symlinks)'
                      : 'Preservar enlaces simbólicos y hard links',
                ),
                subtitle: Text(
                  _isSftp
                      ? 'Guarda y restaura symlinks remotos por SFTP sin duplicar su destino'
                      : 'Guarda symlinks sin duplicar destino y reconstruye hard links',
                ),
                value: _preserveLinks,
                onChanged: (v) => setState(() => _preserveLinks = v),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Cifrado de extremo a extremo (AES-256-GCM)'),
                subtitle: Text(
                  _isEditing
                      ? 'El cifrado se define al crear el plan para garantizar consistencia del catálogo.'
                      : 'Cifra bloques, versiones y snapshots antes de subirlos a Google Drive.',
                ),
                value: _encryption,
                onChanged: _isEditing ? null : (v) => setState(() => _encryption = v),
              ),
              if (!_isEditing && _encryption) ...[
                const SizedBox(height: 6),
                TextField(
                  controller: _passwordCtrl,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: 'Contraseña de cifrado',
                    prefixIcon: const Icon(Icons.lock_outline_rounded),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _confirmPasswordCtrl,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: 'Confirmar contraseña',
                    prefixIcon: const Icon(Icons.lock_outline_rounded),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
                const SizedBox(height: 6),
                if (widget.backupManager.isKeyringAvailable)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    dense: true,
                    value: _rememberInKeyring,
                    onChanged: (v) => setState(() => _rememberInKeyring = v ?? false),
                    title: const Text('Recordar clave en el llavero de este PC'),
                    subtitle: const Text(
                      'Necesario para que las copias automáticas programadas funcionen tras reiniciar el ordenador. La clave se guarda cifrada en el llavero de Linux y nunca sale a la nube.',
                    ),
                  ),
                const SizedBox(height: 4),
                Text(
                  'Importante: guarda esta contraseña en un lugar seguro. Si la pierdes, no será posible descifrar los backups.',
                  style: t.labelSmall?.copyWith(color: cucuBeak),
                ),
              ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      bottomNavigationBar: Material(
        color: scheme.surfaceContainerLow,
        shape: Border(
          top: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
          child: SafeArea(
            top: false,
            child: Center(
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_error != null) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        margin: const EdgeInsets.only(bottom: 10),
                        decoration: BoxDecoration(
                          color: scheme.errorContainer.withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: scheme.error.withValues(alpha: 0.5)),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.error_outline_rounded, size: 17, color: scheme.error),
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
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: _saving ? null : () => Navigator.of(context).pop(),
                          child: const Text('Cancelar'),
                        ),
                        const SizedBox(width: 10),
                        FilledButton.icon(
                          onPressed: _saving ? null : _save,
                          icon: _saving
                              ? const SizedBox(
                                  width: 15,
                                  height: 15,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : Icon(_isEditing ? Icons.save_outlined : Icons.add_rounded, size: 18),
                          label: Text(
                            _saving ? 'Guardando…' : (_isEditing ? 'Guardar cambios' : 'Crear plan'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// Diálogo de Restauración a Punto Temporal e Historial Activo / Inactivo
// =============================================================================

typedef _HistoricalFileItem = ({
  String relativePath,
  FileVersionRecord latestVersion,
  int versionCount,
  bool deletedInLatest,
});

class _SnapshotFolderNode {
  _SnapshotFolderNode(this.path);

  final String path;
  final List<String> subfolders = [];
  final List<SnapshotFileEntry> files = [];
  int totalFiles = 0;
  int totalBytes = 0;
}

class _SnapshotFolderIndex {
  _SnapshotFolderIndex._(this.nodes, this.allFolders, this.allFiles);

  final Map<String, _SnapshotFolderNode> nodes;
  final List<String> allFolders;
  final List<SnapshotFileEntry> allFiles;

  static Future<_SnapshotFolderIndex> fromEntriesAsync(List<SnapshotFileEntry> entries) async {
    final nodes = <String, _SnapshotFolderNode>{'': _SnapshotFolderNode('')};
    final subSets = <String, Set<String>>{'': <String>{}};
    final allFiles = <SnapshotFileEntry>[];

    void ensureFolder(String folderPath) {
      if (folderPath.isEmpty) return;
      final parts = folderPath.split('/');
      var cur = '';
      for (final seg in parts) {
        if (seg.isEmpty) continue;
        final next = cur.isEmpty ? seg : '$cur/$seg';
        nodes.putIfAbsent(next, () => _SnapshotFolderNode(next));
        subSets.putIfAbsent(next, () => <String>{});
        subSets.putIfAbsent(cur, () => <String>{}).add(next);
        cur = next;
      }
    }

    String trimSlashes(String s) {
      var start = 0;
      var end = s.length;
      while (start < end && s.codeUnitAt(start) == 47) {
        start++;
      }
      while (end > start && s.codeUnitAt(end - 1) == 47) {
        end--;
      }
      return (start == 0 && end == s.length) ? s : s.substring(start, end);
    }

    var processed = 0;
    for (final e in entries) {
      final clean = trimSlashes(e.relativePath);
      if (clean.isEmpty) continue;
      if (e.isFolder) {
        ensureFolder(clean);
      } else {
        allFiles.add(e);
        final slash = clean.lastIndexOf('/');
        final parent = slash < 0 ? '' : clean.substring(0, slash);
        ensureFolder(parent);
        nodes[parent]!.files.add(e);
        var cur = parent;
        while (true) {
          final node = nodes[cur]!;
          node.totalFiles++;
          node.totalBytes += e.size;
          if (cur.isEmpty) break;
          final idx = cur.lastIndexOf('/');
          cur = idx < 0 ? '' : cur.substring(0, idx);
        }
      }
      if ((++processed & 0x3FFF) == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    var sortedNodes = 0;
    for (final kv in nodes.entries) {
      final subs = (subSets[kv.key] ?? const <String>{}).toList()..sort();
      kv.value.subfolders.addAll(subs);
      kv.value.files.sort((a, b) => a.relativePath.compareTo(b.relativePath));
      if ((++sortedNodes & 0xFFF) == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    final allFolders = nodes.keys.where((k) => k.isNotEmpty).toList()..sort();
    return _SnapshotFolderIndex._(nodes, allFolders, allFiles);
  }

  _SnapshotFolderNode nodeFor(String folder) => nodes[folder] ?? nodes['']!;
}

class _HistoricalFolderNode {
  _HistoricalFolderNode(this.path);

  final String path;
  final List<String> subfolders = [];
  final List<_HistoricalFileItem> files = [];
  int totalFiles = 0;
  int activeFiles = 0;
  int deletedFiles = 0;
  int totalBytes = 0;
}

class _HistoricalFolderIndex {
  _HistoricalFolderIndex._(this.nodes, this.allFolders, this.allFiles);

  final Map<String, _HistoricalFolderNode> nodes;
  final List<String> allFolders;
  final List<_HistoricalFileItem> allFiles;

  static Future<_HistoricalFolderIndex> fromItemsAsync(List<_HistoricalFileItem> items) async {
    final nodes = <String, _HistoricalFolderNode>{'': _HistoricalFolderNode('')};
    final subSets = <String, Set<String>>{'': <String>{}};
    final allFiles = List<_HistoricalFileItem>.from(items);

    void ensureFolder(String folderPath) {
      if (folderPath.isEmpty) return;
      final parts = folderPath.split('/');
      var cur = '';
      for (final seg in parts) {
        if (seg.isEmpty) continue;
        final next = cur.isEmpty ? seg : '$cur/$seg';
        nodes.putIfAbsent(next, () => _HistoricalFolderNode(next));
        subSets.putIfAbsent(next, () => <String>{});
        subSets.putIfAbsent(cur, () => <String>{}).add(next);
        cur = next;
      }
    }

    String trimSlashes(String s) {
      var start = 0;
      var end = s.length;
      while (start < end && s.codeUnitAt(start) == 47) {
        start++;
      }
      while (end > start && s.codeUnitAt(end - 1) == 47) {
        end--;
      }
      return (start == 0 && end == s.length) ? s : s.substring(start, end);
    }

    var processed = 0;
    for (final item in items) {
      final clean = trimSlashes(item.relativePath);
      if (clean.isEmpty) continue;
      final slash = clean.lastIndexOf('/');
      final parent = slash < 0 ? '' : clean.substring(0, slash);
      ensureFolder(parent);
      nodes[parent]!.files.add(item);
      var cur = parent;
      while (true) {
        final node = nodes[cur]!;
        node.totalFiles++;
        if (item.deletedInLatest) {
          node.deletedFiles++;
        } else {
          node.activeFiles++;
        }
        node.totalBytes += item.latestVersion.size;
        if (cur.isEmpty) break;
        final idx = cur.lastIndexOf('/');
        cur = idx < 0 ? '' : cur.substring(0, idx);
      }
      if ((++processed & 0x3FFF) == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    var sortedNodes = 0;
    for (final kv in nodes.entries) {
      final subs = (subSets[kv.key] ?? const <String>{}).toList()..sort();
      kv.value.subfolders.addAll(subs);
      kv.value.files.sort((a, b) => a.relativePath.compareTo(b.relativePath));
      if ((++sortedNodes & 0xFFF) == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    final allFolders = nodes.keys.where((k) => k.isNotEmpty).toList()..sort();
    return _HistoricalFolderIndex._(nodes, allFolders, allFiles);
  }

  _HistoricalFolderNode nodeFor(String folder) => nodes[folder] ?? nodes['']!;
}

class _BackupRestoreView extends StatefulWidget {
  const _BackupRestoreView({
    super.key,
    required this.backupManager,
    required this.plan,
    required this.isWide,
    required this.onBack,
  });

  final BackupManager backupManager;
  final BackupPlan plan;
  final bool isWide;
  final VoidCallback onBack;

  @override
  State<_BackupRestoreView> createState() => _BackupRestoreViewState();
}

class _BackupRestoreViewState extends State<_BackupRestoreView> {
  final TextEditingController _searchCtrl = TextEditingController();
  int _modeIndex = 0; // 0 = por punto temporal, 1 = catálogo Activo/Inactivo
  String? _selectedSnapshotId;
  BackupSnapshot? _loadedSnapshot;
  _SnapshotFolderIndex? _snapshotIndex;
  String _snapshotCurrentFolder = '';
  List<_HistoricalFileItem>? _historicalFiles;
  _HistoricalFolderIndex? _historicalIndex;
  String _historicalCurrentFolder = '';
  bool _loading = true;
  bool _restoring = false;
  String? _error;
  String? _statusNote;

  BackupCatalog? get _catalog => widget.backupManager.catalogForPlan(widget.plan.id);

  @override
  void initState() {
    super.initState();
    final snaps = _catalog?.snapshots ?? const [];
    if (snaps.isNotEmpty) {
      _selectedSnapshotId = snaps.last.id;
      _loadSelectedSnapshot();
    } else {
      _loading = false;
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadSelectedSnapshot() async {
    final id = _selectedSnapshotId;
    if (id == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final snap = await widget.backupManager.loadSnapshot(widget.plan.id, id);
      final idx = await _SnapshotFolderIndex.fromEntriesAsync(snap.entries);
      if (mounted) {
        setState(() {
          _loadedSnapshot = snap;
          _snapshotIndex = idx;
          if (_snapshotCurrentFolder.isNotEmpty && !idx.nodes.containsKey(_snapshotCurrentFolder)) {
            _snapshotCurrentFolder = '';
          }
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

  Future<void> _loadHistoricalFiles() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.backupManager.listAllHistoricalFiles(widget.plan.id);
      final idx = await _HistoricalFolderIndex.fromItemsAsync(list);
      if (mounted) {
        setState(() {
          _historicalFiles = list;
          _historicalIndex = idx;
          if (_historicalCurrentFolder.isNotEmpty && !idx.nodes.containsKey(_historicalCurrentFolder)) {
            _historicalCurrentFolder = '';
          }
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

  Future<
      ({
        bool original,
        String? folder,
        bool includeDeleted,
        RestoreConflictPolicy conflictPolicy,
        SftpRestoreTarget? sftpTarget,
      })?> _askRestoreDestination(
    String label, {
    String? infoSubtitle,
    bool showIncludeDeletedOption = false,
    List<SnapshotFileEntry> Function(bool includeDeleted)? entriesProvider,
    String? onlyRelativePath,
  }) async {
    final plan = widget.plan;
    final planSftp = plan.sftpSource;
    final detectedKeys = discoverDefaultSshKeyPaths();

    final scrollCtrl = ScrollController();
    final folderCtrl = TextEditingController();
    final remoteFolderCtrl = TextEditingController();
    final sftpUrlCtrl = TextEditingController();
    final sftpHostCtrl = TextEditingController(text: planSftp?.host ?? '');
    final sftpPortCtrl = TextEditingController(text: '${planSftp?.port ?? 22}');
    final sftpUserCtrl = TextEditingController(text: planSftp?.username ?? 'root');
    final sftpKeyCtrl = TextEditingController(
      text: planSftp?.privateKeyPath ?? (detectedKeys.isNotEmpty ? detectedKeys.first : ''),
    );
    final sftpPasswordCtrl = TextEditingController();
    final sftpPassphraseCtrl = TextEditingController();
    Timer? debounceTimer;
    try {
      return await showDialog<
          ({
            bool original,
            String? folder,
            bool includeDeleted,
            RestoreConflictPolicy conflictPolicy,
            SftpRestoreTarget? sftpTarget,
          })>(
        context: context,
        builder: (ctx) {
          var restoreToSftp = plan.isSftpPlan;
          var useOriginal = false;
          var includeDeleted = true;
          var conflictPolicy = RestoreConflictPolicy.skipExisting;
          var sftpAuthType = planSftp?.authType ?? SftpAuthType.sshKey;
          var editSftpServer = !plan.isSftpPlan;
          var obscureSftpSecret = true;
          var testingSftp = false;
          SftpConnectionTestResult? sftpTestResult;
          String? sftpError;
          String? pinnedFingerprint = planSftp?.hostKeyFingerprint;

          RestoreEstimate? estimate;
          var estimating = false;
          var estimateGen = 0;

          SftpSourceConfig buildTargetSftpConfig() {
            final host = sftpHostCtrl.text.trim();
            final port = int.tryParse(sftpPortCtrl.text.trim()) ?? 22;
            final user = sftpUserCtrl.text.trim();
            final sameServer = planSftp != null &&
                planSftp.host == host &&
                planSftp.port == port;
            return SftpSourceConfig(
              host: host,
              port: port,
              username: user,
              authType: sftpAuthType,
              privateKeyPath: sftpAuthType == SftpAuthType.sshKey &&
                      sftpKeyCtrl.text.trim().isNotEmpty
                  ? sftpKeyCtrl.text.trim()
                  : null,
              hostKeyFingerprint:
                  pinnedFingerprint ?? (sameServer ? planSftp.hostKeyFingerprint : null),
            );
          }

          Future<void> refreshEstimate(StateSetter setDlg) async {
            if (entriesProvider == null || !ctx.mounted) return;
            final gen = ++estimateGen;
            final targetFolder = restoreToSftp
                ? (useOriginal ? null : remoteFolderCtrl.text.trim())
                : (useOriginal ? null : folderCtrl.text.trim());
            setDlg(() => estimating = true);
            try {
              final entries = entriesProvider(includeDeleted);
              final est = await widget.backupManager.estimateRestore(
                entries: entries,
                onlyRelativePath: onlyRelativePath,
                targetDirectory:
                    (targetFolder == null || targetFolder.isEmpty) ? null : targetFolder,
                restoreToOriginalPaths: useOriginal,
                conflictPolicy: conflictPolicy,
                isSftpTarget: restoreToSftp,
              );
              if (gen == estimateGen && ctx.mounted) {
                setDlg(() {
                  estimate = est;
                  estimating = false;
                });
              }
            } catch (_) {
              if (gen == estimateGen && ctx.mounted) {
                setDlg(() => estimating = false);
              }
            }
          }

          void scheduleDebouncedEstimate(StateSetter setDlg) {
            debounceTimer?.cancel();
            debounceTimer = Timer(const Duration(milliseconds: 300), () {
              if (ctx.mounted) refreshEstimate(setDlg);
            });
          }

          var didInitialEstimate = false;

          return StatefulBuilder(
            builder: (ctx, setDlg) {
              if (!didInitialEstimate && entriesProvider != null) {
                didInitialEstimate = true;
                Future.microtask(() => refreshEstimate(setDlg));
              }
              final scheme = Theme.of(ctx).colorScheme;
              final t = Theme.of(ctx).textTheme;
              final est = estimate;
              final canUseOriginal = restoreToSftp ? plan.isSftpPlan : !plan.isSftpPlan;
              final needsPasswordInput = restoreToSftp &&
                  sftpAuthType == SftpAuthType.password &&
                  (editSftpServer || widget.backupManager.needsSftpPasswordPrompt(plan));

              return AlertDialog(
                title: Text(label),
                contentPadding: const EdgeInsets.fromLTRB(24, 16, 10, 16),
                content: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 570),
                  child: Scrollbar(
                    controller: scrollCtrl,
                    thumbVisibility: true,
                    child: SingleChildScrollView(
                      controller: scrollCtrl,
                      padding: const EdgeInsets.only(right: 18, top: 4, bottom: 4),
                      child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (infoSubtitle != null) ...[
                          Text(
                            infoSubtitle,
                            style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                          const SizedBox(height: 10),
                        ],
                        Text(
                          'Destino de la restauración',
                          style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 6),
                        SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<bool>(
                            segments: const [
                              ButtonSegment<bool>(
                                value: false,
                                icon: Icon(Icons.computer_rounded, size: 16),
                                label: Text('Este equipo (local)'),
                              ),
                              ButtonSegment<bool>(
                                value: true,
                                icon: Icon(Icons.dns_rounded, size: 16),
                                label: Text('Servidor SFTP'),
                              ),
                            ],
                            selected: {restoreToSftp},
                            onSelectionChanged: (sel) {
                              final next = sel.first;
                              setDlg(() {
                                restoreToSftp = next;
                                sftpError = null;
                                // Evitar restaurar accidentalmente en ruta original al cambiar de destino
                                useOriginal = false;
                              });
                              refreshEstimate(setDlg);
                            },
                          ),
                        ),
                        const SizedBox(height: 10),
                        if (showIncludeDeletedOption) ...[
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              plan.isSftpPlan
                                  ? 'Incluir archivos eliminados del servidor'
                                  : 'Incluir archivos eliminados del PC',
                            ),
                            subtitle: const Text(
                              'Recupera también los archivos borrados desde su última versión guardada.',
                            ),
                            value: includeDeleted,
                            onChanged: (v) {
                              setDlg(() => includeDeleted = v);
                              refreshEstimate(setDlg);
                            },
                          ),
                          const SizedBox(height: 4),
                        ],
                        if (canUseOriginal)
                          SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              restoreToSftp
                                  ? 'Restaurar en la ruta original del servidor'
                                  : 'Restaurar en ubicación original',
                            ),
                            subtitle: Text(
                              restoreToSftp
                                  ? 'Desactivado (recomendado): restaura en otra carpeta del servidor SFTP.'
                                  : 'Desactivado (recomendado): restaura en una carpeta nueva.',
                            ),
                            value: useOriginal,
                            onChanged: (v) {
                              setDlg(() => useOriginal = v);
                              refreshEstimate(setDlg);
                            },
                          ),
                        if (!restoreToSftp) ...[
                          if (!useOriginal) ...[
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: folderCtrl,
                                    onChanged: (_) => scheduleDebouncedEstimate(setDlg),
                                    decoration: InputDecoration(
                                      labelText: 'Carpeta local de destino',
                                      hintText: '/home/usuario/Restaurado',
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                FilledButton.tonal(
                                  onPressed: () async {
                                    final dir = await FilePicker.getDirectoryPath(
                                      dialogTitle: 'Elige dónde restaurar los archivos',
                                    );
                                    if (dir != null) {
                                      folderCtrl.text = dir;
                                      setDlg(() {});
                                      refreshEstimate(setDlg);
                                    }
                                  },
                                  child: const Text('Elegir'),
                                ),
                              ],
                            ),
                          ],
                        ] else ...[
                          // Modo restauración en servidor SFTP
                          if (planSftp != null && !editSftpServer) ...[
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                                ),
                              ),
                              child: Row(
                                children: [
                                  const Icon(Icons.dns_rounded, size: 18, color: cucuBlue),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          planSftp.endpointLabel,
                                          style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                                        ),
                                        Text(
                                          planSftp.authType.label,
                                          style: t.labelSmall?.copyWith(
                                            color: scheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  TextButton(
                                    onPressed: () => setDlg(() => editSftpServer = true),
                                    child: const Text('Cambiar'),
                                  ),
                                ],
                              ),
                            ),
                            if (needsPasswordInput) ...[
                              const SizedBox(height: 8),
                              TextField(
                                controller: sftpPasswordCtrl,
                                obscureText: obscureSftpSecret,
                                decoration: InputDecoration(
                                  labelText: 'Contraseña SFTP de ${planSftp.endpointLabel}',
                                  isDense: true,
                                  suffixIcon: IconButton(
                                    icon: Icon(
                                      obscureSftpSecret
                                          ? Icons.visibility_outlined
                                          : Icons.visibility_off_outlined,
                                    ),
                                    onPressed: () =>
                                        setDlg(() => obscureSftpSecret = !obscureSftpSecret),
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                              ),
                            ],
                          ] else ...[
                            Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: sftpUrlCtrl,
                                    decoration: InputDecoration(
                                      labelText: 'Pegar URL SFTP (opcional)',
                                      hintText: 'sftp://usuario@dominio-o-IP/var/www_restaurado',
                                      isDense: true,
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OutlinedButton(
                                  onPressed: () {
                                    final parsed =
                                        SftpSourceConfig.tryParseSftpUri(sftpUrlCtrl.text);
                                    if (parsed == null) {
                                      setDlg(() => sftpError =
                                          'URL SFTP no válida. Ejemplo: sftp://usuario@dominio-o-IP/var/www o sftp://root@dominio-o-IP/var/www');
                                      return;
                                    }
                                    setDlg(() {
                                      sftpError = null;
                                      sftpHostCtrl.text = parsed.host;
                                      sftpPortCtrl.text = '${parsed.port}';
                                      if (parsed.username != null) {
                                        sftpUserCtrl.text = parsed.username!;
                                      }
                                      if (parsed.remotePath != null) {
                                        remoteFolderCtrl.text = parsed.remotePath!;
                                        useOriginal = false;
                                      }
                                      pinnedFingerprint = null;
                                      sftpUrlCtrl.clear();
                                    });
                                  },
                                  child: const Text('Aplicar'),
                                ),
                                const SizedBox(width: 2),
                                Tooltip(
                                  message:
                                      'Ejemplos: sftp://usuario@dominio-o-IP/var/www o sftp://root@dominio-o-IP:2222/var/www_restaurado',
                                  child: Icon(
                                    Icons.help_outline_rounded,
                                    size: 17,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(
                              'Ej: sftp://usuario@dominio-o-IP/var/www · sftp://root@dominio-o-IP/var/www_restaurado',
                              style: t.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                                fontSize: 11,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  flex: 4,
                                  child: TextField(
                                    controller: sftpHostCtrl,
                                    decoration: InputDecoration(
                                      labelText: 'Dominio o IP',
                                      isDense: true,
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                SizedBox(
                                  width: 80,
                                  child: TextField(
                                    controller: sftpPortCtrl,
                                    keyboardType: TextInputType.number,
                                    decoration: InputDecoration(
                                      labelText: 'Puerto',
                                      isDense: true,
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  flex: 2,
                                  child: TextField(
                                    controller: sftpUserCtrl,
                                    decoration: InputDecoration(
                                      labelText: 'Usuario',
                                      isDense: true,
                                      border: OutlineInputBorder(
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            SizedBox(
                              width: double.infinity,
                              child: SegmentedButton<SftpAuthType>(
                                segments: const [
                                  ButtonSegment<SftpAuthType>(
                                    value: SftpAuthType.sshKey,
                                    label: Text('Clave SSH'),
                                  ),
                                  ButtonSegment<SftpAuthType>(
                                    value: SftpAuthType.password,
                                    label: Text('Contraseña'),
                                  ),
                                ],
                                selected: {sftpAuthType},
                                onSelectionChanged: (sel) =>
                                    setDlg(() => sftpAuthType = sel.first),
                              ),
                            ),
                            const SizedBox(height: 8),
                            if (sftpAuthType == SftpAuthType.sshKey) ...[
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: sftpKeyCtrl,
                                      decoration: InputDecoration(
                                        labelText: 'Clave privada SSH',
                                        hintText: '/home/usuario/.ssh/id_rsa',
                                        isDense: true,
                                        border: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(12),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  FilledButton.tonal(
                                    onPressed: () async {
                                      final home = Platform.environment['HOME'];
                                      final initDir = (home != null &&
                                              Directory(p.join(home, '.ssh')).existsSync())
                                          ? p.join(home, '.ssh')
                                          : null;
                                      final res = await FilePicker.pickFiles(
                                        dialogTitle: 'Selecciona tu clave privada SSH',
                                        initialDirectory: initDir,
                                      );
                                      final path = res.isNotEmpty ? res.first.path : null;
                                      if (path != null) {
                                        sftpKeyCtrl.text = path;
                                        setDlg(() {});
                                      }
                                    },
                                    child: const Text('Elegir'),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              TextField(
                                controller: sftpPassphraseCtrl,
                                obscureText: obscureSftpSecret,
                                decoration: InputDecoration(
                                  labelText: 'Passphrase de la clave (opcional)',
                                  isDense: true,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                              ),
                            ] else ...[
                              TextField(
                                controller: sftpPasswordCtrl,
                                obscureText: obscureSftpSecret,
                                decoration: InputDecoration(
                                  labelText: 'Contraseña SFTP',
                                  isDense: true,
                                  suffixIcon: IconButton(
                                    icon: Icon(
                                      obscureSftpSecret
                                          ? Icons.visibility_outlined
                                          : Icons.visibility_off_outlined,
                                    ),
                                    onPressed: () =>
                                        setDlg(() => obscureSftpSecret = !obscureSftpSecret),
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                              ),
                            ],
                          ],
                          if (!useOriginal) ...[
                            const SizedBox(height: 8),
                            TextField(
                              controller: remoteFolderCtrl,
                              decoration: InputDecoration(
                                labelText: 'Carpeta remota de destino en el servidor',
                                hintText: '/var/www_restaurado',
                                prefixIcon: const Icon(Icons.folder_outlined),
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              OutlinedButton.icon(
                                onPressed: testingSftp
                                    ? null
                                    : () async {
                                        final cfg = buildTargetSftpConfig();
                                        setDlg(() {
                                          testingSftp = true;
                                          sftpTestResult = null;
                                          sftpError = null;
                                        });
                                        final res = await widget.backupManager.testSftpConnection(
                                          config: cfg,
                                          password: sftpAuthType == SftpAuthType.password &&
                                                  sftpPasswordCtrl.text.isNotEmpty
                                              ? sftpPasswordCtrl.text
                                              : null,
                                          passphrase: sftpAuthType == SftpAuthType.sshKey &&
                                                  sftpPassphraseCtrl.text.isNotEmpty
                                              ? sftpPassphraseCtrl.text
                                              : null,
                                          existingPlanId: plan.id,
                                        );
                                        if (ctx.mounted) {
                                          setDlg(() {
                                            testingSftp = false;
                                            sftpTestResult = res;
                                            if (res.hostKeyFingerprint != null) {
                                              pinnedFingerprint = res.hostKeyFingerprint;
                                            }
                                          });
                                        }
                                      },
                                icon: testingSftp
                                    ? const SizedBox(
                                        width: 13,
                                        height: 13,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      )
                                    : const Icon(Icons.network_check_rounded, size: 16),
                                label: Text(testingSftp ? 'Probando…' : 'Probar conexión'),
                              ),
                              if (sftpTestResult != null) ...[
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    sftpTestResult!.message,
                                    style: t.labelSmall?.copyWith(
                                      color: sftpTestResult!.ok
                                          ? const Color(0xFF16A34A)
                                          : scheme.error,
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ],
                          ),
                          if (sftpError != null) ...[
                            const SizedBox(height: 6),
                            Text(sftpError!, style: t.labelSmall?.copyWith(color: scheme.error)),
                          ],
                        ],
                        const SizedBox(height: 14),
                        Text(
                          'Si un archivo ya existe en destino',
                          style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 6),
                        RadioGroup<RestoreConflictPolicy>(
                          groupValue: conflictPolicy,
                          onChanged: (v) {
                            if (v == null) return;
                            setDlg(() => conflictPolicy = v);
                            refreshEstimate(setDlg);
                          },
                          child: Column(
                            children: [
                              RadioListTile<RestoreConflictPolicy>(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                value: RestoreConflictPolicy.skipExisting,
                                title: const Text('Solo restaurar lo que no existe en destino'),
                                subtitle: const Text(
                                  'Conserva intactos los archivos que ya existan y recupera solo los faltantes.',
                                ),
                              ),
                              RadioListTile<RestoreConflictPolicy>(
                                dense: true,
                                contentPadding: EdgeInsets.zero,
                                value: RestoreConflictPolicy.overwrite,
                                title: const Text('Sobrescribir si ya existe'),
                                subtitle: const Text(
                                  'Reemplaza los archivos existentes en destino con la versión del backup.',
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (entriesProvider != null) ...[
                          const SizedBox(height: 12),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: est != null && !est.hasEnoughSpace
                                  ? scheme.errorContainer.withValues(alpha: 0.45)
                                  : scheme.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: est != null && !est.hasEnoughSpace
                                    ? scheme.error
                                    : scheme.outlineVariant.withValues(alpha: 0.45),
                              ),
                            ),
                            child: estimating && est == null
                                ? const Row(
                                    children: [
                                      SizedBox(
                                        width: 15,
                                        height: 15,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      ),
                                      SizedBox(width: 10),
                                      Text('Calculando estimación de recuperación…'),
                                    ],
                                  )
                                : est == null
                                    ? const SizedBox.shrink()
                                    : Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Icon(
                                                est.hasEnoughSpace
                                                    ? Icons.speed_rounded
                                                    : Icons.disc_full_rounded,
                                                size: 16,
                                                color: est.hasEnoughSpace ? cucuBlue : scheme.error,
                                              ),
                                              const SizedBox(width: 6),
                                              Text(
                                                'Estimación de recuperación',
                                                style: t.labelLarge?.copyWith(
                                                  fontWeight: FontWeight.w700,
                                                  color: est.hasEnoughSpace
                                                      ? scheme.onSurface
                                                      : scheme.error,
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            '• Archivos a escribir: ${est.filesToRestore} de ${est.totalFiles}'
                                            '${est.skippedExistingFiles > 0 ? ' (${est.skippedExistingFiles} ya existen y se omitirán)' : ''}',
                                            style: t.bodySmall,
                                          ),
                                          Text(
                                            '• Espacio necesario: ${formatBytes(est.requiredBytes)}'
                                            '${est.availableDiskBytes != null ? ' · Libre en destino: ${formatBytes(est.availableDiskBytes!)}' : ''}',
                                            style: t.bodySmall?.copyWith(
                                              color: est.hasEnoughSpace
                                                  ? scheme.onSurface
                                                  : scheme.error,
                                              fontWeight: est.hasEnoughSpace
                                                  ? FontWeight.normal
                                                  : FontWeight.w700,
                                            ),
                                          ),
                                          Text(
                                            '• Tiempo estimado: ${est.formattedEstimatedTime} (${est.speedSource})',
                                            style: t.bodySmall?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                          ),
                                          if (!est.hasEnoughSpace) ...[
                                            const SizedBox(height: 4),
                                            Text(
                                              'Aviso: no hay espacio libre suficiente en el destino seleccionado.',
                                              style: t.labelSmall?.copyWith(
                                                color: scheme.error,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                          ),
                        ],
                      ],
                    ),
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: const Text('Cancelar'),
                  ),
                  FilledButton(
                    onPressed: () {
                      if (restoreToSftp) {
                        final cfg = buildTargetSftpConfig();
                        if (cfg.host.isEmpty || cfg.username.isEmpty) {
                          setDlg(() => sftpError = 'Completa el host y el usuario SFTP.');
                          return;
                        }
                        if (!useOriginal && remoteFolderCtrl.text.trim().isEmpty) {
                          setDlg(() =>
                              sftpError = 'Indica la carpeta remota de destino en el servidor.');
                          return;
                        }
                        Navigator.of(ctx).pop((
                          original: useOriginal,
                          folder: useOriginal
                              ? null
                              : SftpSourceConfig.normalizeRemotePath(remoteFolderCtrl.text),
                          includeDeleted: includeDeleted,
                          conflictPolicy: conflictPolicy,
                          sftpTarget: SftpRestoreTarget(
                            config: cfg,
                            password: sftpAuthType == SftpAuthType.password &&
                                    sftpPasswordCtrl.text.isNotEmpty
                                ? sftpPasswordCtrl.text
                                : null,
                            passphrase: sftpAuthType == SftpAuthType.sshKey &&
                                    sftpPassphraseCtrl.text.isNotEmpty
                                ? sftpPassphraseCtrl.text
                                : null,
                          ),
                        ));
                      } else {
                        if (!useOriginal && folderCtrl.text.trim().isEmpty) return;
                        Navigator.of(ctx).pop((
                          original: useOriginal,
                          folder: useOriginal ? null : folderCtrl.text.trim(),
                          includeDeleted: includeDeleted,
                          conflictPolicy: conflictPolicy,
                          sftpTarget: null,
                        ));
                      }
                    },
                    child: Text(restoreToSftp ? 'Restaurar en SFTP' : 'Restaurar ahora'),
                  ),
                ],
              );
            },
          );
        },
      );
    } finally {
      debounceTimer?.cancel();
      scrollCtrl.dispose();
      folderCtrl.dispose();
      remoteFolderCtrl.dispose();
      sftpUrlCtrl.dispose();
      sftpHostCtrl.dispose();
      sftpPortCtrl.dispose();
      sftpUserCtrl.dispose();
      sftpKeyCtrl.dispose();
      sftpPasswordCtrl.dispose();
      sftpPassphraseCtrl.dispose();
    }
  }

  Future<void> _triggerRestore({
    required String snapshotId,
    String? onlyRelativePath,
    bool isFolder = false,
  }) async {
    String? infoSubtitle;
    if (isFolder && onlyRelativePath != null) {
      final node = _snapshotIndex?.nodes[onlyRelativePath];
      if (node != null) {
        infoSubtitle = node.totalFiles == 0
            ? 'Carpeta «$onlyRelativePath» (carpeta vacía).'
            : 'Carpeta «$onlyRelativePath» · ${node.totalFiles} ${node.totalFiles == 1 ? 'archivo' : 'archivos'} (${formatBytes(node.totalBytes)}) con toda su estructura interior.';
      }
    }
    final cleanFilter = onlyRelativePath?.replaceAll(RegExp(r'^/+|/+$'), '');
    final snapEntries = _loadedSnapshot?.entries;
    final destChoice = await _askRestoreDestination(
      onlyRelativePath == null
          ? 'Restaurar punto temporal completo'
          : (isFolder
              ? 'Restaurar carpeta «${p.posix.basename(onlyRelativePath)}»'
              : 'Restaurar «${p.posix.basename(onlyRelativePath)}»'),
      infoSubtitle: infoSubtitle,
      onlyRelativePath: cleanFilter,
      entriesProvider: snapEntries == null
          ? null
          : (_) => snapEntries.where((e) {
                if (cleanFilter == null || cleanFilter.isEmpty) return true;
                return e.relativePath == cleanFilter || e.relativePath.startsWith('$cleanFilter/');
              }).toList(),
    );
    if (destChoice == null) return;
    setState(() {
      _restoring = true;
      _error = null;
      _statusNote = null;
    });
    try {
      final res = await widget.backupManager.restoreFromSnapshot(
        planId: widget.plan.id,
        snapshotId: snapshotId,
        targetDirectory: destChoice.folder,
        onlyRelativePath: onlyRelativePath,
        restoreToOriginalPaths: destChoice.original,
        conflictPolicy: destChoice.conflictPolicy,
        sftpTarget: destChoice.sftpTarget,
      );
      if (mounted) {
        setState(() {
          _restoring = false;
          final skippedText = res.skippedFiles > 0
              ? ' (${res.skippedFiles} omitidos por ya existir)'
              : '';
          if (isFolder && res.restoredFiles == 0 && res.skippedFiles == 0) {
            _statusNote = 'Carpeta restaurada correctamente (carpeta vacía creada en destino).';
          } else {
            final prefix = isFolder
                ? 'Carpeta restaurada y verificada por SHA-256'
                : 'Restauración completada y verificada por SHA-256';
            _statusNote =
                '$prefix: ${res.restoredFiles} ${res.restoredFiles == 1 ? 'archivo' : 'archivos'} (${formatBytes(res.restoredBytes)})$skippedText.';
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _restoring = false;
          _error = 'Error restaurando: $e';
        });
      }
    }
  }

  Future<void> _triggerHistoricalFolderRestore(String folderPath) async {
    final node = _historicalIndex?.nodes[folderPath];
    final hasMixed = node != null && node.activeFiles > 0 && node.deletedFiles > 0;
    final String? infoSubtitle;
    if (node == null) {
      infoSubtitle = 'Carpeta «$folderPath».';
    } else if (node.activeFiles == 0) {
      infoSubtitle =
          'Carpeta «$folderPath» · ${node.deletedFiles} ${node.deletedFiles == 1 ? 'archivo eliminado' : 'archivos eliminados'} (${formatBytes(node.totalBytes)}). Se restaurará la última versión guardada de cada archivo.';
    } else if (node.deletedFiles == 0) {
      infoSubtitle =
          'Carpeta «$folderPath» · ${node.activeFiles} ${node.activeFiles == 1 ? 'archivo presente en el PC' : 'archivos presentes en el PC'} (${formatBytes(node.totalBytes)}).';
    } else {
      infoSubtitle =
          'Carpeta «$folderPath» · ${node.totalFiles} archivos (${node.activeFiles} en el PC · ${node.deletedFiles} eliminados · ${formatBytes(node.totalBytes)}).';
    }

    final cleanFolder = folderPath.replaceAll(RegExp(r'^/+|/+$'), '');
    final histFiles = _historicalFiles;
    final destChoice = await _askRestoreDestination(
      'Restaurar carpeta «${p.posix.basename(folderPath)}»',
      infoSubtitle: infoSubtitle,
      showIncludeDeletedOption: hasMixed,
      onlyRelativePath: cleanFolder,
      entriesProvider: histFiles == null
          ? null
          : (incDel) => histFiles
              .where((item) =>
                  (incDel || !item.deletedInLatest) &&
                  item.relativePath.startsWith('$cleanFolder/'))
              .map((m) => m.latestVersion.toSnapshotEntry())
              .toList(),
    );
    if (destChoice == null) return;
    setState(() {
      _restoring = true;
      _error = null;
      _statusNote = null;
    });
    try {
      final res = await widget.backupManager.restoreFolderFromHistory(
        planId: widget.plan.id,
        folderRelativePath: folderPath,
        targetDirectory: destChoice.folder,
        restoreToOriginalPaths: destChoice.original,
        includeDeleted: destChoice.includeDeleted,
        conflictPolicy: destChoice.conflictPolicy,
        sftpTarget: destChoice.sftpTarget,
      );
      if (mounted) {
        setState(() {
          _restoring = false;
          final skippedText = res.skippedFiles > 0
              ? ' (${res.skippedFiles} omitidos por ya existir)'
              : '';
          _statusNote =
              'Carpeta restaurada y verificada por SHA-256: ${res.restoredFiles} ${res.restoredFiles == 1 ? 'archivo' : 'archivos'} (${formatBytes(res.restoredBytes)})$skippedText.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _restoring = false;
          _error = 'Error restaurando: $e';
        });
      }
    }
  }

  Future<void> _triggerVersionRestore(FileVersionRecord version) async {
    final destChoice = await _askRestoreDestination(
      'Restaurar «${p.posix.basename(version.relativePath)}»',
      onlyRelativePath: version.relativePath,
      entriesProvider: (_) => [version.toSnapshotEntry()],
    );
    if (destChoice == null) return;
    setState(() {
      _restoring = true;
      _error = null;
      _statusNote = null;
    });
    try {
      final res = await widget.backupManager.restoreFileVersion(
        planId: widget.plan.id,
        version: version,
        targetDirectory: destChoice.folder,
        restoreToOriginalPath: destChoice.original,
        conflictPolicy: destChoice.conflictPolicy,
        sftpTarget: destChoice.sftpTarget,
      );
      if (mounted) {
        setState(() {
          _restoring = false;
          _statusNote = res.skippedFiles > 0
              ? 'Archivo omitido: ya existe en destino.'
              : 'Versión restaurada y verificada por SHA-256 (${formatBytes(res.restoredBytes)}).';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _restoring = false;
          _error = 'Error restaurando: $e';
        });
      }
    }
  }

  Future<void> _showFileVersionsSheet(String relativePath) async {
    final versions = await widget.backupManager.listFileVersions(widget.plan.id, relativePath);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Versiones de ${p.posix.basename(relativePath)}'),
        content: SizedBox(
          width: 500,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 380),
            child: versions.isEmpty
                ? const Text('No se encontraron versiones vigentes para este archivo.')
                : SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (var i = 0; i < versions.length; i++) ...[
                          if (i > 0) const Divider(height: 1),
                          Builder(
                            builder: (_) {
                              final v = versions[i];
                              final statusText = v.isActive
                                  ? 'Versión actual en el PC'
                                  : (v.version.deletedInSource
                                      ? 'Eliminado del PC el ${formatShortTime(v.deactivatedAt!.toLocal())}'
                                      : 'Versión anterior · sustituida el ${formatShortTime(v.deactivatedAt!.toLocal())}');
                              final color = v.isActive
                                  ? const Color(0xFF22C55E)
                                  : (v.version.deletedInSource
                                      ? Theme.of(ctx).colorScheme.error
                                      : cucuBeak);
                              return ListTile(
                                leading: Icon(
                                  v.isActive ? Icons.check_circle_outline_rounded : Icons.history_rounded,
                                  color: color,
                                ),
                                title: Text(formatShortTime(v.backedUpAt.toLocal())),
                                subtitle: Text('${formatBytes(v.entry.size)} · $statusText'),
                                trailing: FilledButton.tonal(
                                  onPressed: () {
                                    Navigator.of(ctx).pop();
                                    _triggerVersionRestore(v.version);
                                  },
                                  child: const Text('Restaurar'),
                                ),
                              );
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cerrar'),
          ),
        ],
      ),
    );
  }

  Widget _buildBreadcrumbBar({
    required String currentFolder,
    required ValueChanged<String> onNavigate,
    required VoidCallback? onRestoreCurrentFolder,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final segments = currentFolder.isEmpty ? const <String>[] : currentFolder.split('/');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          if (currentFolder.isNotEmpty) ...[
            IconButton(
              tooltip: 'Subir un nivel',
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.arrow_upward_rounded, size: 17),
              onPressed: () {
                final slash = currentFolder.lastIndexOf('/');
                onNavigate(slash < 0 ? '' : currentFolder.substring(0, slash));
              },
            ),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: currentFolder.isEmpty ? null : () => onNavigate(''),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.folder_copy_outlined,
                            size: 15,
                            color: currentFolder.isEmpty ? scheme.onSurface : cucuBlue,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Raíz',
                            style: t.labelMedium?.copyWith(
                              fontWeight: currentFolder.isEmpty ? FontWeight.w700 : FontWeight.w500,
                              color: currentFolder.isEmpty ? scheme.onSurface : cucuBlue,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  for (var i = 0; i < segments.length; i++) ...[
                    Icon(Icons.chevron_right_rounded, size: 16, color: scheme.onSurfaceVariant),
                    Builder(
                      builder: (_) {
                        final isLast = i == segments.length - 1;
                        final targetPath = segments.sublist(0, i + 1).join('/');
                        return InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: isLast ? null : () => onNavigate(targetPath),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                            child: Text(
                              segments[i],
                              style: t.labelMedium?.copyWith(
                                fontWeight: isLast ? FontWeight.w700 : FontWeight.w500,
                                color: isLast ? scheme.onSurface : cucuBlue,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (currentFolder.isNotEmpty && onRestoreCurrentFolder != null) ...[
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              onPressed: _restoring ? null : onRestoreCurrentFolder,
              icon: const Icon(Icons.folder_zip_outlined, size: 16),
              label: const Text('Restaurar esta carpeta'),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRestoringProgress() {
    final t = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: widget.backupManager,
      builder: (context, _) {
        final prog = widget.backupManager.progress;
        final isPaused = (prog?.isPaused ?? false) || widget.backupManager.isRunPaused;
        final hasTotal = prog != null && prog.totalFiles > 0;
        final fraction = hasTotal ? (prog.processedFiles / prog.totalFiles).clamp(0.0, 1.0) : null;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isPaused) ...[
                  const Icon(Icons.pause_circle_filled_rounded, size: 36, color: cucuBeak),
                  const SizedBox(height: 10),
                  LinearProgressIndicator(
                    value: fraction ?? 0.0,
                    color: cucuBeak,
                    borderRadius: BorderRadius.circular(6),
                  ),
                ] else if (fraction != null)
                  LinearProgressIndicator(value: fraction, borderRadius: BorderRadius.circular(6))
                else
                  const CircularProgressIndicator(),
                const SizedBox(height: 14),
                Text(
                  isPaused
                      ? 'Restauración en pausa'
                      : (prog?.phase ?? 'Restaurando y verificando SHA-256…'),
                  style: t.titleSmall,
                  textAlign: TextAlign.center,
                ),
                if (hasTotal) ...[
                  const SizedBox(height: 6),
                  Text(
                    '${prog.processedFiles} / ${prog.totalFiles} archivos · ${formatBytes(prog.processedBytes)} / ${formatBytes(prog.totalBytes)}',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
                if (prog?.currentFile != null && prog!.currentFile!.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    prog.currentFile!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
                const SizedBox(height: 14),
                FilledButton.tonalIcon(
                  onPressed: widget.backupManager.isRunPaused
                      ? widget.backupManager.resumeCurrentRun
                      : widget.backupManager.pauseCurrentRun,
                  icon: Icon(
                    widget.backupManager.isRunPaused
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    size: 18,
                  ),
                  label: Text(
                    widget.backupManager.isRunPaused ? 'Reanudar restauración' : 'Pausar restauración',
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final snaps = (_catalog?.snapshots ?? const []).reversed.toList();
    final q = _searchCtrl.text.trim().toLowerCase();
    final isCompact = MediaQuery.sizeOf(context).width < 760;

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: widget.isWide ? 24 : 12,
        vertical: 14,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Cabecera a pantalla completa con botón Volver y Restaurar todo
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: _restoring ? null : widget.onBack,
                icon: const Icon(Icons.arrow_back_rounded, size: 18),
                label: const Text('Volver'),
              ),
              const SizedBox(width: 12),
              const Icon(Icons.restore_rounded, color: cucuBlue, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Restaurar · ${widget.plan.name}',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (_modeIndex == 0 && snaps.isNotEmpty) ...[
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: (_restoring || _selectedSnapshotId == null)
                      ? null
                      : () => _triggerRestore(snapshotId: _selectedSnapshotId!),
                  icon: const Icon(Icons.download_rounded, size: 17),
                  label: const Text('Restaurar todo'),
                ),
              ],
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChoiceChip(
                label: const Text('Por fecha de copia'),
                selected: _modeIndex == 0,
                onSelected: (_) {
                  setState(() => _modeIndex = 0);
                  if (_loadedSnapshot == null) _loadSelectedSnapshot();
                },
              ),
              ChoiceChip(
                label: const Text('Todos los archivos y borrados'),
                selected: _modeIndex == 1,
                onSelected: (_) {
                  setState(() => _modeIndex = 1);
                  if (_historicalFiles == null) _loadHistoricalFiles();
                },
              ),
              Text(
                _modeIndex == 0
                    ? 'Restaura archivos, carpetas o todo tal como estaba en una fecha concreta.'
                    : 'Muestra todos los archivos guardados alguna vez —incluidos los borrados— sin buscar por fecha.',
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (_modeIndex == 0 && snaps.isNotEmpty && !isCompact)
            Row(
              children: [
                Expanded(
                  flex: 5,
                  child: DropdownButtonFormField<String>(
                    initialValue: _selectedSnapshotId,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: 'Fecha de la copia',
                      isDense: true,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    items: [
                      for (final s in snaps)
                        DropdownMenuItem(
                          value: s.id,
                          child: Text(
                            '${formatShortTime(s.createdAt.toLocal())} · ${s.isFull ? 'FULL' : 'INC'} · ${s.totalFiles} archivos (${formatBytes(s.logicalBytes)})',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null && v != _selectedSnapshotId) {
                        setState(() => _selectedSnapshotId = v);
                        _loadSelectedSnapshot();
                      }
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 6,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      hintText: 'Filtrar carpetas o archivos por nombre o ruta…',
                      prefixIcon: const Icon(Icons.search_rounded, size: 19),
                      suffixIcon: q.isEmpty
                          ? null
                          : IconButton(
                              tooltip: 'Limpiar filtro',
                              icon: const Icon(Icons.close_rounded, size: 18),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() {});
                              },
                            ),
                      isDense: true,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ),
              ],
            )
          else ...[
            if (_modeIndex == 0 && snaps.isNotEmpty) ...[
              DropdownButtonFormField<String>(
                initialValue: _selectedSnapshotId,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: 'Fecha de la copia',
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
                items: [
                  for (final s in snaps)
                    DropdownMenuItem(
                      value: s.id,
                      child: Text(
                        '${formatShortTime(s.createdAt.toLocal())} · ${s.isFull ? 'FULL' : 'INC'} · ${s.totalFiles} archivos (${formatBytes(s.logicalBytes)})',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (v) {
                  if (v != null && v != _selectedSnapshotId) {
                    setState(() => _selectedSnapshotId = v);
                    _loadSelectedSnapshot();
                  }
                },
              ),
              const SizedBox(height: 8),
            ],
            TextField(
              controller: _searchCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'Filtrar carpetas o archivos por nombre o ruta…',
                prefixIcon: const Icon(Icons.search_rounded, size: 19),
                suffixIcon: q.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Limpiar filtro',
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() {});
                        },
                      ),
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ],
          if (_statusNote != null) ...[
            const SizedBox(height: 8),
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
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 90),
              child: SingleChildScrollView(
                child: Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
              ),
            ),
          ],
          const SizedBox(height: 10),
          Expanded(
            child: Material(
              color: scheme.surfaceContainerLow,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.35),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: _restoring
                    ? _buildRestoringProgress()
                    : _loading
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const CircularProgressIndicator(),
                                const SizedBox(height: 14),
                                Text(
                                  widget.plan.enableEncryption
                                      ? 'Descifrando y cargando el índice de la copia…'
                                      : 'Cargando carpetas y archivos de la copia…',
                                  style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ],
                            ),
                          )
                        : _modeIndex == 0
                            ? _buildSnapshotEntriesList(q)
                            : _buildHistoricalFilesList(q),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSnapshotEntriesList(String q) {
    final index = _snapshotIndex;
    if (index == null || (index.allFolders.isEmpty && index.allFiles.isEmpty)) {
      return const Center(child: Text('No hay carpetas ni archivos en este punto temporal.'));
    }

    if (q.isNotEmpty) {
      final matchingFolders = index.allFolders.where((f) => f.toLowerCase().contains(q)).toList();
      final matchingFiles =
          index.allFiles.where((e) => e.relativePath.toLowerCase().contains(q)).toList();
      final totalItems = matchingFolders.length + matchingFiles.length;
      if (totalItems == 0) {
        return const Center(child: Text('No hay carpetas ni archivos coincidentes en este punto temporal.'));
      }
      return ListView.separated(
        itemCount: totalItems,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (ctx, i) {
          if (i < matchingFolders.length) {
            final folderPath = matchingFolders[i];
            final node = index.nodeFor(folderPath);
            return _buildSnapshotFolderTile(
              folderPath: folderPath,
              displayName: folderPath,
              node: node,
              onOpen: () {
                _searchCtrl.clear();
                setState(() => _snapshotCurrentFolder = folderPath);
              },
            );
          }
          final e = matchingFiles[i - matchingFolders.length];
          return _buildSnapshotFileTile(e, showFullPath: true);
        },
      );
    }

    final currentNode = index.nodeFor(_snapshotCurrentFolder);
    final folders = currentNode.subfolders;
    final files = currentNode.files;
    final totalItems = folders.length + files.length;

    return Column(
      children: [
        _buildBreadcrumbBar(
          currentFolder: _snapshotCurrentFolder,
          onNavigate: (target) => setState(() => _snapshotCurrentFolder = target),
          onRestoreCurrentFolder: (_selectedSnapshotId == null || _snapshotCurrentFolder.isEmpty)
              ? null
              : () => _triggerRestore(
                    snapshotId: _selectedSnapshotId!,
                    onlyRelativePath: _snapshotCurrentFolder,
                    isFolder: true,
                  ),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: totalItems == 0
              ? const Center(child: Text('Esta carpeta está vacía en este punto temporal.'))
              : ListView.separated(
                  itemCount: totalItems,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (ctx, i) {
                    if (i < folders.length) {
                      final folderPath = folders[i];
                      final node = index.nodeFor(folderPath);
                      return _buildSnapshotFolderTile(
                        folderPath: folderPath,
                        displayName: p.posix.basename(folderPath),
                        node: node,
                        onOpen: () => setState(() => _snapshotCurrentFolder = folderPath),
                      );
                    }
                    final e = files[i - folders.length];
                    return _buildSnapshotFileTile(e, showFullPath: false);
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildSnapshotFolderTile({
    required String folderPath,
    required String displayName,
    required _SnapshotFolderNode node,
    required VoidCallback onOpen,
  }) {
    final subtitle = node.totalFiles == 0
        ? 'Carpeta vacía'
        : '${node.totalFiles} ${node.totalFiles == 1 ? 'archivo' : 'archivos'} · ${formatBytes(node.totalBytes)}';
    return ListTile(
      dense: true,
      onTap: onOpen,
      leading: const Icon(Icons.folder_rounded, size: 22, color: cucuBeak),
      title: Tooltip(
        message: folderPath,
        waitDuration: const Duration(milliseconds: 500),
        child: Text(
          displayName,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ),
      subtitle: Text(subtitle),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FilledButton.tonal(
            onPressed: _selectedSnapshotId == null
                ? null
                : () => _triggerRestore(
                      snapshotId: _selectedSnapshotId!,
                      onlyRelativePath: folderPath,
                      isFolder: true,
                    ),
            child: const Text('Restaurar carpeta'),
          ),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right_rounded, size: 18),
        ],
      ),
    );
  }

  Widget _buildSnapshotFileTile(SnapshotFileEntry e, {required bool showFullPath}) {
    return ListTile(
      dense: true,
      leading: const Icon(Icons.insert_drive_file_outlined, size: 20),
      title: Tooltip(
        message: e.relativePath,
        waitDuration: const Duration(milliseconds: 500),
        child: Text(
          showFullPath ? e.relativePath : p.posix.basename(e.relativePath),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      subtitle: Text('${formatBytes(e.size)} · ${e.chunks.length} extensiones'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            onPressed: () => _showFileVersionsSheet(e.relativePath),
            child: const Text('Versiones'),
          ),
          FilledButton.tonal(
            onPressed: () => _triggerRestore(
              snapshotId: _selectedSnapshotId!,
              onlyRelativePath: e.relativePath,
            ),
            child: const Text('Restaurar'),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoricalFilesList(String q) {
    final index = _historicalIndex;
    if (index == null || index.allFiles.isEmpty) {
      return const Center(child: Text('No hay archivos en el catálogo de versiones.'));
    }

    if (q.isNotEmpty) {
      final matchingFolders = index.allFolders.where((f) => f.toLowerCase().contains(q)).toList();
      final matchingFiles =
          index.allFiles.where((f) => f.relativePath.toLowerCase().contains(q)).toList();
      final totalItems = matchingFolders.length + matchingFiles.length;
      if (totalItems == 0) {
        return const Center(child: Text('No hay carpetas ni archivos coincidentes en el catálogo.'));
      }
      return ListView.separated(
        itemCount: totalItems,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (ctx, i) {
          if (i < matchingFolders.length) {
            final folderPath = matchingFolders[i];
            final node = index.nodeFor(folderPath);
            return _buildHistoricalFolderTile(
              folderPath: folderPath,
              displayName: folderPath,
              node: node,
              onOpen: () {
                _searchCtrl.clear();
                setState(() => _historicalCurrentFolder = folderPath);
              },
            );
          }
          final item = matchingFiles[i - matchingFolders.length];
          return _buildHistoricalFileTile(item, showFullPath: true);
        },
      );
    }

    final currentNode = index.nodeFor(_historicalCurrentFolder);
    final folders = currentNode.subfolders;
    final files = currentNode.files;
    final totalItems = folders.length + files.length;

    return Column(
      children: [
        _buildBreadcrumbBar(
          currentFolder: _historicalCurrentFolder,
          onNavigate: (target) => setState(() => _historicalCurrentFolder = target),
          onRestoreCurrentFolder: _historicalCurrentFolder.isEmpty
              ? null
              : () => _triggerHistoricalFolderRestore(_historicalCurrentFolder),
        ),
        const SizedBox(height: 6),
        Expanded(
          child: totalItems == 0
              ? const Center(child: Text('No hay archivos en esta carpeta del catálogo.'))
              : ListView.separated(
                  itemCount: totalItems,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (ctx, i) {
                    if (i < folders.length) {
                      final folderPath = folders[i];
                      final node = index.nodeFor(folderPath);
                      return _buildHistoricalFolderTile(
                        folderPath: folderPath,
                        displayName: p.posix.basename(folderPath),
                        node: node,
                        onOpen: () => setState(() => _historicalCurrentFolder = folderPath),
                      );
                    }
                    final item = files[i - folders.length];
                    return _buildHistoricalFileTile(item, showFullPath: false);
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildHistoricalFolderTile({
    required String folderPath,
    required String displayName,
    required _HistoricalFolderNode node,
    required VoidCallback onOpen,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final allDeleted = node.activeFiles == 0 && node.deletedFiles > 0;
    final String statusSummary;
    if (allDeleted) {
      statusSummary =
          '${node.deletedFiles} ${node.deletedFiles == 1 ? 'eliminado' : 'eliminados'} (recuperable)';
    } else if (node.deletedFiles > 0) {
      statusSummary = '${node.activeFiles} en el PC · ${node.deletedFiles} eliminados';
    } else {
      statusSummary = '${node.activeFiles} en el PC';
    }

    return ListTile(
      dense: true,
      onTap: onOpen,
      leading: Icon(
        allDeleted ? Icons.folder_delete_outlined : Icons.folder_rounded,
        size: 22,
        color: allDeleted ? scheme.error : cucuBeak,
      ),
      title: Tooltip(
        message: folderPath,
        waitDuration: const Duration(milliseconds: 500),
        child: Text(
          displayName,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
      ),
      subtitle: Text('${formatBytes(node.totalBytes)} · $statusSummary'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FilledButton.tonal(
            onPressed: () => _triggerHistoricalFolderRestore(folderPath),
            child: const Text('Restaurar carpeta'),
          ),
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right_rounded, size: 18),
        ],
      ),
    );
  }

  Widget _buildHistoricalFileTile(_HistoricalFileItem item, {required bool showFullPath}) {
    final scheme = Theme.of(context).colorScheme;
    final estado = item.deletedInLatest
        ? 'Eliminado del PC (recuperable)'
        : 'Presente en el PC';
    return ListTile(
      dense: true,
      leading: Icon(
        item.deletedInLatest ? Icons.restore_from_trash_rounded : Icons.check_circle_outline_rounded,
        size: 20,
        color: item.deletedInLatest ? scheme.error : const Color(0xFF22C55E),
      ),
      title: Tooltip(
        message: item.relativePath,
        waitDuration: const Duration(milliseconds: 500),
        child: Text(
          showFullPath ? item.relativePath : p.posix.basename(item.relativePath),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      subtitle: Text(
        '${formatBytes(item.latestVersion.size)} · ${item.versionCount} ${item.versionCount == 1 ? 'versión' : 'versiones'} · $estado',
      ),
      trailing: FilledButton.tonal(
        onPressed: () => _showFileVersionsSheet(item.relativePath),
        child: const Text('Ver versiones'),
      ),
    );
  }
}
