import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tv_models.dart';
import '../tv_state.dart';
import '../tv_theme.dart';
import '../tv_thumbnail_cache.dart';
import 'tv_pin_screen.dart';
import 'tv_settings_screen.dart';
import 'tv_viewer_screen.dart';

enum _TvRootTab { library, myDrive, cucuFolder, favorites }

enum _TvMediaFilter {
  all('Todo', Icons.perm_media_rounded),
  photos('Fotos', Icons.photo_rounded),
  videos('Vídeos', Icons.videocam_rounded);

  const _TvMediaFilter(this.label, this.icon);
  final String label;
  final IconData icon;
}

enum _TvFolderSort {
  newestFirst('Recientes'),
  oldestFirst('Antiguas'),
  alphabetical('A-Z');

  const _TvFolderSort(this.label);
  final String label;
}

const String _kLibraryRootId = '__library__';

class _BreadcrumbNode {
  const _BreadcrumbNode({required this.id, required this.name});
  final String id;
  final String name;
}

/// Navegador principal de carpetas, fotos y vídeos para Android TV (solo lectura).
class TvHomeScreen extends StatefulWidget {
  const TvHomeScreen({super.key, required this.state});

  final TvAppState state;

  @override
  State<TvHomeScreen> createState() => _TvHomeScreenState();
}

class _TvHomeScreenState extends State<TvHomeScreen> {
  late _TvRootTab _activeTab;
  List<_BreadcrumbNode> _pathStack = const [_BreadcrumbNode(id: 'root', name: 'Mi unidad')];
  List<TvMediaItem> _items = const [];
  Map<String, String> _authHeaders = const {};
  bool _loading = true;
  String? _error;
  _TvMediaFilter _mediaFilter = _TvMediaFilter.all;
  _TvFolderSort _folderSort = _TvFolderSort.newestFirst;
  bool _collectingSlideshow = false;
  bool _cancelSlideshowScan = false;
  int _scanFoundCount = 0;
  String _scanCurrentFolder = '';
  String? _directUpdateError;
  final FocusNode _myDriveBtnNode = FocusNode();
  final FocusNode _firstItemNode = FocusNode();
  final FocusNode _cancelScanNode = FocusNode();
  final FocusNode _closeUpdateErrNode = FocusNode();

  _BreadcrumbNode get _currentNode => _pathStack.last;
  String get _currentPathLabel => _pathStack.map((e) => e.name).join(' / ');

  List<TvMediaItem> get _visibleItems {
    final folders = _items.where((i) => i.isFolder).toList();
    final media = _items.where((i) {
      if (i.isFolder) return false;
      switch (_mediaFilter) {
        case _TvMediaFilter.all:
          return true;
        case _TvMediaFilter.photos:
          return i.isPhoto;
        case _TvMediaFilter.videos:
          return i.isVideo;
      }
    }).toList();

    switch (_folderSort) {
      case _TvFolderSort.newestFirst:
        media.sort((a, b) {
          final ta = a.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final tb = b.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final cmp = tb.compareTo(ta);
          return cmp != 0 ? cmp : a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
      case _TvFolderSort.oldestFirst:
        media.sort((a, b) {
          final ta = a.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final tb = b.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final cmp = ta.compareTo(tb);
          return cmp != 0 ? cmp : a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
      case _TvFolderSort.alphabetical:
        media.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    }
    return [...folders, ...media];
  }

  void _cycleFilter() {
    final nextIdx = (_mediaFilter.index + 1) % _TvMediaFilter.values.length;
    setState(() => _mediaFilter = _TvMediaFilter.values[nextIdx]);
  }

  void _cycleSort() {
    final nextIdx = (_folderSort.index + 1) % _TvFolderSort.values.length;
    setState(() => _folderSort = _TvFolderSort.values[nextIdx]);
  }

  @override
  void initState() {
    super.initState();
    if (widget.state.hasLibraryFolders) {
      _activeTab = _TvRootTab.library;
    } else {
      _activeTab = widget.state.startInMyDrive ? _TvRootTab.myDrive : _TvRootTab.cucuFolder;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_myDriveBtnNode.hasFocus && !_firstItemNode.hasFocus) {
        _myDriveBtnNode.requestFocus();
      }
    });
    _initRootTab(_activeTab);
  }

  @override
  void dispose() {
    _myDriveBtnNode.dispose();
    _firstItemNode.dispose();
    _cancelScanNode.dispose();
    _closeUpdateErrNode.dispose();
    super.dispose();
  }

  Future<void> _initRootTab(_TvRootTab tab) async {
    setState(() {
      _activeTab = tab;
      _error = null;
    });
    if (tab == _TvRootTab.library) {
      final libs = widget.state.libraryFolders;
      if (libs.isEmpty) {
        return _initRootTab(
          widget.state.startInMyDrive ? _TvRootTab.myDrive : _TvRootTab.cucuFolder,
        );
      }
      if (libs.length == 1) {
        _pathStack = [_BreadcrumbNode(id: libs.first.id, name: libs.first.name)];
        await _loadCurrentFolder();
        return;
      }
      setState(() {
        _pathStack = const [_BreadcrumbNode(id: _kLibraryRootId, name: 'Mis carpetas')];
        _items = libs
            .map(
              (f) => TvMediaItem(
                id: f.id,
                name: f.name,
                mimeType: 'application/vnd.google-apps.folder',
                kind: TvMediaKind.folder,
                folderPathLabel: f.pathLabel,
              ),
            )
            .toList();
        _loading = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _items.isNotEmpty) {
          _firstItemNode.requestFocus();
        }
      });
      return;
    }
    if (tab == _TvRootTab.favorites) {
      setState(() {
        _pathStack = const [_BreadcrumbNode(id: 'favorites', name: 'Favoritos')];
        _items = const [];
        _loading = false;
      });
      return;
    }

    if (tab == _TvRootTab.myDrive) {
      _pathStack = const [_BreadcrumbNode(id: 'root', name: 'Mi unidad')];
      await _loadCurrentFolder();
      return;
    }

    // Carpeta CucuDrive
    setState(() => _loading = true);
    final drive = widget.state.driveService;
    if (drive == null) {
      setState(() {
        _loading = false;
        _error = 'No hay ninguna cuenta vinculada.';
      });
      return;
    }
    try {
      final rootFolder = await drive.findRootFolderByName(widget.state.cucuRootFolderName);
      if (!mounted) return;
      if (rootFolder == null) {
        setState(() {
          _pathStack = [_BreadcrumbNode(id: 'root', name: 'Mi unidad')];
          _activeTab = _TvRootTab.myDrive;
        });
        await _loadCurrentFolder();
        return;
      }
      _pathStack = [_BreadcrumbNode(id: rootFolder.id, name: rootFolder.name)];
      await _loadCurrentFolder();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'No se pudo cargar Google Drive: $e';
      });
    }
  }

  Future<void> _loadCurrentFolder() async {
    if (_currentNode.id == _kLibraryRootId) {
      await _initRootTab(_TvRootTab.library);
      return;
    }
    final drive = widget.state.driveService;
    if (drive == null) return;
    widget.state.touchActivity();
    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      final headers = await drive.getAuthHeaders();
      final items = await drive.listFolder(
        _currentNode.id,
        customExcludedFolders: widget.state.customExcludedFolders,
        folderPathLabel: _currentPathLabel,
      );
      if (!mounted) return;
      setState(() {
        _authHeaders = headers;
        _items = items;
        _loading = false;
      });
      if (items.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _firstItemNode.requestFocus();
          }
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Error cargando carpeta: $e';
      });
    }
  }

  Future<void> _enterFolder(String id, String name) async {
    setState(() {
      _pathStack = [..._pathStack, _BreadcrumbNode(id: id, name: name)];
    });
    await _loadCurrentFolder();
  }

  Future<void> _openFavorite(TvFavoriteFolder fav) async {
    setState(() {
      _activeTab = _TvRootTab.myDrive;
      _pathStack = [
        const _BreadcrumbNode(id: 'root', name: 'Mi unidad'),
        _BreadcrumbNode(id: fav.id, name: fav.name),
      ];
    });
    await _loadCurrentFolder();
  }

  Future<void> _goUpFolder() async {
    if (_pathStack.length <= 1) return;
    setState(() {
      _pathStack = _pathStack.sublist(0, _pathStack.length - 1);
    });
    await _loadCurrentFolder();
  }

  void _openMediaItem(TvMediaItem tapped) {
    final mediaOnly = _visibleItems.where((i) => !i.isFolder).toList();
    final idx = mediaOnly.indexWhere((i) => i.id == tapped.id);
    if (idx < 0) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TvViewerScreen(
          state: widget.state,
          items: mediaOnly,
          initialIndex: idx,
          startSlideshow: false,
          title: _currentPathLabel,
        ),
      ),
    );
  }

  void _cancelSlideshowCollection() {
    if (!_collectingSlideshow) return;
    setState(() {
      _cancelSlideshowScan = true;
      _collectingSlideshow = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        if (_items.isNotEmpty) {
          _firstItemNode.requestFocus();
        } else {
          _myDriveBtnNode.requestFocus();
        }
      }
    });
  }

  Future<void> _launchSlideshow({required bool includeSubfolders}) async {
    if (_activeTab == _TvRootTab.favorites || _collectingSlideshow) return;
    final drive = widget.state.driveService;
    if (drive == null) return;

    if (!includeSubfolders && _currentNode.id != _kLibraryRootId) {
      final localMedia = _items
          .where((i) => i.isPhoto || (widget.state.slideshowIncludeVideos && i.isVideo))
          .toList();
      if (localMedia.isNotEmpty) {
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => TvViewerScreen(
              state: widget.state,
              items: localMedia,
              startSlideshow: true,
              title: _currentPathLabel,
            ),
          ),
        );
        return;
      }
      // Si la carpeta actual solo tiene subcarpetas, recopilamos recursivamente automáticamente
      final hasFolders = _items.any((i) => i.isFolder);
      if (!hasFolders) {
        _showToast('Esta carpeta no contiene fotos ni vídeos.');
        return;
      }
      return _launchSlideshow(includeSubfolders: true);
    }

    setState(() {
      _collectingSlideshow = true;
      _cancelSlideshowScan = false;
      _scanFoundCount = 0;
      _scanCurrentFolder = _currentNode.name;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _collectingSlideshow) {
        _cancelScanNode.requestFocus();
      }
    });

    try {
      final List<TvMediaItem> collected = [];
      if (_currentNode.id == _kLibraryRootId) {
        // Recopilar únicamente las carpetas elegidas por el usuario en su biblioteca
        for (final lib in widget.state.libraryFolders) {
          if (_cancelSlideshowScan || !mounted) break;
          final part = await drive.collectMediaForSlideshow(
            lib.id,
            customExcludedFolders: widget.state.customExcludedFolders,
            includeSubfolders: true,
            includeVideos: widget.state.slideshowIncludeVideos,
            rootLabel: lib.name,
            onProgress: (count, folder) {
              if (mounted && !_cancelSlideshowScan) {
                setState(() {
                  _scanFoundCount = collected.length + count;
                  _scanCurrentFolder = folder;
                });
              }
            },
            isCancelled: () => _cancelSlideshowScan || !mounted,
          );
          if (_cancelSlideshowScan || !mounted) break;
          collected.addAll(part);
        }
      } else {
        final part = await drive.collectMediaForSlideshow(
          _currentNode.id,
          customExcludedFolders: widget.state.customExcludedFolders,
          includeSubfolders: true,
          includeVideos: widget.state.slideshowIncludeVideos,
          rootLabel: _currentPathLabel,
          onProgress: (count, folder) {
            if (mounted && !_cancelSlideshowScan) {
              setState(() {
                _scanFoundCount = count;
                _scanCurrentFolder = folder;
              });
            }
          },
          isCancelled: () => _cancelSlideshowScan || !mounted,
        );
        collected.addAll(part);
      }

      if (!mounted || _cancelSlideshowScan) return;
      setState(() => _collectingSlideshow = false);

      if (collected.isEmpty) {
        _showToast('No se encontraron fotos ni vídeos en esta carpeta ni en sus subcarpetas.');
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => TvViewerScreen(
            state: widget.state,
            items: collected,
            startSlideshow: true,
            title: _currentNode.id == _kLibraryRootId
                ? 'Mis carpetas'
                : '$_currentPathLabel (+ subcarpetas)',
          ),
        ),
      );
    } catch (e) {
      if (!mounted || _cancelSlideshowScan) return;
      setState(() => _collectingSlideshow = false);
      _showToast('Error preparando presentación: $e');
    }
  }

  Future<void> _startDirectUpdate() async {
    final updater = widget.state.updater;
    if (updater == null || updater.available == null || updater.installing) return;
    setState(() => _directUpdateError = null);
    try {
      await updater.install();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _directUpdateError = '$e'.replaceFirst('Exception: ', '');
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _closeUpdateErrNode.requestFocus();
      });
    }
  }

  Future<void> _openSettings() async {
    if (widget.state.pinEnabled) {
      final allowed = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (ctx) => TvPinScreen(
            mode: TvPinMode.verify,
            title: 'Introduce el PIN para Ajustes',
            subtitle: 'Protegido para evitar cambios accidentales desde el salón.',
            allowCancel: true,
            onCancel: () => Navigator.of(ctx).pop(false),
            onVerifyPin: (pin) {
              final ok = widget.state.verifyPinOnly(pin);
              if (ok) Navigator.of(ctx).pop(true);
              return ok;
            },
          ),
        ),
      );
      if (allowed != true || !mounted) return;
    }

    final prevLibraryIds = widget.state.libraryFolders.map((f) => f.id).join(',');
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TvSettingsScreen(state: widget.state),
      ),
    );
    if (!mounted) return;
    final nextLibraryIds = widget.state.libraryFolders.map((f) => f.id).join(',');
    if (prevLibraryIds != nextLibraryIds) {
      await _initRootTab(
        widget.state.hasLibraryFolders ? _TvRootTab.library : _TvRootTab.myDrive,
      );
    } else if (_activeTab != _TvRootTab.favorites) {
      await _loadCurrentFolder();
    }
  }

  void _showToast(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(color: TvPalette.textPrimary)),
        backgroundColor: TvPalette.surfaceElevated,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.goBack) {
      if (_collectingSlideshow) {
        _cancelSlideshowCollection();
        return KeyEventResult.handled;
      }
      if (_pathStack.length > 1) {
        _goUpFolder();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final canPop = !_collectingSlideshow && _pathStack.length <= 1;
    final foldersCount = _items.where((i) => i.isFolder).length;
    final photosCount = _items.where((i) => i.isPhoto).length;
    final videosCount = _items.where((i) => i.isVideo).length;
    final isCurrentFavorite =
        _pathStack.length > 1 && _currentNode.id != _kLibraryRootId && s.isFavorite(_currentNode.id);

    return PopScope(
      canPop: canPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (_collectingSlideshow) {
            _cancelSlideshowCollection();
          } else if (_pathStack.length > 1) {
            _goUpFolder();
          }
        }
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleKey,
        child: Scaffold(
          backgroundColor: TvPalette.background,
          body: Stack(
            children: [
              SafeArea(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Menú lateral izquierdo fijo (estilo Android TV: todo 100 % visible sin scroll horizontal)
                    _buildLeftSidebar(s),

                    // Panel derecho: barra de ruta/acciones + cuadrícula multimedia
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (_activeTab == _TvRootTab.favorites)
                            Container(
                              padding: const EdgeInsets.fromLTRB(22, 16, 22, 14),
                              decoration: const BoxDecoration(
                                color: TvPalette.surface,
                                border: Border(
                                  bottom: BorderSide(color: TvPalette.border),
                                ),
                              ),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.star_rounded,
                                    color: TvPalette.folderAmber,
                                    size: 24,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    'Favoritos (${s.favoriteFolders.length})',
                                    style: const TextStyle(
                                      fontSize: 19,
                                      fontWeight: FontWeight.w800,
                                      color: TvPalette.textPrimary,
                                    ),
                                  ),
                                ],
                              ),
                            )
                          else
                            Container(
                              padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
                              decoration: const BoxDecoration(
                                color: TvPalette.surface,
                                border: Border(
                                  bottom: BorderSide(color: TvPalette.border),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _pathStack.map((n) => n.name).join('  ›  '),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 17,
                                            fontWeight: FontWeight.w800,
                                            color: TvPalette.textPrimary,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Text(
                                        _loading
                                            ? 'Cargando...'
                                            : '$foldersCount carp. · $photosCount fotos · $videosCount víd.',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: TvPalette.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 10),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    children: [
                                      if (_pathStack.length > 1)
                                        TvActionButton(
                                          label: 'Subir',
                                          icon: Icons.arrow_upward_rounded,
                                          compact: true,
                                          onPressed: _goUpFolder,
                                        ),
                                      if (_pathStack.length > 1)
                                        TvActionButton(
                                          label: isCurrentFavorite ? 'Favorita' : 'Fijar',
                                          icon: isCurrentFavorite
                                              ? Icons.star_rounded
                                              : Icons.star_border_rounded,
                                          active: isCurrentFavorite,
                                          compact: true,
                                          onPressed: () => s.toggleFavoriteFolder(
                                            TvFavoriteFolder(
                                              id: _currentNode.id,
                                              name: _currentNode.name,
                                              pathLabel: _currentPathLabel,
                                            ),
                                          ),
                                        ),
                                      TvActionButton(
                                        label: 'Diapositivas',
                                        icon: Icons.play_arrow_rounded,
                                        primary: true,
                                        compact: true,
                                        onPressed: () => _launchSlideshow(includeSubfolders: false),
                                      ),
                                      TvActionButton(
                                        label: '+ Subcarpetas',
                                        icon: Icons.burst_mode_rounded,
                                        compact: true,
                                        onPressed: () => _launchSlideshow(includeSubfolders: true),
                                      ),
                                      if (_currentNode.id != _kLibraryRootId) ...[
                                        TvActionButton(
                                          label: _mediaFilter.label,
                                          icon: _mediaFilter.icon,
                                          active: _mediaFilter != _TvMediaFilter.all,
                                          compact: true,
                                          onPressed: _cycleFilter,
                                        ),
                                        TvActionButton(
                                          label: _folderSort.label,
                                          icon: Icons.sort_rounded,
                                          active: _folderSort != _TvFolderSort.newestFirst,
                                          compact: true,
                                          onPressed: _cycleSort,
                                        ),
                                      ],
                                      TvActionButton(
                                        label: '',
                                        icon: Icons.refresh_rounded,
                                        compact: true,
                                        onPressed: _loadCurrentFolder,
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),

                          // Contenido principal (cuadrícula de carpetas/fotos/vídeos o favoritos)
                          Expanded(
                            child: _activeTab == _TvRootTab.favorites
                                ? _buildFavoritesGrid(s)
                                : _buildMediaGrid(),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),

              // Overlay de descarga/instalación directa de actualización (sin pedir PIN)
              if (s.updater != null)
                ListenableBuilder(
                  listenable: s.updater!,
                  builder: (ctx, _) {
                    final u = s.updater!;
                    if (!u.installing && _directUpdateError == null) {
                      return const SizedBox.shrink();
                    }
                    final avail = u.available;
                    final pct = ((u.progress ?? 0) * 100).round();
                    return Container(
                      color: Colors.black87,
                      alignment: Alignment.center,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 540),
                        margin: const EdgeInsets.all(24),
                        padding: const EdgeInsets.all(28),
                        decoration: BoxDecoration(
                          color: TvPalette.surface,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: TvPalette.border, width: 1.5),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _directUpdateError != null
                                  ? Icons.info_outline_rounded
                                  : Icons.system_update_rounded,
                              color: _directUpdateError != null
                                  ? TvPalette.folderAmber
                                  : TvPalette.focusBorder,
                              size: 46,
                            ),
                            const SizedBox(height: 14),
                            Text(
                              _directUpdateError != null
                                  ? 'Actualización'
                                  : 'Descargando actualización${avail != null ? ' v${avail.version}' : ''}...',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w800,
                                color: TvPalette.textPrimary,
                              ),
                            ),
                            if (_directUpdateError != null) ...[
                              const SizedBox(height: 12),
                              Text(
                                _directUpdateError!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  fontSize: 15,
                                  color: TvPalette.textSecondary,
                                  height: 1.4,
                                ),
                              ),
                              const SizedBox(height: 20),
                              TvActionButton(
                                label: 'Cerrar',
                                icon: Icons.close_rounded,
                                primary: true,
                                autofocus: true,
                                focusNode: _closeUpdateErrNode,
                                onPressed: () => setState(() => _directUpdateError = null),
                              ),
                            ] else ...[
                              const SizedBox(height: 14),
                              LinearProgressIndicator(
                                value: u.progress,
                                minHeight: 8,
                                borderRadius: BorderRadius.circular(6),
                                backgroundColor: TvPalette.background,
                                color: TvPalette.focusBorder,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '$pct% · Verificando firma Ed25519 y SHA-256...',
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: TvPalette.focusBorder,
                                ),
                              ),
                              if (avail != null && avail.notes.trim().isNotEmpty) ...[
                                const SizedBox(height: 12),
                                Text(
                                  avail.notes,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    color: TvPalette.textSecondary,
                                  ),
                                ),
                              ],
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),

              // Overlay de escaneo recursivo para diapositivas + subcarpetas
              if (_collectingSlideshow)
                Container(
                  color: Colors.black87,
                  alignment: Alignment.center,
                  child: Container(
                    padding: const EdgeInsets.all(32),
                    decoration: BoxDecoration(
                      color: TvPalette.surface,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: TvPalette.border),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 18),
                        const Text(
                          'Recopilando fotos y vídeos...',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            color: TvPalette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '$_scanFoundCount elementos encontrados',
                          style: const TextStyle(
                            fontSize: 16,
                            color: TvPalette.focusBorder,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (_scanCurrentFolder.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            _scanCurrentFolder,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              fontSize: 13,
                              color: TvPalette.textSecondary,
                            ),
                          ),
                        ],
                        const SizedBox(height: 22),
                        TvActionButton(
                          label: 'Cancelar',
                          icon: Icons.close_rounded,
                          danger: true,
                          autofocus: true,
                          focusNode: _cancelScanNode,
                          onPressed: _cancelSlideshowCollection,
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLeftSidebar(TvAppState s) {
    return Container(
      width: 206,
      decoration: const BoxDecoration(
        color: TvPalette.surface,
        border: Border(right: BorderSide(color: TvPalette.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Marca CucuDrive + BETA
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 12, 14),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: Image.asset(
                    'assets/icon.png',
                    width: 30,
                    height: 30,
                    errorBuilder: (_, _, _) => Container(
                      width: 30,
                      height: 30,
                      color: TvPalette.primary,
                      child: const Icon(Icons.tv_rounded, color: Colors.white, size: 18),
                    ),
                  ),
                ),
                const SizedBox(width: 9),
                const Expanded(
                  child: Text(
                    'CucuDrive',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      color: TvPalette.textPrimary,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: TvPalette.folderAmber.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: TvPalette.folderAmber.withValues(alpha: 0.65),
                    ),
                  ),
                  child: const Text(
                    'BETA',
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.7,
                      color: TvPalette.folderAmber,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: TvPalette.border),

          // Secciones principales (todas visibles en vertical)
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (s.hasLibraryFolders) ...[
                    _TvSidebarItem(
                      label: 'Mis carpetas',
                      icon: Icons.photo_library_rounded,
                      active: _activeTab == _TvRootTab.library,
                      autofocus: true,
                      focusNode: _myDriveBtnNode,
                      onPressed: () => _initRootTab(_TvRootTab.library),
                    ),
                    const SizedBox(height: 6),
                  ],
                  _TvSidebarItem(
                    label: 'Mi unidad',
                    icon: Icons.cloud_outlined,
                    active: _activeTab == _TvRootTab.myDrive,
                    autofocus: !s.hasLibraryFolders,
                    focusNode: s.hasLibraryFolders ? null : _myDriveBtnNode,
                    onPressed: () => _initRootTab(_TvRootTab.myDrive),
                  ),
                  const SizedBox(height: 6),
                  _TvSidebarItem(
                    label: s.cucuRootFolderName,
                    icon: Icons.folder_special_rounded,
                    active: _activeTab == _TvRootTab.cucuFolder,
                    onPressed: () => _initRootTab(_TvRootTab.cucuFolder),
                  ),
                  const SizedBox(height: 6),
                  _TvSidebarItem(
                    label: 'Favoritos',
                    badge: '${s.favoriteFolders.length}',
                    icon: Icons.star_rounded,
                    active: _activeTab == _TvRootTab.favorites,
                    onPressed: () => _initRootTab(_TvRootTab.favorites),
                  ),
                ],
              ),
            ),
          ),

          // Acciones fijas inferiores: Actualizar (si hay), Bloquear y Ajustes
          const Divider(height: 1, color: TvPalette.border),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (s.updater != null)
                  ListenableBuilder(
                    listenable: s.updater!,
                    builder: (ctx, _) {
                      final u = s.updater!;
                      final avail = u.available;
                      if (avail == null) return const SizedBox.shrink();
                      final pct = ((u.progress ?? 0) * 100).round();
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: _TvSidebarItem(
                          label: u.installing
                              ? 'Descargando $pct%...'
                              : 'Actualizar v${avail.version}',
                          icon: Icons.system_update_rounded,
                          primary: true,
                          onPressed: _startDirectUpdate,
                        ),
                      );
                    },
                  ),
                if (s.pinEnabled) ...[
                  _TvSidebarItem(
                    label: 'Bloquear',
                    icon: Icons.lock_rounded,
                    onPressed: s.lockNow,
                  ),
                  const SizedBox(height: 6),
                ],
                _TvSidebarItem(
                  label: 'Ajustes',
                  icon: Icons.settings_rounded,
                  onPressed: _openSettings,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFavoritesGrid(TvAppState s) {
    if (s.favoriteFolders.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.star_outline_rounded, size: 72, color: TvPalette.textSecondary),
            SizedBox(height: 14),
            Text(
              'Aún no tienes carpetas favoritas',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
            ),
            SizedBox(height: 6),
            Text(
              'Entra en cualquier carpeta de fotos o vídeos y pulsa «Fijar» para acceder desde aquí con un clic.',
              style: TextStyle(color: TvPalette.textSecondary, fontSize: 15),
            ),
          ],
        ),
      );
    }

    return GridView.builder(
      padding: const EdgeInsets.all(32),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 280,
        childAspectRatio: 1.45,
        crossAxisSpacing: 20,
        mainAxisSpacing: 20,
      ),
      itemCount: s.favoriteFolders.length,
      itemBuilder: (ctx, i) {
        final fav = s.favoriteFolders[i];
        return TvFocusableCard(
          autofocus: i == 0,
          onPressed: () => _openFavorite(fav),
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Row(
                children: [
                  Icon(Icons.folder_rounded, color: TvPalette.folderAmber, size: 38),
                  Spacer(),
                  Icon(Icons.star_rounded, color: TvPalette.folderAmber, size: 22),
                ],
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    fav.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: TvPalette.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    fav.pathLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: TvPalette.textSecondary),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMediaGrid() {
    if (_loading) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Cargando Google Drive...', style: TextStyle(color: TvPalette.textSecondary)),
          ],
        ),
      );
    }

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_rounded, size: 64, color: TvPalette.danger),
              const SizedBox(height: 14),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 17),
              ),
              const SizedBox(height: 20),
              TvActionButton(
                label: 'Reintentar',
                icon: Icons.refresh_rounded,
                primary: true,
                autofocus: true,
                onPressed: _loadCurrentFolder,
              ),
            ],
          ),
        ),
      );
    }

    final visible = _visibleItems;
    if (visible.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.photo_library_outlined, size: 72, color: TvPalette.textSecondary),
            const SizedBox(height: 14),
            Text(
              _mediaFilter == _TvMediaFilter.all
                  ? 'No hay fotos, vídeos ni carpetas visibles aquí'
                  : 'No hay elementos con el filtro «${_mediaFilter.label}»',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              _mediaFilter == _TvMediaFilter.all
                  ? 'Solo se muestran carpetas multimedia, fotografías y vídeos (las carpetas de backups están ocultas).'
                  : 'Cambia el filtro arriba a «Todo» para ver el resto de elementos.',
              style: const TextStyle(color: TvPalette.textSecondary),
            ),
            if (_mediaFilter != _TvMediaFilter.all) ...[
              const SizedBox(height: 16),
              TvActionButton(
                label: 'Mostrar todo',
                icon: Icons.perm_media_rounded,
                autofocus: true,
                onPressed: () => setState(() => _mediaFilter = _TvMediaFilter.all),
              ),
            ] else if (_pathStack.length > 1) ...[
              const SizedBox(height: 20),
              TvActionButton(
                label: 'Volver a la carpeta anterior',
                icon: Icons.arrow_upward_rounded,
                autofocus: true,
                onPressed: _goUpFolder,
              ),
            ],
          ],
        ),
      );
    }

    return GridView.builder(
      padding: const EdgeInsets.all(22),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 215,
        childAspectRatio: 1.08,
        crossAxisSpacing: 16,
        mainAxisSpacing: 16,
      ),
      itemCount: visible.length,
      itemBuilder: (ctx, i) {
        final item = visible[i];
        return _TvMediaTile(
          item: item,
          authHeaders: _authHeaders,
          thumbnailCache: widget.state.thumbnailCache,
          autofocus: i == 0,
          focusNode: i == 0 ? _firstItemNode : null,
          onPressed: () {
            if (item.isFolder) {
              _enterFolder(item.id, item.name);
            } else {
              _openMediaItem(item);
            }
          },
        );
      },
    );
  }
}

class _TvMediaTile extends StatelessWidget {
  const _TvMediaTile({
    required this.item,
    required this.authHeaders,
    required this.onPressed,
    this.thumbnailCache,
    this.autofocus = false,
    this.focusNode,
  });

  final TvMediaItem item;
  final Map<String, String> authHeaders;
  final VoidCallback onPressed;
  final TvThumbnailCache? thumbnailCache;
  final bool autofocus;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    if (item.isFolder) {
      return TvFocusableCard(
        autofocus: autofocus,
        focusNode: focusNode,
        onPressed: onPressed,
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: TvPalette.folderAmber.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(
                Icons.folder_rounded,
                color: TvPalette.folderAmber,
                size: 28,
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  item.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: TvPalette.textPrimary,
                    height: 1.15,
                  ),
                ),
                const SizedBox(height: 2),
                const Text(
                  'Carpeta',
                  style: TextStyle(fontSize: 11, color: TvPalette.textSecondary),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final thumbUrl = item.highResThumbnailUrl;

    return TvFocusableCard(
      autofocus: autofocus,
      focusNode: focusNode,
      onPressed: onPressed,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (thumbUrl != null)
            TvCachedThumbnail(
              fileId: item.id,
              url: thumbUrl,
              headers: authHeaders,
              cache: thumbnailCache,
              fit: BoxFit.cover,
              placeholder: _mediaPlaceholder(),
            )
          else
            _mediaPlaceholder(),
          if (item.isVideo)
            Center(
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white70, width: 1.5),
                ),
                child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 30),
              ),
            ),
          if (item.isVideo && item.formattedDuration.isNotEmpty)
            Positioned(
              top: 8,
              right: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.78),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  item.formattedDuration,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 18, 10, 8),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [Color(0xDD0A0F1D), Colors.transparent],
                ),
              ),
              child: Text(
                item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _mediaPlaceholder() {
    return Container(
      color: TvPalette.surfaceElevated,
      alignment: Alignment.center,
      child: Icon(
        item.isVideo ? Icons.videocam_rounded : Icons.photo_rounded,
        size: 46,
        color: TvPalette.textSecondary,
      ),
    );
  }
}

class _TvSidebarItem extends StatelessWidget {
  const _TvSidebarItem({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.badge,
    this.active = false,
    this.primary = false,
    this.autofocus = false,
    this.focusNode,
  });

  final String label;
  final IconData icon;
  final VoidCallback onPressed;
  final String? badge;
  final bool active;
  final bool primary;
  final bool autofocus;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final Color bg;
    final Color focusedBg;
    if (primary) {
      bg = TvPalette.primary;
      focusedBg = const Color(0xFF2563EB);
    } else if (active) {
      bg = TvPalette.primary.withValues(alpha: 0.24);
      focusedBg = TvPalette.primary;
    } else {
      bg = Colors.transparent;
      focusedBg = TvPalette.surfaceElevated;
    }

    return TvFocusableCard(
      onPressed: onPressed,
      autofocus: autofocus,
      focusNode: focusNode,
      borderRadius: 11,
      color: bg,
      focusedColor: focusedBg,
      scaleOnFocus: 1.03,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Icon(
            icon,
            size: 19,
            color: (active || primary) ? TvPalette.textPrimary : TvPalette.textSecondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                fontWeight: (active || primary) ? FontWeight.w700 : FontWeight.w600,
                color: TvPalette.textPrimary,
              ),
            ),
          ),
          if (badge != null) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: TvPalette.background.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                badge!,
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: TvPalette.textSecondary,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
