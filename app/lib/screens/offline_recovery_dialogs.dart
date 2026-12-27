// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 Robert Eduardo Murillo Orellana

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../offline_recovery.dart';
import '../theme.dart';
import '../widgets.dart';

/// Abre el asistente interactivo para descifrar una **Bóveda cifrada** desde una
/// carpeta local descargada manualmente de Google Drive o Google Takeout, sin usar
/// Google Drive API ni requerir conexión a Internet.
Future<void> showOfflineVaultRecoveryDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const _OfflineVaultRecoveryDialog(),
  );
}

/// Abre el asistente interactivo para restaurar **Backups de CucuDrive** (cifrados
/// con AES-256 o sin cifrar) desde una carpeta local descargada manualmente de
/// Google Drive o Google Takeout, sin usar Google Drive API.
Future<void> showOfflineBackupRecoveryDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const _OfflineBackupRecoveryDialog(),
  );
}

Future<void> _openLocalFolder(String folderPath) async {
  try {
    if (Platform.isLinux) {
      await Process.start('xdg-open', [folderPath], mode: ProcessStartMode.detached);
    }
  } catch (_) {}
}

String _formatDateTimeShort(DateTime dt) {
  final l = dt.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(l.day)}/${two(l.month)}/${l.year} ${two(l.hour)}:${two(l.minute)}';
}

Widget _offlineBanner(BuildContext context, {required String text}) {
  final scheme = Theme.of(context).colorScheme;
  const okGreen = Color(0xFF22C55E);
  return Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: okGreen.withValues(alpha: 0.10),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: okGreen.withValues(alpha: 0.35)),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Icon(Icons.verified_user_rounded, color: okGreen, size: 20),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurface),
          ),
        ),
      ],
    ),
  );
}

// =============================================================================
// 1. DIÁLOGO: RECUPERACIÓN OFFLINE DE BÓVEDA CIFRADA
// =============================================================================

class _OfflineVaultRecoveryDialog extends StatefulWidget {
  const _OfflineVaultRecoveryDialog();

  @override
  State<_OfflineVaultRecoveryDialog> createState() => _OfflineVaultRecoveryDialogState();
}

class _OfflineVaultRecoveryDialogState extends State<_OfflineVaultRecoveryDialog> {
  String? _selectedSourcePath;
  OfflineVaultInfo? _vaultInfo;
  bool _scanning = false;

  bool _useRecoveryKey = false;
  final _secretCtrl = TextEditingController();
  bool _obscureSecret = true;
  String? _destinationPath;

  bool _running = false;
  OfflineRecoveryProgress? _progress;
  OfflineVaultRecoveryResult? _result;
  String? _error;

  @override
  void dispose() {
    _secretCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickSourceDir() async {
    final picked = await FilePicker.getDirectoryPath(
      dialogTitle: 'Selecciona la carpeta descargada (CucuDrive Bóveda o Google Takeout)',
    );
    if (picked == null || picked.trim().isEmpty || !mounted) return;
    setState(() {
      _selectedSourcePath = picked.trim();
      _vaultInfo = null;
      _error = null;
      _result = null;
      _scanning = true;
    });
    try {
      final dir = Directory(picked.trim());
      final info = await OfflineVaultRecovery.discoverAndInspect(dir);
      if (!mounted) return;
      if (info == null) {
        final hasPartial = await OfflineVaultRecovery.hasPartialVaultParts(dir);
        if (!mounted) return;
        setState(() {
          _scanning = false;
          _error = hasPartial
              ? 'Esta carpeta parece una parte incompleta de una descarga dividida de Google Drive '
                  '(se detectaron archivos cifrados .cv, pero falta «cucuvault.json», normalmente en la parte -001.zip). '
                  'Descomprime todas las partes (-001, -002…) en la misma carpeta y selecciona esa carpeta padre.'
              : 'No se encontró «cucuvault.json» en esa carpeta ni en sus subcarpetas. '
                  'Asegúrate de descomprimir el archivo de Google Takeout o descargar la carpeta «CucuDrive Bóveda» completa.';
        });
      } else {
        setState(() {
          _scanning = false;
          _vaultInfo = info;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _scanning = false;
        _error = 'Error leyendo la carpeta de la Bóveda: $e';
      });
    }
  }

  Future<void> _pickDestinationDir() async {
    final picked = await FilePicker.getDirectoryPath(
      dialogTitle: 'Elige la carpeta de destino para los archivos descifrados',
    );
    if (picked == null || picked.trim().isEmpty || !mounted) return;
    setState(() {
      _destinationPath = picked.trim();
      _error = null;
    });
  }

  Future<void> _startRecovery() async {
    final info = _vaultInfo;
    final dest = _destinationPath;
    final secret = _secretCtrl.text;
    if (info == null || dest == null || secret.trim().isEmpty) return;

    setState(() {
      _running = true;
      _error = null;
      _result = null;
      _progress = const OfflineRecoveryProgress(
        phase: 'Iniciando descifrado offline…',
        processedFiles: 0,
        totalFiles: 0,
        processedBytes: 0,
        totalBytes: 0,
      );
    });

    try {
      final res = await OfflineVaultRecovery.recoverToDirectory(
        vaultInfo: info,
        destinationDir: Directory(dest),
        password: _useRecoveryKey ? null : secret,
        recoveryKey: _useRecoveryKey ? secret : null,
        onProgress: (prog) {
          if (mounted) {
            setState(() => _progress = prog);
          }
        },
      );
      if (!mounted) return;
      _secretCtrl.clear();
      setState(() {
        _running = false;
        _result = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    const okGreen = Color(0xFF22C55E);

    final canStart = !_running &&
        !_scanning &&
        _vaultInfo != null &&
        _destinationPath != null &&
        _secretCtrl.text.trim().isNotEmpty;

    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.enhanced_encryption_rounded, color: scheme.primary),
          const SizedBox(width: 10),
          const Expanded(child: Text('Recuperar Bóveda offline (sin Google API)')),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _offlineBanner(
                context,
                text:
                    'Descifra tus archivos 100 % en local sin usar la API de Google Drive ni Internet. '
                    'Solo necesitas la carpeta «CucuDrive Bóveda» descargada desde drive.google.com o Google Takeout '
                    'y tu contraseña (o clave de recuperación). Si Google dividió la descarga en varios ZIP (-001, -002…), '
                    'descomprímelos en la misma carpeta padre y selecciónala.',
              ),
              const SizedBox(height: 16),
              if (_result != null) ...[
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: okGreen.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: okGreen.withValues(alpha: 0.45)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.check_circle_rounded, color: okGreen),
                          const SizedBox(width: 8),
                          Text(
                            'Bóveda descifrada correctamente',
                            style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${_result!.decryptedFiles} archivos y ${_result!.decryptedFolders} carpetas '
                        '(${formatBytes(_result!.decryptedBytes)}) recuperados en:',
                        style: t.bodySmall,
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        _result!.destinationDir.path,
                        style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      if (_result!.warnings.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          'Avisos (${_result!.warnings.length}): ${_result!.warnings.first}',
                          style: t.bodySmall?.copyWith(color: cucuBeak),
                        ),
                      ],
                    ],
                  ),
                ),
              ] else ...[
                Text(
                  '1. Carpeta descargada (Drive web o Google Takeout)',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: Text(
                          _selectedSourcePath ?? 'Ninguna carpeta seleccionada',
                          style: t.bodySmall?.copyWith(
                            color: _selectedSourcePath == null
                                ? scheme.onSurfaceVariant
                                : scheme.onSurface,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: (_running || _scanning) ? null : _pickSourceDir,
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('Elegir'),
                    ),
                  ],
                ),
                if (_scanning) ...[
                  const SizedBox(height: 10),
                  const LinearProgressIndicator(),
                ],
                if (_vaultInfo != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer.withValues(alpha: 0.28),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: scheme.primary.withValues(alpha: 0.45)),
                    ),
                    child: Row(
                      children: [
                        Icon(Icons.check_circle_outline_rounded, color: scheme.primary, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Bóveda detectada: ${_vaultInfo!.encryptedFilesCount} archivos cifrados '
                            '(${formatBytes(_vaultInfo!.totalEncryptedBytes)}) · AES-256-GCM'
                            '${_vaultInfo!.mergedPartsCount > 1 ? ' · ${_vaultInfo!.mergedPartsCount} partes ZIP unificadas' : ''}',
                            style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Text(
                  '2. Contraseña o clave de recuperación',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('Contraseña'), icon: Icon(Icons.password_rounded, size: 16)),
                    ButtonSegment(value: true, label: Text('Clave de recuperación'), icon: Icon(Icons.key_rounded, size: 16)),
                  ],
                  selected: {_useRecoveryKey},
                  onSelectionChanged: _running
                      ? null
                      : (sel) => setState(() {
                            _useRecoveryKey = sel.first;
                            _error = null;
                          }),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _secretCtrl,
                  enabled: !_running,
                  obscureText: !_useRecoveryKey && _obscureSecret,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: _useRecoveryKey
                        ? 'Clave de recuperación (formato XXXX-XXXX-…)'
                        : 'Contraseña de la Bóveda',
                    border: const OutlineInputBorder(),
                    suffixIcon: _useRecoveryKey
                        ? null
                        : IconButton(
                            onPressed: () => setState(() => _obscureSecret = !_obscureSecret),
                            icon: Icon(
                              _obscureSecret
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                            ),
                          ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  '3. Carpeta de destino (archivos descifrados)',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: Text(
                          _destinationPath ?? 'Elige dónde guardar los archivos recuperados',
                          style: t.bodySmall?.copyWith(
                            color: _destinationPath == null
                                ? scheme.onSurfaceVariant
                                : scheme.onSurface,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: _running ? null : _pickDestinationDir,
                      icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                      label: const Text('Destino'),
                    ),
                  ],
                ),
                if (_running && _progress != null) ...[
                  const SizedBox(height: 16),
                  Text(_progress!.phase, style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: _progress!.totalFiles > 0 ? _progress!.fraction : null,
                  ),
                  if (_progress!.currentItem != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      '${_progress!.processedFiles}/${_progress!.totalFiles} · ${_progress!.currentItem}',
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.error.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: scheme.error.withValues(alpha: 0.45)),
                  ),
                  child: Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (_result != null) ...[
          if (Platform.isLinux)
            OutlinedButton.icon(
              onPressed: () => _openLocalFolder(_result!.destinationDir.path),
              icon: const Icon(Icons.folder_open_rounded, size: 18),
              label: const Text('Abrir carpeta'),
            ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cerrar'),
          ),
        ] else ...[
          TextButton(
            onPressed: _running ? null : () => Navigator.of(context).pop(),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: canStart ? _startRecovery : null,
            icon: const Icon(Icons.lock_open_rounded, size: 18),
            label: Text(_running ? 'Descifrando…' : 'Descifrar offline'),
          ),
        ],
      ],
    );
  }
}

// =============================================================================
// 2. DIÁLOGO: RECUPERACIÓN OFFLINE DE BACKUPS (AES-256 Y SIN CIFRAR)
// =============================================================================

class _OfflineBackupRecoveryDialog extends StatefulWidget {
  const _OfflineBackupRecoveryDialog();

  @override
  State<_OfflineBackupRecoveryDialog> createState() => _OfflineBackupRecoveryDialogState();
}

class _OfflineBackupRecoveryDialogState extends State<_OfflineBackupRecoveryDialog> {
  String? _selectedSourcePath;
  List<OfflineBackupPlanInfo> _plans = const [];
  OfflineBackupPlanInfo? _selectedPlan;
  String? _selectedSnapshotId;
  bool _scanning = false;

  final _passwordCtrl = TextEditingController();
  bool _obscurePassword = true;
  String? _destinationPath;

  bool _running = false;
  OfflineRecoveryProgress? _progress;
  OfflineBackupRecoveryResult? _result;
  String? _error;

  @override
  void dispose() {
    _passwordCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickSourceDir() async {
    final picked = await FilePicker.getDirectoryPath(
      dialogTitle: 'Selecciona la carpeta descargada (CucuDrive Backups o Google Takeout)',
    );
    if (picked == null || picked.trim().isEmpty || !mounted) return;
    setState(() {
      _selectedSourcePath = picked.trim();
      _plans = const [];
      _selectedPlan = null;
      _selectedSnapshotId = null;
      _error = null;
      _result = null;
      _scanning = true;
    });
    try {
      final dir = Directory(picked.trim());
      final found = await OfflineBackupRecovery.discoverPlans(dir);
      if (!mounted) return;
      if (found.isEmpty) {
        final hasPartial = await OfflineBackupRecovery.hasPartialBackupParts(dir);
        if (!mounted) return;
        setState(() {
          _scanning = false;
          _error = hasPartial
              ? 'Esta carpeta parece una parte incompleta de una descarga dividida de Google Drive '
                  '(por ejemplo -002.zip): se encontraron archivos de backup (packs, snapshots o versions.idx), '
                  'pero falta «catalog.json.gz» (normalmente en la parte -001.zip). '
                  'Descomprime todas las partes (-001, -002…) en la misma carpeta y selecciona esa carpeta padre.'
              : 'No se encontraron planes de backup («catalog.json.gz») en esa carpeta ni en sus subcarpetas. '
                  'Asegúrate de descomprimir el archivo de Google Takeout o descargar la carpeta «CucuDrive Backups» completa.';
        });
      } else {
        final first = found.first;
        final snaps = first.restorableSnapshots;
        setState(() {
          _scanning = false;
          _plans = found;
          _selectedPlan = first;
          _selectedSnapshotId = snaps.isNotEmpty ? snaps.first.id : null;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _scanning = false;
        _error = 'Error explorando los backups locales: $e';
      });
    }
  }

  Future<void> _pickDestinationDir() async {
    final picked = await FilePicker.getDirectoryPath(
      dialogTitle: 'Elige la carpeta de destino para restaurar el backup',
    );
    if (picked == null || picked.trim().isEmpty || !mounted) return;
    setState(() {
      _destinationPath = picked.trim();
      _error = null;
    });
  }

  Future<void> _startRestore() async {
    final plan = _selectedPlan;
    final snapId = _selectedSnapshotId;
    final dest = _destinationPath;
    if (plan == null || snapId == null || dest == null) return;

    setState(() {
      _running = true;
      _error = null;
      _result = null;
      _progress = const OfflineRecoveryProgress(
        phase: 'Iniciando restauración offline…',
        processedFiles: 0,
        totalFiles: 0,
        processedBytes: 0,
        totalBytes: 0,
      );
    });

    try {
      final res = await OfflineBackupRecovery.restoreSnapshot(
        planInfo: plan,
        snapshotId: snapId,
        destinationDir: Directory(dest),
        password: plan.encrypted ? _passwordCtrl.text : null,
        onProgress: (prog) {
          if (mounted) {
            setState(() => _progress = prog);
          }
        },
      );
      if (!mounted) return;
      _passwordCtrl.clear();
      setState(() {
        _running = false;
        _result = res;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    const okGreen = Color(0xFF22C55E);

    final plan = _selectedPlan;
    final needsPassword = plan != null && plan.encrypted;
    final canStart = !_running &&
        !_scanning &&
        plan != null &&
        _selectedSnapshotId != null &&
        _destinationPath != null &&
        (!needsPassword || _passwordCtrl.text.isNotEmpty);

    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.restore_page_rounded, color: scheme.primary),
          const SizedBox(width: 10),
          const Expanded(child: Text('Restaurar backup offline (sin Google API)')),
        ],
      ),
      content: SizedBox(
        width: 580,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _offlineBanner(
                context,
                text:
                    'Restaura y descifra cualquier plan de backup 100 % en local sin usar Google Drive API. '
                    'Puedes descargar toda la carpeta «CucuDrive Backups» o solo la carpeta de un plan concreto dentro de ella '
                    '(p. ej. «plan_…») desde drive.google.com o Google Takeout. Si Google dividió la descarga en varios ZIP '
                    '(-001, -002…), descomprímelos en la misma carpeta padre y selecciónala.',
              ),
              const SizedBox(height: 16),
              if (_result != null) ...[
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: okGreen.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: okGreen.withValues(alpha: 0.45)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.check_circle_rounded, color: okGreen),
                          const SizedBox(width: 8),
                          Text(
                            'Backup «${_result!.planName}» restaurado',
                            style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${_result!.restoredFiles} archivos y ${_result!.restoredFolders} carpetas '
                        '(${formatBytes(_result!.restoredBytes)}) restaurados con verificación SHA-256 en:',
                        style: t.bodySmall,
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        _result!.destinationDir.path,
                        style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
              ] else ...[
                Text(
                  '1. Carpeta descargada (CucuDrive Backups, un plan concreto o Takeout)',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: Text(
                          _selectedSourcePath ?? 'Ninguna carpeta seleccionada',
                          style: t.bodySmall?.copyWith(
                            color: _selectedSourcePath == null
                                ? scheme.onSurfaceVariant
                                : scheme.onSurface,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: (_running || _scanning) ? null : _pickSourceDir,
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('Elegir'),
                    ),
                  ],
                ),
                if (_scanning) ...[
                  const SizedBox(height: 10),
                  const LinearProgressIndicator(),
                ],
                if (_plans.isNotEmpty && plan != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    '2. Plan y punto temporal detectados (${_plans.length})',
                    style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<OfflineBackupPlanInfo>(
                    initialValue: plan,
                    decoration: const InputDecoration(
                      labelText: 'Plan de backup',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final pInfo in _plans)
                        DropdownMenuItem(
                          value: pInfo,
                          child: Text(
                            '${pInfo.planName} (${pInfo.deviceName}) · '
                            '${pInfo.encrypted ? 'AES-256' : 'Sin cifrar'}'
                            '${pInfo.mergedPartsCount > 1 ? ' · ${pInfo.mergedPartsCount} partes' : ''}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _running
                        ? null
                        : (val) {
                            if (val == null) return;
                            final snaps = val.restorableSnapshots;
                            setState(() {
                              _selectedPlan = val;
                              _selectedSnapshotId = snaps.isNotEmpty ? snaps.first.id : null;
                              _error = null;
                            });
                          },
                  ),
                  const SizedBox(height: 10),
                  if (plan.restorableSnapshots.isEmpty)
                    Text(
                      'No se encontraron archivos .snap en la subcarpeta snapshots/ de este plan.',
                      style: t.bodySmall?.copyWith(color: scheme.error),
                    )
                  else
                    DropdownButtonFormField<String>(
                      initialValue: _selectedSnapshotId,
                      decoration: const InputDecoration(
                        labelText: 'Punto temporal (snapshot)',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (final snap in plan.restorableSnapshots)
                          DropdownMenuItem(
                            value: snap.id,
                            child: Text(
                              '${_formatDateTimeShort(snap.createdAt)} · '
                              '${snap.totalFiles} archivos (${formatBytes(snap.logicalBytes)})',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: _running
                          ? null
                          : (val) => setState(() {
                                _selectedSnapshotId = val;
                                _error = null;
                              }),
                    ),
                  if (plan.missingPackIds.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Aviso: faltan ${plan.missingPackIds.length} archivo(s) .cucupack en packs/. '
                      'Si Google Drive dividió la descarga en varios ZIP (-001, -002…), descomprime todas las partes en la misma carpeta.',
                      style: t.bodySmall?.copyWith(color: cucuBeak),
                    ),
                  ],
                  if (needsPassword) ...[
                    const SizedBox(height: 14),
                    TextField(
                      controller: _passwordCtrl,
                      enabled: !_running,
                      obscureText: _obscurePassword,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        labelText: 'Contraseña de cifrado AES-256 del plan',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                          icon: Icon(
                            _obscurePassword
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Text(
                    '3. Carpeta de destino',
                    style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: scheme.outlineVariant),
                          ),
                          child: Text(
                            _destinationPath ?? 'Elige dónde restaurar los archivos',
                            style: t.bodySmall?.copyWith(
                              color: _destinationPath == null
                                  ? scheme.onSurfaceVariant
                                  : scheme.onSurface,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: _running ? null : _pickDestinationDir,
                        icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                        label: const Text('Destino'),
                      ),
                    ],
                  ),
                ],
                if (_running && _progress != null) ...[
                  const SizedBox(height: 16),
                  Text(_progress!.phase, style: t.bodySmall?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: _progress!.totalFiles > 0 ? _progress!.fraction : null,
                  ),
                  if (_progress!.currentItem != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      '${_progress!.processedFiles}/${_progress!.totalFiles} · ${_progress!.currentItem}',
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.error.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: scheme.error.withValues(alpha: 0.45)),
                  ),
                  child: Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (_result != null) ...[
          if (Platform.isLinux)
            OutlinedButton.icon(
              onPressed: () => _openLocalFolder(_result!.destinationDir.path),
              icon: const Icon(Icons.folder_open_rounded, size: 18),
              label: const Text('Abrir carpeta'),
            ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cerrar'),
          ),
        ] else ...[
          TextButton(
            onPressed: _running ? null : () => Navigator.of(context).pop(),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            onPressed: canStart ? _startRestore : null,
            icon: const Icon(Icons.restore_rounded, size: 18),
            label: Text(_running ? 'Restaurando…' : 'Restaurar offline'),
          ),
        ],
      ],
    );
  }
}
