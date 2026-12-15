import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tv_models.dart';
import '../tv_state.dart';
import '../tv_theme.dart';
import 'tv_library_picker_screen.dart';
import 'tv_pairing_screen.dart';
import 'tv_pin_screen.dart';

enum _TvSettingsCategory {
  slideshow('Diapositivas y marco', Icons.slideshow_rounded),
  folders('Carpetas', Icons.photo_library_rounded),
  security('Seguridad (PIN)', Icons.lock_rounded),
  storage('Almacenamiento', Icons.cached_rounded),
  account('Cuenta y app', Icons.account_circle_rounded);

  const _TvSettingsCategory(this.label, this.icon);
  final String label;
  final IconData icon;
}

/// Ajustes de CucuDrive organizados en 2 columnas (categorías fijas a la izquierda
/// y controles a la derecha) para navegar cómodamente con el mando sin largos desplazamientos.
class TvSettingsScreen extends StatefulWidget {
  const TvSettingsScreen({super.key, required this.state});

  final TvAppState state;

  @override
  State<TvSettingsScreen> createState() => _TvSettingsScreenState();
}

class _TvSettingsScreenState extends State<TvSettingsScreen> {
  static const List<int> _autoLockOptions = [0, 5, 15, 30];
  static const List<int> _intervalOptions = [4, 6, 8, 12, 20, 30];
  static const List<int> _maxVideoOptions = [0, 15, 30, 60];

  _TvSettingsCategory _selected = _TvSettingsCategory.slideshow;
  List<TvMediaItem> _rootFolders = const [];
  bool _loadingFolders = true;
  int? _thumbCacheBytes;
  bool _clearingCache = false;
  String? _updateMessage;
  bool _updateMessageError = false;
  final FocusNode _backBtnNode = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _backBtnNode.requestFocus();
    });
    _loadRootFolders();
    _loadCacheSize();
  }

  @override
  void dispose() {
    _backBtnNode.dispose();
    super.dispose();
  }

  Future<void> _loadCacheSize() async {
    final cache = widget.state.thumbnailCache;
    if (cache == null) return;
    final bytes = await cache.totalSizeBytes();
    if (mounted) setState(() => _thumbCacheBytes = bytes);
  }

  Future<void> _clearThumbCache() async {
    final cache = widget.state.thumbnailCache;
    if (cache == null || _clearingCache) return;
    setState(() => _clearingCache = true);
    await cache.clear();
    final bytes = await cache.totalSizeBytes();
    if (mounted) {
      setState(() {
        _thumbCacheBytes = bytes;
        _clearingCache = false;
      });
    }
  }

  String _formatMb(int bytes) {
    final mb = bytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  Future<void> _loadRootFolders() async {
    final drive = widget.state.driveService;
    if (drive == null) {
      setState(() => _loadingFolders = false);
      return;
    }
    try {
      final all = await drive.listFolder('root', customExcludedFolders: const {});
      if (!mounted) return;
      setState(() {
        _rootFolders = all.where((item) => item.isFolder).toList();
        _loadingFolders = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _loadingFolders = false);
      }
    }
  }

  Future<void> _openCreateOrChangePin() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (ctx) => TvPinScreen(
          mode: TvPinMode.create,
          title: widget.state.pinEnabled
              ? 'Nuevo PIN de 4 dígitos'
              : 'Activar PIN de 4 dígitos',
          subtitle: 'Se pedirá al abrir CucuDrive o al entrar en Ajustes.',
          allowCancel: true,
          onCancel: () => Navigator.of(ctx).pop(),
          onPinCreated: (pin) async {
            await widget.state.setPin(pin);
            if (ctx.mounted) Navigator.of(ctx).pop();
          },
        ),
      ),
    );
  }

  Future<void> _confirmUnlink() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: TvPalette.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(color: TvPalette.border),
        ),
        title: const Text('¿Desvincular esta televisión?'),
        content: const Text(
          'Se borrará la sesión local de CucuDrive. Tus fotos y vídeos en Google Drive permanecerán intactos.',
        ),
        actions: [
          TvActionButton(
            label: 'Cancelar',
            autofocus: true,
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          TvActionButton(
            label: 'Desvincular',
            icon: Icons.link_off_rounded,
            danger: true,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    if (confirm == true && mounted) {
      await widget.state.unlinkAccount();
      if (mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    }
  }

  Future<void> _checkUpdatesNow() async {
    final updater = widget.state.updater;
    if (updater == null || updater.checking) return;
    setState(() {
      _updateMessage = null;
      _updateMessageError = false;
    });
    try {
      final found = await updater.check();
      if (!mounted) return;
      setState(() {
        if (found == null) {
          _updateMessage = 'Tienes instalada la última versión (v${updater.currentVersion}).';
          _updateMessageError = false;
        } else {
          _updateMessage = 'Nueva versión v${found.version} disponible.';
          _updateMessageError = false;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _updateMessage =
            'No se pudo comprobar actualizaciones: ${'$e'.replaceFirst('Exception: ', '')}';
        _updateMessageError = true;
      });
    }
  }

  Future<void> _installUpdateNow() async {
    final updater = widget.state.updater;
    if (updater == null || updater.installing) return;
    setState(() {
      _updateMessage = null;
      _updateMessageError = false;
    });
    try {
      await updater.install();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _updateMessage = '$e'.replaceFirst('Exception: ', '');
        _updateMessageError = true;
      });
    }
  }

  String _autoLockLabel(int minutes) {
    if (minutes == 0) return 'Al volver del reposo';
    return 'Tras $minutes min';
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.goBack) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final s = widget.state;
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _handleKey,
          child: Scaffold(
            backgroundColor: TvPalette.background,
            body: SafeArea(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Columna izquierda fija: Volver + 5 categorías siempre visibles
                  _buildCategorySidebar(s),

                  // Panel derecho: solo la categoría seleccionada
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(28, 24, 32, 28),
                      child: _buildCategoryPanel(s),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildCategorySidebar(TvAppState s) {
    return Container(
      width: 238,
      decoration: const BoxDecoration(
        color: TvPalette.surface,
        border: Border(right: BorderSide(color: TvPalette.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 16, 14, 14),
            child: Row(
              children: [
                TvActionButton(
                  label: 'Volver',
                  icon: Icons.arrow_back_rounded,
                  autofocus: true,
                  focusNode: _backBtnNode,
                  compact: true,
                  onPressed: () => Navigator.of(context).pop(),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    'Ajustes',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      color: TvPalette.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: TvPalette.border),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(10, 12, 10, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: _TvSettingsCategory.values.map((cat) {
                  final isSelected = _selected == cat;
                  final hasUpdateDot =
                      cat == _TvSettingsCategory.account && s.updater?.available != null;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: _SettingsCategoryItem(
                      label: cat.label,
                      icon: cat.icon,
                      active: isSelected,
                      highlightDot: hasUpdateDot,
                      onPressed: () => setState(() => _selected = cat),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryPanel(TvAppState s) {
    switch (_selected) {
      case _TvSettingsCategory.slideshow:
        return _buildSlideshowCategory(s);
      case _TvSettingsCategory.folders:
        return _buildFoldersCategory(s);
      case _TvSettingsCategory.security:
        return _buildSecurityCategory(s);
      case _TvSettingsCategory.storage:
        return _buildStorageCategory(s);
      case _TvSettingsCategory.account:
        return _buildAccountCategory(s);
    }
  }

  Widget _buildSlideshowCategory(TvAppState s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SettingsSection(
          icon: Icons.slideshow_rounded,
          title: 'Presentación de diapositivas',
          subtitle: 'Configura el ritmo, el orden y cómo se reproducen los vídeos.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Tiempo por foto:',
                style: TextStyle(color: TvPalette.textSecondary, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: _intervalOptions.map((sec) {
                  return TvActionButton(
                    label: '$sec s',
                    active: s.slideshowIntervalSeconds == sec,
                    compact: true,
                    onPressed: () => s.updateSlideshowPrefs(intervalSeconds: sec),
                  );
                }).toList(),
              ),
              const SizedBox(height: 16),
              const Text(
                'Orden de reproducción:',
                style: TextStyle(color: TvPalette.textSecondary, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: TvSlideshowOrder.values.map((order) {
                  return TvActionButton(
                    label: order.label,
                    active: s.slideshowOrder == order,
                    compact: true,
                    onPressed: () => s.updateSlideshowPrefs(order: order),
                  );
                }).toList(),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  TvActionButton(
                    label: s.slideshowIncludeVideos
                        ? 'Incluir vídeos: Activado'
                        : 'Incluir vídeos: Solo fotos',
                    icon: Icons.videocam_rounded,
                    active: s.slideshowIncludeVideos,
                    compact: true,
                    onPressed: () => s.updateSlideshowPrefs(
                      includeVideos: !s.slideshowIncludeVideos,
                    ),
                  ),
                  TvActionButton(
                    label: s.slideshowIncludeSubfolders
                        ? 'Incluir subcarpetas: Sí'
                        : 'Incluir subcarpetas: No',
                    icon: Icons.account_tree_rounded,
                    active: s.slideshowIncludeSubfolders,
                    compact: true,
                    onPressed: () => s.updateSlideshowPrefs(
                      includeSubfolders: !s.slideshowIncludeSubfolders,
                    ),
                  ),
                  TvActionButton(
                    label: s.slideshowMuteVideos
                        ? 'Silenciar vídeos: Sí'
                        : 'Silenciar vídeos: No',
                    icon: s.slideshowMuteVideos
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    active: s.slideshowMuteVideos,
                    compact: true,
                    onPressed: () => s.updateSlideshowPrefs(
                      muteVideos: !s.slideshowMuteVideos,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const Text(
                'Duración máxima por vídeo en diapositivas:',
                style: TextStyle(color: TvPalette.textSecondary, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: _maxVideoOptions.map((sec) {
                  return TvActionButton(
                    label: sec == 0 ? 'Vídeo completo' : 'Máx. $sec s',
                    active: s.slideshowMaxVideoSeconds == sec,
                    compact: true,
                    onPressed: () => s.updateSlideshowPrefs(maxVideoSeconds: sec),
                  );
                }).toList(),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        _SettingsSection(
          icon: Icons.auto_awesome_motion_rounded,
          title: 'Modo Marco digital',
          subtitle: 'Efecto suave sobre las fotos e información discreta en las esquinas.',
          child: Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              TvActionButton(
                label: s.kenBurnsEnabled ? 'Efecto Ken Burns: Sí' : 'Efecto Ken Burns: No',
                icon: Icons.auto_awesome_motion_rounded,
                active: s.kenBurnsEnabled,
                compact: true,
                onPressed: () => s.updateSlideshowPrefs(
                  kenBurnsEnabled: !s.kenBurnsEnabled,
                ),
              ),
              TvActionButton(
                label: s.showPhotoDateOverlay ? 'Fecha en esquina: Sí' : 'Fecha en esquina: No',
                icon: Icons.calendar_today_rounded,
                active: s.showPhotoDateOverlay,
                compact: true,
                onPressed: () => s.updateSlideshowPrefs(
                  showPhotoDateOverlay: !s.showPhotoDateOverlay,
                ),
              ),
              TvActionButton(
                label: s.showClockOverlay ? 'Reloj en esquina: Sí' : 'Reloj en esquina: No',
                icon: Icons.schedule_rounded,
                active: s.showClockOverlay,
                compact: true,
                onPressed: () => s.updateSlideshowPrefs(
                  showClockOverlay: !s.showClockOverlay,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildFoldersCategory(TvAppState s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SettingsSection(
          icon: Icons.photo_library_rounded,
          title: 'Carpetas de fotos y vídeos',
          subtitle: s.hasLibraryFolders
              ? 'Al abrir CucuDrive y al lanzar diapositivas se usan directamente estas carpetas (más rápido que escanear toda Mi unidad).'
              : 'Actualmente usas toda Mi unidad. Si eliges una o varias carpetas donde guardas tus fotos y vídeos, la carga y las diapositivas serán mucho más rápidas.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (s.hasLibraryFolders) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: s.libraryFolders.map((f) {
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                      decoration: BoxDecoration(
                        color: TvPalette.primary.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: TvPalette.focusBorder.withValues(alpha: 0.6),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.folder_rounded, size: 16, color: TvPalette.folderAmber),
                          const SizedBox(width: 6),
                          Text(
                            f.pathLabel.isNotEmpty ? f.pathLabel : f.name,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: TvPalette.textPrimary,
                            ),
                          ),
                        ],
                      ),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 14),
              ],
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  TvActionButton(
                    label: s.hasLibraryFolders
                        ? 'Cambiar carpetas elegidas'
                        : 'Elegir carpetas de fotos y vídeos',
                    icon: Icons.folder_special_rounded,
                    primary: !s.hasLibraryFolders,
                    compact: true,
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => TvLibraryPickerScreen(state: s),
                        ),
                      );
                    },
                  ),
                  if (s.hasLibraryFolders)
                    TvActionButton(
                      label: 'Usar toda Mi unidad',
                      icon: Icons.cloud_outlined,
                      compact: true,
                      onPressed: () => s.useAllMyDriveLibrary(),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              const Text(
                'Si usas todo Drive, empezar en:',
                style: TextStyle(color: TvPalette.textSecondary, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  TvActionButton(
                    label: 'Mi unidad',
                    icon: Icons.cloud_outlined,
                    active: s.startInMyDrive,
                    compact: true,
                    onPressed: () => s.setStartInMyDrive(true),
                  ),
                  TvActionButton(
                    label: 'Carpeta ${s.cucuRootFolderName}',
                    icon: Icons.folder_special_rounded,
                    active: !s.startInMyDrive,
                    compact: true,
                    onPressed: () => s.setStartInMyDrive(false),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        _SettingsSection(
          icon: Icons.visibility_off_rounded,
          title: 'Carpetas ocultas en esta TV',
          subtitle:
              'Pulsa sobre cualquiera de tus carpetas de Mi unidad para ocultarla o volver a mostrarla en la televisión.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (s.customExcludedFolders.isNotEmpty) ...[
                const Text(
                  'Ocultadas por ti (pulsa para volver a mostrar):',
                  style: TextStyle(color: TvPalette.textSecondary, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: s.customExcludedFolders.map((name) {
                    return TvActionButton(
                      label: '$name (Oculta)',
                      icon: Icons.visibility_off_rounded,
                      danger: true,
                      compact: true,
                      onPressed: () => s.removeCustomExcludedFolder(name),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 14),
              ],
              const Text(
                'Carpetas visibles en Mi unidad:',
                style: TextStyle(color: TvPalette.textSecondary, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 10),
              if (_loadingFolders)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else if (_rootFolders.isEmpty)
                const Text(
                  'No se encontraron carpetas adicionales en Mi unidad.',
                  style: TextStyle(color: TvPalette.textSecondary),
                )
              else
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: _rootFolders
                      .where(
                        (folder) => !s.customExcludedFolders.any(
                          (e) => e.toLowerCase() == folder.name.toLowerCase(),
                        ),
                      )
                      .map((folder) {
                        return TvActionButton(
                          label: folder.name,
                          icon: Icons.folder_rounded,
                          compact: true,
                          onPressed: () => s.addCustomExcludedFolder(folder.name),
                        );
                      })
                      .toList(),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSecurityCategory(TvAppState s) {
    return _SettingsSection(
      icon: Icons.lock_rounded,
      title: 'Seguridad con PIN de 4 dígitos',
      subtitle: 'Protege tus fotos y vídeos en tu televisión con un código de 4 números.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              TvActionButton(
                label: s.pinEnabled ? 'Cambiar PIN' : 'Activar PIN de 4 dígitos',
                icon: Icons.pin_rounded,
                primary: !s.pinEnabled,
                onPressed: _openCreateOrChangePin,
              ),
              if (s.pinEnabled)
                TvActionButton(
                  label: 'Desactivar PIN',
                  icon: Icons.lock_open_rounded,
                  danger: true,
                  onPressed: () => s.disablePin(),
                ),
              if (s.pinEnabled)
                TvActionButton(
                  label: 'Bloquear ahora',
                  icon: Icons.lock_outline_rounded,
                  onPressed: () {
                    Navigator.of(context).pop();
                    s.lockNow();
                  },
                ),
            ],
          ),
          if (s.pinEnabled) ...[
            const SizedBox(height: 18),
            const Text(
              'Volver a pedir PIN:',
              style: TextStyle(color: TvPalette.textSecondary, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: _autoLockOptions.map((mins) {
                return TvActionButton(
                  label: _autoLockLabel(mins),
                  active: s.pinAutoLockMinutes == mins,
                  compact: true,
                  onPressed: () => s.setPinAutoLockMinutes(mins),
                );
              }).toList(),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStorageCategory(TvAppState s) {
    return _SettingsSection(
      icon: Icons.cached_rounded,
      title: 'Caché local de miniaturas',
      subtitle:
          'Guarda miniaturas en la televisión (máx. 100 MB con limpieza automática LRU) para que tus carpetas carguen al instante al volver a abrirlas.',
      child: s.thumbnailCache == null
          ? const Text(
              'Caché temporal gestionada automáticamente por el sistema.',
              style: TextStyle(color: TvPalette.textSecondary),
            )
          : Wrap(
              spacing: 12,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  _thumbCacheBytes == null
                      ? 'Calculando espacio...'
                      : 'Espacio usado: ${_formatMb(_thumbCacheBytes!)} / 100 MB',
                  style: const TextStyle(
                    color: TvPalette.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                TvActionButton(
                  label: _clearingCache ? 'Vaciando...' : 'Vaciar caché',
                  icon: Icons.delete_sweep_rounded,
                  compact: true,
                  onPressed: _clearingCache ? null : _clearThumbCache,
                ),
              ],
            ),
    );
  }

  Widget _buildAccountCategory(TvAppState s) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (s.updater != null) ...[
          ListenableBuilder(
            listenable: s.updater!,
            builder: (ctx, _) {
              final u = s.updater!;
              final avail = u.available;
              return _SettingsSection(
                icon: Icons.system_update_rounded,
                title: 'Actualizaciones',
                subtitle:
                    'Versión instalada: CucuDrive v${u.currentVersion} (Beta) · Descarga firmada desde cucudrive.com.',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        TvActionButton(
                          label: u.enabled
                              ? 'Comprobar al abrir: Activado'
                              : 'Comprobar al abrir: Desactivado',
                          icon: u.enabled
                              ? Icons.notifications_active_rounded
                              : Icons.notifications_off_outlined,
                          active: u.enabled,
                          compact: true,
                          onPressed: () => u.setEnabled(!u.enabled),
                        ),
                        TvActionButton(
                          label: u.checking ? 'Comprobando...' : 'Buscar ahora',
                          icon: Icons.refresh_rounded,
                          compact: true,
                          onPressed: u.checking || !u.supported ? null : _checkUpdatesNow,
                        ),
                        if (avail != null)
                          TvActionButton(
                            label: u.installing
                                ? 'Descargando ${((u.progress ?? 0) * 100).round()}%...'
                                : 'Descargar e instalar v${avail.version}',
                            icon: Icons.download_rounded,
                            primary: true,
                            compact: true,
                            onPressed: u.installing ? null : _installUpdateNow,
                          ),
                      ],
                    ),
                    if (u.installing && u.progress != null) ...[
                      const SizedBox(height: 12),
                      LinearProgressIndicator(
                        value: u.progress,
                        backgroundColor: TvPalette.background,
                        color: TvPalette.focusBorder,
                      ),
                    ],
                    if (avail != null && avail.notes.trim().isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        'Novedades v${avail.version}: ${avail.notes}',
                        style: const TextStyle(color: TvPalette.textPrimary, fontSize: 14),
                      ),
                    ],
                    if (_updateMessage != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _updateMessage!,
                        style: TextStyle(
                          color: _updateMessageError ? TvPalette.danger : TvPalette.success,
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 18),
        ],
        _SettingsSection(
          icon: Icons.account_circle_rounded,
          title: 'Cuenta Google Drive',
          subtitle: 'Cuenta vinculada en modo solo lectura: ${s.accountEmail}',
          child: Wrap(
            spacing: 12,
            runSpacing: 10,
            children: [
              TvActionButton(
                label: 'Revincular cuenta por QR',
                icon: Icons.qr_code_2_rounded,
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (ctx) => TvPairingScreen(
                        state: s,
                        isRelinking: true,
                        onDone: () => Navigator.of(ctx).pop(),
                      ),
                    ),
                  );
                },
              ),
              TvActionButton(
                label: 'Desvincular cuenta',
                icon: Icons.link_off_rounded,
                danger: true,
                onPressed: _confirmUnlink,
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        const _SettingsSection(
          icon: Icons.code_rounded,
          title: 'Acerca de y licencia',
          subtitle:
              'CucuDrive TV · Software libre bajo licencia GNU General Public License v3.0 (GPL-3.0-only).',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Código fuente: https://github.com/remurillo/cucudrive',
                style: TextStyle(
                  color: TvPalette.textPrimary,
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
              SizedBox(height: 6),
              Text(
                'Web oficial: https://cucudrive.com · Un desarrollo de cucusoftware.com',
                style: TextStyle(
                  color: TvPalette.textSecondary,
                  fontSize: 13,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingsCategoryItem extends StatelessWidget {
  const _SettingsCategoryItem({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.active = false,
    this.highlightDot = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback onPressed;
  final bool active;
  final bool highlightDot;

  @override
  Widget build(BuildContext context) {
    return TvFocusableCard(
      onPressed: onPressed,
      borderRadius: 11,
      color: active ? TvPalette.primary.withValues(alpha: 0.24) : Colors.transparent,
      focusedColor: active ? TvPalette.primary : TvPalette.surfaceElevated,
      scaleOnFocus: 1.03,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      child: Row(
        children: [
          Icon(
            icon,
            size: 19,
            color: active ? TvPalette.textPrimary : TvPalette.textSecondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                color: TvPalette.textPrimary,
              ),
            ),
          ),
          if (highlightDot)
            Container(
              width: 8,
              height: 8,
              decoration: const BoxDecoration(
                color: TvPalette.focusBorder,
                shape: BoxShape.circle,
              ),
            ),
        ],
      ),
    );
  }
}

class _SettingsSection extends StatelessWidget {
  const _SettingsSection({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: TvPalette.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: TvPalette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: TvPalette.focusBorder, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 19,
                    fontWeight: FontWeight.w700,
                    color: TvPalette.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: const TextStyle(
              fontSize: 13.5,
              color: TvPalette.textSecondary,
            ),
          ),
          const SizedBox(height: 16),
          child,
        ],
      ),
    );
  }
}
