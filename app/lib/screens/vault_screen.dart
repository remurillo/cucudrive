import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../vault/vault_crypto.dart';
import '../vault/vault_engine.dart';
import '../widgets.dart';
import 'offline_recovery_dialogs.dart';

/// Pestaña **Bóveda** (cifrado zero-knowledge de nombres y contenidos en cliente).
/// Permite elegir en cada PC entre **Unidad virtual** (sin copia en claro en SSD al bloquear)
/// o **Carpeta local sincronizada** (`~/CucuDrive Bóveda`, acceso offline a velocidad de SSD).
class VaultScreen extends StatefulWidget {
  const VaultScreen({
    super.key,
    required this.appState,
    required this.vaultEngine,
    required this.isWide,
    this.onOpenAccount,
    this.isAndroidOverride,
  });

  final AppState appState;
  final VaultEngine vaultEngine;
  final bool isWide;
  final VoidCallback? onOpenAccount;
  final bool? isAndroidOverride;

  @override
  State<VaultScreen> createState() => _VaultScreenState();
}

class _VaultScreenState extends State<VaultScreen> {
  bool get _isAndroid => (widget.isAndroidOverride ?? Platform.isAndroid) || v.cloudOnly;
  final _pwCtrl = TextEditingController();
  final _pwConfirmCtrl = TextEditingController();
  bool _obscurePw = true;
  bool _busy = false;
  bool _rememberKeyringDraft = false;
  VaultAccessMode _draftMode = VaultAccessMode.virtualDrive;
  String? _draftLocalPath;
  String? _inlineError;

  bool _wasUnlocked = false;

  VaultEngine get v => widget.vaultEngine;
  AppState get s => widget.appState;

  @override
  void initState() {
    super.initState();
    _draftMode = v.mode;
    _draftLocalPath = v.localVaultPath;
    _rememberKeyringDraft = v.rememberInKeyring;
    _wasUnlocked = v.isUnlocked;
    v.addListener(_onVaultChanged);

    if (s.connectionMode != ConnectionMode.unconfigured && !v.hasCheckedRemote && !v.isCheckingRemote) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !v.hasCheckedRemote && !v.isCheckingRemote) {
          unawaited(v.checkRemoteStatus());
        }
      });
    }
  }

  @override
  void dispose() {
    v.removeListener(_onVaultChanged);
    _pwCtrl.dispose();
    _pwConfirmCtrl.dispose();
    super.dispose();
  }

  void _onVaultChanged() {
    if (!mounted) return;
    if (v.isUnlocked && !_wasUnlocked) {
      _wasUnlocked = true;
    } else if (!v.isUnlocked && _wasUnlocked) {
      _wasUnlocked = false;
    }
    setState(() {});
  }

  Future<void> _openVaultExplorerModal() async {
    if (!v.isUnlocked) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820, maxHeight: 620),
          child: _VaultExplorerView(
            vaultEngine: v,
            onClose: () => Navigator.of(ctx).pop(),
          ),
        ),
      ),
    );
  }

  Future<void> _pickLocalVaultFolder() async {
    final picked = await FilePicker.getDirectoryPath(
      dialogTitle: 'Elige carpeta local para CucuDrive Bóveda',
      initialDirectory: _draftLocalPath ?? v.localVaultPath,
    );
    if (picked != null && picked.trim().isNotEmpty && mounted) {
      setState(() => _draftLocalPath = picked.trim());
    }
  }

  Future<void> _handleCreateVault() async {
    final pw = _pwCtrl.text;
    final confirm = _pwConfirmCtrl.text;
    if (pw.length < 6) {
      setState(() => _inlineError = 'La contraseña debe tener al menos 6 caracteres.');
      return;
    }
    if (pw != confirm) {
      setState(() => _inlineError = 'Las contraseñas no coinciden.');
      return;
    }
    setState(() {
      _busy = true;
      _inlineError = null;
    });
    try {
      final recoveryKey = await v.createVault(
        password: pw,
        mode: _isAndroid ? VaultAccessMode.cloudOnDemand : _draftMode,
        localVaultPath: _isAndroid ? null : _draftLocalPath,
        rememberInKeyring: !_isAndroid && _rememberKeyringDraft,
      );
      _pwCtrl.clear();
      _pwConfirmCtrl.clear();
      if (mounted) {
        await _showRecoveryKeyDialog(recoveryKey);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _inlineError = '$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _handleUnlock() async {
    final pw = _pwCtrl.text;
    if (pw.isEmpty) {
      setState(() => _inlineError = 'Introduce tu contraseña de la Bóveda.');
      return;
    }
    setState(() {
      _busy = true;
      _inlineError = null;
    });
    try {
      if (!_isAndroid &&
          (_draftMode != v.mode ||
              (_draftMode == VaultAccessMode.localSynced &&
                  _draftLocalPath != null &&
                  _draftLocalPath != v.localVaultPath))) {
        await v.setMode(_draftMode, customLocalPath: _draftLocalPath);
      }
      await v.unlockWithPassword(
        pw,
        rememberInKeyring: _isAndroid ? false : _rememberKeyringDraft,
      );
      _pwCtrl.clear();
    } catch (e) {
      if (mounted) {
        setState(() => _inlineError = '$e');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _showRecoveryKeyDialog(String recoveryKey) async {
    var acknowledged = false;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.key_rounded, color: cucuBeak),
              SizedBox(width: 10),
              Expanded(child: Text('Guarda tu clave de recuperación')),
            ],
          ),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Esta Bóveda usa cifrado de extremo a extremo (zero-knowledge). '
                  'Si olvidas tu contraseña, esta clave es la ÚNICA forma de recuperar tus archivos. '
                  'No se volverá a mostrar.',
                ),
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Theme.of(ctx).colorScheme.outlineVariant),
                  ),
                  child: SelectableText(
                    recoveryKey,
                    style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.1,
                        ),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: recoveryKey));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Clave de recuperación copiada al portapapeles')),
                        );
                      },
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      label: const Text('Copiar clave'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final content =
                            'CucuDrive Bóveda — Clave de recuperación\n'
                            'Guarda este archivo en un lugar seguro y privado.\n\n'
                            'Clave: $recoveryKey\n';
                        final saveUri = await FilePicker.saveFile(
                          dialogTitle: 'Guardar clave de recuperación de CucuDrive Bóveda',
                          fileName: 'cucudrive-boveda-recuperacion.txt',
                          bytes: Uint8List.fromList(utf8.encode(content)),
                        );
                        if (saveUri != null) {
                          final savePath = saveUri.scheme == 'file' ? saveUri.toFilePath() : saveUri.toString();
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Guardada en $savePath')),
                            );
                          }
                        }
                      },
                      icon: const Icon(Icons.save_alt_rounded, size: 18),
                      label: const Text('Guardar en .txt'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: acknowledged,
                  onChanged: (val) => setDlgState(() => acknowledged = val ?? false),
                  title: const Text(
                    'He guardado mi clave de recuperación en un lugar seguro',
                    style: TextStyle(fontSize: 13),
                  ),
                  controlAffinity: ListTileControlAffinity.leading,
                ),
              ],
            ),
          ),
          actions: [
            FilledButton(
              onPressed: acknowledged ? () => Navigator.of(ctx).pop() : null,
              child: const Text('Continuar'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showRecoveryUnlockDialog() async {
    final recCtrl = TextEditingController();
    String? err;
    var working = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: const Text('Desbloquear con clave de recuperación'),
          content: SizedBox(
            width: 440,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Introduce la clave de recuperación de 32 caracteres (con o sin guiones). '
                  'Después podrás establecer una nueva contraseña sin re-cifrar tus archivos.',
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: recCtrl,
                  autofocus: true,
                  decoration: const InputDecoration(
                    labelText: 'Clave de recuperación',
                    hintText: 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (err != null) ...[
                  const SizedBox(height: 8),
                  Text(err!, style: TextStyle(color: Theme.of(ctx).colorScheme.error, fontSize: 12)),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: working ? null : () => Navigator.of(ctx).pop(),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: working
                  ? null
                  : () async {
                      setDlgState(() {
                        working = true;
                        err = null;
                      });
                      try {
                        await v.unlockWithRecoveryKey(recCtrl.text);
                        if (ctx.mounted) Navigator.of(ctx).pop();
                        if (mounted) {
                          unawaited(_showChangePasswordDialog(afterRecovery: true));
                        }
                      } catch (e) {
                        setDlgState(() {
                          working = false;
                          err = '$e';
                        });
                      }
                    },
              child: Text(working ? 'Verificando…' : 'Desbloquear'),
            ),
          ],
        ),
      ),
    );
    recCtrl.dispose();
  }

  Future<void> _showChangePasswordDialog({bool afterRecovery = false}) async {
    final currentCtrl = TextEditingController();
    final newCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String? err;
    var working = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: Text(afterRecovery ? 'Establecer nueva contraseña' : 'Cambiar contraseña de la Bóveda'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Se actualiza únicamente la envoltura de la Master Key en Google Drive '
                  '(no hace falta volver a subir ni re-cifrar ningún archivo).',
                ),
                const SizedBox(height: 12),
                if (!afterRecovery && !v.unlockedWithRecovery) ...[
                  TextField(
                    controller: currentCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'Contraseña actual',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                TextField(
                  controller: newCtrl,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Nueva contraseña (mín. 6 caracteres)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: confirmCtrl,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Confirmar nueva contraseña',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (err != null) ...[
                  const SizedBox(height: 8),
                  Text(err!, style: TextStyle(color: Theme.of(ctx).colorScheme.error, fontSize: 12)),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: working ? null : () => Navigator.of(ctx).pop(),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: working
                  ? null
                  : () async {
                      if (newCtrl.text.length < 6) {
                        setDlgState(() => err = 'La nueva contraseña debe tener al menos 6 caracteres.');
                        return;
                      }
                      if (newCtrl.text != confirmCtrl.text) {
                        setDlgState(() => err = 'Las contraseñas no coinciden.');
                        return;
                      }
                      setDlgState(() {
                        working = true;
                        err = null;
                      });
                      try {
                        await v.changePassword(
                          currentPassword: currentCtrl.text,
                          newPassword: newCtrl.text,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Contraseña de la Bóveda actualizada')),
                          );
                        }
                      } catch (e) {
                        setDlgState(() {
                          working = false;
                          err = '$e';
                        });
                      }
                    },
              child: Text(working ? 'Guardando…' : 'Guardar'),
            ),
          ],
        ),
      ),
    );
    currentCtrl.dispose();
    newCtrl.dispose();
    confirmCtrl.dispose();
  }

  Future<void> _handleSwitchMode(VaultAccessMode targetMode) async {
    if (targetMode == v.mode) return;
    if (targetMode == VaultAccessMode.virtualDrive && v.mode == VaultAccessMode.localSynced) {
      var deleteLocal = false;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlgState) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.cloud_circle_outlined, color: cucuBlue),
                SizedBox(width: 10),
                Expanded(child: Text('Cambiar a Unidad virtual cifrada')),
              ],
            ),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Al cambiar a este modo ocurrirá lo siguiente:',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '• La carpeta local (${v.localVaultPath}) quedará completamente desvinculada: a partir de ahora NO se sincronizará nada de lo que añadas, edites o borres en esa carpeta.\n'
                    '• La Bóveda se montará como unidad virtual «CucuDrive Bóveda» en Nautilus bajo demanda (cifrando y descifrando al vuelo).\n'
                    '• Tus archivos ya subidos a Google Drive se conservan intactos y seguirán disponibles desde la unidad virtual.\n'
                    '• Al bloquear la Bóveda, la unidad desaparece de Nautilus y no queda ninguna caché descifrada en el PC.',
                  ),
                  const SizedBox(height: 14),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    value: deleteLocal,
                    onChanged: (val) => setDlgState(() => deleteLocal = val ?? false),
                    title: Text(
                      'Sincronizar últimos cambios y eliminar la carpeta local (${v.localVaultPath})',
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    subtitle: const Text(
                      'Si la dejas desmarcada, la carpeta local se conservará en tu disco como copia independiente sin sincronizar.',
                      style: TextStyle(fontSize: 12),
                    ),
                    controlAffinity: ListTileControlAffinity.leading,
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
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Cambiar a Unidad virtual'),
              ),
            ],
          ),
        ),
      );
      if (confirmed != true) return;
      await v.setMode(
        VaultAccessMode.virtualDrive,
        deleteLocalPlaintextFolder: deleteLocal,
      );
    } else {
      var targetLocalPath = v.localVaultPath;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDlgState) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.folder_special_outlined, color: cucuBlue),
                SizedBox(width: 10),
                Expanded(child: Text('Cambiar a Carpeta local sincronizada')),
              ],
            ),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Al cambiar a este modo ocurrirá lo siguiente:',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    '• Se desmontará la unidad virtual de Nautilus.\n'
                    '• Los archivos de tu Bóveda se descargarán y descifrarán en tu PC para trabajar sin conexión.\n'
                    '• Cualquier cambio en esa carpeta se cifrará y sincronizará automáticamente con Google Drive mientras la Bóveda esté desbloqueada.\n'
                    '• Nota: los archivos quedarán en claro en tu disco local (en Google Drive siguen 100 % cifrados en nombres y contenidos).',
                  ),
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: Theme.of(ctx).colorScheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Theme.of(ctx).colorScheme.outlineVariant),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Carpeta local destino',
                                style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
                                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                                    ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                targetLocalPath,
                                style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: () async {
                            final picked = await FilePicker.getDirectoryPath(
                              dialogTitle: 'Elige carpeta local para CucuDrive Bóveda',
                              initialDirectory: targetLocalPath,
                            );
                            if (picked != null && picked.trim().isNotEmpty) {
                              setDlgState(() => targetLocalPath = picked.trim());
                            }
                          },
                          child: const Text('Cambiar'),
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
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Cambiar y sincronizar'),
              ),
            ],
          ),
        ),
      );
      if (confirmed != true) return;
      await v.setMode(
        VaultAccessMode.localSynced,
        customLocalPath: targetLocalPath,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    if (s.connectionMode == ConnectionMode.unconfigured) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: SectionCard(
              title: 'BÓVEDA CIFRADA',
              subtitle: 'Conecta tu cuenta de Google Drive para crear o desbloquear tu Bóveda',
              padding: const EdgeInsets.all(20),
              children: [
                const Text(
                  'La Bóveda cifrada protege tus archivos privados con cifrado zero-knowledge '
                  'AES-256-GCM (nombres y contenidos) antes de subirlos a Google Drive.',
                ),
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    spacing: 10,
                    runSpacing: 8,
                    alignment: WrapAlignment.end,
                    children: [
                      OutlinedButton.icon(
                        key: const Key('btn_vault_offline_recovery'),
                        onPressed: () => showOfflineVaultRecoveryDialog(context),
                        icon: const Icon(Icons.folder_zip_outlined, size: 18),
                        label: const Text('Recuperar offline (sin Google API)'),
                      ),
                      FilledButton.icon(
                        onPressed: widget.onOpenAccount,
                        icon: const Icon(Icons.cloud_outlined),
                        label: const Text('Ir a Cuenta Drive'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (v.isCheckingRemote && !v.hasCheckedRemote) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 14),
            Text('Comprobando Bóveda cifrada en Google Drive…'),
          ],
        ),
      );
    }

    if (!v.isUnlocked) {
      return SingleChildScrollView(
        padding: EdgeInsets.all(widget.isWide ? 24 : 14),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: v.hasRemoteVault
                ? _buildUnlockCard(context, scheme, t)
                : _buildCreateVaultCard(context, scheme, t),
          ),
        ),
      );
    }

    if (_isAndroid) {
      return _buildMobileUnlockedView(context, scheme, t);
    }

    return SingleChildScrollView(
      padding: EdgeInsets.symmetric(
        horizontal: widget.isWide ? 28 : 14,
        vertical: widget.isWide ? 24 : 14,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 880),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (v.unlockedWithRecovery) ...[
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: cucuBeak.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: cucuBeak.withValues(alpha: 0.45)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.key_rounded, color: cucuBeak),
                      const SizedBox(width: 12),
                      const Expanded(
                        child: Text(
                          'Has desbloqueado la Bóveda con tu clave de recuperación. Establece ahora una nueva contraseña.',
                        ),
                      ),
                      FilledButton.tonal(
                        onPressed: () => _showChangePasswordDialog(afterRecovery: true),
                        child: const Text('Nueva contraseña'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
              ],
              _buildUnlockedHeaderCard(context, scheme, t),
              const SizedBox(height: 24),
              _buildVaultSettingsCard(context, scheme, t),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildModeSelector(BuildContext context, {required ValueChanged<VaultAccessMode> onSelect}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    Widget optionCard({
      required VaultAccessMode mode,
      required IconData icon,
      required String title,
      required String badge,
      required String description,
    }) {
      final selected = _draftMode == mode;
      return InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => onSelect(mode),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: selected
                ? scheme.primaryContainer.withValues(alpha: 0.42)
                : scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? scheme.primary : scheme.outlineVariant,
              width: selected ? 1.6 : 1,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: selected ? scheme.primary : scheme.onSurfaceVariant),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(title, style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: selected
                                ? scheme.primary.withValues(alpha: 0.16)
                                : scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            badge,
                            style: t.labelSmall?.copyWith(
                              color: selected ? scheme.primary : scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      description,
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Icon(
                selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                color: selected ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        optionCard(
          mode: VaultAccessMode.virtualDrive,
          icon: Icons.cloud_circle_outlined,
          title: 'Unidad virtual cifrada',
          badge: 'Sin copia en SSD',
          description:
              'Al desbloquear se monta «CucuDrive Bóveda» en Nautilus. Al bloquear desaparece y no queda ningún archivo descifrado en tu disco.',
        ),
        const SizedBox(height: 10),
        optionCard(
          mode: VaultAccessMode.localSynced,
          icon: Icons.folder_special_outlined,
          title: 'Carpeta local sincronizada',
          badge: 'Offline + velocidad SSD',
          description:
              'Sincroniza bidireccionalmente una carpeta local en tu PC (cifrando nombres y contenidos al subir a Google Drive).',
        ),
        if (_draftMode == VaultAccessMode.localSynced) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Carpeta local: ${_draftLocalPath ?? v.localVaultPath}',
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _pickLocalVaultFolder,
                icon: const Icon(Icons.folder_open_rounded, size: 18),
                label: const Text('Elegir'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildCreateVaultCard(BuildContext context, ColorScheme scheme, TextTheme t) {
    return SectionCard(
      title: 'CREAR BÓVEDA CIFRADA',
      subtitle: 'Cifrado zero-knowledge AES-256-GCM de nombres y contenidos, separado de tu sincronización normal',
      padding: const EdgeInsets.all(20),
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: cucuBlue.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(14),
              ),
              child: const Icon(Icons.enhanced_encryption_rounded, color: cucuBlue, size: 28),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Tu espacio privado en Google Drive',
                    style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Se guarda aparte en «CucuDrive Bóveda». Ni Google ni nadie sin tu contraseña podrá ver los nombres ni el contenido de tus archivos.',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),
        if (!_isAndroid) ...[
          Text('1. Elige cómo quieres usar la Bóveda en este PC', style: t.labelLarge),
          const SizedBox(height: 8),
          _buildModeSelector(
            context,
            onSelect: (m) => setState(() => _draftMode = m),
          ),
          const SizedBox(height: 18),
          Text('2. Contraseña de la Bóveda', style: t.labelLarge),
        ] else ...[
          Text(
            'Acceso seguro bajo demanda: tus archivos se descifran en caché privada y se borran al bloquear.',
            style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 14),
          Text('Contraseña de la Bóveda', style: t.labelLarge),
        ],
        const SizedBox(height: 8),
        TextField(
          controller: _pwCtrl,
          obscureText: _obscurePw,
          decoration: InputDecoration(
            labelText: 'Contraseña (mínimo 6 caracteres)',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              onPressed: () => setState(() => _obscurePw = !_obscurePw),
              icon: Icon(_obscurePw ? Icons.visibility_outlined : Icons.visibility_off_outlined),
            ),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _pwConfirmCtrl,
          obscureText: _obscurePw,
          onSubmitted: (_) => _handleCreateVault(),
          decoration: const InputDecoration(
            labelText: 'Repite la contraseña',
            border: OutlineInputBorder(),
          ),
        ),
        if (v.canUseKeyring) ...[
          const SizedBox(height: 8),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _rememberKeyringDraft,
            onChanged: (val) => setState(() => _rememberKeyringDraft = val ?? false),
            title: const Text('Recordar clave en el llavero de Linux (opcional)'),
            subtitle: const Text(
              'Desactivado por defecto: te pedirá la contraseña cada vez que abras la Bóveda.',
              style: TextStyle(fontSize: 12),
            ),
            controlAffinity: ListTileControlAffinity.leading,
          ),
        ],
        if (_inlineError != null || v.lastError != null) ...[
          const SizedBox(height: 10),
          Text(
            _inlineError ?? v.lastError!,
            style: t.bodySmall?.copyWith(color: scheme.error),
          ),
        ],
        const SizedBox(height: 16),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 8,
          children: [
            TextButton.icon(
              key: const Key('btn_vault_offline_recovery'),
              onPressed: _busy ? null : () => showOfflineVaultRecoveryDialog(context),
              icon: const Icon(Icons.folder_zip_outlined, size: 18),
              label: const Text('Recuperar offline'),
            ),
            TextButton.icon(
              onPressed: _busy ? null : () => v.checkRemoteStatus(),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Comprobar de nuevo'),
            ),
            FilledButton.icon(
              onPressed: _busy ? null : _handleCreateVault,
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.lock_open_rounded),
              label: Text(_busy ? 'Creando Bóveda…' : 'Crear Bóveda cifrada'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildUnlockCard(BuildContext context, ColorScheme scheme, TextTheme t) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildSectionHeading(
          context,
          title: 'Desbloquear Bóveda',
          subtitle: 'Bóveda cifrada detectada en Google Drive («CucuDrive Bóveda»)',
        ),
        Container(
          padding: const EdgeInsets.all(22),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isDark
                  ? [
                      scheme.surfaceContainerHigh.withValues(alpha: 0.90),
                      scheme.surfaceContainerLow.withValues(alpha: 0.96),
                    ]
                  : [
                      scheme.surfaceContainerLowest,
                      scheme.surfaceContainerLow,
                    ],
            ),
            border: Border.all(
              color: scheme.primary.withValues(alpha: isDark ? 0.42 : 0.28),
              width: 1.1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _VaultSafeIcon(unlocked: false, size: 58, primaryColor: scheme.primary),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Bóveda bloqueada', style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                        const SizedBox(height: 2),
                        Text(
                          _isAndroid
                              ? 'Introduce tu contraseña para ver y gestionar tus archivos cifrados bajo demanda.'
                              : 'Introduce tu contraseña para descifrar tus archivos y elegir cómo acceder desde este PC.',
                          style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (!_isAndroid) ...[
                const SizedBox(height: 18),
                _buildModeSelector(
                  context,
                  onSelect: (m) => setState(() => _draftMode = m),
                ),
              ],
              const SizedBox(height: 16),
              TextField(
                controller: _pwCtrl,
                obscureText: _obscurePw,
                autofocus: true,
                onSubmitted: (_) => _handleUnlock(),
                decoration: InputDecoration(
                  labelText: 'Contraseña de la Bóveda',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    onPressed: () => setState(() => _obscurePw = !_obscurePw),
                    icon: Icon(_obscurePw ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  ),
                ),
              ),
              if (v.canUseKeyring) ...[
                const SizedBox(height: 6),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _rememberKeyringDraft,
                  onChanged: (val) => setState(() => _rememberKeyringDraft = val ?? false),
                  title: const Text('Recordar clave en el llavero de Linux'),
                  controlAffinity: ListTileControlAffinity.leading,
                ),
              ],
              if (_inlineError != null || v.lastError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _inlineError ?? v.lastError!,
                  style: t.bodySmall?.copyWith(color: scheme.error),
                ),
              ],
              const SizedBox(height: 14),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      TextButton.icon(
                        onPressed: _busy ? null : _showRecoveryUnlockDialog,
                        icon: const Icon(Icons.key_rounded, size: 18),
                        label: const Text('Usar clave de recuperación'),
                      ),
                      TextButton.icon(
                        key: const Key('btn_vault_offline_recovery'),
                        onPressed: _busy ? null : () => showOfflineVaultRecoveryDialog(context),
                        icon: const Icon(Icons.folder_zip_outlined, size: 18),
                        label: const Text('Recuperar offline'),
                      ),
                    ],
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    ),
                    onPressed: _busy ? null : _handleUnlock,
                    icon: _busy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.lock_open_rounded),
                    label: Text(_busy ? 'Desbloqueando…' : 'Desbloquear Bóveda'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _showMobileVaultOptionsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Seguridad de la Bóveda',
                  style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 14),
                Text(
                  'Bloqueo automático por inactividad',
                  style: Theme.of(ctx).textTheme.labelLarge,
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final mins in const [5, 15, 30, 0])
                      ChoiceChip(
                        label: Text(mins == 0 ? 'Nunca' : '$mins min'),
                        selected: v.autoLockMinutes == mins,
                        onSelected: (_) {
                          v.setAutoLockMinutes(mins);
                          setSheetState(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(ctx).pop();
                      unawaited(_showChangePasswordDialog());
                    },
                    icon: const Icon(Icons.password_rounded, size: 18),
                    label: const Text('Cambiar contraseña de la Bóveda'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMobileUnlockedView(BuildContext context, ColorScheme scheme, TextTheme t) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final lockRed = isDark ? const Color(0xFFB91C1C) : const Color(0xFFDC2626);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (v.unlockedWithRecovery)
          Container(
            margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: cucuBeak.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: cucuBeak.withValues(alpha: 0.45)),
            ),
            child: Row(
              children: [
                const Icon(Icons.key_rounded, color: cucuBeak, size: 20),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Desbloqueada por recuperación',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton(
                  onPressed: () => _showChangePasswordDialog(afterRecovery: true),
                  child: const Text('Nueva clave'),
                ),
              ],
            ),
          ),
        Container(
          margin: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            color: scheme.surfaceContainerLow,
            border: Border.all(color: scheme.primary.withValues(alpha: isDark ? 0.4 : 0.28)),
          ),
          child: Row(
            children: [
              _VaultSafeIcon(unlocked: true, size: 34, primaryColor: scheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Desbloqueada',
                      style: t.labelLarge?.copyWith(
                        color: const Color(0xFF22C55E),
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      '${v.cachedItemCount} archivo${v.cachedItemCount == 1 ? '' : 's'} · ${formatBytes(v.cachedTotalBytes)}',
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Seguridad de la Bóveda',
                onPressed: _showMobileVaultOptionsSheet,
                icon: const Icon(Icons.tune_rounded, size: 20),
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  shape: const StadiumBorder(),
                  backgroundColor: lockRed,
                  foregroundColor: Colors.white,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                ),
                onPressed: () => v.lock(),
                icon: const Icon(Icons.lock_rounded, size: 15),
                label: const Text('Bloquear'),
              ),
            ],
          ),
        ),
        Expanded(
          child: _VaultExplorerView(
            vaultEngine: v,
            isCompactMobile: true,
          ),
        ),
      ],
    );
  }

  Widget _buildSectionHeading(
    BuildContext context, {
    required String title,
    required String subtitle,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12, left: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: t.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.1,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildVaultPill(
    BuildContext context, {
    required IconData icon,
    required String label,
    required Color accentColor,
    bool neutral = false,
    bool spinning = false,
    String? tooltip,
    VoidCallback? onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fg = neutral ? scheme.onSurface : accentColor;
    final bg = neutral
        ? scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.55 : 0.7)
        : accentColor.withValues(alpha: isDark ? 0.14 : 0.10);
    final border = neutral
        ? scheme.outlineVariant.withValues(alpha: isDark ? 0.65 : 0.8)
        : accentColor.withValues(alpha: isDark ? 0.55 : 0.42);

    final content = Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (spinning)
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2, color: fg),
            )
          else
            Icon(icon, size: 15, color: fg),
          const SizedBox(width: 7),
          Text(
            label,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                ),
          ),
        ],
      ),
    );

    final interactive = onTap != null
        ? InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: onTap,
            child: content,
          )
        : content;

    if (tooltip != null && tooltip.isNotEmpty) {
      return Tooltip(message: tooltip, child: interactive);
    }
    return interactive;
  }

  Widget _buildUnlockedHeaderCard(BuildContext context, ColorScheme scheme, TextTheme t) {
    final isVirtual = v.mode == VaultAccessMode.virtualDrive;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isCompact = MediaQuery.sizeOf(context).width < 680;
    const okGreen = Color(0xFF22C55E);
    final lockRed = isDark ? const Color(0xFFB91C1C) : const Color(0xFFDC2626);

    final subtitle = isVirtual
        ? 'Unidad virtual montada (${v.virtualDavUrl ?? 'WebDAV'}) · Cero archivos en claro al bloquear'
        : 'Carpeta local sincronizada (${v.localVaultPath}) · Acceso offline + cifrado en Drive';

    final statusPills = Wrap(
      spacing: 10,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _buildVaultPill(
          context,
          icon: Icons.lock_open_rounded,
          label: 'Desbloqueada',
          accentColor: okGreen,
        ),
        _buildVaultPill(
          context,
          icon: isVirtual ? Icons.cloud_circle_outlined : Icons.folder_outlined,
          label: isVirtual ? 'Unidad virtual' : 'Carpeta local',
          accentColor: scheme.primary,
        ),
        _buildVaultPill(
          context,
          icon: Icons.description_outlined,
          label:
              '${v.cachedItemCount} archivo${v.cachedItemCount == 1 ? '' : 's'} · ${formatBytes(v.cachedTotalBytes)}',
          accentColor: scheme.onSurfaceVariant,
          neutral: true,
        ),
        if (!isVirtual)
          _buildVaultPill(
            context,
            icon: Icons.sync_rounded,
            label: v.isSyncing ? 'Sincronizando…' : 'Sincronizado',
            accentColor: v.isSyncing ? scheme.primary : okGreen,
            spinning: v.isSyncing,
            tooltip: v.isSyncing ? 'Sincronizando cambios de la Bóveda' : 'Pulsa para sincronizar ahora',
            onTap: v.isSyncing ? null : () => v.syncLocalNow(reason: 'Sincronización manual'),
          )
        else if (VaultCrypto.isNativeAccelerated)
          _buildVaultPill(
            context,
            icon: Icons.bolt_rounded,
            label: 'AES-256-GCM',
            accentColor: okGreen,
            tooltip: 'Cifrado acelerado por hardware (AES-NI)',
          ),
      ],
    );

    final actionButtons = Wrap(
      spacing: 12,
      runSpacing: 10,
      children: [
        FilledButton.icon(
          style: FilledButton.styleFrom(
            shape: const StadiumBorder(),
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
          ),
          onPressed: v.openInFileManager,
          icon: const Icon(Icons.folder_open_rounded, size: 18),
          label: Text(isVirtual ? 'Abrir unidad en Nautilus' : 'Abrir carpeta en Nautilus'),
        ),
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            shape: const StadiumBorder(),
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
            backgroundColor: scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.35 : 0.45),
            side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.75)),
          ),
          onPressed: _openVaultExplorerModal,
          icon: const Icon(Icons.list_alt_rounded, size: 18),
          label: const Text('Ver archivos'),
        ),
        FilledButton.icon(
          style: FilledButton.styleFrom(
            shape: const StadiumBorder(),
            backgroundColor: lockRed,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 13),
          ),
          onPressed: () => v.lock(),
          icon: const Icon(Icons.lock_rounded, size: 18),
          label: const Text('Bloquear Bóveda'),
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildSectionHeading(
          context,
          title: 'Bóveda cifrada activa',
          subtitle: subtitle,
        ),
        Container(
          padding: EdgeInsets.symmetric(
            horizontal: isCompact ? 16 : 24,
            vertical: isCompact ? 18 : 22,
          ),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isDark
                  ? [
                      scheme.surfaceContainerHigh.withValues(alpha: 0.92),
                      scheme.surfaceContainerLow.withValues(alpha: 0.96),
                    ]
                  : [
                      scheme.surfaceContainerLowest,
                      scheme.surfaceContainerLow,
                    ],
            ),
            border: Border.all(
              color: scheme.primary.withValues(alpha: isDark ? 0.46 : 0.32),
              width: 1.15,
            ),
            boxShadow: [
              BoxShadow(
                color: (isDark ? scheme.primary : Colors.black).withValues(alpha: isDark ? 0.14 : 0.05),
                blurRadius: isDark ? 24 : 14,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (isCompact)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(child: _VaultSafeIcon(unlocked: true, size: 68, primaryColor: scheme.primary)),
                    const SizedBox(height: 16),
                    statusPills,
                    const SizedBox(height: 16),
                    actionButtons,
                  ],
                )
              else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: _VaultSafeIcon(unlocked: true, size: 78, primaryColor: scheme.primary),
                    ),
                    Container(
                      width: 1,
                      height: 82,
                      margin: const EdgeInsets.symmetric(horizontal: 22),
                      color: scheme.outlineVariant.withValues(alpha: isDark ? 0.38 : 0.5),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          statusPills,
                          const SizedBox(height: 16),
                          actionButtons,
                        ],
                      ),
                    ),
                  ],
                ),
              if (v.lastError != null) ...[
                const SizedBox(height: 12),
                Text(v.lastError!, style: t.bodySmall?.copyWith(color: scheme.error)),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildVaultSettingsCard(BuildContext context, ColorScheme scheme, TextTheme t) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    Widget settingRow({
      required IconData icon,
      required String title,
      required String tooltip,
      required Widget trailing,
    }) {
      return Tooltip(
        message: tooltip,
        waitDuration: const Duration(milliseconds: 500),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          child: LayoutBuilder(
            builder: (ctx, constraints) {
              final narrow = constraints.maxWidth < 560;
              final leadingPart = Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 20, color: scheme.primary),
                  const SizedBox(width: 14),
                  Flexible(
                    child: Text(
                      title,
                      style: t.bodyLarge?.copyWith(fontWeight: FontWeight.w500),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              );
              if (narrow) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    leadingPart,
                    const SizedBox(height: 10),
                    Align(alignment: Alignment.centerRight, child: trailing),
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(child: leadingPart),
                  const SizedBox(width: 16),
                  trailing,
                ],
              );
            },
          ),
        ),
      );
    }

    Widget timeChip(int mins) {
      final selected = v.autoLockMinutes == mins;
      final label = mins == 0 ? 'Nunca' : '$mins min';
      return InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => v.setAutoLockMinutes(mins),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          decoration: BoxDecoration(
            color: selected
                ? scheme.primary.withValues(alpha: isDark ? 0.28 : 0.16)
                : scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.32 : 0.55),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected
                  ? scheme.primary.withValues(alpha: 0.7)
                  : scheme.outlineVariant.withValues(alpha: 0.6),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (selected) ...[
                Icon(Icons.check_rounded, size: 15, color: scheme.primary),
                const SizedBox(width: 5),
              ],
              Text(
                label,
                style: t.labelMedium?.copyWith(
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildSectionHeading(
          context,
          title: 'Opciones y seguridad de la bóveda',
          subtitle: 'Puedes cambiar de modo, ajustar el bloqueo automático o cambiar la contraseña sin re-cifrar',
        ),
        Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            color: scheme.surfaceContainerLow.withValues(alpha: isDark ? 0.85 : 1),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: isDark ? 0.45 : 0.7),
            ),
          ),
          child: Column(
            children: [
              settingRow(
                icon: Icons.swap_horiz_rounded,
                title: 'Modo de acceso en este PC',
                tooltip: v.mode == VaultAccessMode.virtualDrive
                    ? 'Unidad virtual montada en Nautilus (sin archivos en claro en disco)'
                    : 'Carpeta local sincronizada (${v.localVaultPath})',
                trailing: SegmentedButton<VaultAccessMode>(
                  style: ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    shape: WidgetStatePropertyAll(
                      RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
                    ),
                  ),
                  segments: const [
                    ButtonSegment(
                      value: VaultAccessMode.virtualDrive,
                      label: Text('Virtual'),
                      icon: Icon(Icons.cloud_circle_outlined, size: 16),
                    ),
                    ButtonSegment(
                      value: VaultAccessMode.localSynced,
                      label: Text('Carpeta local'),
                      icon: Icon(Icons.folder_special_outlined, size: 16),
                    ),
                  ],
                  selected: {v.mode},
                  onSelectionChanged: (sel) => _handleSwitchMode(sel.first),
                ),
              ),
              Divider(height: 1, indent: 20, endIndent: 20, color: scheme.outlineVariant.withValues(alpha: 0.32)),
              settingRow(
                icon: Icons.timer_outlined,
                title: 'Bloqueo automático por inactividad',
                tooltip: v.autoLockMinutes == 0
                    ? 'Solo se bloqueará al pulsar Bloquear o cerrar CucuDrive'
                    : 'Se bloquea automáticamente tras ${v.autoLockMinutes} minutos sin uso',
                trailing: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final mins in const [15, 30, 60, 0]) timeChip(mins),
                  ],
                ),
              ),
              if (v.canUseKeyring) ...[
                Divider(height: 1, indent: 20, endIndent: 20, color: scheme.outlineVariant.withValues(alpha: 0.32)),
                settingRow(
                  icon: Icons.vpn_key_outlined,
                  title: 'Recordar clave en el llavero de Linux',
                  tooltip:
                      'Desbloquea la Bóveda automáticamente al abrir CucuDrive; desactívalo para pedir siempre la contraseña',
                  trailing: Switch(
                    value: v.rememberInKeyring,
                    onChanged: (val) => v.setRememberInKeyring(val),
                  ),
                ),
              ],
              Divider(height: 1, indent: 20, endIndent: 20, color: scheme.outlineVariant.withValues(alpha: 0.32)),
              settingRow(
                icon: Icons.password_rounded,
                title: 'Contraseña de la Bóveda',
                tooltip: 'Cambia tu contraseña al instante sin re-cifrar ni volver a subir archivos',
                trailing: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  ),
                  onPressed: () => _showChangePasswordDialog(),
                  child: const Text('Cambiar contraseña'),
                ),
              ),
              Divider(height: 1, indent: 20, endIndent: 20, color: scheme.outlineVariant.withValues(alpha: 0.32)),
              settingRow(
                icon: Icons.folder_zip_outlined,
                title: 'Recuperación offline (sin Google API)',
                tooltip:
                    'Descifra una carpeta «CucuDrive Bóveda» descargada manualmente desde Google Drive o Google Takeout sin usar la API de Google',
                trailing: OutlinedButton(
                  key: const Key('btn_vault_offline_recovery'),
                  style: OutlinedButton.styleFrom(
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  ),
                  onPressed: () => showOfflineVaultRecoveryDialog(context),
                  child: const Text('Descifrar carpeta local'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Ilustración vectorial elegante de caja fuerte con resplandor suave adaptado al tema activo.
class _VaultSafeIcon extends StatelessWidget {
  const _VaultSafeIcon({
    required this.unlocked,
    required this.size,
    required this.primaryColor,
  });

  final bool unlocked;
  final double size;
  final Color primaryColor;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final accent = unlocked ? const Color(0xFF22C55E) : primaryColor;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _VaultSafePainter(accent: accent, isDark: isDark),
      ),
    );
  }
}

class _VaultSafePainter extends CustomPainter {
  const _VaultSafePainter({required this.accent, required this.isDark});

  final Color accent;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // Resplandor ambiental suave detrás y debajo de la caja fuerte
    final glowPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          accent.withValues(alpha: isDark ? 0.36 : 0.22),
          accent.withValues(alpha: isDark ? 0.10 : 0.04),
          accent.withValues(alpha: 0.0),
        ],
        stops: const [0.0, 0.55, 1.0],
      ).createShader(Rect.fromCircle(center: Offset(w * 0.5, h * 0.52), radius: w * 0.62));
    canvas.drawCircle(Offset(w * 0.5, h * 0.52), w * 0.62, glowPaint);

    final bottomGlow = Paint()
      ..color = accent.withValues(alpha: isDark ? 0.48 : 0.24)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 7);
    canvas.drawOval(
      Rect.fromCenter(center: Offset(w * 0.5, h * 0.90), width: w * 0.64, height: h * 0.11),
      bottomGlow,
    );

    // Patitas de la caja fuerte
    final footPaint = Paint()..color = accent.withValues(alpha: isDark ? 0.85 : 0.78);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.20, h * 0.82, w * 0.13, h * 0.09),
        Radius.circular(w * 0.03),
      ),
      footPaint,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(w * 0.67, h * 0.82, w * 0.13, h * 0.09),
        Radius.circular(w * 0.03),
      ),
      footPaint,
    );

    // Cuerpo exterior redondeado
    final bodyRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(w * 0.12, h * 0.12, w * 0.76, h * 0.72),
      Radius.circular(w * 0.14),
    );
    final bodyFill = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: isDark
            ? [accent.withValues(alpha: 0.30), accent.withValues(alpha: 0.12)]
            : [accent.withValues(alpha: 0.18), accent.withValues(alpha: 0.07)],
      ).createShader(bodyRect.outerRect);
    canvas.drawRRect(bodyRect, bodyFill);

    final strokePaint = Paint()
      ..color = accent.withValues(alpha: isDark ? 0.92 : 0.85)
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 0.042;
    canvas.drawRRect(bodyRect, strokePaint);

    // Marco interior de la puerta
    final doorRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(w * 0.21, h * 0.21, w * 0.58, h * 0.54),
      Radius.circular(w * 0.08),
    );
    canvas.drawRRect(
      doorRect,
      Paint()
        ..color = accent.withValues(alpha: isDark ? 0.55 : 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = w * 0.024,
    );

    // Bisagras a la izquierda
    final hingePaint = Paint()
      ..color = accent.withValues(alpha: isDark ? 0.92 : 0.82)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = w * 0.042;
    canvas.drawLine(Offset(w * 0.19, h * 0.31), Offset(w * 0.19, h * 0.40), hingePaint);
    canvas.drawLine(Offset(w * 0.19, h * 0.56), Offset(w * 0.19, h * 0.65), hingePaint);

    // Dial / rueda de combinación central
    final center = Offset(w * 0.51, h * 0.48);
    final dialRadius = w * 0.16;
    canvas.drawCircle(
      center,
      dialRadius,
      Paint()
        ..color = accent.withValues(alpha: isDark ? 0.22 : 0.14)
        ..style = PaintingStyle.fill,
    );
    canvas.drawCircle(
      center,
      dialRadius,
      Paint()
        ..color = accent.withValues(alpha: isDark ? 0.95 : 0.88)
        ..style = PaintingStyle.stroke
        ..strokeWidth = w * 0.036,
    );

    // Radios / muescas del dial
    final spokePaint = Paint()
      ..color = accent.withValues(alpha: isDark ? 0.95 : 0.88)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = w * 0.026;
    for (var i = 0; i < 4; i++) {
      final angle = i * math.pi / 2 + math.pi / 4;
      final p1 = Offset(
        center.dx + math.cos(angle) * (dialRadius * 0.36),
        center.dy + math.sin(angle) * (dialRadius * 0.36),
      );
      final p2 = Offset(
        center.dx + math.cos(angle) * (dialRadius * 0.88),
        center.dy + math.sin(angle) * (dialRadius * 0.88),
      );
      canvas.drawLine(p1, p2, spokePaint);
    }

    // Centro del dial
    canvas.drawCircle(
      center,
      dialRadius * 0.28,
      Paint()..color = accent.withValues(alpha: isDark ? 0.96 : 0.9),
    );
  }

  @override
  bool shouldRepaint(covariant _VaultSafePainter oldDelegate) =>
      oldDelegate.accent != accent || oldDelegate.isDark != isDark;
}

/// Explorador virtualizado reutilizable de la Bóveda cifrada:
/// - En PC se abre bajo demanda en un diálogo modal (para no recargar el panel ni competir con Nautilus).
/// - Preparado para incrustarse directamente a pantalla completa en la futura versión móvil (Android).
class _VaultExplorerView extends StatefulWidget {
  const _VaultExplorerView({
    required this.vaultEngine,
    this.onClose,
    this.isCompactMobile = false,
  });

  final VaultEngine vaultEngine;
  final VoidCallback? onClose;
  final bool isCompactMobile;

  @override
  State<_VaultExplorerView> createState() => _VaultExplorerViewState();
}

class _VaultExplorerViewState extends State<_VaultExplorerView> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _currentFolder = '';
  List<RemoteDriveItem> _items = const [];
  final Set<String> _selectedRelPaths = <String>{};
  bool _loading = true;
  bool _bulkBusy = false;
  String? _error;

  VaultEngine get v => widget.vaultEngine;
  bool get _isSelecting => _selectedRelPaths.isNotEmpty;

  void _toggleSelect(String relPath) {
    setState(() {
      if (_selectedRelPaths.contains(relPath)) {
        _selectedRelPaths.remove(relPath);
      } else {
        _selectedRelPaths.add(relPath);
      }
    });
  }

  void _clearSelection() {
    if (_selectedRelPaths.isEmpty) return;
    setState(_selectedRelPaths.clear);
  }

  void _toggleSelectAll(List<RemoteDriveItem> visible) {
    if (visible.isEmpty) return;
    final allSelected = visible.every((e) => _selectedRelPaths.contains(e.relativePath));
    setState(() {
      if (allSelected) {
        _selectedRelPaths.clear();
      } else {
        for (final item in visible) {
          _selectedRelPaths.add(item.relativePath);
        }
      }
    });
  }

  List<RemoteDriveItem> _selectedItemsFrom(List<RemoteDriveItem> visible) {
    final byPath = {for (final i in _items) i.relativePath: i};
    for (final i in visible) {
      byPath[i.relativePath] = i;
    }
    return _selectedRelPaths
        .map((p) => byPath[p])
        .whereType<RemoteDriveItem>()
        .toList();
  }

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!v.isUnlocked) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await v.browseFolder(_currentFolder);
      if (mounted) {
        setState(() {
          _items = list;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  void _navigate(String path) {
    _searchCtrl.clear();
    setState(() {
      _currentFolder = path;
      _selectedRelPaths.clear();
    });
    unawaited(_load());
  }

  void _goUp() {
    if (_currentFolder.isEmpty) return;
    final idx = _currentFolder.lastIndexOf('/');
    _navigate(idx <= 0 ? '' : _currentFolder.substring(0, idx));
  }

  Future<void> _uploadFiles() async {
    final picked = await FilePicker.pickFiles();
    if (picked.isEmpty) return;
    final files = picked
        .where((f) => f.path != null && f.path!.isNotEmpty)
        .map((f) => File(f.path!))
        .toList();
    if (files.isEmpty) return;
    try {
      await v.uploadFilesToVault(files, targetFolder: _currentFolder);
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${files.length} archivo(s) cifrados y subidos a la Bóveda')),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Error subiendo a la Bóveda: $e');
      }
    }
  }

  Future<void> _createFolder() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nueva carpeta cifrada'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Nombre de la carpeta',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancelar')),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('Crear'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || name.isEmpty) return;
    final rel = _currentFolder.isEmpty ? name : '$_currentFolder/$name';
    try {
      await v.createFolderInVault(rel);
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = 'Error creando carpeta: $e');
    }
  }

  Future<void> _deleteItems(List<RemoteDriveItem> items) async {
    if (items.isEmpty) return;
    final scheme = Theme.of(context).colorScheme;
    final folderCount = items.where((e) => e.isFolder).length;
    final fileCount = items.length - folderCount;
    final String body;
    if (items.length == 1) {
      final item = items.first;
      body = item.isFolder
          ? 'Se moverá la carpeta cifrada «${item.name}» y todo su contenido a la papelera de Google Drive.'
          : 'Se moverá «${item.name}» a la papelera de Google Drive.';
    } else {
      final parts = <String>[];
      if (folderCount > 0) parts.add(folderCount == 1 ? '1 carpeta' : '$folderCount carpetas');
      if (fileCount > 0) parts.add(fileCount == 1 ? '1 archivo' : '$fileCount archivos');
      body = 'Se moverán ${parts.join(' y ')} de la Bóveda a la papelera de Google Drive.';
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          items.length == 1
              ? (items.first.isFolder
                  ? 'Eliminar carpeta de la Bóveda'
                  : 'Eliminar archivo de la Bóveda')
              : '¿Eliminar ${items.length} elementos?',
        ),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancelar')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() {
      _bulkBusy = true;
      _error = null;
    });
    try {
      final deleted = await v.deleteItemsFromVault(items);
      _clearSelection();
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              deleted == 1
                  ? 'Elemento eliminado de la Bóveda.'
                  : '$deleted elementos eliminados de la Bóveda.',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Error eliminando: $e');
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _renameItem(RemoteDriveItem item) async {
    final ctrl = TextEditingController(text: item.name);
    if (!item.isFolder) {
      final dot = item.name.lastIndexOf('.');
      if (dot > 0) {
        ctrl.selection = TextSelection(baseOffset: 0, extentOffset: dot);
      }
    }
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(item.isFolder ? 'Renombrar carpeta cifrada' : 'Renombrar archivo cifrado'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Nuevo nombre',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (val) => Navigator.of(ctx).pop(val.trim()),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancelar')),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (newName == null || newName.isEmpty || newName == item.name) return;
    if (newName.contains('/') || newName.contains(r'\')) {
      if (mounted) {
        setState(() => _error = 'El nombre no puede contener barras (/ o \\).');
      }
      return;
    }
    final idx = item.relativePath.lastIndexOf('/');
    final parent = idx <= 0 ? '' : item.relativePath.substring(0, idx);
    final newRel = parent.isEmpty ? newName : '$parent/$newName';
    setState(() {
      _bulkBusy = true;
      _error = null;
    });
    try {
      await v.renameOrMoveItemInVault(item, newRel);
      _clearSelection();
      await _load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Renombrado a «$newName»')),
        );
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Error renombrando: $e');
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _moveItems(List<RemoteDriveItem> items) async {
    if (items.isEmpty) return;
    setState(() {
      _bulkBusy = true;
      _error = null;
    });
    List<String> folders;
    try {
      folders = await v.listAllVaultFolderPaths();
    } catch (e) {
      if (mounted) {
        setState(() {
          _bulkBusy = false;
          _error = 'No se pudieron listar las carpetas: $e';
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() => _bulkBusy = false);

    final selectedFolders = items.where((e) => e.isFolder).map((e) => e.relativePath).toSet();
    bool isInvalidTarget(String candidate) {
      for (final f in selectedFolders) {
        if (candidate == f || candidate.startsWith('$f/')) return true;
      }
      return false;
    }

    final targetFolder = await showDialog<String>(
      context: context,
      builder: (dCtx) {
        final scheme = Theme.of(dCtx).colorScheme;
        return AlertDialog(
          title: Text(
            items.length == 1
                ? 'Mover «${items.first.name}»'
                : 'Mover ${items.length} elementos',
          ),
          content: SizedBox(
            width: 340,
            height: 300,
            child: ListView.separated(
              itemCount: folders.length,
              separatorBuilder: (_, _) => Divider(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.3),
              ),
              itemBuilder: (ctx, idx) {
                final path = folders[idx];
                final invalid = isInvalidTarget(path);
                final isCurrent = path == _currentFolder;
                return ListTile(
                  dense: true,
                  enabled: !invalid,
                  leading: Icon(
                    path.isEmpty ? Icons.lock_open_rounded : Icons.folder_rounded,
                    color: invalid
                        ? scheme.onSurfaceVariant.withValues(alpha: 0.35)
                        : cucuBlue,
                    size: 20,
                  ),
                  title: Text(
                    path.isEmpty ? 'Bóveda (raíz)' : path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: invalid
                      ? const Text('No permitido (carpeta seleccionada)')
                      : (isCurrent ? const Text('Carpeta actual') : null),
                  onTap: invalid ? null : () => Navigator.of(dCtx).pop(path),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: const Text('Cancelar'),
            ),
          ],
        );
      },
    );
    if (targetFolder == null) return;
    setState(() {
      _bulkBusy = true;
      _error = null;
    });
    try {
      final moved = await v.moveItemsInVault(items, targetFolder);
      _clearSelection();
      await _load();
      if (mounted) {
        final destLabel = targetFolder.isEmpty ? 'Bóveda' : targetFolder;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              moved == 0
                  ? 'Los elementos ya estaban en «$destLabel».'
                  : (moved == 1
                      ? '1 elemento movido a «$destLabel».'
                      : '$moved elementos movidos a «$destLabel».'),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Error moviendo: $e');
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _showItemDetails(RemoteDriveItem item) async {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: scheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    item.isFolder ? Icons.folder_rounded : Icons.enhanced_encryption_rounded,
                    color: cucuBlue,
                    size: 28,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.name,
                          style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          'Bóveda/${item.relativePath}',
                          style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(13),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Tipo: ${item.isFolder ? 'Carpeta cifrada' : 'Archivo cifrado'}', style: t.bodySmall),
                    const SizedBox(height: 4),
                    if (!item.isFolder) ...[
                      Text('Tamaño descifrado: ${formatBytes(item.size)}', style: t.bodySmall),
                      const SizedBox(height: 4),
                    ],
                    Text('Cifrado: AES-256-GCM (nombre y contenido)', style: t.bodySmall),
                    const SizedBox(height: 4),
                    Text('Modificado: ${formatShortTime(item.modifiedAt)}', style: t.bodySmall),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              if (!item.isFolder)
                FilledButton.icon(
                  onPressed: () {
                    Navigator.of(ctx).pop();
                    unawaited(v.openVaultFile(item));
                  },
                  icon: const Icon(Icons.open_in_new_rounded, size: 17),
                  label: const Text('Descifrar y abrir'),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showItemContextSheet(RemoteDriveItem item) async {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: scheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 2, 8, 10),
                child: Row(
                  children: [
                    Icon(
                      item.isFolder ? Icons.folder_rounded : Icons.insert_drive_file_outlined,
                      color: item.isFolder ? cucuBlue : scheme.primary,
                      size: 24,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.name,
                            style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            item.isFolder
                                ? 'Carpeta cifrada'
                                : '${formatBytes(item.size)} · AES-256-GCM',
                            style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              ListTile(
                leading: Icon(
                  item.isFolder ? Icons.folder_open_rounded : Icons.open_in_new_rounded,
                  color: scheme.primary,
                ),
                title: Text(item.isFolder ? 'Abrir carpeta' : 'Descifrar y abrir'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  if (item.isFolder) {
                    _navigate(item.relativePath);
                  } else {
                    unawaited(v.openVaultFile(item));
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.drive_file_rename_outline_rounded),
                title: const Text('Renombrar'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _renameItem(item);
                },
              ),
              ListTile(
                leading: const Icon(Icons.drive_file_move_outlined),
                title: const Text('Mover a otra carpeta'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _moveItems([item]);
                },
              ),
              ListTile(
                leading: const Icon(Icons.info_outline_rounded),
                title: const Text('Ver detalles'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _showItemDetails(item);
                },
              ),
              ListTile(
                leading: const Icon(Icons.checklist_rounded),
                title: const Text('Seleccionar varios'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _toggleSelect(item.relativePath);
                },
              ),
              ListTile(
                leading: Icon(Icons.delete_outline_rounded, color: scheme.error),
                title: Text('Eliminar', style: TextStyle(color: scheme.error)),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _deleteItems([item]);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSelectionActionBar(BuildContext context, List<RemoteDriveItem> visibleItems) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final selected = _selectedItemsFrom(visibleItems);
    final count = selected.length;
    final allVisibleSelected =
        visibleItems.isNotEmpty && visibleItems.every((e) => _selectedRelPaths.contains(e.relativePath));

    Widget actionChip({
      required IconData icon,
      required String label,
      required VoidCallback? onTap,
      bool isDanger = false,
    }) {
      final fg = isDanger ? scheme.error : scheme.onSurface;
      final bg = isDanger
          ? scheme.errorContainer.withValues(alpha: 0.45)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.85);
      return Material(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: _bulkBusy ? null : onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 16, color: fg),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: t.labelMedium?.copyWith(
                    color: fg,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      decoration: BoxDecoration(
        color: scheme.primaryContainer.withValues(alpha: 0.48),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.42)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 4, 8, 4),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Cancelar selección',
                  visualDensity: VisualDensity.compact,
                  onPressed: _bulkBusy ? null : _clearSelection,
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
                Expanded(
                  child: Text(
                    count == 1 ? '1 seleccionado' : '$count seleccionados',
                    style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton.icon(
                  onPressed: _bulkBusy ? null : () => _toggleSelectAll(visibleItems),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  ),
                  icon: Icon(
                    allVisibleSelected ? Icons.deselect_rounded : Icons.select_all_rounded,
                    size: 17,
                  ),
                  label: Text(allVisibleSelected ? 'Ninguno' : 'Todos'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  if (count == 1) ...[
                    actionChip(
                      icon: Icons.drive_file_rename_outline_rounded,
                      label: 'Renombrar',
                      onTap: () => _renameItem(selected.first),
                    ),
                    const SizedBox(width: 8),
                  ],
                  actionChip(
                    icon: Icons.drive_file_move_outlined,
                    label: 'Mover',
                    onTap: selected.isEmpty ? null : () => _moveItems(selected),
                  ),
                  if (count == 1) ...[
                    const SizedBox(width: 8),
                    actionChip(
                      icon: Icons.info_outline_rounded,
                      label: 'Detalles',
                      onTap: () {
                        final item = selected.first;
                        _clearSelection();
                        _showItemDetails(item);
                      },
                    ),
                  ],
                  const SizedBox(width: 8),
                  actionChip(
                    icon: Icons.delete_outline_rounded,
                    label: 'Eliminar',
                    isDanger: true,
                    onTap: selected.isEmpty ? null : () => _deleteItems(selected),
                  ),
                ],
              ),
            ),
          ),
          if (_bulkBusy)
            const ClipRRect(
              borderRadius: BorderRadius.vertical(bottom: Radius.circular(14)),
              child: LinearProgressIndicator(minHeight: 2.5),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final segments = _currentFolder.isEmpty ? const <String>[] : _currentFolder.split('/');
    final q = _searchCtrl.text.trim().toLowerCase();
    final filtered = q.isEmpty
        ? _items
        : _items.where((e) => e.name.toLowerCase().contains(q)).toList();

    final isCompact = widget.isCompactMobile || MediaQuery.sizeOf(context).width < 600;

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(isCompact ? 14 : 18, isCompact ? 8 : 14, isCompact ? 10 : 12, 8),
          child: Row(
            children: [
              if (!isCompact) ...[
                const Icon(Icons.enhanced_encryption_rounded, color: cucuBlue, size: 22),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isCompact ? 'Archivos cifrados' : 'Archivos en la Bóveda',
                      style: (isCompact ? t.titleSmall : t.titleMedium)?.copyWith(fontWeight: FontWeight.w700),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      q.isEmpty
                          ? '${_items.length} elemento${_items.length == 1 ? '' : 's'}'
                          : 'Mostrando ${filtered.length} de ${_items.length}',
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (isCompact) ...[
                IconButton(
                  tooltip: 'Subir archivo cifrado',
                  onPressed: _uploadFiles,
                  icon: const Icon(Icons.upload_file_rounded, size: 21),
                ),
                IconButton(
                  tooltip: 'Nueva carpeta cifrada',
                  onPressed: _createFolder,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 21),
                ),
                IconButton(
                  tooltip: 'Actualizar lista',
                  onPressed: _loading ? null : _load,
                  icon: const Icon(Icons.refresh_rounded, size: 21),
                ),
              ] else ...[
                OutlinedButton.icon(
                  onPressed: _uploadFiles,
                  icon: const Icon(Icons.upload_file_rounded, size: 17),
                  label: const Text('Subir'),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _createFolder,
                  icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                  label: const Text('Carpeta'),
                ),
              ],
              if (widget.onClose != null) ...[
                const SizedBox(width: 6),
                IconButton(
                  tooltip: 'Cerrar',
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(isCompact ? 10 : 14, 0, isCompact ? 10 : 14, 8),
          child: isCompact
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        if (_currentFolder.isNotEmpty)
                          IconButton(
                            tooltip: 'Subir un nivel',
                            onPressed: _goUp,
                            icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                          ),
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: [
                                TextButton.icon(
                                  onPressed: () => _navigate(''),
                                  icon: const Icon(Icons.lock_open_rounded, size: 15),
                                  label: const Text('Bóveda'),
                                ),
                                for (var i = 0; i < segments.length; i++) ...[
                                  Icon(Icons.chevron_right_rounded, size: 17, color: scheme.onSurfaceVariant),
                                  TextButton(
                                    onPressed: () => _navigate(segments.sublist(0, i + 1).join('/')),
                                    child: Text(segments[i]),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    TextField(
                      controller: _searchCtrl,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: 'Filtrar archivos…',
                        prefixIcon: const Icon(Icons.search_rounded, size: 18),
                        suffixIcon: _searchCtrl.text.isEmpty
                            ? null
                            : IconButton(
                                onPressed: _searchCtrl.clear,
                                icon: const Icon(Icons.clear_rounded, size: 16),
                              ),
                        border: const OutlineInputBorder(),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      ),
                    ),
                  ],
                )
              : Row(
                  children: [
                    if (_currentFolder.isNotEmpty)
                      IconButton(
                        tooltip: 'Subir un nivel',
                        onPressed: _goUp,
                        icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                      ),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            TextButton.icon(
                              onPressed: () => _navigate(''),
                              icon: const Icon(Icons.lock_open_rounded, size: 16),
                              label: const Text('CucuDrive Bóveda'),
                            ),
                            for (var i = 0; i < segments.length; i++) ...[
                              Icon(Icons.chevron_right_rounded, size: 18, color: scheme.onSurfaceVariant),
                              TextButton(
                                onPressed: () => _navigate(segments.sublist(0, i + 1).join('/')),
                                child: Text(segments[i]),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 210,
                      child: TextField(
                        controller: _searchCtrl,
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: 'Filtrar…',
                          prefixIcon: const Icon(Icons.search_rounded, size: 18),
                          suffixIcon: _searchCtrl.text.isEmpty
                              ? null
                              : IconButton(
                                  onPressed: _searchCtrl.clear,
                                  icon: const Icon(Icons.clear_rounded, size: 16),
                                ),
                          border: const OutlineInputBorder(),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: 'Actualizar lista',
                      onPressed: _loading ? null : _load,
                      icon: const Icon(Icons.refresh_rounded, size: 20),
                    ),
                  ],
                ),
        ),
        if (_isSelecting) _buildSelectionActionBar(context, filtered),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
            child: Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
          ),
        const Divider(height: 1),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : filtered.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.enhanced_encryption_outlined,
                              size: 40,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              q.isEmpty
                                  ? 'Esta carpeta cifrada está vacía'
                                  : 'Sin coincidencias para «${_searchCtrl.text.trim()}»',
                              style: t.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                    )
                  : Scrollbar(
                      child: ListView.separated(
                        itemCount: filtered.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.35),
                        ),
                        itemBuilder: (ctx, idx) {
                          final item = filtered[idx];
                          final isMultiSelected = _selectedRelPaths.contains(item.relativePath);
                          return ListTile(
                            selected: isMultiSelected,
                            selectedTileColor: scheme.primaryContainer.withValues(alpha: 0.55),
                            leading: _isSelecting
                                ? Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        isMultiSelected
                                            ? Icons.check_circle_rounded
                                            : Icons.radio_button_unchecked_rounded,
                                        color: isMultiSelected ? scheme.primary : scheme.outline,
                                        size: 21,
                                      ),
                                      const SizedBox(width: 8),
                                      Icon(
                                        item.isFolder
                                            ? Icons.folder_rounded
                                            : Icons.insert_drive_file_outlined,
                                        color: item.isFolder ? cucuBlue : scheme.onSurfaceVariant,
                                      ),
                                    ],
                                  )
                                : Icon(
                                    item.isFolder
                                        ? Icons.folder_rounded
                                        : Icons.insert_drive_file_outlined,
                                    color: item.isFolder ? cucuBlue : scheme.onSurfaceVariant,
                                  ),
                            title: Text(item.name, overflow: TextOverflow.ellipsis),
                            subtitle: Text(
                              item.isFolder
                                  ? 'Carpeta cifrada'
                                  : '${formatBytes(item.size)} · Cifrado AES-256-GCM',
                              style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                            onLongPress: () {
                              HapticFeedback.mediumImpact();
                              _toggleSelect(item.relativePath);
                            },
                            onTap: () {
                              if (_isSelecting) {
                                _toggleSelect(item.relativePath);
                                return;
                              }
                              if (item.isFolder) {
                                _navigate(item.relativePath);
                              } else {
                                unawaited(v.openVaultFile(item));
                              }
                            },
                            trailing: _isSelecting
                                ? null
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (!isCompact && !item.isFolder)
                                        IconButton(
                                          tooltip: 'Descifrar y abrir',
                                          onPressed: () => unawaited(v.openVaultFile(item)),
                                          icon: const Icon(Icons.open_in_new_rounded, size: 19),
                                        ),
                                      IconButton(
                                        tooltip: 'Más opciones',
                                        onPressed: () => _showItemContextSheet(item),
                                        icon: const Icon(Icons.more_vert_rounded, size: 20),
                                      ),
                                    ],
                                  ),
                          );
                        },
                      ),
                    ),
        ),
      ],
    );

    if (!widget.isCompactMobile) return content;

    return PopScope(
      canPop: !_isSelecting && _currentFolder.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (_isSelecting) {
            _clearSelection();
          } else if (_currentFolder.isNotEmpty) {
            _goUp();
          }
        }
      },
      child: content,
    );
  }
}
