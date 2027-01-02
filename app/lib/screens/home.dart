import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../backup/backup_engine.dart';
import '../backup/backup_models.dart';
import '../i18n.dart';
import '../models.dart';
import '../sync_engine.dart';
import '../theme.dart';
import '../vault/vault_engine.dart';
import '../virtual_drive/webdav_server.dart';
import '../widgets.dart';
import '../window_bar.dart';
import 'backup_events_view.dart';
import 'backups_screen.dart';
import 'drive_revisions_dialog.dart';
import 'drive_share_dialog.dart';
import 'drive_trash_ui.dart';
import 'storage_analyzer_dialog.dart';
import 'help_dialog.dart';
import 'oauth_screen.dart';
import 'photo_viewer.dart';
import 'settings_screen.dart';
import 'update_ui.dart';
import 'vault_screen.dart';

enum _NavTab {
  files('Archivos', Icons.folder_copy_outlined, Icons.folder_copy_rounded),
  vault('Bóveda', Icons.enhanced_encryption_outlined, Icons.enhanced_encryption_rounded),
  backups('Backups', Icons.backup_outlined, Icons.backup_rounded),
  activity('Actividad', Icons.history_outlined, Icons.history_rounded),
  help('Ayuda', Icons.help_outline_rounded, Icons.help_rounded),
  account('Cuenta Drive', Icons.cloud_outlined, Icons.cloud_done_rounded),
  settings('Ajustes', Icons.tune_outlined, Icons.tune_rounded);

  const _NavTab(this.label, this.icon, this.selectedIcon);
  final String label;
  final IconData icon;
  final IconData selectedIcon;

  static List<_NavTab> visibleTabs({required bool isAndroid, required bool isWide}) {
    if (isAndroid || !isWide) {
      // En móvil y ventanas estrechas mantenemos 5 pestañas limpias en NavigationBar
      // y dejamos Ayuda en un icono discreto `?` en la barra superior.
      return const [_NavTab.files, _NavTab.vault, _NavTab.activity, _NavTab.account, _NavTab.settings];
    }
    return _NavTab.values;
  }

  String getDisplayLabel({required bool isAndroid}) {
    switch (this) {
      case _NavTab.files:
        return isAndroid ? tr('nav.files') : tr('nav.sync');
      case _NavTab.vault:
        return CucuI18n.instance.isSpanish ? 'Bóveda' : 'Vault';
      case _NavTab.backups:
        return tr('nav.backups');
      case _NavTab.activity:
        return tr('nav.activity');
      case _NavTab.help:
        return tr('nav.help');
      case _NavTab.account:
        return isAndroid ? tr('nav.account_mobile') : tr('nav.account');
      case _NavTab.settings:
        return tr('nav.settings');
    }
  }

  IconData getDisplayIcon({required bool isAndroid}) {
    if (this == _NavTab.files && !isAndroid) {
      return Icons.cloud_sync_outlined;
    }
    return icon;
  }

  IconData getDisplaySelectedIcon({required bool isAndroid}) {
    if (this == _NavTab.files && !isAndroid) {
      return Icons.cloud_sync_rounded;
    }
    return selectedIcon;
  }
}

enum _FileFilter {
  all('Todos'),
  savedByHash('Ahorrados (MD5 igual)'),
  synced('Sincronizados'),
  folders('Carpetas'),
  photos('Fotos');

  const _FileFilter(this.label);
  final String label;

  static List<_FileFilter> visibleFor({required bool isAndroid, required bool uploadOnlyMode}) {
    if (isAndroid && uploadOnlyMode) {
      return const [_FileFilter.all, _FileFilter.folders, _FileFilter.photos];
    }
    return const [_FileFilter.all, _FileFilter.savedByHash, _FileFilter.synced, _FileFilter.folders];
  }
}

enum _ActivitySourceFilter {
  all,
  sync,
  vault,
  backups,
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.state,
    this.backupManager,
    this.virtualDrive,
    this.vaultEngine,
    this.isAndroidOverride,
  });
  final AppState state;
  final BackupManager? backupManager;
  final CucuVirtualDriveService? virtualDrive;
  final VaultEngine? vaultEngine;
  final bool? isAndroidOverride;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  bool get _isAndroid => widget.isAndroidOverride ?? Platform.isAndroid;
  _NavTab _tab = _NavTab.files;
  _FileFilter _filter = _FileFilter.all;
  _ActivitySourceFilter _activityFilter = _ActivitySourceFilter.all;
  String _currentFolder = '';
  String? _selectedPath;
  final Set<String> _multiSelectedPaths = <String>{};
  bool _isBulkBusy = false;
  bool _androidSetupBannerDismissed = false;
  bool _androidHealthBannerDismissed = false;
  final TextEditingController _searchCtrl = TextEditingController();

  bool get _isMultiSelecting => _multiSelectedPaths.isNotEmpty;

  void _toggleMultiSelect(String relPath) {
    _updateExplorerState(() {
      if (_multiSelectedPaths.contains(relPath)) {
        _multiSelectedPaths.remove(relPath);
      } else {
        _multiSelectedPaths.add(relPath);
      }
    });
  }

  void _clearMultiSelection() {
    if (_multiSelectedPaths.isEmpty) return;
    _updateExplorerState(_multiSelectedPaths.clear);
  }

  void _toggleSelectAllVisible(List<SyncEntry> visibleItems) {
    if (visibleItems.isEmpty) return;
    final allSelected = visibleItems.every((e) => _multiSelectedPaths.contains(e.relativePath));
    _updateExplorerState(() {
      if (allSelected) {
        _multiSelectedPaths.clear();
      } else {
        for (final item in visibleItems) {
          _multiSelectedPaths.add(item.relativePath);
        }
      }
    });
  }

  List<SyncEntry> _resolveSelectedEntries(List<SyncEntry> visibleItems) {
    final byPath = {for (final item in visibleItems) item.relativePath: item};
    final result = <SyncEntry>[];
    for (final path in _multiSelectedPaths) {
      final found = byPath[path] ?? s.entryByPath(path);
      if (found != null) {
        result.add(found);
      }
    }
    return result;
  }
  final ValueNotifier<int> _explorerRevision = ValueNotifier<int>(0);
  StreamSubscription<String>? _noticeSub;
  BackupManager? _ownedBackupManager;
  CucuVirtualDriveService? _ownedVirtualDrive;
  VaultEngine? _ownedVaultEngine;

  AppState get s => widget.state;
  BackupManager? get _backupManager => widget.backupManager ?? _ownedBackupManager;
  CucuVirtualDriveService? get _virtualDrive => widget.virtualDrive ?? _ownedVirtualDrive;
  VaultEngine? get _vaultEngine => widget.vaultEngine ?? _ownedVaultEngine;

  void _updateExplorerState(VoidCallback fn) {
    if (mounted) {
      setState(fn);
    } else {
      fn();
    }
    _explorerRevision.value++;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.vaultEngine == null) {
      _ownedVaultEngine = VaultEngine(
        supportDir: s.supportDir,
        backendProvider: () => s.activeDriveBackend,
        cloudOnly: _isAndroid,
        enableBackgroundWatchers: !_isAndroid && !Platform.environment.containsKey('FLUTTER_TEST'),
        integrateWithDesktop: !_isAndroid && !Platform.environment.containsKey('FLUTTER_TEST'),
        onLog: s.logExternal,
      );
    }
    unawaited(_vaultEngine?.init());
    if (!_isAndroid) {
      if (widget.backupManager == null) {
        _ownedBackupManager = BackupManager(
          supportDir: s.supportDir,
          backendProvider: () => s.activeDriveBackend,
          onLog: s.logExternal,
          onBackgroundCleanupCompleted: () => unawaited(s.refreshDriveQuota()),
          onScheduledBackupFailed: (plan, err) {
            if (err is BackupMissingFilesWarning) {
              unawaited(
                s.notifyBackupShieldWarning(
                  plan.name,
                  missingCount: err.missingCount,
                  totalActiveCount: err.totalActiveCount,
                ),
              );
            } else {
              unawaited(s.notifyBackupFailure(plan.name, '$err'));
            }
          },
        );
      }
      if (widget.virtualDrive == null) {
        _ownedVirtualDrive = CucuVirtualDriveService(
          supportDir: s.supportDir,
          backendProvider: () => s.activeDriveBackend,
          remoteRootFolderProvider: () => s.remoteRootFolderName,
          cacheLimitBytes: s.virtualDriveCacheLimitMb * 1024 * 1024,
          onCloudWrite: s.notifyVirtualDriveWrite,
          onLog: s.logExternal,
        );
      }
      final enableSched = !Platform.environment.containsKey('FLUTTER_TEST');
      unawaited(_backupManager?.init(enableScheduler: enableSched));
      s.addShutdownHook(_onAppShutdown);
      if (enableSched &&
          s.virtualDriveEnabled &&
          s.connectionMode != ConnectionMode.unconfigured) {
        unawaited(_virtualDrive?.mount());
      }
    }
    if (Platform.isLinux) {
      setOnWindowRestored(() {
        if (mounted) setState(() {});
        _explorerRevision.value++;
      });
      setOnDesktopActionRequested(_handleExternalDesktopAction);
      if (!Platform.environment.containsKey('FLUTTER_TEST')) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          final pending = await consumePendingDesktopAction();
          if (pending != null && mounted) {
            _handleExternalDesktopAction(pending.action, pending.payload);
          }
        });
      }
    }
    _searchCtrl.addListener(() {
      if (mounted) setState(() {});
      _explorerRevision.value++;
    });
    _noticeSub = s.notices.listen((msg) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      }
    });
    final openTab = Platform.environment['CUCU_OPEN_TAB'];
    if (openTab == 'vault') {
      _tab = _NavTab.vault;
    } else if (openTab == 'backups' && !_isAndroid) {
      _tab = _NavTab.backups;
    } else if (openTab == 'activity') {
      _tab = _NavTab.activity;
    } else if (openTab == 'help') {
      _tab = _NavTab.help;
    } else if (openTab == 'account') {
      _tab = _NavTab.account;
    } else if (openTab == 'settings') {
      _tab = _NavTab.settings;
    } else if (s.connectionMode == ConnectionMode.unconfigured) {
      // Arranque directo en Cuenta Drive cuando todavía no se ha vinculado ninguna cuenta
      _tab = _NavTab.account;
    }
  }

  Future<void> _toggleVirtualDrive(bool enable) async {
    final vd = _virtualDrive;
    if (vd == null) return;
    if (enable && s.connectionMode == ConnectionMode.unconfigured) {
      setState(() => _tab = _NavTab.account);
      return;
    }
    s.setVirtualDriveEnabled(enable);
    try {
      if (enable) {
        await vd.mount();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('vdrive.mounted_snack'))),
          );
        }
      } else {
        await vd.unmount();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('vdrive.unmounted_snack'))),
          );
        }
      }
    } catch (e) {
      s.setVirtualDriveEnabled(false);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('vdrive.mount_error', {'error': e}))),
        );
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      _vaultEngine?.prepareForShutdownSync();
      return;
    }
    if (state == AppLifecycleState.resumed) {
      if (mounted) setState(() {});
      WidgetsBinding.instance.scheduleFrame();
      if (_isAndroid) {
        s.refreshAndroidPermissions().then((_) {
          final hasAnyMedia = s.androidStorageGranted ||
              s.androidPhotoPermissionGranted ||
              s.androidVideoPermissionGranted ||
              s.androidPartialStorageOnly;
          if (hasAnyMedia && s.connectionMode != ConnectionMode.unconfigured) {
            s.performFastCheck(reason: 'Vuelta a la app en Android');
          }
        });
      }
    }
  }

  void _onAppShutdown() {
    _vaultEngine?.prepareForShutdownSync();
    _virtualDrive?.unmountAndWipeSync();
  }

  @override
  void dispose() {
    s.removeShutdownHook(_onAppShutdown);
    if (Platform.isLinux) {
      setOnWindowRestored(null);
      setOnDesktopActionRequested(null);
    }
    WidgetsBinding.instance.removeObserver(this);
    _noticeSub?.cancel();
    _ownedVaultEngine?.dispose();
    _ownedVirtualDrive?.dispose();
    _ownedBackupManager?.dispose();
    _searchCtrl.dispose();
    _explorerRevision.dispose();
    super.dispose();
  }

  bool get _isBrowsingHierarchy =>
      _searchCtrl.text.trim().isEmpty && _filter == _FileFilter.all;

  void _navigateToFolder(String folderRelPath) {
    _updateExplorerState(() {
      _currentFolder = folderRelPath;
      _selectedPath = folderRelPath;
      _multiSelectedPaths.clear();
      _searchCtrl.clear();
      _filter = _FileFilter.all;
    });
    if (_isAndroid && s.uploadOnlyMode) {
      s.ensureRemoteFolderChildrenLoaded(folderRelPath);
    }
  }

  void _enterFolder(String folderRelPath) => _navigateToFolder(folderRelPath);

  void _goUpFolder() {
    if (_currentFolder.isEmpty) return;
    final idx = _currentFolder.lastIndexOf('/');
    final parent = idx <= 0 ? '' : _currentFolder.substring(0, idx);
    _navigateToFolder(parent);
  }

  int _countItemsInFolder(String folderRelPath) => s.countItemsInFolder(folderRelPath);

  bool _isAutoUploadFolder(String folder) {
    final norm = folder.trim().toLowerCase();
    final target = AppState.androidAutoUploadFolder.toLowerCase();
    return norm == target ||
        norm.startsWith('$target/') ||
        norm == 'subidas automaticas' ||
        norm.startsWith('subidas automaticas/');
  }

  List<SyncEntry> _filteredEntries() {
    final q = _searchCtrl.text.trim().toLowerCase();
    if (!_isBrowsingHierarchy) {
      final filtered = s.entries.where((e) {
        if (_filter == _FileFilter.savedByHash && !e.savedByHashDeduplication) return false;
        if (_filter == _FileFilter.synced && e.isFolder) return false;
        if (_filter == _FileFilter.folders && !e.isFolder) return false;
        if (_filter == _FileFilter.photos && !e.isImage) return false;
        if (q.isNotEmpty) {
          return e.relativePath.toLowerCase().contains(q) ||
              (e.localMd5?.toLowerCase().contains(q) ?? false);
        }
        return true;
      }).toList();
      if (_filter == _FileFilter.photos) {
        filtered.sort((a, b) {
          final byDate = b.modifiedAt.compareTo(a.modifiedAt);
          if (byDate != 0) return byDate;
          return b.name.toLowerCase().compareTo(a.name.toLowerCase());
        });
      }
      return filtered;
    }

    // Explorador jerárquico por carpetas dentro de CucuDrive
    final prefix = _currentFolder.isEmpty ? '' : '$_currentFolder/';
    final directByRelPath = <String, SyncEntry>{};

    for (final e in s.entries) {
      if (_currentFolder.isNotEmpty && !e.relativePath.startsWith(prefix)) {
        continue;
      }
      final remainder = _currentFolder.isEmpty
          ? e.relativePath
          : e.relativePath.substring(prefix.length);
      if (remainder.isEmpty) continue;

      final slashIdx = remainder.indexOf('/');
      if (slashIdx == -1) {
        // Es hijo directo de la carpeta actual
        directByRelPath[e.relativePath] = e;
      } else {
        // Pertenece a una subcarpeta: nos aseguramos de que la subcarpeta aparezca
        final subName = remainder.substring(0, slashIdx);
        final subRel = _currentFolder.isEmpty ? subName : '$_currentFolder/$subName';
        directByRelPath.putIfAbsent(
          subRel,
          () => SyncEntry(
            relativePath: subRel,
            name: subName,
            isFolder: true,
            size: 0,
            modifiedAt: e.modifiedAt,
            status: SyncItemStatus.synced,
            lastActionSummary: 'Carpeta en CucuDrive',
          ),
        );
      }
    }

    final list = directByRelPath.values.toList();
    final sortByDateDesc = _isAutoUploadFolder(_currentFolder);
    list.sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      if (sortByDateDesc && !a.isFolder) {
        final byDate = b.modifiedAt.compareTo(a.modifiedAt);
        if (byDate != 0) return byDate;
        return b.name.toLowerCase().compareTo(a.name.toLowerCase());
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return list;
  }

  Future<void> _openLocalFolder() async {
    try {
      await Process.run('xdg-open', [s.localSyncPath]);
    } catch (_) {}
  }

  Future<void> _openGoogleDriveWeb() async {
    final rootId = s.remoteRootFolderId;
    final cleanRemoteRoot = s.remoteRootFolderName.trim();
    final Uri uri;
    if (cleanRemoteRoot.isEmpty || cleanRemoteRoot == '/') {
      uri = Uri.parse('https://drive.google.com/drive/my-drive');
    } else if (rootId != null && rootId.isNotEmpty && rootId != 'root' && rootId != 'simulated_root') {
      uri = Uri.parse('https://drive.google.com/drive/folders/$rootId');
    } else {
      uri = Uri.parse('https://drive.google.com/drive/search?q=${Uri.encodeComponent(s.remoteRootFolderName)}');
    }
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return;
      }
    } catch (_) {}
    try {
      await Process.run('xdg-open', [uri.toString()]);
    } catch (_) {}
  }

  Future<void> _openFileOrFolder(String relPath) async {
    final fullPath = p.joinAll([s.localSyncPath, ...relPath.split('/')]);
    final file = File(fullPath);
    if (file.existsSync()) {
      try {
        await Process.run('xdg-open', [fullPath]);
        return;
      } catch (_) {}
    }
    _showInFolder(relPath);
  }

  Future<void> _showInFolder(String relPath) async {
    final fullPath = p.joinAll([s.localSyncPath, ...relPath.split('/')]);
    final parentDir = p.dirname(fullPath);
    if (Directory(parentDir).existsSync()) {
      try {
        await Process.run('xdg-open', [parentDir]);
        return;
      } catch (_) {}
    }
    _openLocalFolder();
  }

  Future<void> _showIntegratedExplorerModal({_FileFilter? initialFilter}) async {
    if (initialFilter != null) {
      _filter = initialFilter;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return ListenableBuilder(
          listenable: Listenable.merge([s, _searchCtrl, _explorerRevision]),
          builder: (dialogCtx, _) {
            final canPop = _currentFolder.isEmpty;
            return PopScope(
              canPop: canPop,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop && _currentFolder.isNotEmpty) {
                  _goUpFolder();
                }
              },
              child: Dialog.fullscreen(
                backgroundColor: scheme.surface,
                child: Scaffold(
                  appBar: AppBar(
                    title: const Text('Explorador de metadatos de CucuDrive'),
                    actions: [
                      TextButton.icon(
                        onPressed: () => Navigator.pop(dialogCtx),
                        icon: const Icon(Icons.close_rounded, size: 20),
                        label: const Text('Cerrar'),
                      ),
                      const SizedBox(width: 8),
                    ],
                  ),
                  body: _buildFilesTab(dialogCtx, isWide: true),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _pickAndUploadFilesToCurrentFolder() async {
    try {
      final picked = await FilePicker.pickFiles(
        dialogTitle: 'Seleccionar archivos para subir a CucuDrive',
        type: FileType.any,
      );
      if (picked.isEmpty) return;
      final files = picked
          .where((f) => f.path != null)
          .map((f) => File(f.path!))
          .toList();
      if (files.isEmpty) return;
      await s.uploadFilesIntoFolder(files, _currentFolder);
    } catch (_) {}
  }

  Future<void> _promptCreateNewFolder() async {
    final ctrl = TextEditingController();
    final createdName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Nueva carpeta en CucuDrive'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            labelText: 'Nombre de la carpeta',
            hintText: _currentFolder.isEmpty
                ? 'En la raíz de CucuDrive'
                : 'Dentro de $_currentFolder',
          ),
          onSubmitted: (val) => Navigator.pop(ctx, val),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text),
            child: const Text('Crear'),
          ),
        ],
      ),
    );
    if (createdName != null && createdName.trim().isNotEmpty) {
      await s.createNewSubfolder(_currentFolder, createdName);
    }
  }

  Future<void> _openSelectedItem(SyncEntry entry) async {
    if (entry.isFolder) {
      _enterFolder(entry.relativePath);
      return;
    }
    if (_isAndroid) {
      final file = await s.ensureLocalFileForOpen(entry);
      if (file == null || !mounted) return;
      final lower = entry.name.toLowerCase();
      final isImg = lower.endsWith('.png') ||
          lower.endsWith('.jpg') ||
          lower.endsWith('.jpeg') ||
          lower.endsWith('.webp') ||
          lower.endsWith('.gif');
      final isTxt = lower.endsWith('.txt') ||
          lower.endsWith('.md') ||
          lower.endsWith('.csv') ||
          lower.endsWith('.json') ||
          lower.endsWith('.log');

      if (isImg || isTxt) {
        await _showBuiltInPreviewDialog(entry, file, isImg: isImg);
      } else {
        final ok = await s.openAndroidFileWithSystem(file);
        if (!ok && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Archivo descargado en: ${file.path}')),
          );
        }
      }
      return;
    }
    final fullPath = p.joinAll([s.localSyncPath, ...entry.relativePath.split('/')]);
    try {
      await Process.run('xdg-open', [fullPath]);
    } catch (_) {}
  }

  Future<void> _showBuiltInPreviewDialog(
    SyncEntry entry,
    File file, {
    required bool isImg,
  }) async {
    String? textContent;
    if (!isImg) {
      try {
        textContent = await file.readAsString();
      } catch (e) {
        textContent = 'No se pudo leer como texto: $e';
      }
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        return Dialog.fullscreen(
          backgroundColor: scheme.surface,
          child: Scaffold(
            appBar: AppBar(
              title: Text(entry.name, overflow: TextOverflow.ellipsis),
              actions: [
                if (_isAndroid)
                  TextButton.icon(
                    onPressed: () => s.openAndroidFileWithSystem(file),
                    icon: const Icon(Icons.open_in_new_rounded, size: 18),
                    label: const Text('Abrir con otra app'),
                  ),
              ],
            ),
            body: isImg
                ? Center(
                    child: InteractiveViewer(
                      minScale: 0.5,
                      maxScale: 4.0,
                      child: Image.file(file, fit: BoxFit.contain),
                    ),
                  )
                : SingleChildScrollView(
                    padding: const EdgeInsets.all(18),
                    child: SelectableText(
                      textContent ?? '',
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontFamily: 'monospace',
                        fontSize: 13,
                      ),
                    ),
                  ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final bm = _backupManager;
    final vd = _virtualDrive;
    final ve = _vaultEngine;
    final listenables = <Listenable>[s, CucuI18n.instance, ?bm, ?vd, ?ve];
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (context, _) {
        final isWideHint = MediaQuery.sizeOf(context).width >= 860;
        final canPop = !(_tab == _NavTab.files && (_isMultiSelecting || _currentFolder.isNotEmpty)) &&
            !(!isWideHint && _tab == _NavTab.help);
        return PopScope(
          canPop: canPop,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) {
              if (_tab == _NavTab.files && _isMultiSelecting) {
                _clearMultiSelection();
              } else if (_tab == _NavTab.help) {
                setState(() => _tab = _NavTab.files);
              } else if (_currentFolder.isNotEmpty) {
                _goUpFolder();
              }
            }
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isWide = constraints.maxWidth >= 860;
              if (isWide) {
                return _buildWideDesktop(context);
              }
              return _buildNarrowMobile(context);
            },
          ),
        );
      },
    );
  }

  ({int errors, int warnings, int total}) _countUnreviewedActivityAlerts() {
    final bm = _backupManager;
    final ve = _vaultEngine;
    final backupErrors = bm?.unreviewedErrorCount ?? 0;
    final backupWarnings = bm?.unreviewedWarningCount ?? 0;
    final syncErrors = s.unreviewedActivityErrorCount;
    final vaultErrors = ve?.unreviewedErrorCount ?? 0;
    final vaultWarnings = (ve?.unreviewedAlertCount ?? 0) - vaultErrors;
    final errors = backupErrors + syncErrors + vaultErrors;
    final warnings = backupWarnings + vaultWarnings;
    return (errors: errors, warnings: warnings, total: errors + warnings);
  }

  Future<void> _markAllActivityAlertsReviewed() async {
    s.markAllActivityAlertsReviewed();
    _vaultEngine?.markAllAlertsReviewed();
    await _backupManager?.markAllAlertsReviewed();
  }

  Widget _buildWideDesktop(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final alerts = _countUnreviewedActivityAlerts();

    return Scaffold(
      body: Row(
        children: [
          // Barra lateral izquierda de navegación (superficie surfaceContainerLow)
          Container(
            width: 228,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              border: Border(
                right: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildBrandHeader(context),
                const SizedBox(height: 8),
                for (final item in _NavTab.visibleTabs(isAndroid: _isAndroid, isWide: true))
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                    child: Material(
                      color: _tab == item ? scheme.primaryContainer : Colors.transparent,
                      borderRadius: BorderRadius.circular(14),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: () => setState(() => _tab = item),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                          child: Row(
                            children: [
                              Icon(
                                _tab == item
                                    ? item.getDisplaySelectedIcon(isAndroid: _isAndroid)
                                    : item.getDisplayIcon(isAndroid: _isAndroid),
                                size: 20,
                                color: _tab == item
                                    ? scheme.onPrimaryContainer
                                    : scheme.onSurfaceVariant,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  item.getDisplayLabel(isAndroid: _isAndroid),
                                  style: TextStyle(
                                    color: _tab == item
                                        ? scheme.onPrimaryContainer
                                        : scheme.onSurface,
                                    fontWeight:
                                        _tab == item ? FontWeight.w700 : FontWeight.w500,
                                    fontSize: 14,
                                  ),
                                ),
                              ),
                              if (item == _NavTab.activity && alerts.total > 0)
                                Container(
                                  key: const Key('sidebar_activity_alert_badge'),
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    color: alerts.errors > 0 ? scheme.error : cucuBeak,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '${alerts.total}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      height: 1.1,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                const Spacer(),
                _buildSidebarQuotaCard(context),
              ],
            ),
          ),

          // Área principal derecha
          Expanded(
            child: Column(
              children: [
                _buildTopStatusBar(context, isWide: true),
                const UpdateBanner(),
                Expanded(child: _buildCurrentTabBody(context, isWide: true)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNarrowMobile(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final navTabs = _NavTab.visibleTabs(isAndroid: _isAndroid, isWide: false);
    final selectedNavIdx = navTabs.indexOf(_tab);
    final alerts = _countUnreviewedActivityAlerts();
    Widget navIcon(IconData iconData, _NavTab item) {
      final icon = Icon(iconData);
      if (item == _NavTab.activity && alerts.total > 0) {
        return Badge(
          backgroundColor: alerts.errors > 0 ? scheme.error : cucuBeak,
          label: Text('${alerts.total}'),
          child: icon,
        );
      }
      return icon;
    }
    return Scaffold(
      body: Column(
        children: [
          Container(
            color: scheme.surfaceContainerLow,
            child: SafeArea(
              bottom: false,
              child: _buildTopStatusBar(context, isWide: false),
            ),
          ),
          const UpdateBanner(),
          Expanded(child: _buildCurrentTabBody(context, isWide: false)),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: selectedNavIdx >= 0 ? selectedNavIdx : 0,
        onDestinationSelected: (idx) => setState(() {
          _multiSelectedPaths.clear();
          _tab = navTabs[idx];
        }),
        destinations: [
          for (final item in navTabs)
            NavigationDestination(
              icon: navIcon(item.getDisplayIcon(isAndroid: _isAndroid), item),
              selectedIcon: navIcon(item.getDisplaySelectedIcon(isAndroid: _isAndroid), item),
              label: item.getDisplayLabel(isAndroid: _isAndroid),
            ),
        ],
      ),
    );
  }

  Widget _buildBrandHeader(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 10),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.asset(
              'assets/icon.png',
              width: 38,
              height: 38,
              fit: BoxFit.cover,
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'CucuDrive',
                  style: t.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: scheme.onSurface,
                  ),
                ),
                Text(
                  _isAndroid
                      ? tr('brand.subtitle_android', {'version': appVersion})
                      : tr('brand.subtitle_desktop', {'version': appVersion}),
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSidebarQuotaCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final ratio = s.storageTotalBytes > 0
        ? (s.storageUsedBytes / s.storageTotalBytes).clamp(0.01, 1.0)
        : 0.02;

    return Padding(
      padding: const EdgeInsets.all(12),
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () => _showIntegratedExplorerModal(initialFilter: _FileFilter.savedByHash),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.bolt_rounded, size: 16, color: cucuBeak),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        tr('sidebar.md5_title'),
                        style: t.labelSmall?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.4,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  tr('sidebar.md5_files', {'count': s.filesSkippedByHash}),
                  style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  tr('sidebar.md5_saved', {'bytes': formatBytes(s.bytesSavedByHash)}),
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: ratio,
                    minHeight: 5,
                    backgroundColor: scheme.surfaceContainerLow,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  tr('sidebar.quota_used', {'used': formatBytes(s.storageUsedBytes)}),
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                if (s.connectionMode != ConnectionMode.unconfigured ||
                    !_isAndroid ||
                    s.localTrashBytes > 0 ||
                    s.localTrashFileCount > 0) ...[
                  const SizedBox(height: 8),
                  Divider(
                    height: 1,
                    color: scheme.outlineVariant.withValues(alpha: 0.35),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    tr('sidebar.trash_section'),
                    style: t.labelSmall?.copyWith(
                      fontSize: 10,
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                    ),
                  ),
                ],
                if (s.connectionMode != ConnectionMode.unconfigured) ...[
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      Icon(
                        Icons.delete_outline_rounded,
                        size: 13,
                        color: s.storageTrashBytes > 0 ? cucuBeak : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              s.isEmptyingDriveTrash || s.isDriveTrashReclaiming
                                  ? tr('sidebar.drive_trash_emptying')
                                  : (s.storageTrashBytes > 0
                                      ? tr('sidebar.drive_trash_size', {
                                          'size': formatBytes(s.storageTrashBytes),
                                        })
                                      : tr('sidebar.drive_trash_empty')),
                              style: t.labelSmall?.copyWith(
                                color: (s.storageTrashBytes > 0 || s.isDriveTrashReclaiming)
                                    ? cucuBeak
                                    : scheme.onSurfaceVariant,
                                fontWeight: (s.storageTrashBytes > 0 || s.isDriveTrashReclaiming)
                                    ? FontWeight.w700
                                    : FontWeight.normal,
                              ),
                              maxLines: 1,
                              softWrap: false,
                            ),
                          ),
                        ),
                      ),
                      if (s.storageTrashBytes > 0 && !s.isDriveTrashReclaiming) ...[
                        const SizedBox(width: 4),
                        Tooltip(
                          message: tr('sidebar.drive_trash_tooltip'),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: s.isEmptyingDriveTrash
                                ? null
                                : () => showEmptyDriveTrashDialog(context, s),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                              child: s.isEmptyingDriveTrash
                                  ? const SizedBox(
                                      width: 11,
                                      height: 11,
                                      child: CircularProgressIndicator(strokeWidth: 1.6),
                                    )
                                  : Text(
                                      tr('sidebar.trash_empty_action'),
                                      style: t.labelSmall?.copyWith(
                                        color: scheme.error,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
                if (!_isAndroid || s.localTrashBytes > 0 || s.localTrashFileCount > 0) ...[
                  const SizedBox(height: 5),
                  Tooltip(
                    message:
                        '${s.localTrashDir.path}\n${s.localTrashRetentionDays > 0 ? tr('sidebar.local_trash_auto_days', {'days': s.localTrashRetentionDays}) : tr('sidebar.local_trash_auto_off')}',
                    child: Row(
                      children: [
                        Icon(
                          Icons.folder_delete_outlined,
                          size: 13,
                          color: (s.localTrashBytes > 0 || s.localTrashFileCount > 0)
                              ? cucuBeak
                              : scheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                s.isEmptyingLocalTrash
                                    ? tr('sidebar.local_trash_emptying')
                                    : (s.localTrashBytes > 0 || s.localTrashFileCount > 0
                                        ? tr('sidebar.local_trash_size', {
                                            'size': formatBytes(s.localTrashBytes),
                                          })
                                        : tr('sidebar.local_trash_empty')),
                                style: t.labelSmall?.copyWith(
                                  color: (s.localTrashBytes > 0 ||
                                          s.localTrashFileCount > 0 ||
                                          s.isEmptyingLocalTrash)
                                      ? cucuBeak
                                      : scheme.onSurfaceVariant,
                                  fontWeight: (s.localTrashBytes > 0 ||
                                          s.localTrashFileCount > 0 ||
                                          s.isEmptyingLocalTrash)
                                      ? FontWeight.w700
                                      : FontWeight.normal,
                                ),
                                maxLines: 1,
                                softWrap: false,
                              ),
                            ),
                          ),
                        ),
                        if (s.localTrashBytes > 0 || s.localTrashFileCount > 0) ...[
                          const SizedBox(width: 4),
                          Tooltip(
                            message: tr('sidebar.local_trash_tooltip'),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(6),
                              onTap: s.isEmptyingLocalTrash
                                  ? null
                                  : () => showEmptyLocalTrashDialog(context, s),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                child: s.isEmptyingLocalTrash
                                    ? const SizedBox(
                                        width: 11,
                                        height: 11,
                                        child: CircularProgressIndicator(strokeWidth: 1.6),
                                      )
                                    : Text(
                                        tr('sidebar.trash_empty_action'),
                                        style: t.labelSmall?.copyWith(
                                          color: scheme.error,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                              ),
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
    );
  }

  Widget _buildTopStatusBar(BuildContext context, {required bool isWide}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final mode = s.connectionMode;
    final bm = _backupManager;
    final ve = _vaultEngine;

    // 0. Cabecera exclusiva de la Bóveda cifrada
    if (_tab == _NavTab.vault && ve != null) {
      final vColor = ve.isUnlocked
          ? const Color(0xFF22C55E)
          : (ve.hasRemoteVault ? cucuBlue : const Color(0xFF94A3B8));
      final vIcon = ve.isUnlocked
          ? Icons.lock_open_rounded
          : (ve.hasRemoteVault ? Icons.lock_rounded : Icons.enhanced_encryption_outlined);
      final vLabel = ve.isUnlocked
          ? 'Desbloqueada'
          : (ve.hasRemoteVault ? 'Bloqueada' : 'Sin configurar');
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: EdgeInsets.symmetric(horizontal: isWide ? 18 : 12, vertical: isWide ? 12 : 10),
            color: scheme.surfaceContainerLow,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _NavTab.vault.getDisplayLabel(isAndroid: _isAndroid),
                        style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        ve.statusMessage,
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                StatusPill(label: vLabel, icon: vIcon, color: vColor),
                const SizedBox(width: 4),
                Tooltip(
                  message: tr('top.tooltip_help'),
                  child: IconButton(
                    onPressed: () => setState(() => _tab = _NavTab.help),
                    icon: const Icon(Icons.help_outline_rounded, size: 21),
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.45)),
        ],
      );
    }

    // 1. Cabecera exclusiva de Backups (sin botones ni estado de sincronización)
    if (_tab == _NavTab.backups && bm != null) {
      final failedCount = bm.unreviewedErrorCount;
      final warnCount = bm.unreviewedWarningCount;
      final deviceCount = bm.plansGroupedByDevice.length;

      final Color bColor;
      final IconData bIcon;
      final String bLabel;
      if (bm.isRunning && bm.isRunPaused) {
        bColor = cucuBeak;
        bIcon = Icons.pause_circle_outline_rounded;
        bLabel = tr('status.paused');
      } else if (bm.isRunning) {
        bColor = cucuBlue;
        bIcon = Icons.sync_rounded;
        bLabel = tr('top.backup_running');
      } else if (mode == ConnectionMode.unconfigured) {
        bColor = const Color(0xFF94A3B8);
        bIcon = Icons.cloud_off_rounded;
        bLabel = tr('status.unlinked');
      } else if (failedCount > 0) {
        bColor = scheme.error;
        bIcon = Icons.error_outline_rounded;
        bLabel = failedCount == 1
            ? tr('top.backup_errors_one')
            : tr('top.backup_errors_many', {'count': failedCount});
      } else if (warnCount > 0) {
        bColor = cucuBeak;
        bIcon = Icons.warning_amber_rounded;
        bLabel = warnCount == 1 ? '1 aviso pendiente' : '$warnCount avisos pendientes';
      } else {
        bColor = const Color(0xFF22C55E);
        bIcon = Icons.backup_rounded;
        bLabel = tr('common.ready');
      }

      final activePlanCount = bm.activePlans.length;
      final retiredPlanCount = bm.retiredPlans.length;
      final bSubtitle = bm.isRunning
          ? (bm.isRunPaused
              ? 'Operación en pausa · pulsa Reanudar para continuar'
              : (bm.progress?.phase ?? '${tr('top.backup_running')}…'))
          : activePlanCount == 0
              ? (retiredPlanCount > 0
                  ? '$retiredPlanCount ${retiredPlanCount == 1 ? 'plan en histórico' : 'planes en histórico'} (solo lectura)'
                  : tr('top.subtitle_backups_empty'))
              : tr('top.subtitle_backups_summary', {
                  'plans': activePlanCount,
                  'planWord': activePlanCount == 1
                      ? tr('backup.plan_singular')
                      : tr('backup.plan_plural'),
                  'devices': deviceCount,
                  'deviceWord': deviceCount == 1
                      ? tr('backup.device_singular')
                      : tr('backup.device_plural'),
                });

      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: EdgeInsets.symmetric(horizontal: isWide ? 18 : 12, vertical: isWide ? 12 : 10),
            color: scheme.surfaceContainerLow,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            tr('nav.backups'),
                            style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          Tooltip(
                            message: tr('top.tooltip_rename_device'),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(20),
                              onTap: () async {
                                final updated = await showRenameBackupDeviceDialog(context, bm);
                                if (updated != null && context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        tr('backup.rename_updated_snack', {'name': updated}),
                                      ),
                                    ),
                                  );
                                }
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerHigh,
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: scheme.primary.withValues(alpha: 0.35),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.computer_rounded, size: 14, color: scheme.primary),
                                    const SizedBox(width: 5),
                                    Text(
                                      bm.deviceName,
                                      style: t.labelMedium?.copyWith(
                                        fontWeight: FontWeight.w700,
                                        color: scheme.onSurface,
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                    Icon(Icons.edit_outlined, size: 13, color: scheme.primary),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          StatusPill(
                            label: bLabel,
                            icon: bIcon,
                            color: bColor,
                            onTap: () {
                              if (mode == ConnectionMode.unconfigured) {
                                setState(() => _tab = _NavTab.account);
                              } else if (failedCount > 0) {
                                setState(() {
                                  _activityFilter = _ActivitySourceFilter.backups;
                                  _tab = _NavTab.activity;
                                });
                              }
                            },
                          ),
                          if (bm.hasBackgroundCleanup)
                            StatusPill(
                              label: bm.backgroundCleanupStatus.paused
                                  ? 'Limpieza en pausa (${bm.backgroundCleanupStatus.pendingCount})'
                                  : 'Limpiando Drive · ${bm.backgroundCleanupStatus.completedCount}/${bm.backgroundCleanupStatus.totalCount}',
                              icon: bm.backgroundCleanupStatus.paused
                                  ? Icons.pause_circle_outline_rounded
                                  : Icons.cleaning_services_rounded,
                              color: bm.backgroundCleanupStatus.paused ? cucuBeak : cucuBlue,
                            ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        bSubtitle,
                        style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () => setState(() {
                    _activityFilter = _ActivitySourceFilter.backups;
                    _tab = _NavTab.activity;
                  }),
                  icon: const Icon(Icons.history_rounded, size: 17),
                  label: Text(tr('top.backup_activity')),
                ),
                if (isWide) ...[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: tr('top.tooltip_help'),
                    child: IconButton(
                      onPressed: () => setState(() => _tab = _NavTab.help),
                      icon: const Icon(Icons.help_outline_rounded, size: 21),
                    ),
                  ),
                ],
              ],
            ),
          ),
          Divider(
            height: 1,
            thickness: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ],
      );
    }

    // 2. Cabeceras contextuales limpias para Actividad, Ayuda, Cuenta Drive y Ajustes
    final isSyncTab = _tab == _NavTab.files;

    final bool hasActiveError = s.lastError != null &&
        !s.isSyncing &&
        (s.statusMessage.toLowerCase().contains('error') ||
            s.statusMessage.toLowerCase().contains('falló') ||
            s.statusMessage.toLowerCase().contains('atención'));

    final Color pillColor;
    final IconData pillIcon;
    final String pillLabel;
    if (s.isSessionExpired) {
      pillColor = const Color(0xFFF59E0B);
      pillIcon = Icons.lock_clock_rounded;
      pillLabel = tr('status.session_expired');
    } else if (!s.syncEnabled && mode != ConnectionMode.unconfigured) {
      pillColor = const Color(0xFFF59E0B);
      pillIcon = Icons.sync_disabled_rounded;
      pillLabel = tr('status.sync_disabled');
    } else if (s.isPaused) {
      pillColor = const Color(0xFFF59E0B);
      pillIcon = Icons.pause_circle_outline_rounded;
      pillLabel = tr('status.paused');
    } else if (s.isSyncing) {
      pillColor = cucuBlue;
      pillIcon = Icons.sync_rounded;
      pillLabel = tr('status.syncing');
    } else if (hasActiveError) {
      pillColor = scheme.error;
      pillIcon = Icons.error_outline_rounded;
      pillLabel = tr('status.attention');
    } else if (mode == ConnectionMode.googleDrive) {
      pillColor = const Color(0xFF22C55E);
      pillIcon = Icons.cloud_done_rounded;
      pillLabel = tr('status.connected');
    } else {
      pillColor = const Color(0xFF94A3B8);
      pillIcon = Icons.cloud_off_rounded;
      pillLabel = tr('status.unlinked');
    }

    final String subtitleText;
    if (isSyncTab) {
      subtitleText = s.isSyncing
          ? (s.currentTransferFile != null &&
                  !s.statusMessage.contains(s.currentTransferFile!)
              ? '${s.statusMessage} · ${s.currentTransferFile}'
              : s.statusMessage)
          : s.statusMessage;
    } else {
      switch (_tab) {
        case _NavTab.activity:
          subtitleText = (!_isAndroid && isWide && bm != null)
              ? tr('top.subtitle_activity')
              : s.statusMessage;
        case _NavTab.help:
          subtitleText = tr('top.subtitle_help');
        case _NavTab.account:
          subtitleText = mode == ConnectionMode.googleDrive
              ? tr('top.subtitle_account_ok')
              : tr('top.subtitle_account_none');
        case _NavTab.settings:
          subtitleText = tr('top.subtitle_settings');
        case _NavTab.files:
        case _NavTab.vault:
        case _NavTab.backups:
          subtitleText = s.statusMessage;
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: EdgeInsets.symmetric(horizontal: isWide ? 18 : 12, vertical: isWide ? 12 : 10),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          isWide ? _tab.getDisplayLabel(isAndroid: _isAndroid) : 'CucuDrive',
                          style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (isSyncTab || _tab == _NavTab.account)
                          StatusPill(
                            label: pillLabel,
                            icon: pillIcon,
                            color: pillColor,
                            tooltip: '${mode.tooltip}\nEstado: ${s.statusMessage}',
                            onTap: () {
                              if (s.isSessionExpired) {
                                setState(() => _tab = _NavTab.account);
                                return;
                              }
                              if (hasActiveError) {
                                showDialog<void>(
                                  context: context,
                                  builder: (dCtx) => AlertDialog(
                                    title: Row(
                                      children: [
                                        const Icon(Icons.warning_amber_rounded, color: Color(0xFFEF4444)),
                                        const SizedBox(width: 8),
                                        Text(tr('status.system_title')),
                                      ],
                                    ),
                                    content: SelectableText(
                                      s.lastError ?? s.statusMessage,
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () => Navigator.pop(dCtx),
                                        child: Text(tr('common.close')),
                                      ),
                                      TextButton(
                                        onPressed: () {
                                          Navigator.pop(dCtx);
                                          s.clearOrphanErrors();
                                          s.synchronizeNow(reason: 'Limpieza de errores');
                                        },
                                        child: Text(tr('status.clear_errors')),
                                      ),
                                      FilledButton.icon(
                                        onPressed: () {
                                          Navigator.pop(dCtx);
                                          s.synchronizeNow(reason: 'Reintento manual');
                                        },
                                        icon: const Icon(Icons.sync_rounded, size: 16),
                                        label: Text(tr('common.retry_now')),
                                      ),
                                    ],
                                  ),
                                );
                              } else if (mode == ConnectionMode.unconfigured) {
                                setState(() => _tab = _NavTab.account);
                              }
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitleText,
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (isSyncTab) ...[
                if (!_isAndroid && isWide) ...[
                  Tooltip(
                    message: tr('top.tooltip_open_local'),
                    child: OutlinedButton.icon(
                      onPressed: _openLocalFolder,
                      icon: const Icon(Icons.folder_open_rounded, size: 17),
                      label: Text(tr('top.open_local')),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Tooltip(
                    message: tr('top.tooltip_drive_web'),
                    child: OutlinedButton.icon(
                      onPressed: _openGoogleDriveWeb,
                      icon: const Icon(Icons.open_in_browser_rounded, size: 17),
                      label: Text(tr('top.drive_web')),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Tooltip(
                  message: s.isPaused ? tr('top.tooltip_resume') : tr('top.tooltip_pause'),
                  child: IconButton(
                    onPressed: s.togglePause,
                    icon: Icon(s.isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded),
                  ),
                ),
                Tooltip(
                  message: tr('top.tooltip_sync'),
                  child: FilledButton.tonalIcon(
                    onPressed: s.isSyncing
                        ? null
                        : () {
                            if (s.connectionMode == ConnectionMode.unconfigured) {
                              setState(() => _tab = _NavTab.account);
                            } else {
                              s.synchronizeNow(reason: 'Sincronización manual');
                            }
                          },
                    icon: Icon(
                      s.connectionMode == ConnectionMode.unconfigured
                          ? Icons.login_rounded
                          : Icons.sync_rounded,
                      size: 18,
                    ),
                    label: Text(
                      s.connectionMode == ConnectionMode.unconfigured
                          ? (isWide ? tr('top.connect_drive') : tr('common.connect'))
                          : (isWide ? tr('top.sync_now') : tr('top.sync_short')),
                    ),
                  ),
                ),
              ],
              if (_tab != _NavTab.help) ...[
                const SizedBox(width: 4),
                Tooltip(
                  message: tr('top.tooltip_help'),
                  child: IconButton(
                    onPressed: () => setState(() => _tab = _NavTab.help),
                    icon: const Icon(Icons.help_outline_rounded, size: 21),
                  ),
                ),
              ] else if (!isWide) ...[
                const SizedBox(width: 4),
                IconButton(
                  tooltip: tr('common.close'),
                  onPressed: () => setState(() => _tab = _NavTab.files),
                  icon: const Icon(Icons.close_rounded, size: 21),
                ),
              ],
            ],
          ),
        ),
        SizedBox(
          height: 2.5,
          child: (s.isSyncing && isSyncTab)
              ? LinearProgressIndicator(
                  value: s.syncProgress > 0 ? s.syncProgress : null,
                  minHeight: 2.5,
                  backgroundColor: scheme.surfaceContainerLow,
                )
              : Divider(
                  height: 2.5,
                  thickness: 1,
                  color: scheme.outlineVariant.withValues(alpha: 0.45),
                ),
        ),
      ],
    );
  }

  Widget _buildCurrentTabBody(BuildContext context, {required bool isWide}) {
    switch (_tab) {
      case _NavTab.files:
        if (_isAndroid) {
          return _buildFilesTab(context, isWide: isWide);
        } else {
          return _buildDesktopSyncTab(context, isWide: isWide);
        }
      case _NavTab.vault:
        final ve = _vaultEngine;
        if (ve == null) return const SizedBox.shrink();
        return VaultScreen(
          appState: s,
          vaultEngine: ve,
          isWide: isWide,
          isAndroidOverride: _isAndroid,
          onOpenAccount: () => setState(() => _tab = _NavTab.account),
        );
      case _NavTab.backups:
        final bm = _backupManager;
        if (bm == null) return const SizedBox.shrink();
        return BackupsScreen(
          appState: s,
          backupManager: bm,
          isWide: isWide,
        );
      case _NavTab.activity:
        return _buildActivityTab(context, isWide: isWide);
      case _NavTab.help:
        return HelpScreen(
          isWide: isWide,
          embedded: true,
          isAndroidOverride: _isAndroid,
        );
      case _NavTab.account:
        return OAuthScreen(
          state: s,
          embedded: true,
          onOpenSync: () => setState(() => _tab = _NavTab.files),
          onOpenBackups:
              _isAndroid ? null : () => setState(() => _tab = _NavTab.backups),
        );
      case _NavTab.settings:
        return SettingsScreen(
          state: s,
          embedded: true,
          onOpenHelp: () => setState(() => _tab = _NavTab.help),
          isAndroidOverride: _isAndroid,
        );
    }
  }

  Widget _buildDesktopSyncTab(BuildContext context, {required bool isWide}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final mode = s.connectionMode;

    final bool hasActiveError = s.lastError != null &&
        !s.isSyncing &&
        (s.statusMessage.toLowerCase().contains('error') ||
            s.statusMessage.toLowerCase().contains('falló') ||
            s.statusMessage.toLowerCase().contains('atención'));

    final Color statusColor;
    final IconData statusIcon;
    final String statusTitle;
    final String statusSubtitle;
    if (!s.syncEnabled && mode != ConnectionMode.unconfigured) {
      statusColor = const Color(0xFFF59E0B);
      statusIcon = Icons.sync_disabled_rounded;
      statusTitle = tr('sync.disabled_title');
      statusSubtitle = tr('sync.disabled_subtitle');
    } else if (s.isPaused) {
      statusColor = const Color(0xFFF59E0B);
      statusIcon = Icons.pause_circle_filled_rounded;
      statusTitle = tr('sync.paused_title');
      statusSubtitle = tr('sync.paused_subtitle');
    } else if (s.isSyncing) {
      statusColor = cucuBlue;
      statusIcon = Icons.sync_rounded;
      final isFinalizingInCloud = s.batchTotalBytes > 0 &&
          s.batchTransferredBytes >= s.batchTotalBytes &&
          s.isSyncing;
      statusTitle = isFinalizingInCloud
          ? tr('sync.verifying_title')
          : tr('sync.syncing_title');

      final speedStr = s.currentSpeedBytesPerSec > 0
          ? '${formatBytes(s.currentSpeedBytesPerSec.round())}/s'
          : null;
      final etaStr = (s.estimatedRemaining != null && s.estimatedRemaining!.inSeconds > 0)
          ? AppState.formatEta(s.estimatedRemaining)
          : null;
      final extraDetails = [
        ?speedStr,
        ?etaStr,
      ].join(' · ');

      if (s.currentTransferFile != null) {
        if (isFinalizingInCloud) {
          statusSubtitle = tr('sync.processing_cloud', {'file': s.currentTransferFile!});
        } else {
          statusSubtitle = extraDetails.isNotEmpty
              ? tr('sync.transferring_extra', {
                  'file': s.currentTransferFile!,
                  'extra': extraDetails,
                })
              : tr('sync.transferring', {'file': s.currentTransferFile!});
        }
      } else {
        statusSubtitle = s.statusMessage;
      }
    } else if (s.isSessionExpired) {
      statusColor = const Color(0xFFF59E0B);
      statusIcon = Icons.lock_clock_rounded;
      statusTitle = tr('sync.expired_title');
      statusSubtitle = s.lastError ?? tr('sync.expired_subtitle');
    } else if (hasActiveError) {
      statusColor = scheme.error;
      statusIcon = Icons.error_outline_rounded;
      statusTitle = tr('sync.error_title');
      statusSubtitle = s.lastError ?? s.statusMessage;
    } else if (mode == ConnectionMode.googleDrive) {
      statusColor = const Color(0xFF22C55E);
      statusIcon = Icons.cloud_done_rounded;
      statusTitle = tr('sync.ok_title');
      statusSubtitle = tr('sync.ok_subtitle', {'count': s.entriesCount});
    } else {
      statusColor = const Color(0xFF94A3B8);
      statusIcon = Icons.cloud_off_rounded;
      statusTitle = tr('sync.unlinked_title');
      statusSubtitle = tr('sync.unlinked_subtitle');
    }

    final double storageRatio = s.storageTotalBytes > 0
        ? (s.storageUsedBytes / s.storageTotalBytes).clamp(0.01, 1.0)
        : 0.02;

    final Color storageBarColor = storageRatio >= 0.95
        ? scheme.error
        : (storageRatio >= 0.80 ? const Color(0xFFF59E0B) : cucuBlue);

    return SingleChildScrollView(
      padding: EdgeInsets.symmetric(
        horizontal: isWide ? 28 : 16,
        vertical: 20,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 880),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1. Escudo de seguridad si hay borrados bloqueados
              if (s.hasShieldBlockedDeletions) ...[
                _buildShieldBanner(context),
                const SizedBox(height: 16),
              ],

              // 2. Tarjeta principal de Estado y Almacenamiento (Hero Card)
              Builder(
                builder: (context) {
                  final isCompactHero = MediaQuery.sizeOf(context).width < 600;
                  final Widget heroAction;
                  if (s.isSessionExpired) {
                    heroAction = FilledButton.icon(
                      onPressed: () => setState(() => _tab = _NavTab.account),
                      icon: const Icon(Icons.login_rounded, size: 18),
                      label: Text(tr('sync.reconnect_account')),
                    );
                  } else if (!s.syncEnabled && mode != ConnectionMode.unconfigured) {
                    heroAction = FilledButton.icon(
                      onPressed: () => s.setSyncEnabled(true),
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(tr('sync.enable_sync')),
                    );
                  } else if (s.isPaused) {
                    heroAction = FilledButton.tonalIcon(
                      onPressed: s.togglePause,
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(tr('common.resume')),
                    );
                  } else if (mode == ConnectionMode.unconfigured) {
                    heroAction = FilledButton.icon(
                      onPressed: () => setState(() => _tab = _NavTab.account),
                      icon: const Icon(Icons.login_rounded, size: 18),
                      label: Text(tr('common.connect')),
                    );
                  } else if (hasActiveError) {
                    heroAction = FilledButton.tonalIcon(
                      onPressed: () {
                        s.clearOrphanErrors();
                        s.synchronizeNow(reason: 'Reintento tras error');
                      },
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(tr('common.retry')),
                    );
                  } else if (s.isSyncing) {
                    heroAction = StatusPill(
                      label: tr('sync.in_progress'),
                      icon: Icons.sync_rounded,
                      color: cucuBlue,
                    );
                  } else {
                    heroAction = StatusPill(
                      label: s.lastSyncAt != null
                          ? tr('sync.up_to_date_at', {'time': formatShortTime(s.lastSyncAt!)})
                          : tr('sync.up_to_date'),
                      icon: Icons.check_circle_outline_rounded,
                      color: const Color(0xFF22C55E),
                    );
                  }

                  return Container(
                    padding: EdgeInsets.all(isCompactHero ? 16 : 20),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: statusColor.withValues(alpha: 0.35),
                        width: 1.2,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: isCompactHero ? 44 : 54,
                              height: isCompactHero ? 44 : 54,
                              decoration: BoxDecoration(
                                color: statusColor.withValues(alpha: 0.15),
                                shape: BoxShape.circle,
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                statusIcon,
                                color: statusColor,
                                size: isCompactHero ? 24 : 28,
                              ),
                            ),
                            SizedBox(width: isCompactHero ? 12 : 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    statusTitle,
                                    style: t.titleMedium?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      fontSize: isCompactHero ? 16 : 18,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    statusSubtitle,
                                    style: t.bodySmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                      fontSize: 13,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (!isCompactHero) ...[
                              const SizedBox(width: 12),
                              heroAction,
                            ],
                          ],
                        ),
                        if (isCompactHero) ...[
                          const SizedBox(height: 12),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: heroAction,
                          ),
                        ],
                        const SizedBox(height: 16),
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.35),
                        ),
                        const SizedBox(height: 14),

                        // Barra de cuota y deduplicación MD5
                        Row(
                          children: [
                            Icon(Icons.cloud_outlined, size: 16, color: cucuBlue),
                            const SizedBox(width: 7),
                            Expanded(
                              child: Text(
                                tr('sync.storage_label', {
                                  'used': formatBytes(s.storageUsedBytes),
                                  'total': s.storageTotalBytes > 0
                                      ? formatBytes(s.storageTotalBytes)
                                      : '15 GB',
                                }),
                                style: t.labelSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '${(storageRatio * 100).toStringAsFixed(0)}%',
                              style: t.labelSmall?.copyWith(
                                color: storageBarColor,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: LinearProgressIndicator(
                            value: storageRatio,
                            minHeight: 7,
                            backgroundColor: scheme.surfaceContainerLow,
                            color: storageBarColor,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 12,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: s.syncEnabled
                                        ? const Color(0xFF22C55E)
                                        : const Color(0xFFF59E0B),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Flexible(
                                  child: Text(
                                    s.syncEnabled
                                        ? tr('sync.inotify_active', {
                                            'seconds': s.pollIntervalSeconds,
                                          })
                                        : tr('sync.watcher_waiting'),
                                    style: t.labelSmall?.copyWith(
                                      color: scheme.onSurface,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            if (s.filesUploaded > 0 || s.filesDownloaded > 0)
                              Text(
                                tr('sync.counters', {
                                  'up': s.filesUploaded,
                                  'down': s.filesDownloaded,
                                }),
                                style: t.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            if (mode != ConnectionMode.unconfigured) ...[
                              TextButton.icon(
                                key: const Key('btn_open_explorer_revisions'),
                                onPressed: () =>
                                    _showIntegratedExplorerModal(initialFilter: _FileFilter.all),
                                icon: const Icon(Icons.history_rounded, size: 15),
                                label: const Text('Explorar archivos y versiones'),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                              ),
                              TextButton.icon(
                                key: const Key('btn_storage_analyzer'),
                                onPressed: () => showStorageAnalyzerDialog(context, state: s),
                                icon: const Icon(Icons.pie_chart_outline_rounded, size: 15),
                                label: const Text('Analizar espacio y duplicados'),
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                ),
                              ),
                              if (s.syncEnabled)
                                TextButton.icon(
                                  onPressed: s.isSyncing ? null : () => s.setSyncEnabled(false),
                                  icon: const Icon(Icons.sync_disabled_rounded, size: 15),
                                  label: Text(tr('sync.disable_sync_local')),
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    foregroundColor: scheme.onSurfaceVariant,
                                  ),
                                )
                              else
                                TextButton.icon(
                                  onPressed: () =>
                                      SettingsScreen.showAddOmittedFolderDialog(context, s),
                                  icon: const Icon(Icons.tune_rounded, size: 15),
                                  label: Text(tr('sync.choose_folders_first')),
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                  ),
                                ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),

              if (!_isAndroid && _virtualDrive != null) ...[
                const SizedBox(height: 16),
                _buildVirtualDriveCard(context, _virtualDrive!),
              ],

              const SizedBox(height: 18),

              // 3. Actividad reciente
              _buildRecentActivitySection(context),

              const SizedBox(height: 24),

              // 4. Enlace secundario para ver el explorador de metadatos integrado
              Center(
                child: TextButton.icon(
                  onPressed: () => _showIntegratedExplorerModal(initialFilter: _FileFilter.all),
                  icon: Icon(Icons.account_tree_outlined, size: 16, color: scheme.onSurfaceVariant),
                  label: Text(
                    tr('sync.open_explorer_link'),
                    style: t.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVirtualDriveCard(BuildContext context, CucuVirtualDriveService vd) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final isMounted = vd.isRunning;
    final isConnected = s.connectionMode != ConnectionMode.unconfigured;

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isMounted
              ? const Color(0xFF22C55E).withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: (isMounted ? const Color(0xFF22C55E) : cucuBlue).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.storage_rounded,
                  color: isMounted ? const Color(0xFF22C55E) : cucuBlue,
                  size: 22,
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
                          tr('vdrive.title'),
                          style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        StatusPill(
                          label: vd.isStarting
                              ? tr('vdrive.mounting')
                              : (isMounted ? tr('vdrive.mounted') : tr('vdrive.disabled')),
                          icon: isMounted ? Icons.check_circle_outline_rounded : Icons.cloud_queue_rounded,
                          color: isMounted ? const Color(0xFF22C55E) : const Color(0xFF94A3B8),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tr('vdrive.subtitle'),
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Switch(
                value: isMounted,
                onChanged: (!isConnected || vd.isStarting) ? null : _toggleVirtualDrive,
              ),
            ],
          ),
          if (isMounted) ...[
            const SizedBox(height: 12),
            Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.3)),
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.tonalIcon(
                  onPressed: () => vd.openInFileManager(),
                  icon: const Icon(Icons.folder_open_rounded, size: 17),
                  label: Text(tr('vdrive.open_btn')),
                ),
                OutlinedButton.icon(
                  onPressed: vd.cacheUsedBytes == 0
                      ? null
                      : () async {
                          await vd.clearCache();
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(tr('vdrive.cache_cleared'))),
                            );
                          }
                        },
                  icon: const Icon(Icons.cleaning_services_outlined, size: 16),
                  label: Text(tr('vdrive.clear_cache')),
                ),
                Text(
                  tr('vdrive.status_line', {
                    'url': vd.davUrl,
                    'used': formatBytes(vd.cacheUsedBytes),
                    'limit': s.virtualDriveCacheLimitMb,
                  }),
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ],
          if (vd.lastError != null) ...[
            const SizedBox(height: 8),
            Text(
              tr('vdrive.warning_prefix', {'error': vd.lastError!}),
              style: t.labelSmall?.copyWith(color: scheme.error),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRecentActivitySection(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final events = s.activities;
    final recent = events.take(8).toList();

    return SectionCard(
      title: tr('sync.recent_activity_title'),
      subtitle: tr('sync.recent_activity_subtitle'),
      trailing: events.isNotEmpty
          ? TextButton.icon(
              onPressed: () => setState(() => _tab = _NavTab.activity),
              icon: const Icon(Icons.arrow_forward_rounded, size: 16),
              label: Text('${tr('sync.view_all_history')} (${events.length})'),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                foregroundColor: scheme.primary,
              ),
            )
          : null,
      children: [
        if (recent.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
            child: Row(
              children: [
                Icon(Icons.history_rounded, size: 28, color: scheme.onSurfaceVariant),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    s.isSyncing ? tr('sync.recent_syncing') : tr('sync.recent_empty'),
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          )
        else
          for (final ev in recent)
            if (MediaQuery.sizeOf(context).width < 600)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      margin: const EdgeInsets.only(top: 2),
                      decoration: BoxDecoration(
                        color: ev.kind.color.withValues(alpha: 0.14),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(ev.kind.icon, color: ev.kind.color, size: 17),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            ev.relativePath,
                            style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 4),
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              StatusPill(label: ev.kind.label, color: ev.kind.color),
                              Text(
                                '${ev.bytes > 0 ? '${formatBytes(ev.bytes)} · ' : ''}${formatShortTime(ev.timestamp)}',
                                style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.open_in_new_rounded, size: 18),
                      onPressed: () => _openFileOrFolder(ev.relativePath),
                    ),
                  ],
                ),
              )
            else
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                leading: Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: ev.kind.color.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(ev.kind.icon, color: ev.kind.color, size: 18),
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: SelectableText(
                        ev.relativePath,
                        style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                        maxLines: 1,
                      ),
                    ),
                    const SizedBox(width: 8),
                    StatusPill(
                      label: ev.kind.label,
                      color: ev.kind.color,
                    ),
                  ],
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '${ev.detail}${ev.bytes > 0 ? ' · ${formatBytes(ev.bytes)}' : ''} · ${formatShortTime(ev.timestamp)}',
                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Tooltip(
                      message: 'Abrir archivo en el sistema',
                      child: IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.open_in_new_rounded, size: 18),
                        onPressed: () => _openFileOrFolder(ev.relativePath),
                      ),
                    ),
                    Tooltip(
                      message: 'Mostrar en la carpeta local',
                      child: IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.folder_open_rounded, size: 18),
                        onPressed: () => _showInFolder(ev.relativePath),
                      ),
                    ),
                  ],
                ),
              ),
      ],
    );
  }

  Widget _buildFilesTab(BuildContext context, {required bool isWide}) {
    final scheme = Theme.of(context).colorScheme;
    final items = _filteredEntries();
    final selectedEntry = (_selectedPath != null ? s.entryByPath(_selectedPath!) : null) ??
        (items.where((e) => !e.isFolder).firstOrNull ?? (items.isNotEmpty ? items.first : null));

    final showAndroidHealthBanner = _isAndroid &&
        s.uploadOnlyMode &&
        s.syncEnabled &&
        s.hasAndroidBackgroundIssues &&
        !_androidHealthBannerDismissed &&
        s.connectionMode != ConnectionMode.unconfigured;

    final listColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_isAndroid &&
            s.uploadOnlyMode &&
            !s.syncEnabled &&
            !_androidSetupBannerDismissed &&
            s.connectionMode != ConnectionMode.unconfigured)
          _buildAndroidAutoUploadSetupBanner(context),
        if (showAndroidHealthBanner)
          _buildAndroidBackgroundHealthBanner(context)
        else if (_isAndroid && !s.androidStorageGranted)
          _buildAndroidPermissionBanner(context),
        if (s.hasShieldBlockedDeletions)
          _buildShieldBanner(context),
        // Resumen rápido en tarjetas compactas (solo escritorio; en Android aporta ruido y quita espacio)
        if (!_isAndroid)
          _buildMetricsRow(context, isWide: isWide),

        // Buscador (esquinas ~15px, relleno de superficie elevada) + Píldoras de filtro
        Padding(
          padding: EdgeInsets.fromLTRB(16, _isAndroid ? 12 : 6, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _searchCtrl,
                decoration: InputDecoration(
                  hintText: _isAndroid
                      ? 'Buscar en ${s.remoteRootFolderName == '/' ? 'Google Drive' : s.remoteRootFolderName}…'
                      : 'Buscar por nombre, carpeta o hash MD5 en ~/CucuDrive…',
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: _searchCtrl.text.isNotEmpty
                      ? IconButton(
                          tooltip: 'Limpiar búsqueda',
                          icon: const Icon(Icons.close_rounded, size: 18),
                          onPressed: _searchCtrl.clear,
                        )
                      : null,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  filled: true,
                  fillColor: scheme.surfaceContainerHigh,
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(15),
                    borderSide: BorderSide(
                      color: scheme.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(15),
                    borderSide: BorderSide(color: scheme.primary, width: 1.5),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final f in _FileFilter.visibleFor(
                      isAndroid: _isAndroid,
                      uploadOnlyMode: s.uploadOnlyMode,
                    )) ...[
                      _buildFilterPill(context, f),
                      const SizedBox(width: 8),
                    ],
                  ],
                ),
              ),
              if (_isBrowsingHierarchy && (_currentFolder.isNotEmpty || s.entriesCount > 0)) ...[
                const SizedBox(height: 10),
                _buildBreadcrumbBar(context),
              ],
            ],
          ),
        ),
        if (_isMultiSelecting) _buildMultiSelectActionBar(context, items),

        // Lista de archivos y carpetas sincronizados
        Expanded(
          child: items.isEmpty
              ? ((s.isFolderLoading(_currentFolder) ||
                      (_isAndroid &&
                          s.entriesCount == 0 &&
                          s.connectionMode != ConnectionMode.unconfigured))
                  ? _buildLoadingFolderState(context)
                  : _buildEmptyState(context))
              : RefreshIndicator(
                  onRefresh: () async {
                    if (_isAndroid && s.uploadOnlyMode) {
                      await s.ensureRemoteFolderChildrenLoaded(_currentFolder, force: true);
                      if (s.syncEnabled) {
                        await s.synchronizeNow(reason: 'Actualización manual');
                      }
                    } else {
                      await s.synchronizeNow(reason: 'Actualización manual');
                    }
                  },
                  child: ListView.builder(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                    itemCount: items.length,
                    itemBuilder: (context, index) {
                      final entry = items[index];
                      final isMultiSelected = _multiSelectedPaths.contains(entry.relativePath);
                      final isSelected = isMultiSelected ||
                          (!_isMultiSelecting &&
                              isWide &&
                              selectedEntry?.relativePath == entry.relativePath);
                      return _buildFileRow(
                        context,
                        entry: entry,
                        isSelected: isSelected,
                        isMultiSelected: isMultiSelected,
                        showDivider: index < items.length - 1,
                      );
                    },
                  ),
                ),
        ),
      ],
    );

    if (!isWide) return listColumn;

    return Row(
      children: [
        Expanded(flex: 6, child: listColumn),
        Container(
          width: 350,
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            border: Border(
              left: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.45)),
            ),
          ),
          child: selectedEntry == null
              ? _buildEmptyInspector(context)
              : _buildEntryInspector(context, selectedEntry),
        ),
      ],
    );
  }

  Widget _buildBreadcrumbBar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final segments = _currentFolder.isEmpty ? <String>[] : _currentFolder.split('/');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  if (_currentFolder.isNotEmpty) ...[
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: _goUpFolder,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.arrow_back_rounded, size: 16, color: scheme.primary),
                            const SizedBox(width: 4),
                            Text(
                              'Subir',
                              style: t.labelSmall?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text('|', style: TextStyle(color: scheme.outlineVariant)),
                    const SizedBox(width: 6),
                  ],
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => _navigateToFolder(''),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.cloud_done_outlined,
                            size: 15,
                            color: _currentFolder.isEmpty ? scheme.primary : scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            s.remoteRootFolderName,
                            style: t.labelMedium?.copyWith(
                              color: _currentFolder.isEmpty ? scheme.primary : scheme.onSurface,
                              fontWeight: _currentFolder.isEmpty ? FontWeight.w700 : FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  for (var i = 0; i < segments.length; i++) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(Icons.chevron_right_rounded, size: 16, color: scheme.onSurfaceVariant),
                    ),
                    Builder(
                      builder: (context) {
                        final subPath = segments.sublist(0, i + 1).join('/');
                        final isLast = i == segments.length - 1;
                        return InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => _navigateToFolder(subPath),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.folder_open_rounded,
                                  size: 15,
                                  color: isLast ? cucuBeak : scheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  segments[i],
                                  style: t.labelMedium?.copyWith(
                                    color: isLast ? scheme.onSurface : scheme.onSurfaceVariant,
                                    fontWeight: isLast ? FontWeight.w700 : FontWeight.w500,
                                  ),
                                ),
                              ],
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
          if (s.connectionMode != ConnectionMode.unconfigured) ...[
            Tooltip(
              message: 'Crear carpeta aquí',
              child: IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.create_new_folder_outlined, size: 19),
                onPressed: s.isSyncing ? null : _promptCreateNewFolder,
              ),
            ),
            Tooltip(
              message: 'Subir archivos sueltos a esta carpeta',
              child: IconButton(
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.upload_file_rounded, size: 19, color: scheme.primary),
                onPressed: s.isSyncing ? null : _pickAndUploadFilesToCurrentFolder,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAndroidBackgroundHealthBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final es = CucuI18n.instance.isSpanish;
    final isCompact = MediaQuery.sizeOf(context).width < 560;
    final count = s.androidBackgroundIssuesCount;

    Widget checkItem({
      required IconData icon,
      required String title,
      required String subtitle,
      required Widget action,
    }) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(icon, size: 18, color: const Color(0xFFF59E0B)),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: t.labelMedium?.copyWith(fontWeight: FontWeight.w700)),
                  Text(
                    subtitle,
                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            action,
          ],
        ),
      );
    }

    return Container(
      margin: EdgeInsets.fromLTRB(isCompact ? 12 : 16, 12, isCompact ? 12 : 16, 0),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.48)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.warning_amber_rounded, color: Color(0xFFF59E0B), size: 22),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      es
                          ? (count == 1
                              ? 'Falta 1 ajuste para subir en segundo plano'
                              : 'Faltan $count ajustes para subir en segundo plano')
                          : (count == 1
                              ? '1 setting needed for background uploads'
                              : '$count settings needed for background uploads'),
                      style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      es
                          ? 'Sin estos permisos el móvil puede pausar o impedir las subidas automáticas.'
                          : 'Without these permissions Android may pause or block automatic uploads.',
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: es ? 'Ocultar aviso' : 'Dismiss',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close_rounded, size: 18, color: scheme.onSurfaceVariant),
                onPressed: () => setState(() => _androidHealthBannerDismissed = true),
              ),
            ],
          ),
          if (!s.androidAllFilesGranted)
            checkItem(
              icon: Icons.folder_open_rounded,
              title: es ? 'Acceso total a archivos' : 'All files access',
              subtitle: s.androidStorageGranted
                  ? (es
                      ? 'Solo galería básica activa · Activa «Acceso total» para detección fiable'
                      : 'Basic media only · Enable All files access for reliable background detection')
                  : (es
                      ? 'Necesario para leer las fotos y vídeos de la cámara'
                      : 'Required to read camera photos and videos'),
              action: FilledButton.tonal(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: s.requestAndroidStoragePermission,
                child: Text(es ? 'Activar' : 'Enable'),
              ),
            ),
          if (!s.androidBatteryExempt)
            checkItem(
              icon: Icons.battery_saver_rounded,
              title: es ? 'Batería sin restricciones' : 'Unrestricted battery',
              subtitle: es
                  ? 'Evita que el sistema detenga CucuDrive al apagar la pantalla'
                  : 'Prevents Android from pausing CucuDrive when screen turns off',
              action: FilledButton.tonal(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: s.requestAndroidBatteryExempt,
                child: Text(es ? 'Permitir' : 'Allow'),
              ),
            ),
          if (!s.androidNotificationsGranted)
            checkItem(
              icon: Icons.notifications_off_outlined,
              title: es ? 'Notificaciones' : 'Notifications',
              subtitle: es
                  ? 'Necesario para mantener activo el servicio persistente'
                  : 'Needed to keep the persistent background service alive',
              action: FilledButton.tonal(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: s.requestAndroidNotificationPermission,
                child: Text(es ? 'Activar' : 'Enable'),
              ),
            ),
          if (s.isHonorOrHuaweiDevice && !s.androidAutoStartAcked)
            checkItem(
              icon: Icons.rocket_launch_outlined,
              title: es ? 'Inicio de apps (Honor / MagicOS)' : 'App launch (Honor / MagicOS)',
              subtitle: es
                  ? 'Desactiva «Gestionar automáticamente» y activa los 3 interruptores'
                  : 'Disable "Manage automatically" and enable all 3 background toggles',
              action: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: s.openAndroidAutoStartSettings,
                    child: Text(es ? 'Abrir' : 'Open'),
                  ),
                  IconButton(
                    tooltip: es ? 'Ya lo he configurado' : 'Already configured',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.check_circle_outline_rounded, size: 20),
                    onPressed: () => s.setAndroidAutoStartAcked(true),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAndroidAutoUploadSetupBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final es = CucuI18n.instance.isSpanish;
    final isCompact = MediaQuery.sizeOf(context).width < 560;

    return Container(
      margin: EdgeInsets.fromLTRB(isCompact ? 12 : 16, 12, isCompact ? 12 : 16, 0),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.cloud_upload_outlined, color: Color(0xFFF59E0B), size: 23),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      es
                          ? 'Subidas automáticas en espera'
                          : 'Automatic uploads on hold',
                      style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      es
                          ? 'Elige qué carpeta vigilar y si quieres subir todo o solo lo nuevo antes de activarlas.'
                          : 'Choose which folder to watch and whether to upload everything or only new items before enabling.',
                      style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: es ? 'Ocultar aviso' : 'Dismiss',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close_rounded, size: 18, color: scheme.onSurfaceVariant),
                onPressed: () => setState(() => _androidSetupBannerDismissed = true),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: () => setState(() => _tab = _NavTab.account),
                icon: const Icon(Icons.tune_rounded, size: 17),
                label: Text(es ? 'Elegir qué subir' : 'Choose what to upload'),
              ),
              OutlinedButton.icon(
                onPressed: () => setState(() => _tab = _NavTab.settings),
                icon: const Icon(Icons.settings_outlined, size: 17),
                label: Text(es ? 'Ajustes' : 'Settings'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAndroidPermissionBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final isCompact = MediaQuery.sizeOf(context).width < 560;
    final String bannerTitle;
    final String bannerBody;
    final String actionLabel;
    if (s.androidPartialStorageOnly) {
      bannerTitle = 'Acceso limitado a fotos y vídeos';
      bannerBody =
          'Android está en modo «acceso limitado»: las fotos y vídeos nuevos de la cámara no son visibles. Pulsa «Permitir todo» para subirlos automáticamente a "${s.remoteRootFolderName}".';
      actionLabel = 'Permitir todo';
    } else if (s.androidPhotoPermissionGranted && !s.androidVideoPermissionGranted) {
      bannerTitle = 'Falta permiso para subir vídeos';
      bannerBody =
          'CucuDrive tiene acceso a fotos pero no a vídeos. Activa el permiso de vídeos para subirlos automáticamente a "${s.remoteRootFolderName}".';
      actionLabel = 'Permitir';
    } else if (!s.androidPhotoPermissionGranted && s.androidVideoPermissionGranted) {
      bannerTitle = 'Falta permiso para subir fotos';
      bannerBody =
          'CucuDrive tiene acceso a vídeos pero no a fotos. Activa el permiso de fotos para subirlas automáticamente a "${s.remoteRootFolderName}".';
      actionLabel = 'Permitir';
    } else {
      bannerTitle = isCompact
          ? 'Permiso para Subidas automáticas'
          : 'Permiso para Subidas automáticas de cámara';
      bannerBody =
          'Activa el acceso a fotos y vídeos para vigilar la cámara (DCIM/Camera) y subirlos automáticamente a "${s.remoteRootFolderName}".';
      actionLabel = 'Permitir';
    }
    final actionBtn = FilledButton.tonal(
      onPressed: s.requestAndroidStoragePermission,
      child: Text(actionLabel),
    );

    return Container(
      margin: EdgeInsets.fromLTRB(isCompact ? 12 : 16, 12, isCompact ? 12 : 16, 0),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cucuBeak.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cucuBeak.withValues(alpha: 0.45)),
      ),
      child: isCompact
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.photo_camera_back_rounded, color: cucuBeak, size: 24),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            bannerTitle,
                            style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            bannerBody,
                            style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Align(alignment: Alignment.centerRight, child: actionBtn),
              ],
            )
          : Row(
              children: [
                const Icon(Icons.photo_camera_back_rounded, color: cucuBeak, size: 26),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        bannerTitle,
                        style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        bannerBody,
                        style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                actionBtn,
              ],
            ),
    );
  }

  Widget _buildLiveProgressBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final pct = (s.syncProgress * 100).clamp(0.0, 100.0).toStringAsFixed(1);
    final hasBytes = s.batchTotalBytes > 0;
    final speedStr = s.currentSpeedBytesPerSec > 0
        ? '${formatBytes(s.currentSpeedBytesPerSec.round())}/s'
        : null;
    final etaStr = AppState.formatEta(s.estimatedRemaining);
    final isFinalizingInCloud =
        hasBytes && s.batchTransferredBytes >= s.batchTotalBytes && s.isSyncing;

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2.2,
                  color: scheme.primary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  isFinalizingInCloud
                      ? 'Verificando en Google Drive: ${s.currentTransferFile ?? ''}'
                      : (s.currentTransferFile != null
                          ? 'Sincronizando: ${s.currentTransferFile}'
                          : s.statusMessage),
                  style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              StatusPill(
                label: isFinalizingInCloud ? 'Finalizando' : '$pct%',
                icon: isFinalizingInCloud
                    ? Icons.cloud_done_outlined
                    : Icons.trending_up_rounded,
                color: cucuBlue,
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: s.syncProgress > 0 ? s.syncProgress : null,
              minHeight: 7,
              backgroundColor: scheme.surfaceContainerLow,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 14,
            runSpacing: 4,
            children: [
              if (hasBytes)
                Text(
                  '${formatBytes(s.batchTransferredBytes)} de ${formatBytes(s.batchTotalBytes)}',
                  style: t.labelSmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              if (s.batchTotalFiles > 0)
                Text(
                  'Archivo ${s.batchCompletedFiles + 1} de ${s.batchTotalFiles}',
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              if (speedStr != null)
                Text(
                  'Velocidad: $speedStr',
                  style: t.labelSmall?.copyWith(
                    color: cucuBlue,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              if (hasBytes)
                Text(
                  isFinalizingInCloud
                      ? 'Estado: Procesando y verificando en la nube…'
                      : 'Tiempo restante: $etaStr',
                  style: t.labelSmall?.copyWith(
                    color: cucuBeak,
                    fontWeight: FontWeight.w700,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMetricsRow(BuildContext context, {required bool isWide}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    Widget metricCard({
      required IconData icon,
      required Color color,
      required String value,
      required String label,
      required String sub,
      VoidCallback? onTap,
    }) {
      final card = Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(15),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.15),
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: color, size: 17),
            ),
            const SizedBox(width: 9),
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
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      );

      return Expanded(
        child: onTap != null
            ? Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(15),
                  onTap: onTap,
                  child: card,
                ),
              )
            : card,
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(isWide ? 16 : 12, 12, isWide ? 16 : 12, 6),
      child: Row(
        children: [
          metricCard(
            icon: Icons.bolt_rounded,
            color: cucuBeak,
            value: '${s.filesSkippedByHash} omitidos',
            label: 'Ya en la nube',
            sub: '${formatBytes(s.bytesSavedByHash)} ahorrados',
            onTap: () => _updateExplorerState(() => _filter = _FileFilter.savedByHash),
          ),
          SizedBox(width: isWide ? 10 : 8),
          metricCard(
            icon: Icons.swap_vert_circle_outlined,
            color: cucuBlue,
            value: '↑${s.filesUploaded} · ↓${s.filesDownloaded}',
            label: 'Sincronizados',
            sub: '${s.entriesCount} en ~/CucuDrive',
            onTap: () => _updateExplorerState(() => _filter = _FileFilter.synced),
          ),
          if (isWide) ...[
            const SizedBox(width: 10),
            metricCard(
              icon: Icons.radar_rounded,
              color: const Color(0xFF22C55E),
              value: s.watchLocalInotify ? 'inotify activo' : 'Manual',
              label: 'Tiempo real PC',
              sub: 'Nube cada ${s.pollIntervalSeconds} s',
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFilterPill(BuildContext context, _FileFilter filter) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _filter == filter;
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () => _updateExplorerState(() {
        _multiSelectedPaths.clear();
        _filter = filter;
      }),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected ? scheme.primary : scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        child: Text(
          filter.label,
          style: TextStyle(
            color: selected ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
            fontSize: 12,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  void _showInspectorSheet(BuildContext context, SyncEntry entry) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: 460,
          child: _buildEntryInspector(ctx, entry),
        ),
      ),
    );
  }

  Future<void> _openDriveRevisions(BuildContext dialogContext, SyncEntry entry) async {
    final restored = await showDriveRevisionsDialog(
      dialogContext,
      state: s,
      entry: entry,
    );
    if (restored != null && mounted) {
      setState(() {
        _selectedPath = restored.relativePath;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Versión anterior de «${restored.name}» restaurada correctamente.'),
        ),
      );
    }
  }

  String _normalizeExternalRelPath(String rawPath) {
    var relPath = rawPath.trim();
    if (relPath.isEmpty) return '';
    final syncRoot = p.normalize(s.localSyncPath);
    final normRaw = p.normalize(relPath);
    if (p.isAbsolute(normRaw)) {
      if (normRaw == syncRoot) return '';
      final prefix = '$syncRoot${Platform.pathSeparator}';
      if (normRaw.startsWith(prefix)) {
        relPath = normRaw.substring(prefix.length);
      }
    }
    return relPath.replaceAll(r'\', '/').replaceAll(RegExp(r'^/+|/+$'), '');
  }

  Future<void> _openEntryInDriveWeb(SyncEntry? entry) async {
    final uri = s.driveWebUriForEntry(entry);
    if (uri == null) {
      const msg = 'Este elemento aún no tiene un ID sincronizado en Google Drive.';
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text(msg)));
      }
      unawaited(sendDesktopNotification('CucuDrive', msg));
      return;
    }
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _copyShareLinkForEntry(SyncEntry entry) async {
    try {
      final res = await s.createOrGetShareLinkForEntry(entry);
      await copyTextToDesktopClipboard(res.url);
      final msg = res.publicShared
          ? 'Enlace compartido de «${entry.name}» copiado al portapapeles.'
          : 'Enlace de Drive de «${entry.name}» copiado (tu cuenta restringe el acceso público).';
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      }
      unawaited(sendDesktopNotification('Enlace copiado', msg));
    } catch (e) {
      final err = 'No se pudo obtener el enlace de «${entry.name}»: $e';
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
      }
      unawaited(sendDesktopNotification('Error compartiendo enlace', err));
    }
  }

  Future<void> _confirmExcludeFolderFromDesktop(String relPath) async {
    if (!mounted || relPath.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Excluir carpeta de la sincronización'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Text(
            '¿Quieres excluir la carpeta «$relPath» de la sincronización de CucuDrive?\n\n'
            'Tus archivos locales y los de Google Drive se conservarán sin borrarse, pero dejarán de sincronizarse.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton.icon(
            key: const Key('confirm_exclude_folder_btn'),
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.folder_off_outlined, size: 17),
            label: const Text('Excluir carpeta'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await s.addOmittedFolder(relPath);
    if (!mounted) return;
    final msg = 'Carpeta «$relPath» excluida de la sincronización.';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    unawaited(sendDesktopNotification('Carpeta excluida', msg));
  }

  void _handleExternalDesktopAction(String action, String payload) {
    if (!mounted) return;
    final relPath = _normalizeExternalRelPath(payload);

    switch (action) {
      case 'sync-now':
        unawaited(s.synchronizeNow(reason: 'Menú contextual de Nautilus'));
        unawaited(sendDesktopNotification('CucuDrive', 'Sincronización inmediata iniciada.'));
        return;

      case 'open-web':
        if (relPath.isEmpty) {
          unawaited(_openEntryInDriveWeb(null));
          return;
        }
        final entry = s.entryByPath(relPath);
        if (entry != null && (entry.driveFileId?.isNotEmpty ?? false)) {
          unawaited(_openEntryInDriveWeb(entry));
        } else {
          final msg = entry == null
              ? 'No se encontró «$relPath» en el índice sincronizado.'
              : '«${entry.name}» aún no tiene un ID en Google Drive.';
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
          unawaited(sendDesktopNotification('CucuDrive', msg));
        }
        return;

      case 'copy-link':
        final entry = s.entryByPath(relPath);
        if (entry != null && (entry.driveFileId?.isNotEmpty ?? false)) {
          unawaited(_copyShareLinkForEntry(entry));
        } else {
          final msg = entry == null
              ? 'No se encontró «$relPath» en el índice sincronizado.'
              : '«${entry.name}» aún no tiene un ID en Google Drive.';
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
          unawaited(sendDesktopNotification('CucuDrive', msg));
        }
        return;

      case 'exclude-folder':
        if (relPath.isNotEmpty) {
          unawaited(_confirmExcludeFolderFromDesktop(relPath));
        }
        return;

      case 'versions':
        final entry = s.entryByPath(relPath);
        if (entry != null && !entry.isFolder && (entry.driveFileId?.isNotEmpty ?? false)) {
          _openDriveRevisions(context, entry);
        } else {
          final msg = entry == null
              ? 'No se encontró «$relPath» en el índice sincronizado. Sincroniza primero o revisa si está excluido.'
              : '«${entry.name}» todavía no tiene un ID sincronizado en Google Drive.';
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
        }
        return;
    }
  }

  File? _findLocalFileForAvatar(SyncEntry entry) {
    if (entry.isFolder) return null;
    if (_isAndroid && s.uploadOnlyMode) {
      final subRel = s.extractLocalCameraRelPath(entry.relativePath);
      if (subRel != null) {
        final camFile = File(p.joinAll([s.localSyncPath, ...subRel.split('/')]));
        if (camFile.existsSync()) return camFile;
      }
      final downloadDir = s.androidStorageGranted
          ? Directory('/storage/emulated/0/Download/CucuDrive')
          : Directory(p.join(s.supportDir.path, 'cache_drive'));
      final dlFile = File(p.joinAll([downloadDir.path, ...entry.relativePath.split('/')]));
      if (dlFile.existsSync()) return dlFile;
      return null;
    }
    final pcFile = File(p.joinAll([s.localSyncPath, ...entry.relativePath.split('/')]));
    if (pcFile.existsSync()) return pcFile;
    return null;
  }

  Widget _buildMultiSelectActionBar(BuildContext context, List<SyncEntry> visibleItems) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final selectedEntries = _resolveSelectedEntries(visibleItems);
    final count = selectedEntries.length;
    final allVisibleSelected =
        visibleItems.isNotEmpty && visibleItems.every((e) => _multiSelectedPaths.contains(e.relativePath));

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
          onTap: _isBulkBusy ? null : onTap,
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
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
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
                  onPressed: _isBulkBusy ? null : _clearMultiSelection,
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
                  onPressed: _isBulkBusy ? null : () => _toggleSelectAllVisible(visibleItems),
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
                      onTap: () => _showRenameEntryDialog(context, selectedEntries.first),
                    ),
                    const SizedBox(width: 8),
                  ],
                  actionChip(
                    icon: Icons.drive_file_move_outlined,
                    label: 'Mover',
                    onTap: selectedEntries.isEmpty
                        ? null
                        : () => _showMoveEntriesDialog(context, selectedEntries),
                  ),
                  if (count == 1) ...[
                    const SizedBox(width: 8),
                    if (!selectedEntries.first.isFolder &&
                        (selectedEntries.first.driveFileId?.isNotEmpty ?? false)) ...[
                      actionChip(
                        icon: Icons.history_rounded,
                        label: 'Versiones',
                        onTap: () {
                          final entry = selectedEntries.first;
                          _clearMultiSelection();
                          _openDriveRevisions(context, entry);
                        },
                      ),
                      const SizedBox(width: 8),
                    ],
                    actionChip(
                      icon: Icons.info_outline_rounded,
                      label: 'Detalles',
                      onTap: () {
                        final entry = selectedEntries.first;
                        _clearMultiSelection();
                        _showInspectorSheet(context, entry);
                      },
                    ),
                  ],
                  const SizedBox(width: 8),
                  actionChip(
                    icon: Icons.delete_outline_rounded,
                    label: 'Eliminar',
                    isDanger: true,
                    onTap: selectedEntries.isEmpty
                        ? null
                        : () => _confirmTrashEntriesDialog(context, selectedEntries),
                  ),
                ],
              ),
            ),
          ),
          if (_isBulkBusy)
            const ClipRRect(
              borderRadius: BorderRadius.vertical(bottom: Radius.circular(14)),
              child: LinearProgressIndicator(minHeight: 2.5),
            ),
        ],
      ),
    );
  }

  Future<void> _showEntryContextMenuSheet(BuildContext context, SyncEntry entry) async {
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
                      entry.isFolder ? Icons.folder_rounded : Icons.insert_drive_file_outlined,
                      color: entry.isFolder ? cucuBeak : scheme.primary,
                      size: 24,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            entry.name,
                            style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            entry.isFolder ? 'Carpeta' : formatBytes(entry.size),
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
                  entry.isFolder ? Icons.folder_open_rounded : Icons.open_in_new_rounded,
                  color: scheme.primary,
                ),
                title: Text(entry.isFolder ? 'Abrir carpeta' : 'Abrir archivo'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  if (entry.isFolder) {
                    _enterFolder(entry.relativePath);
                  } else if (entry.isImage) {
                    final allImages = _filteredEntries().where((e) => e.isImage).toList();
                    final photoIndex = allImages.indexWhere((e) => e.relativePath == entry.relativePath);
                    PhotoGalleryViewer.open(
                      context,
                      photos: allImages,
                      initialIndex: photoIndex >= 0 ? photoIndex : 0,
                      state: s,
                      onInfoPressed: (infoEntry) => _showInspectorSheet(context, infoEntry),
                    );
                  } else {
                    _openSelectedItem(entry);
                  }
                },
              ),
              ListTile(
                leading: const Icon(Icons.drive_file_rename_outline_rounded),
                title: const Text('Renombrar'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _showRenameEntryDialog(context, entry);
                },
              ),
              ListTile(
                leading: const Icon(Icons.drive_file_move_outlined),
                title: const Text('Mover a otra carpeta'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _showMoveEntriesDialog(context, [entry]);
                },
              ),
              if (entry.driveFileId?.isNotEmpty ?? false) ...[
                ListTile(
                  leading: const Icon(Icons.open_in_browser_rounded),
                  title: const Text('Abrir en Google Drive Web'),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _openEntryInDriveWeb(entry);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.share_outlined),
                  title: const Text('Compartir y gestionar enlaces'),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    showDriveShareDialog(context, state: s, entry: entry);
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.link_rounded),
                  title: const Text('Copiar enlace compartido'),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _copyShareLinkForEntry(entry);
                  },
                ),
              ],
              if (!entry.isFolder && (entry.driveFileId?.isNotEmpty ?? false))
                ListTile(
                  leading: const Icon(Icons.history_rounded),
                  title: const Text('Historial de versiones (Drive)'),
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _openDriveRevisions(context, entry);
                  },
                ),
              ListTile(
                leading: const Icon(Icons.info_outline_rounded),
                title: const Text('Ver detalles'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _showInspectorSheet(context, entry);
                },
              ),
              ListTile(
                leading: const Icon(Icons.checklist_rounded),
                title: const Text('Seleccionar varios'),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _toggleMultiSelect(entry.relativePath);
                },
              ),
              ListTile(
                leading: Icon(Icons.delete_outline_rounded, color: scheme.error),
                title: Text('Eliminar', style: TextStyle(color: scheme.error)),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _confirmTrashEntriesDialog(context, [entry]);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showRenameEntryDialog(BuildContext context, SyncEntry entry) async {
    final ctrl = TextEditingController(text: entry.name);
    if (!entry.isFolder) {
      final dot = entry.name.lastIndexOf('.');
      if (dot > 0) {
        ctrl.selection = TextSelection(baseOffset: 0, extentOffset: dot);
      }
    }
    final newName = await showDialog<String>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(entry.isFolder ? 'Renombrar carpeta' : 'Renombrar archivo'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Nuevo nombre',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.pop(dCtx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dCtx),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dCtx, ctrl.text.trim()),
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (newName == null || newName.isEmpty || newName == entry.name) return;
    if (newName.contains('/') || newName.contains(r'\')) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('El nombre no puede contener barras (/ o \\).')),
        );
      }
      return;
    }
    final parent = p.posix.dirname(entry.relativePath);
    final newRel = (parent == '.' || parent.isEmpty) ? newName : '$parent/$newName';
    setState(() => _isBulkBusy = true);
    try {
      await s.renameOrMoveEntry(entry, newRel);
      _clearMultiSelection();
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Renombrado a "$newName"')),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo renombrar: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isBulkBusy = false);
    }
  }

  Future<void> _showMoveEntriesDialog(BuildContext context, List<SyncEntry> entries) async {
    if (entries.isEmpty) return;
    final folders = s.listKnownFolderPaths();
    final selectedFolders = entries.where((e) => e.isFolder).map((e) => e.relativePath).toSet();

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
            entries.length == 1
                ? 'Mover "${entries.first.name}"'
                : 'Mover ${entries.length} elementos',
          ),
          content: SizedBox(
            width: 340,
            height: 320,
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
                final label = path.isEmpty
                    ? (s.remoteRootFolderName == '/' ? 'Raíz de Drive' : s.remoteRootFolderName)
                    : path;
                return ListTile(
                  dense: true,
                  enabled: !invalid,
                  leading: Icon(
                    path.isEmpty ? Icons.cloud_done_outlined : Icons.folder_rounded,
                    color: invalid
                        ? scheme.onSurfaceVariant.withValues(alpha: 0.35)
                        : (path.isEmpty ? scheme.primary : cucuBeak),
                    size: 20,
                  ),
                  title: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: invalid
                      ? const Text('No permitido (carpeta seleccionada)')
                      : (isCurrent ? const Text('Carpeta actual') : null),
                  onTap: invalid ? null : () => Navigator.pop(dCtx, path),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dCtx),
              child: const Text('Cancelar'),
            ),
          ],
        );
      },
    );
    if (targetFolder == null) return;
    setState(() => _isBulkBusy = true);
    try {
      final moved = await s.moveEntries(entries, targetFolder);
      _clearMultiSelection();
      if (context.mounted) {
        final destLabel = targetFolder.isEmpty ? s.remoteRootFolderName : targetFolder;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              moved == 0
                  ? 'Los elementos ya estaban en "$destLabel".'
                  : (moved == 1
                      ? '1 elemento movido a "$destLabel".'
                      : '$moved elementos movidos a "$destLabel".'),
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo mover: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isBulkBusy = false);
    }
  }

  Future<void> _confirmTrashEntriesDialog(BuildContext context, List<SyncEntry> entries) async {
    if (entries.isEmpty) return;
    final scheme = Theme.of(context).colorScheme;
    final folderCount = entries.where((e) => e.isFolder).length;
    final fileCount = entries.length - folderCount;
    final String body;
    if (entries.length == 1) {
      final single = entries.first;
      body = single.isFolder
          ? 'Se enviará la carpeta "${single.name}" y todo su contenido a la papelera de Google Drive.'
          : 'Se enviará "${single.name}" a la papelera de Google Drive.';
    } else {
      final parts = <String>[];
      if (folderCount > 0) parts.add(folderCount == 1 ? '1 carpeta' : '$folderCount carpetas');
      if (fileCount > 0) parts.add(fileCount == 1 ? '1 archivo' : '$fileCount archivos');
      body = 'Se enviarán ${parts.join(' y ')} a la papelera de Google Drive.';
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text(
          entries.length == 1
              ? '¿Eliminar de Google Drive?'
              : '¿Eliminar ${entries.length} elementos?',
        ),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dCtx, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.pop(dCtx, true),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    setState(() => _isBulkBusy = true);
    try {
      final deleted = await s.trashEntries(entries);
      _clearMultiSelection();
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              deleted == 1
                  ? 'Elemento enviado a la papelera.'
                  : '$deleted elementos enviados a la papelera.',
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo eliminar: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isBulkBusy = false);
    }
  }

  Widget _buildFileRow(
    BuildContext context, {
    required SyncEntry entry,
    required bool isSelected,
    bool isMultiSelected = false,
    required bool showDivider,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final status = entry.status;

    final subtitleParts = <String>[];
    if (entry.isFolder) {
      final count = _countItemsInFolder(entry.relativePath);
      if (_isAndroid) {
        subtitleParts.add(count == 1 ? '1 elemento' : '$count elementos');
      } else {
        subtitleParts.add('$count elementos dentro');
        subtitleParts.add('Toca para entrar');
      }
    } else {
      subtitleParts.add(formatBytes(entry.size));
      if (!_isAndroid && entry.localMd5 != null && entry.localMd5!.length >= 8) {
        subtitleParts.add('MD5: ${entry.localMd5!.substring(0, 8)}');
      }
      if (!_isAndroid && entry.lastActionSummary != null) {
        subtitleParts.add(entry.lastActionSummary!);
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          color: isSelected
              ? scheme.primaryContainer.withValues(alpha: isMultiSelected ? 0.72 : 1.0)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(15),
          child: InkWell(
            borderRadius: BorderRadius.circular(15),
            onSecondaryTapUp: !_isAndroid
                ? (_) => _showEntryContextMenuSheet(context, entry)
                : null,
            onLongPress: () {
              HapticFeedback.mediumImpact();
              _toggleMultiSelect(entry.relativePath);
            },
            onTap: () {
              if (_isMultiSelecting) {
                _toggleMultiSelect(entry.relativePath);
                return;
              }
              if (entry.isFolder) {
                _enterFolder(entry.relativePath);
                return;
              }
              if (entry.isImage) {
                final allImages = _filteredEntries().where((e) => e.isImage).toList();
                final photoIndex = allImages.indexWhere((e) => e.relativePath == entry.relativePath);
                PhotoGalleryViewer.open(
                  context,
                  photos: allImages,
                  initialIndex: photoIndex >= 0 ? photoIndex : 0,
                  state: s,
                  onInfoPressed: (infoEntry) => _showInspectorSheet(context, infoEntry),
                );
                return;
              }
              _updateExplorerState(() => _selectedPath = entry.relativePath);
              if (MediaQuery.sizeOf(context).width < 860) {
                _showInspectorSheet(context, entry);
              }
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              child: Row(
                children: [
                  if (_isMultiSelecting) ...[
                    Icon(
                      isMultiSelected
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      color: isMultiSelected ? scheme.primary : scheme.outline,
                      size: 22,
                    ),
                    const SizedBox(width: 8),
                  ],
                  FileAvatar(
                    name: entry.name,
                    isFolder: entry.isFolder,
                    badgeIcon: status.icon,
                    badgeColor: status.color,
                    badgeTooltip: status.tooltip,
                    thumbnailLink: entry.thumbnailLink,
                    localThumbnailFile: _findLocalFileForAvatar(entry),
                    showBadge: !entry.isFolder,
                    size: 52,
                  ),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                _isBrowsingHierarchy ? entry.name : entry.relativePath,
                                style: t.bodyMedium?.copyWith(
                                  fontWeight: entry.savedByHashDeduplication
                                      ? FontWeight.w700
                                      : FontWeight.w600,
                                  color: isSelected
                                      ? scheme.onPrimaryContainer
                                      : scheme.onSurface,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              formatShortTime(entry.modifiedAt),
                              style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                subtitleParts.join(' · '),
                                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (entry.isFolder) ...[
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 22,
                                color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                              ),
                            ] else if (_isAndroid && s.uploadOnlyMode) ...[
                              Builder(
                                builder: (context) {
                                  final isAutoUpload = entry.relativePath
                                      .startsWith('${AppState.androidAutoUploadFolder}/');
                                  return StatusPill(
                                    label: isAutoUpload ? 'Subido' : 'En la nube',
                                    icon: isAutoUpload
                                        ? Icons.cloud_done_rounded
                                        : Icons.cloud_outlined,
                                    color: isAutoUpload ? cucuBlue : scheme.onSurfaceVariant,
                                    tooltip: isAutoUpload
                                        ? 'Foto/vídeo subido automáticamente a CucuDrive'
                                        : 'Disponible bajo demanda en Google Drive',
                                  );
                                },
                              ),
                            ] else ...[
                              StatusPill(
                                label: status.label,
                                icon: status.icon,
                                color: status.color,
                                tooltip: status.tooltip,
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (!_isMultiSelecting &&
                      !_isAndroid &&
                      !entry.isFolder &&
                      (entry.driveFileId?.isNotEmpty ?? false)) ...[
                    const SizedBox(width: 4),
                    IconButton(
                      key: Key('row_revisions_${entry.relativePath}'),
                      tooltip: 'Historial de versiones (Google Drive)',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 32, minHeight: 36),
                      icon: Icon(
                        Icons.history_rounded,
                        size: 19,
                        color: scheme.primary,
                      ),
                      onPressed: () => _openDriveRevisions(context, entry),
                    ),
                  ],
                  if (!_isMultiSelecting) ...[
                    const SizedBox(width: 2),
                    IconButton(
                      tooltip: 'Más opciones',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 32, minHeight: 36),
                      icon: Icon(
                        Icons.more_vert_rounded,
                        size: 20,
                        color: scheme.onSurfaceVariant,
                      ),
                      onPressed: () => _showEntryContextMenuSheet(context, entry),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        if (showDivider)
          Divider(
            height: 1,
            indent: 75,
            endIndent: 12,
            color: scheme.outlineVariant.withValues(alpha: 0.35),
          ),
      ],
    );
  }

  Widget _buildEntryInspector(BuildContext context, SyncEntry entry) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final hashMatches = entry.localMd5 != null &&
        entry.remoteMd5 != null &&
        entry.localMd5 == entry.remoteMd5;

    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        Row(
          children: [
            FileAvatar(
              name: entry.name,
              isFolder: entry.isFolder,
              badgeIcon: entry.status.icon,
              badgeColor: entry.status.color,
              badgeTooltip: entry.status.tooltip,
              thumbnailLink: entry.thumbnailLink,
              localThumbnailFile: _findLocalFileForAvatar(entry),
              showBadge: !entry.isFolder,
              size: 52,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _isAndroid
                        ? (s.remoteRootFolderName == '/'
                            ? entry.relativePath
                            : '${s.remoteRootFolderName}/${entry.relativePath}')
                        : '~/CucuDrive/${entry.relativePath}',
                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (!entry.isFolder) ...[
          const SizedBox(height: 14),
          Align(
            alignment: Alignment.centerLeft,
            child: (_isAndroid && s.uploadOnlyMode)
                ? Builder(
                    builder: (context) {
                      final isAutoUpload = entry.relativePath
                          .startsWith('${AppState.androidAutoUploadFolder}/');
                      return StatusPill(
                        label: isAutoUpload ? 'Subido' : 'En la nube',
                        icon: isAutoUpload
                            ? Icons.cloud_done_rounded
                            : Icons.cloud_outlined,
                        color: isAutoUpload ? cucuBlue : scheme.onSurfaceVariant,
                        tooltip: isAutoUpload
                            ? 'Foto/vídeo subido automáticamente a CucuDrive'
                            : 'Disponible bajo demanda en Google Drive',
                      );
                    },
                  )
                : StatusPill(
                    label: entry.status.label,
                    icon: entry.status.icon,
                    color: entry.status.color,
                    tooltip: entry.status.tooltip,
                  ),
          ),
        ],
        const SizedBox(height: 14),

        if (entry.savedByHashDeduplication)
          Container(
            padding: const EdgeInsets.all(13),
            margin: const EdgeInsets.only(bottom: 14),
            decoration: BoxDecoration(
              color: cucuBeak.withValues(alpha: 0.13),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: cucuBeak.withValues(alpha: 0.35)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.bolt_rounded, color: cucuBeak, size: 20),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    'Deduplicación activa: CucuDrive comprobó que este fichero ya estaba en la nube con idéntico hash MD5 y evitó volver a subirlo (${formatBytes(entry.size)} ahorrados).',
                    style: t.bodySmall?.copyWith(color: scheme.onSurface),
                  ),
                ),
              ],
            ),
          ),

        // Tarjeta de verificación MD5
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'VERIFICACIÓN DE INTEGRIDAD (MD5)',
                style: t.labelSmall?.copyWith(
                  color: scheme.primary,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.4,
                ),
              ),
              const SizedBox(height: 10),
              _detailRow(context, 'Tamaño', entry.isFolder ? 'Carpeta' : formatBytes(entry.size)),
              _detailRow(context, 'Modificado', formatShortTime(entry.modifiedAt)),
              if (!entry.isFolder) ...[
                if (!_isAndroid || entry.localMd5 != null)
                  _detailRow(
                    context,
                    _isAndroid ? 'MD5 local' : 'MD5 en PC',
                    entry.localMd5 ?? '—',
                  ),
                _detailRow(context, 'MD5 en Drive', entry.remoteMd5 ?? '—'),
                if (!_isAndroid || entry.localMd5 != null)
                  _detailRow(
                    context,
                    'Comparación',
                    hashMatches ? '100% Idénticos (sin resubir)' : 'Pendiente / Diferente',
                  ),
              ],
              _detailRow(context, 'ID en nube', entry.driveFileId ?? '—'),
            ],
          ),
        ),
        const SizedBox(height: 14),
        if (entry.isImage) ...[
          FilledButton.icon(
            onPressed: () {
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
              final allImages = _filteredEntries().where((e) => e.isImage).toList();
              final photoIndex = allImages.indexWhere((e) => e.relativePath == entry.relativePath);
              PhotoGalleryViewer.open(
                context,
                photos: allImages,
                initialIndex: photoIndex >= 0 ? photoIndex : 0,
                state: s,
                onInfoPressed: (infoEntry) => _showInspectorSheet(context, infoEntry),
              );
            },
            icon: const Icon(Icons.photo_library_rounded, size: 17),
            label: const Text('Ver foto a pantalla completa'),
          ),
          const SizedBox(height: 8),
        ],
        if (entry.status == SyncItemStatus.error) ...[
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.errorContainer,
              foregroundColor: scheme.onErrorContainer,
            ),
            onPressed: () {
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
              s.dismissEntry(entry.relativePath);
            },
            icon: const Icon(Icons.clear_rounded, size: 17),
            label: const Text('Descartar este error'),
          ),
          const SizedBox(height: 8),
        ],
        FilledButton.tonalIcon(
          onPressed: () {
            if (Navigator.canPop(context)) {
              Navigator.pop(context);
            }
            _openSelectedItem(entry);
          },
          icon: const Icon(Icons.open_in_new_rounded, size: 17),
          label: const Text('Abrir'),
        ),
        if (!entry.isFolder && (entry.driveFileId?.isNotEmpty ?? false)) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('btn_drive_revisions'),
            onPressed: () {
              final hostCtx = this.context;
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
              _openDriveRevisions(hostCtx, entry);
            },
            icon: const Icon(Icons.history_rounded, size: 17),
            label: const Text('Historial de versiones'),
          ),
        ],
        if (entry.driveFileId?.isNotEmpty ?? false) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('btn_drive_share'),
            onPressed: () {
              final hostCtx = this.context;
              if (Navigator.canPop(context)) {
                Navigator.pop(context);
              }
              showDriveShareDialog(hostCtx, state: s, entry: entry);
            },
            icon: const Icon(Icons.share_outlined, size: 17),
            label: const Text('Compartir y gestionar enlaces'),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('btn_drive_open_web'),
            onPressed: () => _openEntryInDriveWeb(entry),
            icon: const Icon(Icons.open_in_browser_rounded, size: 17),
            label: const Text('Abrir en Google Drive Web'),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('btn_drive_copy_link'),
            onPressed: () => _copyShareLinkForEntry(entry),
            icon: const Icon(Icons.link_rounded, size: 17),
            label: const Text('Copiar enlace compartido'),
          ),
        ],
        if (entry.driveFileId != null) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: scheme.error,
              side: BorderSide(color: scheme.error.withValues(alpha: 0.5)),
            ),
            onPressed: () async {
              final confirm = await showDialog<bool>(
                context: context,
                builder: (dCtx) => AlertDialog(
                  title: const Text('¿Eliminar de Google Drive?'),
                  content: Text(
                    'Se enviará "${entry.name}" a la papelera de Google Drive.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dCtx, false),
                      child: const Text('Cancelar'),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: scheme.error,
                        foregroundColor: scheme.onError,
                      ),
                      onPressed: () => Navigator.pop(dCtx, true),
                      child: const Text('Eliminar'),
                    ),
                  ],
                ),
              );
              if (confirm == true) {
                if (context.mounted && Navigator.canPop(context)) {
                  Navigator.pop(context);
                }
                await s.trashEntry(entry);
              }
            },
            icon: const Icon(Icons.delete_outline_rounded, size: 17),
            label: const Text('Eliminar de CucuDrive'),
          ),
        ],
        if (!_isAndroid) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _openLocalFolder,
            icon: const Icon(Icons.folder_open_rounded, size: 17),
            label: const Text('Abrir carpeta ~/CucuDrive'),
          ),
        ],
      ],
    );
  }

  Widget _detailRow(BuildContext context, String label, String value) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
          const SizedBox(height: 1),
          SelectableText(
            value,
            style: t.bodySmall?.copyWith(
              color: scheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyInspector(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.touch_app_outlined, size: 36, color: scheme.onSurfaceVariant),
            const SizedBox(height: 10),
            Text(
              'Selecciona un archivo o carpeta',
              style: t.titleSmall?.copyWith(fontWeight: FontWeight.w600),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 4),
            Text(
              'Verás aquí su hash MD5 en el PC comparado con el md5Checksum de Google Drive.',
              style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoadingFolderState(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final folderName = _currentFolder.isEmpty ? s.remoteRootFolderName : _currentFolder.split('/').last;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 36,
              height: 36,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                color: scheme.primary,
              ),
            ),
            const SizedBox(height: 18),
            Text(
              _currentFolder.isEmpty
                  ? 'Cargando tus carpetas de CucuDrive…'
                  : 'Cargando contenido de "$folderName"…',
              style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            Text(
              'Consultando directamente con Google Drive',
              style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final unconfigured = s.connectionMode == ConnectionMode.unconfigured;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              unconfigured ? Icons.cloud_sync_outlined : Icons.folder_open_rounded,
              size: 44,
              color: scheme.primary,
            ),
            const SizedBox(height: 12),
            Text(
              unconfigured
                  ? 'Conecta tu cuenta de Google Drive'
                  : (_currentFolder.isNotEmpty
                      ? 'La carpeta "${_currentFolder.split('/').last}" está vacía'
                      : 'Tu carpeta CucuDrive está lista'),
              style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Text(
                unconfigured
                    ? 'Vincula tu cuenta de Google para explorar y sincronizar CucuDrive.'
                    : (_currentFolder.isNotEmpty
                        ? 'Aún no hay archivos dentro de esta carpeta.'
                        : 'Cualquier archivo o carpeta en CucuDrive aparecerá aquí automáticamente.'),
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            ),
            const SizedBox(height: 16),
            if (unconfigured)
              FilledButton.icon(
                onPressed: () => setState(() => _tab = _NavTab.account),
                icon: const Icon(Icons.login_rounded, size: 18),
                label: const Text('Conectar con Google Drive'),
              )
            else
              Wrap(
                spacing: 10,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  if (_currentFolder.isNotEmpty)
                    OutlinedButton.icon(
                      onPressed: _goUpFolder,
                      icon: const Icon(Icons.arrow_back_rounded, size: 18),
                      label: const Text('Volver atrás'),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: s.isSyncing
                        ? null
                        : () {
                            if (_isAndroid && s.uploadOnlyMode) {
                              s.ensureRemoteFolderChildrenLoaded(_currentFolder, force: true);
                            }
                            s.synchronizeNow(reason: 'Sincronización manual');
                          },
                    icon: const Icon(Icons.sync_rounded, size: 18),
                    label: const Text('Actualizar ahora'),
                  ),
                  if (!_isAndroid)
                    OutlinedButton.icon(
                      onPressed: _openLocalFolder,
                      icon: const Icon(Icons.folder_open_rounded, size: 18),
                      label: const Text('Abrir ~/CucuDrive'),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildActivityTab(BuildContext context, {required bool isWide}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    final bm = (!_isAndroid && isWide) ? _backupManager : null;
    final ve = _vaultEngine;
    final syncEvents = s.activities;
    final vaultEvents = ve?.activities ?? const <VaultActivityEvent>[];
    final backupEvents = bm?.events ?? const <BackupExecutionEvent>[];
    final effectiveFilter = (bm == null && ve == null)
        ? _ActivitySourceFilter.sync
        : (bm == null && _activityFilter == _ActivitySourceFilter.backups
            ? _ActivitySourceFilter.all
            : _activityFilter);

    Widget buildVaultRow(VaultActivityEvent ev, {bool showSourceBadge = false}) {
      final (IconData icon, Color color, String badge) = switch (ev.kind) {
        VaultActivityKind.created => (Icons.enhanced_encryption_rounded, const Color(0xFF22C55E), 'Creada'),
        VaultActivityKind.unlocked => (Icons.lock_open_rounded, const Color(0xFF22C55E), 'Desbloqueada'),
        VaultActivityKind.locked => (Icons.lock_rounded, scheme.onSurfaceVariant, 'Bloqueada'),
        VaultActivityKind.uploaded => (Icons.cloud_upload_outlined, cucuBlue, 'Cifrado'),
        VaultActivityKind.downloaded => (Icons.cloud_download_outlined, cucuBlue, 'Descifrado'),
        VaultActivityKind.deleted => (Icons.delete_outline_rounded, cucuBeak, 'Eliminado'),
        VaultActivityKind.folderCreated => (Icons.create_new_folder_outlined, cucuBlue, 'Carpeta'),
        VaultActivityKind.moved => (Icons.drive_file_move_outlined, cucuBlue, 'Movido'),
        VaultActivityKind.conflict => (Icons.warning_amber_rounded, cucuBeak, 'Conflicto'),
        VaultActivityKind.passwordChanged => (Icons.password_rounded, const Color(0xFF22C55E), 'Seguridad'),
        VaultActivityKind.modeChanged => (Icons.swap_horiz_rounded, cucuBlue, 'Modo'),
        VaultActivityKind.error => (Icons.error_outline_rounded, scheme.error, 'Error'),
      };
      return ListTile(
        leading: Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.14),
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: color, size: 19),
        ),
        title: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showSourceBadge) ...[
              StatusPill(
                label: CucuI18n.instance.isSpanish ? 'Bóveda' : 'Vault',
                icon: Icons.enhanced_encryption_rounded,
                color: cucuBlue,
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: SelectableText(
                ev.title,
                style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 12),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                StatusPill(label: badge, color: color),
                if (ev.isAlert && ev.reviewed)
                  StatusPill(
                    label: 'Revisado',
                    icon: Icons.done_all_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                if (ev.isUnreviewedAlert && ve != null)
                  TextButton.icon(
                    onPressed: () => ve.markActivityReviewed(ev),
                    icon: const Icon(Icons.done_rounded, size: 15),
                    label: const Text('Marcar revisado'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                if (ev.isAlert && ve != null)
                  Tooltip(
                    message: 'Descartar notificación',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => ve.dismissActivityEvent(ev),
                      child: Padding(
                        padding: const EdgeInsets.all(3),
                        child: Icon(Icons.close_rounded, size: 16, color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Text(
            '${ev.detail}${ev.bytes != null && ev.bytes! > 0 ? ' · ${formatBytes(ev.bytes!)}' : ''} · ${formatShortTime(ev.timestamp)}',
            style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }

    Widget buildSyncRow(SyncActivityEvent ev, {bool showSourceBadge = false}) {
      if (isCompact) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 36,
                height: 36,
                margin: const EdgeInsets.only(top: 2),
                decoration: BoxDecoration(
                  color: ev.kind.color.withValues(alpha: 0.14),
                  shape: BoxShape.circle,
                ),
                child: Icon(ev.kind.icon, color: ev.kind.color, size: 18),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      ev.relativePath.isEmpty ? 'Sincronización' : ev.relativePath,
                      style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        StatusPill(
                          label: ev.kind.label,
                          color: ev.kind.color,
                        ),
                        if (ev.isAlert && ev.reviewed)
                          StatusPill(
                            label: 'Revisado',
                            icon: Icons.done_all_rounded,
                            color: scheme.onSurfaceVariant,
                          ),
                        if (ev.isUnreviewedAlert)
                          TextButton.icon(
                            onPressed: () => s.markActivityReviewed(ev),
                            icon: const Icon(Icons.done_rounded, size: 15),
                            label: const Text('Marcar revisado'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                        if (ev.isAlert)
                          Tooltip(
                            message: 'Descartar notificación',
                            child: InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: () => s.dismissActivityEvent(ev),
                              child: Padding(
                                padding: const EdgeInsets.all(3),
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 16,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                        Text(
                          '${ev.bytes > 0 ? '${formatBytes(ev.bytes)} · ' : ''}${formatShortTime(ev.timestamp)}',
                          style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                    if (ev.detail.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        ev.detail,
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      }
      return ListTile(
        leading: Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: ev.kind.color.withValues(alpha: 0.14),
            shape: BoxShape.circle,
          ),
          child: Icon(ev.kind.icon, color: ev.kind.color, size: 19),
        ),
        title: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (showSourceBadge) ...[
              StatusPill(
                label: tr('activity.badge_sync'),
                icon: Icons.cloud_sync_rounded,
                color: cucuBlue,
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: SelectableText(
                ev.relativePath.isEmpty ? tr('activity.badge_sync') : ev.relativePath,
                style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 12),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                StatusPill(
                  label: ev.kind.label,
                  color: ev.kind.color,
                ),
                if (ev.isAlert && ev.reviewed)
                  StatusPill(
                    label: 'Revisado',
                    icon: Icons.done_all_rounded,
                    color: scheme.onSurfaceVariant,
                  ),
                if (ev.isUnreviewedAlert)
                  TextButton.icon(
                    onPressed: () => s.markActivityReviewed(ev),
                    icon: const Icon(Icons.done_rounded, size: 15),
                    label: const Text('Marcar revisado'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                if (ev.isAlert)
                  Tooltip(
                    message: 'Descartar notificación',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => s.dismissActivityEvent(ev),
                      child: Padding(
                        padding: const EdgeInsets.all(3),
                        child: Icon(Icons.close_rounded, size: 16, color: scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Text(
            '${ev.detail}${ev.bytes > 0 ? ' · ${formatBytes(ev.bytes)}' : ''} · ${formatShortTime(ev.timestamp)}',
            style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
      );
    }

    Widget buildActivitySourceBar() {
      final unreviewedBackupErrors = bm?.unreviewedErrorCount ?? 0;
      final unreviewedBackupWarnings = bm?.unreviewedWarningCount ?? 0;
      final unreviewedSyncErrors = s.unreviewedActivityErrorCount;
      final unreviewedVaultErrors = ve?.unreviewedErrorCount ?? 0;
      final unreviewedVaultAlerts = ve?.unreviewedAlertCount ?? 0;
      final alerts = _countUnreviewedActivityAlerts();
      Widget tabPill({
        required _ActivitySourceFilter filter,
        required IconData icon,
        required String label,
        required int count,
        Color? badgeColor,
      }) {
        final selected = _activityFilter == filter;
        return InkWell(
          borderRadius: BorderRadius.circular(11),
          onTap: () => setState(() => _activityFilter = filter),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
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
                if (count > 0) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: (badgeColor ?? (selected ? scheme.primary : scheme.onSurfaceVariant))
                          .withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Text(
                      '$count',
                      style: t.labelSmall?.copyWith(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: badgeColor ?? (selected ? scheme.primary : scheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      }

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            tabPill(
              filter: _ActivitySourceFilter.all,
              icon: Icons.timeline_rounded,
              label: tr('activity.tab_all'),
              count: syncEvents.length + vaultEvents.length + backupEvents.length,
              badgeColor: alerts.errors > 0
                  ? scheme.error
                  : (alerts.warnings > 0 ? cucuBeak : null),
            ),
            tabPill(
              filter: _ActivitySourceFilter.sync,
              icon: Icons.cloud_sync_rounded,
              label: tr('activity.tab_sync'),
              count: syncEvents.length,
              badgeColor: unreviewedSyncErrors > 0 ? scheme.error : null,
            ),
            if (ve != null)
              tabPill(
                filter: _ActivitySourceFilter.vault,
                icon: Icons.enhanced_encryption_rounded,
                label: CucuI18n.instance.isSpanish ? 'Bóveda' : 'Vault',
                count: vaultEvents.length,
                badgeColor: unreviewedVaultErrors > 0
                    ? scheme.error
                    : (unreviewedVaultAlerts > 0 ? cucuBeak : null),
              ),
            if (bm != null)
              tabPill(
                filter: _ActivitySourceFilter.backups,
                icon: Icons.backup_rounded,
                label: tr('activity.tab_backups'),
                count: backupEvents.length,
                badgeColor: unreviewedBackupErrors > 0
                    ? scheme.error
                    : (unreviewedBackupWarnings > 0 ? cucuBeak : null),
              ),
          ],
        ),
      );
    }

    Widget buildLiveBackupMiniBanner(BackupProgress prog) {
      final pct = (prog.fraction * 100).toStringAsFixed(0);
      final isPaused = prog.isPaused || (bm?.isRunPaused ?? false);
      final runningPlan = bm?.planById(prog.planId);
      final opLabel = bm?.activeRunOperationLabel;
      final planPrefix = runningPlan != null
          ? (opLabel != null ? '${runningPlan.name} · $opLabel · ' : '${runningPlan.name} · ')
          : '';
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(14),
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
                    const Icon(Icons.pause_circle_filled_rounded, size: 17, color: cucuBeak)
                  else
                    SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                    ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      isPaused
                          ? (prog.currentFile != null
                              ? '${planPrefix}En pausa · ${prog.currentFile}'
                              : '${planPrefix}En pausa · pulsa Reanudar para continuar')
                          : tr('activity.backup_running_prefix', {
                              'detail': prog.currentFile != null
                                  ? '$planPrefix${prog.phase} ${prog.currentFile}'
                                  : '$planPrefix${prog.phase}',
                            }),
                      style: t.bodySmall?.copyWith(fontWeight: FontWeight.w700),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (bm != null && prog.canPause) ...[
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      onPressed: isPaused ? bm.resumeCurrentRun : bm.pauseCurrentRun,
                      icon: Icon(
                        isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                        size: 15,
                      ),
                      label: Text(isPaused ? 'Reanudar' : 'Pausar'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                      ),
                    ),
                  ],
                  if (bm != null && prog.canCancel) ...[
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: bm.isRunCancelRequested ? null : bm.cancelCurrentRun,
                      icon: Icon(Icons.stop_rounded, size: 15, color: scheme.error),
                      label: Text(
                        bm.isRunCancelRequested ? 'Cancelando…' : 'Cancelar',
                        style: TextStyle(color: scheme.error),
                      ),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                      ),
                    ),
                  ],
                  const SizedBox(width: 8),
                  StatusPill(
                    label: isPaused ? 'Pausado · $pct%' : '$pct%',
                    icon: isPaused ? Icons.pause_rounded : Icons.backup_rounded,
                    color: isPaused ? cucuBeak : cucuBlue,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(5),
                child: LinearProgressIndicator(
                  value: isPaused
                      ? prog.fraction.clamp(0.0, 1.0)
                      : (prog.fraction > 0 ? prog.fraction : null),
                  minHeight: 5,
                  color: isPaused ? cucuBeak : null,
                  backgroundColor: scheme.surfaceContainerLow,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final alerts = _countUnreviewedActivityAlerts();

    Widget buildUnreviewedAlertsBanner() {
      final hasErrors = alerts.errors > 0;
      final accent = hasErrors ? scheme.error : cucuBeak;
      final parts = <String>[];
      if (alerts.errors > 0) {
        parts.add(alerts.errors == 1 ? '1 error' : '${alerts.errors} errores');
      }
      if (alerts.warnings > 0) {
        parts.add(alerts.warnings == 1 ? '1 aviso' : '${alerts.warnings} avisos');
      }
      final summaryText = '${parts.join(' y ')} pendiente${alerts.total == 1 ? '' : 's'} de revisar';
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Container(
          key: const Key('activity_unreviewed_alerts_banner'),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: accent.withValues(alpha: 0.45)),
          ),
          child: Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    hasErrors ? Icons.error_outline_rounded : Icons.warning_amber_rounded,
                    size: 18,
                    color: accent,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    summaryText,
                    style: t.bodySmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                ],
              ),
              FilledButton.tonalIcon(
                onPressed: _markAllActivityAlertsReviewed,
                icon: const Icon(Icons.done_all_rounded, size: 16),
                label: const Text('Marcar todo revisado'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 14),
      children: [
        if (bm != null || ve != null) buildActivitySourceBar(),
        if (alerts.total > 0) buildUnreviewedAlertsBanner(),
        if (effectiveFilter != _ActivitySourceFilter.backups &&
            effectiveFilter != _ActivitySourceFilter.vault &&
            s.hasShieldBlockedDeletions)
          _buildShieldBanner(context),
        if (effectiveFilter != _ActivitySourceFilter.backups &&
            effectiveFilter != _ActivitySourceFilter.vault &&
            s.isSyncing)
          _buildLiveProgressBanner(context),
        if (effectiveFilter != _ActivitySourceFilter.sync &&
            effectiveFilter != _ActivitySourceFilter.vault &&
            bm?.progress != null)
          buildLiveBackupMiniBanner(bm!.progress!),
        if (effectiveFilter != _ActivitySourceFilter.sync &&
            effectiveFilter != _ActivitySourceFilter.vault &&
            bm != null &&
            bm.hasBackgroundCleanup)
          BackgroundCleanupBanner(
            backupManager: bm,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          ),
        if (effectiveFilter == _ActivitySourceFilter.backups && bm != null)
          BackupEventsSection(backupManager: bm)
        else if (effectiveFilter == _ActivitySourceFilter.vault && ve != null) ...[
          if (vaultEvents.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 72, horizontal: 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.enhanced_encryption_outlined, size: 42, color: scheme.onSurfaceVariant),
                  const SizedBox(height: 10),
                  Text(
                    'Sin actividad reciente en la Bóveda',
                    style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Aquí aparecerán los desbloqueos, archivos cifrados/descifrados y cambios de modo. Por privacidad, los nombres de archivo se limpian automáticamente al bloquear la Bóveda.',
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 14),
                  FilledButton.tonalIcon(
                    onPressed: () => setState(() => _tab = _NavTab.vault),
                    icon: const Icon(Icons.enhanced_encryption_rounded, size: 18),
                    label: const Text('Ir a Bóveda'),
                  ),
                ],
              ),
            )
          else
            SectionCard(
              title: 'ACTIVIDAD DE LA BÓVEDA',
              subtitle: 'Registro en memoria (los nombres de archivos se borran automáticamente al bloquear)',
              trailing: TextButton.icon(
                onPressed: ve.clearActivities,
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: Text(tr('activity.clear_log')),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: scheme.onSurfaceVariant,
                ),
              ),
              children: [
                for (var i = 0; i < vaultEvents.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.22),
                    ),
                  buildVaultRow(vaultEvents[i]),
                ],
              ],
            ),
        ] else if (effectiveFilter == _ActivitySourceFilter.all && (bm != null || ve != null)) ...[
          if (syncEvents.isEmpty && vaultEvents.isEmpty && backupEvents.isEmpty)
            Padding(
              padding: EdgeInsets.symmetric(
                vertical: (s.isSyncing || (bm?.isRunning ?? false)) ? 28 : 80,
                horizontal: 24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.history_rounded, size: 42, color: scheme.onSurfaceVariant),
                  const SizedBox(height: 10),
                  Text(
                    (s.isSyncing || (bm?.isRunning ?? false))
                        ? tr('activity.running_title')
                        : tr('activity.empty_title'),
                    style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    tr('activity.empty_unified'),
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            )
          else
            Builder(
              builder: (_) {
                final combined = <({
                  DateTime at,
                  SyncActivityEvent? syncEv,
                  VaultActivityEvent? vaultEv,
                  BackupExecutionEvent? backupEv,
                })>[
                  for (final ev in syncEvents) (at: ev.timestamp, syncEv: ev, vaultEv: null, backupEv: null),
                  for (final ev in vaultEvents) (at: ev.timestamp, syncEv: null, vaultEv: ev, backupEv: null),
                  for (final ev in backupEvents) (at: ev.startedAt, syncEv: null, vaultEv: null, backupEv: ev),
                ]..sort((a, b) => b.at.compareTo(a.at));

                return SectionCard(
                  title: tr('activity.unified_title'),
                  subtitle: tr('activity.unified_subtitle'),
                  trailing: TextButton.icon(
                    onPressed: () => _confirmClearActivity(context, includeBackups: true),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                    label: Text(tr('activity.clear_all')),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      foregroundColor: scheme.onSurfaceVariant,
                    ),
                  ),
                  children: [
                    for (var i = 0; i < combined.length && i < 120; i++) ...[
                      if (i > 0)
                        Divider(
                          height: 1,
                          color: scheme.outlineVariant.withValues(alpha: 0.22),
                        ),
                      if (combined[i].syncEv != null)
                        buildSyncRow(combined[i].syncEv!, showSourceBadge: true)
                      else if (combined[i].vaultEv != null)
                        buildVaultRow(combined[i].vaultEv!, showSourceBadge: true)
                      else if (bm != null)
                        BackupEventTile(
                          event: combined[i].backupEv!,
                          backupManager: bm,
                          showSourceBadge: true,
                        ),
                    ],
                  ],
                );
              },
            ),
        ] else ...[
          if (syncEvents.isEmpty)
            Padding(
              padding: EdgeInsets.symmetric(
                vertical: s.isSyncing ? 28 : 80,
                horizontal: 24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.history_rounded, size: 42, color: scheme.onSurfaceVariant),
                  const SizedBox(height: 10),
                  Text(
                    s.isSyncing ? tr('activity.syncing_title') : tr('activity.empty_title'),
                    style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    s.isSyncing ? tr('activity.syncing_desc') : tr('activity.empty_sync'),
                    style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            )
          else
            SectionCard(
              title: tr('activity.sync_title'),
              subtitle: tr('activity.sync_subtitle'),
              trailing: TextButton.icon(
                onPressed: () => _confirmClearActivity(context),
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: Text(tr('activity.clear_log')),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: scheme.onSurfaceVariant,
                ),
              ),
              children: [
                for (final ev in syncEvents) buildSyncRow(ev),
              ],
            ),
        ],
      ],
    );
  }

  Future<void> _confirmClearActivity(
    BuildContext context, {
    bool includeBackups = false,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('activity.clear_dialog_title')),
        content: Text(
          includeBackups ? tr('activity.clear_dialog_all') : tr('activity.clear_dialog_sync'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(tr('common.cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(tr('common.clear')),
          ),
        ],
      ),
    );
    if (ok == true && context.mounted) {
      s.clearActivities();
      if (includeBackups) {
        _vaultEngine?.clearActivities();
        await _backupManager?.clearEvents();
      }
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr('activity.cleared_snack')),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Widget _buildShieldBanner(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final folderCount = s.shieldBlockedFolderCount;
    final fileCount = s.shieldBlockedFileCount;
    final total = s.totalShieldBlockedCount;

    final String detailsText;
    if (fileCount > 0 && folderCount > 0) {
      detailsText = '$fileCount archivo${fileCount > 1 ? 's' : ''} y $folderCount carpeta${folderCount > 1 ? 's' : ''}';
    } else if (fileCount > 0) {
      detailsText = '$fileCount archivo${fileCount > 1 ? 's' : ''}';
    } else {
      detailsText = '$folderCount carpeta${folderCount > 1 ? 's' : ''}';
    }

    return Card(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      color: scheme.errorContainer.withValues(alpha: 0.35),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.error.withValues(alpha: 0.4), width: 1.5),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.shield_outlined, color: scheme.error, size: 24),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '${tr('shield.title')} ($total)',
                    style: t.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Se detectó que $detailsText ya no están en tu PC (~/CucuDrive). '
              'Para prevenir pérdidas accidentales de datos, CucuDrive ha protegido estos elementos en Google Drive.',
              style: t.bodyMedium?.copyWith(color: scheme.onSurface),
            ),
            // Vista previa de ubicaciones principales afectadas
            Builder(
              builder: (ctx) {
                final topDirs = s.shieldBlockedTopDirectories(maxCount: 4);
                if (topDirs.isEmpty) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Ubicaciones principales afectadas:',
                          style: t.labelSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 4),
                        for (final entry in topDirs.entries)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1.5),
                            child: Row(
                              children: [
                                Icon(Icons.folder_outlined, size: 14, color: scheme.onSurfaceVariant),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    entry.key,
                                    style: t.bodySmall?.copyWith(
                                      fontFamily: 'monospace',
                                      fontSize: 11.5,
                                    ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  '${entry.value} elem.',
                                  style: t.bodySmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 14),
            if (s.shieldActionInProgress) ...[
              Row(
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: scheme.error,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      s.shieldActionLabel.isNotEmpty
                          ? s.shieldActionLabel
                          : 'Procesando elementos protegidos…',
                      style: t.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: scheme.onErrorContainer,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: s.cancelShieldAction,
                    icon: const Icon(Icons.stop_rounded, size: 16),
                    label: const Text('Cancelar'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: s.shieldActionTotal > 0 && s.shieldActionCompleted > 0
                      ? s.shieldActionProgress
                      : null,
                  minHeight: 7,
                  color: scheme.error,
                  backgroundColor: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                ),
              ),
            ] else
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: scheme.error,
                      foregroundColor: scheme.onError,
                    ),
                    icon: const Icon(Icons.delete_outline_rounded, size: 18),
                    label: Text(tr('shield.delete_remote')),
                    onPressed: () => _confirmMassDeletion(context, total),
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.cloud_download_outlined, size: 18),
                    label: Text(tr('shield.restore_local')),
                    onPressed: () => _confirmRestoreShield(context, total),
                  ),
                  TextButton.icon(
                    icon: const Icon(Icons.list_alt_rounded, size: 18),
                    label: Text(tr('shield.details_btn')),
                    onPressed: () => _showShieldDetailsDialog(context),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmMassDeletion(BuildContext context, int count) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: Theme.of(ctx).colorScheme.error),
            const SizedBox(width: 8),
            const Text('Confirmar borrado en la nube'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '¿Deseas enviar a la papelera de Google Drive los $count elementos eliminados de tu PC?\n\n'
              'Podrás recuperarlos desde la papelera de Google Drive durante 30 días si los necesitas.',
            ),
            const SizedBox(height: 12),
            InkWell(
              onTap: () {
                Navigator.of(ctx).pop(false);
                _showShieldDetailsDialog(context);
              },
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.visibility_outlined, size: 16, color: Theme.of(ctx).colorScheme.primary),
                    const SizedBox(width: 6),
                    Text(
                      'Revisar los $count elementos antes de borrar',
                      style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                        color: Theme.of(ctx).colorScheme.primary,
                        fontWeight: FontWeight.w600,
                        decoration: TextDecoration.underline,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Sí, eliminar en Google Drive'),
          ),
        ],
      ),
    );

    if (ok == true && context.mounted) {
      await s.confirmShieldDeletions();
    }
  }

  Future<void> _showShieldDetailsDialog(BuildContext context) async {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final allItems = s.shieldBlockedItems;
    final total = allItems.length;

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        var query = '';
        var filterIndex = 0; // 0: Todos, 1: Carpetas, 2: Archivos

        return StatefulBuilder(
          builder: (dialogCtx, setDialogState) {
            final filtered = allItems.where((item) {
              if (filterIndex == 1 && !item.isFolder) return false;
              if (filterIndex == 2 && item.isFolder) return false;
              if (query.isNotEmpty) {
                return item.relativePath.toLowerCase().contains(query.toLowerCase());
              }
              return true;
            }).toList();

            return AlertDialog(
              title: Row(
                children: [
                  Icon(Icons.shield_outlined, color: scheme.error, size: 24),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Elementos protegidos por el Escudo ($total)',
                      style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 680,
                height: 500,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'Estos elementos ya no existen en ~/CucuDrive, pero siguen conservados en Google Drive para protegerte de pérdidas accidentales:',
                      style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      onChanged: (val) => setDialogState(() => query = val.trim()),
                      decoration: InputDecoration(
                        hintText: 'Buscar por nombre o carpeta…',
                        prefixIcon: const Icon(Icons.search_rounded, size: 20),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        filled: true,
                        fillColor: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        SegmentedButton<int>(
                          segments: [
                            ButtonSegment(value: 0, label: Text('Todos ($total)')),
                            ButtonSegment(
                              value: 1,
                              label: Text('Carpetas (${s.shieldBlockedFolderCount})'),
                            ),
                            if (s.shieldBlockedFileCount > 0)
                              ButtonSegment(
                                value: 2,
                                label: Text('Archivos (${s.shieldBlockedFileCount})'),
                              ),
                          ],
                          selected: {filterIndex},
                          onSelectionChanged: (set) {
                            if (set.isNotEmpty) {
                              setDialogState(() => filterIndex = set.first);
                            }
                          },
                          style: const ButtonStyle(
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${filtered.length} visible${filtered.length != 1 ? 's' : ''}',
                          style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: Container(
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerLow,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: scheme.outlineVariant.withValues(alpha: 0.4),
                          ),
                        ),
                        child: filtered.isEmpty
                            ? Center(
                                child: Text(
                                  'Ningún elemento coincide con la búsqueda',
                                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              )
                            : ListView.builder(
                                itemCount: filtered.length,
                                itemBuilder: (itemCtx, idx) {
                                  final item = filtered[idx];
                                  final dir = p.dirname(item.relativePath);
                                  final name = p.basename(item.relativePath);

                                  return ListTile(
                                    dense: true,
                                    visualDensity: VisualDensity.compact,
                                    leading: Icon(
                                      item.isFolder
                                          ? Icons.folder_outlined
                                          : Icons.insert_drive_file_outlined,
                                      size: 20,
                                      color: item.isFolder
                                          ? scheme.secondary
                                          : scheme.primary,
                                    ),
                                    title: Text(
                                      name,
                                      style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                                    ),
                                    subtitle: Text(
                                      dir == '.' ? '/' : dir,
                                      style: t.bodySmall?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                        fontFamily: 'monospace',
                                        fontSize: 11,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    trailing: !item.isFolder && item.size > 0
                                        ? Text(
                                            formatBytes(item.size),
                                            style: t.labelSmall?.copyWith(
                                              color: scheme.onSurfaceVariant,
                                            ),
                                          )
                                        : null,
                                  );
                                },
                              ),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogCtx).pop(),
                  child: const Text('Cerrar'),
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.cloud_download_outlined, size: 16),
                  label: const Text('Restaurar en este equipo'),
                  onPressed: () {
                    Navigator.of(dialogCtx).pop();
                    _confirmRestoreShield(context, total);
                  },
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  ),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16),
                  label: const Text('Eliminar en Google Drive'),
                  onPressed: () {
                    Navigator.of(dialogCtx).pop();
                    _confirmMassDeletion(context, total);
                  },
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _confirmRestoreShield(BuildContext context, int count) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restaurar elementos en PC'),
        content: Text(
          '¿Deseas volver a crear/descargar los $count elementos desde Google Drive a tu carpeta ~/CucuDrive?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Restaurar en PC'),
          ),
        ],
      ),
    );

    if (ok == true && context.mounted) {
      await s.restoreShieldBlockedItems();
    }
  }
}
