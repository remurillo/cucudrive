import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../i18n.dart';
import '../linux_folder_badges.dart';
import '../models.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../widgets.dart';
import '../window_bar.dart';
import 'drive_trash_ui.dart';
import 'help_dialog.dart';
import 'licenses_screen.dart';
import 'update_ui.dart';

enum StartMode {
  minimized('Minimizada', 'Queda en el dock sincronizando en segundo plano', '--minimized'),
  normal('Normal', 'Con el tamaño de la última vez', ''),
  maximized('Maximizada', 'Ocupando toda la pantalla', '--maximized');

  const StartMode(this.label, this.description, this.arg);
  final String label;
  final String description;
  final String arg;
}

class Autostart {
  static String get _configDir =>
      Platform.environment['XDG_CONFIG_HOME'] ?? '${Platform.environment['HOME']}/.config';

  static File get _file => File('$_configDir/autostart/cucudrive.desktop');

  static bool get enabled => _file.existsSync();

  static StartMode get mode {
    try {
      final exec = _file.readAsLinesSync().firstWhere((l) => l.startsWith('Exec='), orElse: () => '');
      if (exec.contains('--maximized')) return StartMode.maximized;
      if (exec.contains('--minimized')) return StartMode.minimized;
      return exec.isEmpty ? StartMode.minimized : StartMode.normal;
    } catch (_) {
      return StartMode.minimized;
    }
  }

  static void set(bool on, StartMode mode) {
    final f = _file;
    if (!on) {
      if (f.existsSync()) f.deleteSync();
      return;
    }
    f.parent.createSync(recursive: true);
    final exe = Platform.resolvedExecutable;
    f.writeAsStringSync('''[Desktop Entry]
Type=Application
Name=CucuDrive
Comment=Sincronización inteligente de Google Drive
Exec=$exe${mode.arg.isEmpty ? '' : ' ${mode.arg}'}
Icon=cucu-drive
Terminal=false
X-GNOME-Autostart-enabled=true
''');
  }
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.state,
    this.embedded = false,
    this.onOpenHelp,
    this.isAndroidOverride,
  });
  final AppState state;
  final bool embedded;
  final VoidCallback? onOpenHelp;
  final bool? isAndroidOverride;

  /// Muestra el diálogo modal para omitir una carpeta de la sincronización en este equipo.
  /// Reutilizable desde Ajustes, Cuenta o cualquier otra pantalla.
  static Future<void> showAddOmittedFolderDialog(BuildContext context, AppState s) async {
    final textCtrl = TextEditingController();
    final availableFuture = s.getAvailableRootFolders();

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final scheme = Theme.of(ctx).colorScheme;
            final t = Theme.of(ctx).textTheme;

            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.folder_off_outlined),
                  SizedBox(width: 10),
                  Text('Omitir carpeta'),
                ],
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Indica el nombre de la carpeta de CucuDrive que no deseas descargar ni sincronizar en este equipo (por ejemplo: Backup).',
                      style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: textCtrl,
                      decoration: InputDecoration(
                        labelText: 'Nombre de la carpeta',
                        hintText: 'Ej: Backup',
                        prefixIcon: const Icon(Icons.folder_outlined),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onChanged: (_) => setDialogState(() {}),
                      onSubmitted: (val) {
                        final trimmed = val.trim();
                        if (trimmed.isNotEmpty) {
                          Navigator.of(ctx).pop();
                          s.addOmittedFolder(trimmed);
                        }
                      },
                    ),
                    FutureBuilder<List<String>>(
                      future: availableFuture,
                      builder: (context, snapshot) {
                        if (!snapshot.hasData) return const SizedBox.shrink();
                        final availableFolders = snapshot.data!
                            .where((f) => !s.omittedFolders.any((om) => om.toLowerCase() == f.toLowerCase()))
                            .toList();
                        if (availableFolders.isEmpty) return const SizedBox.shrink();
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const SizedBox(height: 14),
                            Text('Carpetas detectadas (pulsa para seleccionar):', style: t.labelMedium),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                for (final folder in availableFolders)
                                  ActionChip(
                                    avatar: const Icon(Icons.folder_outlined, size: 16),
                                    label: Text(folder),
                                    onPressed: () {
                                      textCtrl.text = folder;
                                      setDialogState(() {});
                                    },
                                  ),
                              ],
                            ),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(Icons.info_outline_rounded, size: 16, color: scheme.primary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'La carpeta permanecerá 100% intacta en Google Drive y en tus otros ordenadores. Si ya se estaba sincronizando o contenía archivos en este equipo, se eliminarán del disco local para liberar espacio.',
                              style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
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
                FilledButton(
                  onPressed: textCtrl.text.trim().isEmpty
                      ? null
                      : () {
                          final trimmed = textCtrl.text.trim();
                          Navigator.of(ctx).pop();
                          s.addOmittedFolder(trimmed);
                        },
                  child: const Text('Omitir carpeta'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

enum _SettingsTab { sync, system, appearance, info }

class _SettingsScreenState extends State<SettingsScreen> {
  bool _autostartOn = Autostart.enabled;
  StartMode _autostartMode = Autostart.mode;
  _SettingsTab _tab = _SettingsTab.sync;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    unawaited(s.refreshLocalTrashStats());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _selectTab(_SettingsTab next) {
    if (_tab == next) return;
    setState(() => _tab = next);
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  AppState get s => widget.state;
  bool get _isAndroid => widget.isAndroidOverride ?? Platform.isAndroid;

  Future<void> _chooseSyncDirectory() async {
    final chosen = await FilePicker.getDirectoryPath(
      dialogTitle: 'Elige la carpeta local para CucuDrive',
      initialDirectory: s.localSyncPath,
    );
    if (chosen != null && chosen.trim().isNotEmpty) {
      await s.setLocalSyncPath(chosen);
    }
  }

  Future<void> _openSyncFolderInNautilus() async {
    try {
      await Process.run('xdg-open', [s.localSyncPath]);
    } catch (_) {}
  }

  void _applyAutostart(bool on, StartMode mode) {
    try {
      Autostart.set(on, mode);
      setState(() {
        _autostartOn = on;
        _autostartMode = mode;
      });
    } catch (_) {}
  }

  Future<void> _confirmRemoveOmittedFolder(BuildContext context, String folder) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('¿Volver a sincronizar "$folder"?'),
        content: Text(
          'La carpeta "$folder" volverá a estar activa y se descargará en este equipo en la próxima sincronización.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Volver a sincronizar'),
          ),
        ],
      ),
    );
    if (confirm == true) {
      await s.removeOmittedFolder(folder);
    }
  }

  Future<void> _showAddOmittedFolderDialog(BuildContext context) async {
    await SettingsScreen.showAddOmittedFolderDialog(context, s);
  }

  Future<void> _showAddExcludePatternDialog(BuildContext context) async {
    final textCtrl = TextEditingController();
    const suggestions = ['*.iso', '*.log', '*.tmp', '*.bak', 'node_modules', '.git', 'build'];

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final scheme = Theme.of(ctx).colorScheme;
            final t = Theme.of(ctx).textTheme;
            final existingLower = s.syncExcludePatterns.map((e) => e.toLowerCase()).toSet();

            Future<void> pickLocalFile() async {
              final res = await FilePicker.pickFiles(
                dialogTitle: tr('settings.excludes_pick_file'),
                initialDirectory: Directory(s.localSyncPath).existsSync() ? s.localSyncPath : null,
              );
              final picked = res.isNotEmpty ? res.first.path : null;
              if (picked == null || picked.trim().isEmpty) return;
              final normSync = p.normalize(s.localSyncPath);
              final normPicked = p.normalize(picked);
              String value;
              if (p.isWithin(normSync, normPicked)) {
                value = p.posix.joinAll(p.split(p.relative(normPicked, from: normSync)));
              } else {
                value = p.basename(normPicked);
              }
              textCtrl.text = value;
              setDialogState(() {});
            }

            return AlertDialog(
              title: Row(
                children: [
                  const Icon(Icons.filter_alt_off_outlined),
                  const SizedBox(width: 10),
                  Flexible(child: Text(tr('settings.excludes_dialog_title'))),
                ],
              ),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tr('settings.excludes_dialog_desc'),
                      style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: textCtrl,
                            autofocus: true,
                            decoration: InputDecoration(
                              labelText: tr('settings.excludes_input_label'),
                              hintText: tr('settings.excludes_input_hint'),
                              prefixIcon: const Icon(Icons.insert_drive_file_outlined),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                            ),
                            onSubmitted: (_) async {
                              final raw = textCtrl.text.trim();
                              if (raw.isEmpty) return;
                              for (final part in raw.split(RegExp(r'[,;\n]+'))) {
                                if (part.trim().isNotEmpty) {
                                  await s.addSyncExcludePattern(part.trim());
                                }
                              }
                              if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
                            },
                          ),
                        ),
                        if (!_isAndroid) ...[
                          const SizedBox(width: 8),
                          OutlinedButton.icon(
                            onPressed: pickLocalFile,
                            icon: const Icon(Icons.attach_file_rounded, size: 18),
                            label: Text(tr('settings.excludes_pick_btn')),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      tr('settings.excludes_quick_title'),
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final pat in suggestions)
                          if (!existingLower.contains(pat.toLowerCase()))
                            ActionChip(
                              label: Text(pat),
                              onPressed: () async {
                                await s.addSyncExcludePattern(pat);
                                setDialogState(() {});
                              },
                            ),
                      ],
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogCtx).pop(),
                  child: Text(tr('common.close')),
                ),
                FilledButton(
                  onPressed: () async {
                    final raw = textCtrl.text.trim();
                    if (raw.isNotEmpty) {
                      for (final part in raw.split(RegExp(r'[,;\n]+'))) {
                        if (part.trim().isNotEmpty) {
                          await s.addSyncExcludePattern(part.trim());
                        }
                      }
                    }
                    if (dialogCtx.mounted) Navigator.of(dialogCtx).pop();
                  },
                  child: Text(tr('common.add')),
                ),
              ],
            );
          },
        );
      },
    );
    textCtrl.dispose();
  }

  void _openOpenSourceLicenses(BuildContext context) {
    OpenSourceLicensesScreen.open(context);
  }

  Future<void> _exportDiagnosticLog(BuildContext context) async {
    final es = CucuI18n.instance.isSpanish;
    try {
      final now = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      final stamp =
          '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
      final fileName = 'cucudrive-diagnostico-$stamp.log';

      if (!_isAndroid) {
        final report = await s.buildDiagnosticReport();
        final bytes = Uint8List.fromList(utf8.encode(report));
        final savedUri = await FilePicker.saveFile(
          dialogTitle: es
              ? 'Guardar registro de diagnóstico de CucuDrive'
              : 'Save CucuDrive diagnostic log',
          fileName: fileName,
          bytes: bytes,
        );
        if (savedUri == null || !context.mounted) return;
        final savedPath =
            savedUri.isScheme('file') ? savedUri.toFilePath() : savedUri.toString();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              es
                  ? 'Registro de diagnóstico guardado en: $savedPath'
                  : 'Diagnostic log saved to: $savedPath',
            ),
          ),
        );
        return;
      }

      final diagDir = Directory(p.join(s.supportDir.path, 'diagnostico'));
      final file = await s.writeDiagnosticReportFile(targetDir: diagDir);
      var shared = false;
      try {
        shared = await const MethodChannel('cucu/android').invokeMethod<bool>('shareFile', {
              'path': file.path,
              'subject': 'CucuDrive v$appVersion · Diagnóstico',
              'mimeType': 'text/plain',
            }) ??
            false;
      } catch (_) {}

      if (!shared) {
        final dlDir = Directory('/storage/emulated/0/Download');
        if (await dlDir.exists()) {
          final dlCopy = File(p.join(dlDir.path, p.basename(file.path)));
          await file.copy(dlCopy.path);
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  es
                      ? 'Registro guardado en Descargas: ${dlCopy.path}'
                      : 'Log saved to Downloads: ${dlCopy.path}',
                ),
              ),
            );
          }
          return;
        }
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              es ? 'No se pudo exportar el registro: $e' : 'Could not export log: $e',
            ),
          ),
        );
      }
    }
  }

  Future<void> _showDiagnosticLogViewer(BuildContext context) async {
    final es = CucuI18n.instance.isSpanish;
    final report = await s.buildDiagnosticReport();
    if (!context.mounted) return;

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final t = Theme.of(ctx).textTheme;
        return AlertDialog(
          title: Row(
            children: [
              Icon(Icons.bug_report_outlined, color: scheme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  es ? 'Registro de diagnóstico' : 'Diagnostic log',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 640,
            height: 420,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  es
                      ? 'Todos los tokens OAuth, códigos de sesión y secretos se ocultan automáticamente.'
                      : 'All OAuth tokens, session codes, and secrets are automatically redacted.',
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 10),
                Expanded(
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.4),
                      ),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        report,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: report));
                if (ctx.mounted) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    SnackBar(
                      content: Text(
                        es
                            ? 'Registro de diagnóstico copiado al portapapeles'
                            : 'Diagnostic log copied to clipboard',
                      ),
                    ),
                  );
                }
              },
              icon: const Icon(Icons.copy_rounded, size: 17),
              label: Text(es ? 'Copiar' : 'Copy'),
            ),
            FilledButton.tonalIcon(
              onPressed: () {
                Navigator.of(ctx).pop();
                _exportDiagnosticLog(context);
              },
              icon: Icon(
                _isAndroid ? Icons.share_rounded : Icons.download_rounded,
                size: 17,
              ),
              label: Text(_isAndroid
                  ? (es ? 'Compartir' : 'Share')
                  : (es ? 'Exportar .log' : 'Export .log')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(tr('common.close')),
            ),
          ],
        );
      },
    );
  }

  Future<void> _openLogsDirectoryOnLinux() async {
    try {
      await s.flushLogs();
      await Process.start(
        'xdg-open',
        [s.supportDir.path],
        mode: ProcessStartMode.detached,
      );
    } catch (_) {}
  }

  Future<void> _openLocalTrashDirectoryOnLinux() async {
    try {
      final dir = s.localTrashDir;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      await Process.start(
        'xdg-open',
        [dir.path],
        mode: ProcessStartMode.detached,
      );
    } catch (_) {}
  }

  Future<void> _showAboutDialog(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final t = Theme.of(ctx).textTheme;
        return AlertDialog(
          title: Row(
            children: [
              Icon(Icons.cloud_sync_rounded, color: scheme.primary),
              const SizedBox(width: 10),
              Flexible(child: Text(tr('settings.about_cucudrive'))),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        'CucuDrive',
                        style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(
                          color: cucuBlue.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'v$appVersion',
                          style: t.labelSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: cucuBlue,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(
                          color: scheme.tertiaryContainer.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'GNU GPLv3',
                          style: t.labelSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onTertiaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => openExternalUrl(cucuSoftwareUrl),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1),
                            child: Text(
                              tr('settings.about_dev'),
                              style: t.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: scheme.onSurface,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 2),
                        const CucuDriveWebLink(),
                        const SizedBox(height: 2),
                        const CucuDriveGithubLink(),
                        const SizedBox(height: 6),
                        Text(
                          tr('settings.about_copyright'),
                          style: t.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    tr('settings.about_gpl_desc'),
                    style: t.bodySmall?.copyWith(
                      color: scheme.onSurface,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    tr('account.storage_notice'),
                    style: t.bodySmall?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tr('settings.about_desc'),
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tr('settings.about_linux_compat'),
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  const Divider(height: 1),
                  const SizedBox(height: 12),
                  Text(
                    tr('settings.about_oss_title'),
                    style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Esta aplicación utiliza bibliotecas de código abierto sujetas a sus respectivas licencias:\n'
                    '• Flutter y Dart SDK (BSD 3-Clause)\n'
                    '• crypto, http, path, path_provider, url_launcher, ed25519_edwards, qr_flutter, mobile_scanner (BSD 3-Clause)\n'
                    '• material_ui, cupertino_icons, file_picker (MIT)',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.45),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      tr('settings.about_oss_desc'),
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () {
                Navigator.of(ctx).pop();
                _openOpenSourceLicenses(context);
              },
              icon: const Icon(Icons.description_outlined, size: 17),
              label: Text(tr('settings.view_full_licenses')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(tr('common.close')),
            ),
          ],
        );
      },
    );
  }

  Widget _buildTabBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final items = <({_SettingsTab tab, String label, IconData icon})>[
      (tab: _SettingsTab.sync, label: tr('settings.tab_sync'), icon: Icons.sync_rounded),
      (tab: _SettingsTab.system, label: tr('settings.tab_system'), icon: Icons.tune_rounded),
      (tab: _SettingsTab.appearance, label: tr('settings.tab_appearance'), icon: Icons.palette_outlined),
      (tab: _SettingsTab.info, label: tr('settings.tab_info'), icon: Icons.info_outline_rounded),
    ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.35)),
        ),
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final item in items)
                ChoiceChip(
                  showCheckmark: false,
                  avatar: Icon(
                    item.icon,
                    size: 17,
                    color: _tab == item.tab ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
                  ),
                  label: Text(item.label),
                  selected: _tab == item.tab,
                  onSelected: (_) => _selectTab(item.tab),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    final content = ListenableBuilder(
      listenable: Listenable.merge([s, CucuI18n.instance]),
      builder: (context, _) {
        return Column(
          children: [
            _buildTabBar(context),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: ListView(
                    controller: _scrollController,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    children: [
                      if (_tab == _SettingsTab.sync) ...[
                SectionCard(
                  title: tr('settings.sync_folder_section'),
                  subtitle: _isAndroid
                      ? 'Carpeta vigilada en el móvil para subir automáticamente a "${s.remoteRootFolderName}"'
                      : 'Carpeta vigilada mediante inotify y comparada por hash MD5',
                  children: [
                    ResponsiveActionTile(
                      leading: Icon(Icons.folder_special_rounded, color: scheme.primary),
                      title: Text(_isAndroid ? 'Carpeta vigilada en el móvil' : 'Ruta local en el PC'),
                      subtitle: Text(
                        s.localSyncPath,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      action: _isAndroid
                          ? (s.androidAllFilesGranted
                              ? FilledButton.tonal(
                                  onPressed: _chooseSyncDirectory,
                                  child: const Text('Cambiar'),
                                )
                              : const SizedBox.shrink())
                          : Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                OutlinedButton.icon(
                                  onPressed: _openSyncFolderInNautilus,
                                  icon: const Icon(Icons.folder_open_rounded, size: 16),
                                  label: const Text('Abrir'),
                                ),
                                FilledButton.tonal(
                                  onPressed: _chooseSyncDirectory,
                                  child: const Text('Cambiar'),
                                ),
                              ],
                            ),
                    ),
                    if (_isAndroid)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            ChoiceChip(
                              avatar: const Icon(Icons.photo_camera_outlined, size: 16),
                              label: const Text('Cámara (DCIM/Camera)'),
                              selected: s.localSyncPath.toLowerCase() ==
                                  '/storage/emulated/0/dcim/camera',
                              onSelected: (_) =>
                                  s.setLocalSyncPath('/storage/emulated/0/DCIM/Camera'),
                            ),
                            ChoiceChip(
                              avatar: const Icon(Icons.screenshot_outlined, size: 16),
                              label: const Text('Capturas'),
                              selected: s.localSyncPath.toLowerCase() ==
                                  '/storage/emulated/0/pictures/screenshots',
                              onSelected: (_) =>
                                  s.setLocalSyncPath('/storage/emulated/0/Pictures/Screenshots'),
                            ),
                            ChoiceChip(
                              avatar: const Icon(Icons.photo_library_outlined, size: 16),
                              label: const Text('Pictures'),
                              selected: s.localSyncPath.toLowerCase() ==
                                  '/storage/emulated/0/pictures',
                              onSelected: (_) =>
                                  s.setLocalSyncPath('/storage/emulated/0/Pictures'),
                            ),
                            ChoiceChip(
                              avatar: const Icon(Icons.videocam_outlined, size: 16),
                              label: const Text('Vídeos (Movies)'),
                              selected: s.localSyncPath.toLowerCase() ==
                                  '/storage/emulated/0/movies',
                              onSelected: (_) =>
                                  s.setLocalSyncPath('/storage/emulated/0/Movies'),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),

                // En Android en modo Subidas automáticas el móvil no descarga carpetas automáticamente,
                // así que solo mostramos «Carpetas omitidas» si el usuario desactiva solo-subida o ya tenía alguna omitida.
                if (!_isAndroid || !s.uploadOnlyMode || s.omittedFolders.isNotEmpty)
                  SectionCard(
                    title: tr('settings.omitted_section'),
                    subtitle: _isAndroid
                        ? 'Carpetas de CucuDrive que no se descargarán ni sincronizarán'
                        : 'Carpetas principales de CucuDrive que no deseas descargar ni sincronizar en este PC',
                    children: [
                      if (s.omittedFolders.isEmpty)
                        ResponsiveActionTile(
                          leading: Icon(Icons.folder_outlined, color: scheme.primary),
                          title: Text(tr('settings.omitted_all_synced')),
                          subtitle: const Text(
                            'Todas las carpetas de CucuDrive se descargan y sincronizan en este equipo.',
                          ),
                          action: FilledButton.tonalIcon(
                            onPressed: () => _showAddOmittedFolderDialog(context),
                            icon: const Icon(Icons.add_rounded, size: 18),
                            label: const Text('Omitir carpeta'),
                          ),
                        )
                      else ...[
                        for (final folder in s.omittedFolders)
                          ListTile(
                            leading: Icon(Icons.folder_off_outlined, color: scheme.primary),
                            title: Text(folder, style: const TextStyle(fontWeight: FontWeight.w600)),
                            subtitle: const Text('Omitida · No se descarga ni se sincroniza aquí'),
                            trailing: IconButton(
                              icon: Icon(Icons.delete_outline_rounded, color: scheme.onSurfaceVariant),
                              tooltip: 'Volver a sincronizar "$folder"',
                              onPressed: () => _confirmRemoveOmittedFolder(context, folder),
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                          child: Row(
                            children: [
                              OutlinedButton.icon(
                                onPressed: () => _showAddOmittedFolderDialog(context),
                                icon: const Icon(Icons.add_rounded, size: 18),
                                label: const Text('Omitir otra carpeta'),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),

                if (!_isAndroid || !s.uploadOnlyMode || s.syncExcludePatterns.isNotEmpty)
                  SectionCard(
                    title: tr('settings.excludes_section'),
                    subtitle: tr('settings.excludes_subtitle'),
                    children: [
                      if (s.syncExcludePatterns.isEmpty)
                        ResponsiveActionTile(
                          leading: Icon(Icons.filter_alt_off_outlined, color: scheme.primary),
                          title: Text(tr('settings.excludes_empty_title')),
                          subtitle: Text(tr('settings.excludes_empty_desc')),
                          action: FilledButton.tonalIcon(
                            onPressed: () => _showAddExcludePatternDialog(context),
                            icon: const Icon(Icons.add_rounded, size: 18),
                            label: Text(tr('settings.excludes_add_btn')),
                          ),
                        )
                      else ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final pat in s.syncExcludePatterns)
                                InputChip(
                                  avatar: Icon(
                                    pat.contains('*') || pat.contains('?')
                                        ? Icons.auto_fix_off_outlined
                                        : Icons.insert_drive_file_outlined,
                                    size: 16,
                                  ),
                                  label: Text(pat),
                                  deleteButtonTooltipMessage:
                                      tr('settings.excludes_remove_tooltip', {'pattern': pat}),
                                  onDeleted: () => s.removeSyncExcludePattern(pat),
                                ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                          child: Row(
                            children: [
                              OutlinedButton.icon(
                                onPressed: () => _showAddExcludePatternDialog(context),
                                icon: const Icon(Icons.add_rounded, size: 18),
                                label: Text(tr('settings.excludes_add_more_btn')),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),

                if (!_isAndroid)
                  SectionCard(
                    title: 'NOTIFICACIONES DEL ESCRITORIO (LINUX)',
                    subtitle:
                        'Avisos nativos (libnotify) únicamente para eventos importantes cuando la app está en segundo plano.',
                    trailing: TextButton.icon(
                      key: const Key('btn_test_desktop_notification'),
                      onPressed: () async {
                        await s.sendTestDesktopNotification();
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Notificación de prueba enviada al escritorio.'),
                            ),
                          );
                        }
                      },
                      icon: const Icon(Icons.notifications_active_outlined, size: 16),
                      label: const Text('Probar'),
                    ),
                    children: [
                      SwitchListTile(
                        key: const Key('switch_notify_desktop_enabled'),
                        secondary: Icon(Icons.notifications_outlined, color: scheme.primary),
                        title: const Text('Activar notificaciones nativas del escritorio'),
                        subtitle: const Text(
                          'Muestra alertas del sistema cuando ocurre un evento relevante.',
                        ),
                        value: s.notifyDesktopEnabled,
                        onChanged: (v) => s.setDesktopNotifications(enabled: v),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        key: const Key('switch_notify_mass_delete'),
                        dense: true,
                        secondary: const Icon(Icons.shield_outlined, size: 20),
                        title: const Text('Escudo contra borrado masivo'),
                        subtitle: const Text(
                          'Avisar si se bloquea una eliminación masiva accidental en Drive.',
                        ),
                        value: s.notifyMassDeleteShield,
                        onChanged: s.notifyDesktopEnabled
                            ? (v) => s.setDesktopNotifications(massDeleteShield: v)
                            : null,
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        key: const Key('switch_notify_backup_failures'),
                        dense: true,
                        secondary: const Icon(Icons.backup_outlined, size: 20),
                        title: const Text('Fallos en backups programados (locales o SFTP)'),
                        subtitle: const Text(
                          'Avisar si una copia automática no se pudo completar.',
                        ),
                        value: s.notifyBackupFailures,
                        onChanged: s.notifyDesktopEnabled
                            ? (v) => s.setDesktopNotifications(backupFailures: v)
                            : null,
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        key: const Key('switch_notify_conflicts'),
                        dense: true,
                        secondary: const Icon(Icons.call_split_rounded, size: 20),
                        title: const Text('Conflictos de archivos'),
                        subtitle: const Text(
                          'Avisar cuando un archivo cambia a la vez en PC y nube.',
                        ),
                        value: s.notifyConflicts,
                        onChanged: s.notifyDesktopEnabled
                            ? (v) => s.setDesktopNotifications(conflicts: v)
                            : null,
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        key: const Key('switch_notify_quota_high'),
                        dense: true,
                        secondary: const Icon(Icons.storage_rounded, size: 20),
                        title: const Text('Cuota de Google Drive por encima del 90 %'),
                        subtitle: const Text(
                          'Avisar como máximo una vez al día cuando quede poco espacio libre.',
                        ),
                        value: s.notifyQuotaHigh,
                        onChanged: s.notifyDesktopEnabled
                            ? (v) => s.setDesktopNotifications(quotaHigh: v)
                            : null,
                      ),
                    ],
                  ),

                SectionCard(
                  title: _isAndroid
                      ? 'SUBIDAS AUTOMÁTICAS Y NUBE'
                      : 'MOTOR DE SINCRONIZACIÓN Y DEDUPLICACIÓN',
                  subtitle: _isAndroid
                      ? 'Comportamiento al detectar fotos nuevas o cambios en Google Drive'
                      : 'Comportamiento al detectar cambios locales o en Google Drive',
                  children: [
                    if (_isAndroid) ...[
                      SwitchListTile(
                        secondary: Icon(
                          s.syncEnabled
                              ? Icons.sync_rounded
                              : Icons.sync_disabled_rounded,
                          color: s.syncEnabled ? const Color(0xFF22C55E) : scheme.primary,
                        ),
                        title: const Text('Subidas automáticas activas'),
                        subtitle: Text(
                          s.syncEnabled
                              ? 'Activas · Vigilando ${s.localSyncPath}'
                              : 'En espera · No sube nada automáticamente hasta que lo actives',
                        ),
                        value: s.syncEnabled,
                        onChanged: (v) => s.setSyncEnabled(v),
                      ),
                      const Divider(height: 1, indent: 16, endIndent: 16),
                    ],
                    SwitchListTile(
                      secondary: Icon(Icons.cloud_upload_outlined, color: scheme.primary),
                      title: const Text('Modo Subidas automáticas (Solo subir a Drive)'),
                      subtitle: const Text(
                        'Sube las fotos, vídeos y archivos nuevos a Google Drive comparando MD5, pero no los borra de Drive si liberas espacio en tu dispositivo',
                      ),
                      value: s.uploadOnlyMode,
                      onChanged: s.setUploadOnlyMode,
                    ),
                    if (_isAndroid && s.uploadOnlyMode) ...[
                      const Divider(height: 1, indent: 16, endIndent: 16),
                      ResponsiveActionTile(
                        leading: Icon(Icons.smartphone_rounded, color: scheme.primary),
                        title: Text(
                          CucuI18n.instance.isSpanish
                              ? 'Carpeta de este móvil'
                              : 'This phone\'s folder',
                        ),
                        subtitle: Text(
                          s.remoteRootFolderName == '/'
                              ? s.androidAutoUploadTargetFolder
                              : '${s.remoteRootFolderName}/${s.androidAutoUploadTargetFolder}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        action: OutlinedButton(
                          onPressed: () => _showEditAndroidDeviceFolderDialog(context),
                          child: Text(CucuI18n.instance.isSpanish ? 'Cambiar' : 'Rename'),
                        ),
                      ),
                      const Divider(height: 1, indent: 16, endIndent: 16),
                      _buildAndroidMediaPolicyTile(
                        context,
                        icon: Icons.photo_outlined,
                        title: CucuI18n.instance.isSpanish ? 'Fotos de la cámara' : 'Camera photos',
                        isVideo: false,
                        policy: s.androidPhotoUploadPolicy,
                        since: s.androidPhotoUploadSince,
                        onSelect: (p) => s.setAndroidPhotoUploadPolicy(p),
                        onResetNow: () => s.setAndroidPhotoUploadPolicy(
                          AndroidMediaUploadPolicy.onlyNew,
                          sinceOverride: DateTime.now(),
                        ),
                      ),
                      const Divider(height: 1, indent: 16, endIndent: 16),
                      _buildAndroidMediaPolicyTile(
                        context,
                        icon: Icons.videocam_outlined,
                        title: CucuI18n.instance.isSpanish ? 'Vídeos de la cámara' : 'Camera videos',
                        isVideo: true,
                        policy: s.androidVideoUploadPolicy,
                        since: s.androidVideoUploadSince,
                        onSelect: (p) => s.setAndroidVideoUploadPolicy(p),
                        onResetNow: () => s.setAndroidVideoUploadPolicy(
                          AndroidMediaUploadPolicy.onlyNew,
                          sinceOverride: DateTime.now(),
                        ),
                      ),
                      const Divider(height: 1, indent: 16, endIndent: 16),
                    ],
                    SwitchListTile(
                      secondary: Icon(Icons.bolt_rounded, color: scheme.primary),
                      title: Text(
                        _isAndroid
                            ? 'Detección automática de fotos y vídeos'
                            : 'Vigilancia en tiempo real (inotify)',
                      ),
                      subtitle: Text(
                        _isAndroid
                            ? 'Detecta al instante cualquier foto o vídeo nuevo en la carpeta de la cámara'
                            : 'Detecta al instante cualquier archivo nuevo en la carpeta vigilada',
                      ),
                      value: s.watchLocalInotify,
                      onChanged: s.setWatchLocalInotify,
                    ),
                    ResponsiveActionTile(
                      leading: Icon(Icons.cloud_sync_outlined, color: scheme.primary),
                      title: const Text('Comprobación de cambios en la nube'),
                      subtitle: Text('Intervalo de sondeo: cada ${s.pollIntervalSeconds} segundos'),
                      action: Builder(
                        builder: (ctx) {
                          final isCompactDrop = MediaQuery.sizeOf(ctx).width < 600;
                          return DropdownButton<int>(
                            value: [10, 15, 30, 45, 60, 120, 300].contains(s.pollIntervalSeconds)
                                ? s.pollIntervalSeconds
                                : 15,
                            underline: const SizedBox.shrink(),
                            isDense: true,
                            isExpanded: isCompactDrop,
                            onChanged: (val) {
                              if (val != null) s.setPollIntervalSeconds(val);
                            },
                            items: const [
                              DropdownMenuItem(
                                value: 10,
                                child: Text('10 s (Tiempo real)', overflow: TextOverflow.ellipsis),
                              ),
                              DropdownMenuItem(
                                value: 15,
                                child: Text('15 s (Recomendado)', overflow: TextOverflow.ellipsis),
                              ),
                              DropdownMenuItem(value: 30, child: Text('30 s')),
                              DropdownMenuItem(value: 45, child: Text('45 s')),
                              DropdownMenuItem(value: 60, child: Text('1 min')),
                              DropdownMenuItem(value: 120, child: Text('2 min')),
                              DropdownMenuItem(value: 300, child: Text('5 min')),
                            ],
                          );
                        },
                      ),
                    ),
                    // En modo Solo subir en Android no hay conflictos bidireccionales locales/remotos.
                    if (!_isAndroid || !s.uploadOnlyMode)
                      RadioGroup<ConflictPolicy>(
                        groupValue: s.conflictPolicy,
                        onChanged: (ConflictPolicy? v) {
                          if (v != null) s.setConflictPolicy(v);
                        },
                        child: Column(
                          children: [
                            for (final policy in ConflictPolicy.values)
                              RadioListTile<ConflictPolicy>(
                                value: policy,
                                title: Text(policy.label),
                                subtitle: Text(policy.description),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
                if (!_isAndroid || !s.uploadOnlyMode || s.localTrashBytes > 0 || s.localTrashFileCount > 0)
                  SectionCard(
                    title: tr('settings.local_trash_section'),
                    subtitle: tr('settings.local_trash_subtitle'),
                    children: [
                      ResponsiveActionTile(
                        leading: Icon(
                          Icons.folder_delete_outlined,
                          color: (s.localTrashBytes > 0 || s.localTrashFileCount > 0)
                              ? cucuBeak
                              : scheme.primary,
                        ),
                        title: Text(tr('settings.local_trash_space_title')),
                        subtitle: Text(
                          '${(s.localTrashBytes > 0 || s.localTrashFileCount > 0) ? '${formatBytes(s.localTrashBytes)} (${s.localTrashFileCount} ${CucuI18n.instance.isSpanish ? (s.localTrashFileCount == 1 ? 'archivo' : 'archivos') : (s.localTrashFileCount == 1 ? 'file' : 'files')})' : tr('settings.local_trash_empty_label')}\n${s.localTrashDir.path}',
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                        action: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Tooltip(
                              message: tr('settings.local_trash_refresh_tooltip'),
                              child: IconButton(
                                visualDensity: VisualDensity.compact,
                                onPressed: s.isEmptyingLocalTrash
                                    ? null
                                    : () => s.refreshLocalTrashStats(),
                                icon: const Icon(Icons.refresh_rounded, size: 19),
                              ),
                            ),
                            if (!_isAndroid && Platform.isLinux)
                              OutlinedButton.icon(
                                onPressed: _openLocalTrashDirectoryOnLinux,
                                icon: const Icon(Icons.folder_open_rounded, size: 16),
                                label: Text(tr('settings.local_trash_open_folder')),
                              ),
                            OutlinedButton.icon(
                              onPressed: (s.isEmptyingLocalTrash ||
                                      (s.localTrashBytes == 0 && s.localTrashFileCount == 0))
                                  ? null
                                  : () => showEmptyLocalTrashDialog(context, s),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: scheme.error,
                              ),
                              icon: s.isEmptyingLocalTrash
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(strokeWidth: 1.8),
                                    )
                                  : const Icon(Icons.delete_forever_rounded, size: 16),
                              label: Text(tr('settings.local_trash_empty_btn')),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1, indent: 16, endIndent: 16),
                      ResponsiveActionTile(
                        leading: Icon(Icons.auto_delete_outlined, color: scheme.primary),
                        title: Text(tr('settings.local_trash_auto_title')),
                        subtitle: Text(
                          s.localTrashRetentionDays <= 0
                              ? tr('settings.local_trash_auto_off_desc')
                              : tr('settings.local_trash_auto_days_desc', {
                                  'days': s.localTrashRetentionDays,
                                }),
                        ),
                        action: Builder(
                          builder: (ctx) {
                            final isCompactDrop = MediaQuery.sizeOf(ctx).width < 600;
                            const presets = [0, 7, 15, 30, 60, 90];
                            final currentVal = s.localTrashRetentionDays;
                            final values = <int>[
                              ...presets,
                              if (!presets.contains(currentVal)) currentVal,
                            ]..sort();
                            return DropdownButton<int>(
                              value: currentVal,
                              underline: const SizedBox.shrink(),
                              isDense: true,
                              isExpanded: isCompactDrop,
                              onChanged: (val) async {
                                if (val == null) return;
                                final res = await s.setLocalTrashRetentionDays(val);
                                if (context.mounted && res.deletedFiles > 0) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        tr('settings.local_trash_auto_cleaned_snack', {
                                          'count': res.deletedFiles,
                                          'size': formatBytes(res.freedBytes),
                                        }),
                                      ),
                                    ),
                                  );
                                }
                              },
                              items: [
                                for (final d in values)
                                  DropdownMenuItem<int>(
                                    value: d,
                                    child: Text(
                                      d == 0
                                          ? tr('settings.local_trash_opt_off')
                                          : (d == 30
                                              ? tr('settings.local_trash_opt_days_rec', {'days': d})
                                              : tr('settings.local_trash_opt_days', {'days': d})),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                      ],
                      if (_tab == _SettingsTab.system) ...[
                if (!_isAndroid && Platform.isLinux)
                  SectionCard(
                    title: tr('settings.badges_section'),
                    subtitle: tr('settings.badges_subtitle'),
                    children: [
                      RadioGroup<FolderBadgeMode>(
                        groupValue: s.folderBadgeMode,
                        onChanged: (FolderBadgeMode? m) {
                          if (m != null) s.setFolderBadgeMode(m);
                        },
                        child: Column(
                          children: [
                            RadioListTile<FolderBadgeMode>(
                              value: FolderBadgeMode.disabled,
                              title: Text(tr('settings.badges_disabled')),
                              subtitle: Text(tr('settings.badges_disabled_desc')),
                            ),
                            RadioListTile<FolderBadgeMode>(
                              value: FolderBadgeMode.rootOnly,
                              title: Text(tr('settings.badges_root_only')),
                              subtitle: Text(tr('settings.badges_root_only_desc')),
                            ),
                            RadioListTile<FolderBadgeMode>(
                              value: FolderBadgeMode.all,
                              title: Text(tr('settings.badges_all')),
                              subtitle: Text(
                                LinuxFolderBadges.hasNativeEmblemExtension
                                    ? tr('settings.badges_all_desc')
                                    : tr('settings.badges_all_desc_fallback'),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (s.folderBadgeMode != FolderBadgeMode.disabled)
                        SwitchListTile(
                          secondary: Icon(Icons.palette_outlined, color: scheme.primary),
                          title: Text(tr('settings.badges_custom_color')),
                          subtitle: Text(tr('settings.badges_custom_color_desc')),
                          value: s.useCustomFolderIcon,
                          onChanged: s.setUseCustomFolderIcon,
                        ),
                      SwitchListTile(
                        key: const Key('switch_exclude_gnome_indexer'),
                        secondary: Icon(Icons.speed_rounded, color: scheme.primary),
                        title: const Text(
                          'Excluir carpeta sincronizada del indexador de GNOME (reduce uso de CPU)',
                        ),
                        subtitle: const Text(
                          'Crea un archivo oculto .trackerignore en la carpeta sincronizada (nunca se sube a Drive) '
                          'para evitar que localsearch-3 consuma CPU al sincronizar o eliminar archivos.',
                        ),
                        value: s.excludeFromGnomeIndexer,
                        onChanged: (v) async {
                          await s.setExcludeFromGnomeIndexer(v);
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  v
                                      ? 'Carpeta excluida del indexador de GNOME (.trackerignore creado).'
                                      : 'Exclusión del indexador de GNOME desactivada (.trackerignore eliminado).',
                                ),
                              ),
                            );
                          }
                        },
                      ),
                      if (s.folderBadgeMode != FolderBadgeMode.disabled &&
                          LinuxFolderBadges.hasNativeEmblemExtension)
                        ResponsiveActionTile(
                          leading: Icon(Icons.refresh_rounded, color: scheme.primary),
                          title: Text(tr('settings.badges_reload_nautilus')),
                          subtitle: Text(tr('settings.badges_reload_nautilus_desc')),
                          action: OutlinedButton(
                            onPressed: () async {
                              final ok = await LinuxFolderBadges.restartNautilus();
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      ok
                                          ? tr('settings.badges_reload_ok')
                                          : tr('settings.badges_reload_err'),
                                    ),
                                  ),
                                );
                              }
                            },
                            child: Text(tr('settings.badges_reload_btn')),
                          ),
                        ),
                    ],
                  ),
                if (!_isAndroid && Platform.isLinux)
                  SectionCard(
                    title: 'ARRANQUE Y SEGUNDO PLANO',
                    subtitle: 'Mantener CucuDrive sincronizando siempre en segundo plano',
                    children: [
                      SwitchListTile(
                        secondary: Icon(Icons.visibility_off_outlined, color: scheme.primary),
                        title: const Text('Al pulsar la X de cerrar ventana, ocultar en segundo plano'),
                        subtitle: const Text(
                          'Mantiene activa la vigilancia y subida de ~/CucuDrive sin cerrar el proceso',
                        ),
                        value: s.closeToBackgroundOnLinux,
                        onChanged: s.setCloseToBackgroundOnLinux,
                      ),
                      SwitchListTile(
                        secondary: Icon(Icons.power_settings_new_rounded, color: scheme.primary),
                        title: const Text('Abrir CucuDrive al iniciar sesión'),
                        subtitle: const Text('Crea el lanzador en ~/.config/autostart'),
                        value: _autostartOn,
                        onChanged: (v) => _applyAutostart(v, _autostartMode),
                      ),
                      if (_autostartOn)
                        RadioGroup<StartMode>(
                          groupValue: _autostartMode,
                          onChanged: (StartMode? m) {
                            if (m != null) _applyAutostart(_autostartOn, m);
                          },
                          child: Column(
                            children: [
                              for (final m in StartMode.values)
                                RadioListTile<StartMode>(
                                  value: m,
                                  title: Text(m.label),
                                  subtitle: Text(m.description),
                                ),
                            ],
                          ),
                        ),
                      ResponsiveActionTile(
                        leading: Icon(Icons.exit_to_app_rounded, color: scheme.error),
                        title: const Text('Salir completamente de CucuDrive'),
                        subtitle: const Text('Detiene la sincronización y cierra el proceso'),
                        action: OutlinedButton(
                          onPressed: () {
                            s.prepareForShutdown();
                            quitAppCompletely();
                          },
                          child: const Text('Cerrar todo'),
                        ),
                      ),
                    ],
                  ),
                if (_isAndroid)
                  SectionCard(
                    title: 'PERMISOS Y SEGUNDO PLANO EN ANDROID',
                    subtitle: 'Mantener activas las Subidas automáticas de fotos y vídeos de la cámara',
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: (s.hasAndroidBackgroundIssues
                                    ? const Color(0xFFF59E0B)
                                    : const Color(0xFF22C55E))
                                .withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: (s.hasAndroidBackgroundIssues
                                      ? const Color(0xFFF59E0B)
                                      : const Color(0xFF22C55E))
                                  .withValues(alpha: 0.42),
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                s.hasAndroidBackgroundIssues
                                    ? Icons.warning_amber_rounded
                                    : Icons.verified_rounded,
                                size: 20,
                                color: s.hasAndroidBackgroundIssues
                                    ? const Color(0xFFF59E0B)
                                    : const Color(0xFF22C55E),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  s.hasAndroidBackgroundIssues
                                      ? (s.androidBackgroundIssuesCount == 1
                                          ? 'Falta 1 ajuste recomendado para que las subidas en segundo plano no fallen'
                                          : 'Faltan ${s.androidBackgroundIssuesCount} ajustes recomendados para que las subidas en segundo plano no fallen')
                                      : 'Todo listo · Permisos y batería configurados para subir en segundo plano',
                                  style: t.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      SwitchListTile(
                        secondary: Icon(
                          s.androidServiceRunning
                              ? Icons.notifications_active_rounded
                              : Icons.notifications_active_outlined,
                          color: s.androidServiceRunning
                              ? const Color(0xFF22C55E)
                              : scheme.primary,
                        ),
                        title: const Text('Servicio persistente en segundo plano'),
                        subtitle: Text(
                          s.androidServiceRunning
                              ? 'Activo ahora · Vigilando fotos y vídeos al instante en segundo plano'
                              : (s.syncEnabled && s.androidForegroundNotification
                                  ? 'Pendiente de iniciarse · Revisa permisos de notificaciones y batería sin restricciones'
                                  : 'Mantiene CucuDrive activo con una notificación discreta para subir fotos al instante incluso con la app cerrada (recomendado en Honor, Huawei, Xiaomi y Samsung)'),
                        ),
                        value: s.androidForegroundNotification,
                        onChanged: (v) {
                          s.setAndroidForegroundNotification(v);
                          Future<void>.delayed(
                            const Duration(milliseconds: 500),
                            s.refreshAndroidPermissions,
                          );
                        },
                      ),
                      SwitchListTile(
                        secondary: Icon(Icons.wifi_rounded, color: scheme.primary),
                        title: const Text('Subidas automáticas solo con Wi-Fi'),
                        subtitle: const Text(
                          'No consume tus datos móviles al hacer fotos o vídeos fuera de casa; el explorador sigue funcionando siempre',
                        ),
                        value: s.wifiOnlyOnAndroid,
                        onChanged: s.setWifiOnlyOnAndroid,
                      ),
                      ResponsiveActionTile(
                        leading: Icon(
                          s.androidAllFilesGranted
                              ? Icons.verified_user_outlined
                              : Icons.folder_open_rounded,
                          color: s.androidAllFilesGranted
                              ? const Color(0xFF22C55E)
                              : const Color(0xFFF59E0B),
                        ),
                        title: const Text('Acceso total a archivos y galería'),
                        subtitle: Text(
                          s.androidAllFilesGranted
                              ? 'Concedido (Acceso total) · Vigilando ${s.localSyncPath}'
                              : s.androidStorageGranted
                                  ? 'Solo galería básica activa · Pulsa «Activar» para conceder «Acceso total a archivos» y vigilar en segundo plano'
                                  : s.androidPartialStorageOnly
                                      ? 'Acceso limitado: los archivos nuevos no se detectarán. Activa «Acceso total»'
                                      : (s.androidPhotoPermissionGranted && !s.androidVideoPermissionGranted)
                                          ? 'Falta permiso de vídeos · Solo fotos activas'
                                          : (!s.androidPhotoPermissionGranted && s.androidVideoPermissionGranted)
                                              ? 'Falta permiso de fotos · Solo vídeos activos'
                                              : 'Pendiente de activar',
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                        action: s.androidAllFilesGranted
                            ? OutlinedButton(
                                onPressed: s.requestAndroidStoragePermission,
                                child: const Text('Revisar'),
                              )
                            : FilledButton.tonal(
                                onPressed: s.requestAndroidStoragePermission,
                                child: const Text('Activar'),
                              ),
                      ),
                      ResponsiveActionTile(
                        leading: Icon(
                          s.androidNotificationsGranted
                              ? Icons.notifications_rounded
                              : Icons.notifications_off_outlined,
                          color: s.androidNotificationsGranted
                              ? const Color(0xFF22C55E)
                              : const Color(0xFFF59E0B),
                        ),
                        title: const Text('Permiso de notificaciones'),
                        subtitle: Text(
                          s.androidNotificationsGranted
                              ? 'Concedido · Permite mantener visible el servicio en segundo plano'
                              : 'Desactivado · Actívalo para que el servicio persistente funcione sin cortes',
                        ),
                        action: s.androidNotificationsGranted
                            ? OutlinedButton(
                                onPressed: s.requestAndroidNotificationPermission,
                                child: const Text('Ajustes'),
                              )
                            : FilledButton.tonal(
                                onPressed: s.requestAndroidNotificationPermission,
                                child: const Text('Activar'),
                              ),
                      ),
                      ResponsiveActionTile(
                        leading: Icon(
                          s.androidBatteryExempt
                              ? Icons.battery_charging_full_rounded
                              : Icons.battery_saver_rounded,
                          color: s.androidBatteryExempt
                              ? const Color(0xFF22C55E)
                              : const Color(0xFFF59E0B),
                        ),
                        title: const Text('Batería sin restricciones (Segundo plano)'),
                        subtitle: Text(
                          s.androidBatteryExempt
                              ? 'Sin restricciones (Activado) · Android no pausará las subidas en segundo plano'
                              : 'Restringida · Pulsa «Permitir» para quitar el ahorro de batería y subir con la pantalla apagada',
                        ),
                        action: s.androidBatteryExempt
                            ? OutlinedButton(
                                onPressed: s.openAndroidBatterySettings,
                                child: const Text('Ajustes'),
                              )
                            : FilledButton.tonal(
                                onPressed: s.requestAndroidBatteryExempt,
                                child: const Text('Permitir'),
                              ),
                      ),
                      ResponsiveActionTile(
                        leading: Icon(
                          (s.isHonorOrHuaweiDevice && s.androidAutoStartAcked)
                              ? Icons.verified_outlined
                              : Icons.rocket_launch_outlined,
                          color: (s.isHonorOrHuaweiDevice && s.androidAutoStartAcked)
                              ? const Color(0xFF22C55E)
                              : (s.isHonorOrHuaweiDevice
                                  ? const Color(0xFFF59E0B)
                                  : scheme.primary),
                        ),
                        title: Text(
                          s.isHonorOrHuaweiDevice
                              ? 'Inicio de aplicaciones (Honor / MagicOS)'
                              : 'Segundo plano del fabricante',
                        ),
                        subtitle: Text(
                          s.isHonorOrHuaweiDevice
                              ? (s.androidAutoStartAcked
                                  ? 'Configurado · Desactiva «Gestionar automáticamente» y mantén los 3 interruptores activos'
                                  : 'En Honor/Huawei, busca CucuDrive, desactiva «Gestionar automáticamente» y activa Inicio automático, Inicio secundario y Ejecutar en segundo plano')
                              : 'Abre el gestor de inicio automático y segundo plano de tu móvil si el sistema detiene las subidas al cerrar la app',
                        ),
                        action: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            OutlinedButton(
                              onPressed: s.openAndroidAutoStartSettings,
                              child: const Text('Abrir'),
                            ),
                            if (s.isHonorOrHuaweiDevice)
                              FilterChip(
                                label: Text(s.androidAutoStartAcked ? 'Listo' : 'Marcar listo'),
                                selected: s.androidAutoStartAcked,
                                onSelected: (v) => s.setAndroidAutoStartAcked(v),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                      ],
                      if (_tab == _SettingsTab.appearance) ...[
                SectionCard(
                  title: 'TEMA VISUAL',
                  subtitle: 'Identidad azul noche de CucuMail y temas personalizables',
                  children: [
                    RadioGroup<ThemeChoice>(
                      groupValue: s.theme,
                      onChanged: (ThemeChoice? v) {
                        if (v != null) s.setTheme(v);
                      },
                      child: Column(
                        children: [
                          for (final choice in ThemeChoice.values)
                            RadioListTile<ThemeChoice>(
                              value: choice,
                              title: Text(choice.label),
                              subtitle: Text(choice.description),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),

                SectionCard(
                  title: 'COLOR DE ACENTO',
                  subtitle: 'Color de botones, píldoras de estado y elementos seleccionados',
                  padding: const EdgeInsets.all(16),
                  children: [
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        for (final a in accents)
                          InkWell(
                            borderRadius: BorderRadius.circular(24),
                            onTap: () => s.setAccent(a),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              decoration: BoxDecoration(
                                color: s.accent.id == a.id
                                    ? a.color.withValues(alpha: 0.22)
                                    : scheme.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(24),
                                border: Border.all(
                                  color: s.accent.id == a.id
                                      ? a.color
                                      : scheme.outlineVariant.withValues(alpha: 0.4),
                                  width: s.accent.id == a.id ? 1.8 : 1,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 14,
                                    height: 14,
                                    decoration: BoxDecoration(
                                      color: a.color,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    a.label,
                                    style: t.labelMedium?.copyWith(
                                      fontWeight:
                                          s.accent.id == a.id ? FontWeight.w700 : FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
                SectionCard(
                  title: tr('settings.language_section'),
                  subtitle: _isAndroid
                      ? tr('settings.language_subtitle_android')
                      : tr('settings.language_subtitle'),
                  padding: const EdgeInsets.all(16),
                  children: [
                    ListenableBuilder(
                      listenable: CucuI18n.instance,
                      builder: (context, _) {
                        final i18n = CucuI18n.instance;
                        final langs = i18n.availableLanguages;
                        final validValues = <String>{
                          CucuI18n.autoCode,
                          for (final l in langs) l.code,
                        };
                        final currentVal = validValues.contains(i18n.selectedCode)
                            ? i18n.selectedCode
                            : CucuI18n.defaultCode;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            DropdownButtonFormField<String>(
                              initialValue: currentVal,
                              isExpanded: true,
                              decoration: InputDecoration(
                                labelText: tr('settings.language_label'),
                                prefixIcon: const Icon(Icons.translate_rounded, size: 19),
                                isDense: true,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                              items: [
                                DropdownMenuItem<String>(
                                  value: CucuI18n.autoCode,
                                  child: Text(tr('settings.language_auto')),
                                ),
                                for (final lang in langs)
                                  DropdownMenuItem<String>(
                                    value: lang.code,
                                    child: Text(
                                      _isAndroid
                                          ? lang.nativeName
                                          : (lang.isExternal
                                              ? '${lang.nativeName} (${lang.code}.conf · ${tr('settings.language_external_badge')})'
                                              : '${lang.nativeName} (${lang.code}.conf)'),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged: (v) {
                                if (v != null) s.setLanguageCode(v);
                              },
                            ),
                            if (!_isAndroid) ...[
                              const SizedBox(height: 12),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  OutlinedButton.icon(
                                    onPressed: () async {
                                      try {
                                        final file = await i18n.exportTemplateFile();
                                        if (context.mounted) {
                                          ScaffoldMessenger.of(context).showSnackBar(
                                            SnackBar(
                                              content: Text(
                                                tr('settings.language_exported', {'path': file.path}),
                                              ),
                                            ),
                                          );
                                        }
                                      } catch (e) {
                                        if (context.mounted) {
                                          ScaffoldMessenger.of(context).showSnackBar(
                                            SnackBar(content: Text('$e')),
                                          );
                                        }
                                      }
                                    },
                                    icon: const Icon(Icons.note_add_outlined, size: 17),
                                    label: Text(tr('settings.language_export_btn')),
                                  ),
                                  if (Platform.isLinux && i18n.userIdiomasDir != null)
                                    OutlinedButton.icon(
                                      onPressed: () async {
                                        final dir = i18n.userIdiomasDir!;
                                        await dir.create(recursive: true);
                                        try {
                                          await Process.start(
                                            'xdg-open',
                                            [dir.path],
                                            mode: ProcessStartMode.detached,
                                          );
                                        } catch (_) {}
                                      },
                                      icon: const Icon(Icons.folder_open_rounded, size: 17),
                                      label: Text(tr('settings.language_open_dir')),
                                    ),
                                  TextButton.icon(
                                    onPressed: () async {
                                      await i18n.reloadExternalLanguages();
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(context).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              tr('settings.language_reloaded', {
                                                'count': i18n.availableLanguages.length,
                                              }),
                                            ),
                                          ),
                                        );
                                      }
                                    },
                                    icon: const Icon(Icons.refresh_rounded, size: 17),
                                    label: Text(tr('settings.language_reload')),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        );
                      },
                    ),
                  ],
                ),
                      ],
                      if (_tab == _SettingsTab.info) ...[
                const UpdateSettingsCard(),
                SectionCard(
                  title: tr('help.title').toUpperCase(),
                  subtitle: _isAndroid
                      ? tr('help.subtitle_android')
                      : tr('help.subtitle_desktop'),
                  children: [
                    ListTile(
                      leading: Icon(Icons.help_outline_rounded, color: scheme.primary),
                      title: Text(tr('help.title')),
                      subtitle: Text(
                        _isAndroid
                            ? tr('help.subtitle_android')
                            : tr('help.subtitle_desktop'),
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () {
                        if (widget.onOpenHelp != null) {
                          widget.onOpenHelp!();
                        } else {
                          HelpDialog.show(context);
                        }
                      },
                    ),
                  ],
                ),
                SectionCard(
                  title: CucuI18n.instance.isSpanish
                      ? 'DIAGNÓSTICO Y REGISTROS'
                      : 'DIAGNOSTICS & LOGS',
                  subtitle: CucuI18n.instance.isSpanish
                      ? 'Registro técnico saneado (sin contraseñas ni tokens) para reportar problemas'
                      : 'Sanitized technical log (no passwords or tokens) to report issues',
                  padding: const EdgeInsets.all(16),
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.bug_report_outlined, color: scheme.primary, size: 22),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    CucuI18n.instance.isSpanish
                                        ? 'Registro de diagnóstico de CucuDrive'
                                        : 'CucuDrive diagnostic log',
                                    style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    _isAndroid
                                        ? (CucuI18n.instance.isSpanish
                                            ? 'Incluye versión, estado de permisos/batería y últimos errores de sincronización y bóveda, ocultando automáticamente tokens y secretos.'
                                            : 'Includes version, permissions/battery status, and recent sync & vault logs with tokens automatically redacted.')
                                        : (CucuI18n.instance.isSpanish
                                            ? 'Archivo local: ${s.logFile.path}\nIncluye sincronización, bóveda, unidad virtual y backups, ocultando automáticamente tokens y secretos.'
                                            : 'Local file: ${s.logFile.path}\nIncludes sync, vault, virtual drive, and backups with tokens automatically redacted.'),
                                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              onPressed: () => _exportDiagnosticLog(context),
                              icon: Icon(
                                _isAndroid ? Icons.share_rounded : Icons.download_rounded,
                                size: 17,
                              ),
                              label: Text(
                                _isAndroid
                                    ? (CucuI18n.instance.isSpanish
                                        ? 'Compartir / Exportar log'
                                        : 'Share / Export log')
                                    : (CucuI18n.instance.isSpanish
                                        ? 'Exportar log (.log)'
                                        : 'Export log (.log)'),
                              ),
                            ),
                            OutlinedButton.icon(
                              onPressed: () => _showDiagnosticLogViewer(context),
                              icon: const Icon(Icons.article_outlined, size: 17),
                              label: Text(
                                CucuI18n.instance.isSpanish ? 'Ver registro' : 'View log',
                              ),
                            ),
                            if (!_isAndroid && Platform.isLinux)
                              OutlinedButton.icon(
                                onPressed: _openLogsDirectoryOnLinux,
                                icon: const Icon(Icons.folder_open_rounded, size: 17),
                                label: Text(
                                  CucuI18n.instance.isSpanish
                                      ? 'Abrir carpeta de logs'
                                      : 'Open logs folder',
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
                SectionCard(
                  title: tr('settings.about_section'),
                  subtitle: tr('settings.licenses_subtitle'),
                  children: [
                    ListTile(
                      leading: Icon(Icons.info_outline_rounded, color: scheme.primary),
                      title: Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(tr('settings.about_cucudrive')),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: cucuBlue.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'v$appVersion',
                              style: t.labelSmall?.copyWith(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: cucuBlue,
                              ),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: scheme.tertiaryContainer.withValues(alpha: 0.75),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'GNU GPLv3',
                              style: t.labelSmall?.copyWith(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: scheme.onTertiaryContainer,
                              ),
                            ),
                          ),
                        ],
                      ),
                      subtitle: Text(tr('settings.about_subtitle')),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _showAboutDialog(context),
                    ),
                    ListTile(
                      leading: Icon(Icons.code_rounded, color: scheme.primary),
                      title: Text(tr('settings.github_title')),
                      subtitle: Text(tr('settings.github_subtitle')),
                      trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                      onTap: () => openExternalUrl(cucuGithubUrl),
                    ),
                    ListTile(
                      leading: Icon(Icons.description_outlined, color: scheme.primary),
                      title: Text(tr('legal.terms_title')),
                      subtitle: Text(tr('legal.terms_subtitle')),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => showTermsOfUseDialog(context),
                    ),
                    ListTile(
                      leading: Icon(Icons.privacy_tip_outlined, color: scheme.primary),
                      title: Text(tr('legal.privacy_title')),
                      subtitle: Text(tr('legal.privacy_subtitle')),
                      trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                      onTap: () => openExternalUrl(cucuPrivacyUrl),
                    ),
                    ListTile(
                      leading: Icon(Icons.gavel_rounded, color: scheme.primary),
                      title: Text(tr('settings.licenses_title')),
                      subtitle: Text(tr('settings.licenses_subtitle')),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _openOpenSourceLicenses(context),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Center(
                    child: Column(
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => openExternalUrl(cucuSoftwareUrl),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            child: Text(
                              tr('settings.about_dev'),
                              style: t.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: scheme.onSurface,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                        const SizedBox(height: 2),
                        const CucuDriveWebLink(centered: true),
                        const SizedBox(height: 2),
                        const CucuDriveGithubLink(centered: true),
                        const SizedBox(height: 6),
                        Text(
                          tr('settings.about_copyright'),
                          style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                      ],
                    ),
                  ),
                ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );

    if (widget.embedded) return content;
    return Scaffold(
      appBar: AppBar(title: Text(tr('nav.settings'))),
      body: content,
    );
  }

  String _formatCutoffDate(DateTime dt) {
    final l = dt.toLocal();
    final dd = l.day.toString().padLeft(2, '0');
    final mm = l.month.toString().padLeft(2, '0');
    final hh = l.hour.toString().padLeft(2, '0');
    final mi = l.minute.toString().padLeft(2, '0');
    return '$dd/$mm/${l.year} $hh:$mi';
  }

  Future<void> _showEditAndroidDeviceFolderDialog(BuildContext context) async {
    final es = CucuI18n.instance.isSpanish;
    final ctrl = TextEditingController(text: s.androidDeviceFolderName);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(es ? 'Carpeta de este móvil' : 'This phone\'s folder'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              es
                  ? 'Las fotos y vídeos de este dispositivo se subirán a una única carpeta dentro de «${AppState.androidAutoUploadFolder}» (sin subcarpetas por fechas).'
                  : 'Photos and videos from this device will be uploaded into a single folder inside "${AppState.androidAutoUploadFolder}" (no date subfolders).',
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: es ? 'Nombre de la carpeta' : 'Folder name',
                hintText: s.detectedAndroidDeviceName.isNotEmpty
                    ? s.detectedAndroidDeviceName
                    : (es ? 'Ej. Mi Móvil' : 'e.g. My Phone'),
                helperText: es
                    ? 'Déjalo vacío para subir directamente a ${AppState.androidAutoUploadFolder}'
                    : 'Leave empty to upload directly to ${AppState.androidAutoUploadFolder}',
                helperMaxLines: 2,
                border: const OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          if (s.detectedAndroidDeviceName.isNotEmpty &&
              s.androidDeviceFolderName != s.detectedAndroidDeviceName)
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(s.detectedAndroidDeviceName),
              child: Text(es ? 'Usar nombre del móvil' : 'Use phone name'),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(es ? 'Cancelar' : 'Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
            child: Text(es ? 'Guardar' : 'Save'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (result != null) {
      s.setAndroidDeviceFolderName(result);
    }
  }

  Widget _buildAndroidMediaPolicyTile(
    BuildContext context, {
    required IconData icon,
    required String title,
    required bool isVideo,
    required AndroidMediaUploadPolicy policy,
    required DateTime? since,
    required ValueChanged<AndroidMediaUploadPolicy> onSelect,
    required VoidCallback onResetNow,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final es = CucuI18n.instance.isSpanish;

    final String allLabel = es ? (isVideo ? 'Todos' : 'Todas') : 'All';
    final String onlyNewLabel =
        es ? (isVideo ? 'Solo nuevos' : 'Solo nuevas') : 'Only new';
    final String offLabel = es ? 'No subir' : 'Don\'t upload';

    final String statusText = switch (policy) {
      AndroidMediaUploadPolicy.all => es
          ? (isVideo
              ? 'Sube los vídeos que ya tienes en el móvil y los nuevos.'
              : 'Sube las fotos que ya tienes en el móvil y las nuevas.')
          : (isVideo
              ? 'Uploads both existing and new videos.'
              : 'Uploads both existing and new photos.'),
      AndroidMediaUploadPolicy.onlyNew => es
          ? (since != null
              ? (isVideo
                  ? 'Solo vídeos nuevos desde el ${_formatCutoffDate(since)} (los anteriores se omiten).'
                  : 'Solo fotos nuevas desde el ${_formatCutoffDate(since)} (las anteriores se omiten).')
              : (isVideo
                  ? 'Solo vídeos nuevos a partir de ahora.'
                  : 'Solo fotos nuevas a partir de ahora.'))
          : (since != null
              ? 'Only new ${isVideo ? 'videos' : 'photos'} since ${_formatCutoffDate(since)}.'
              : 'Only new ${isVideo ? 'videos' : 'photos'} from now on.'),
      AndroidMediaUploadPolicy.disabled => es
          ? (isVideo
              ? 'No se subirán vídeos automáticamente.'
              : 'No se subirán fotos automáticamente.')
          : (isVideo
              ? 'Videos will not be uploaded automatically.'
              : 'Photos will not be uploaded automatically.'),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: scheme.primary, size: 22),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: t.bodyLarge?.copyWith(fontWeight: FontWeight.w500)),
                    const SizedBox(height: 2),
                    Text(
                      statusText,
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (policy == AndroidMediaUploadPolicy.onlyNew)
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: onResetNow,
                  child: Text(es ? 'Desde ahora' : 'From now'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.only(left: 34),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  label: Text(allLabel),
                  selected: policy == AndroidMediaUploadPolicy.all,
                  onSelected: (_) => onSelect(AndroidMediaUploadPolicy.all),
                ),
                ChoiceChip(
                  label: Text(onlyNewLabel),
                  selected: policy == AndroidMediaUploadPolicy.onlyNew,
                  onSelected: (_) => onSelect(AndroidMediaUploadPolicy.onlyNew),
                ),
                ChoiceChip(
                  label: Text(offLabel),
                  selected: policy == AndroidMediaUploadPolicy.disabled,
                  onSelected: (_) => onSelect(AndroidMediaUploadPolicy.disabled),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
