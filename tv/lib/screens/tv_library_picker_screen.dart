import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tv_models.dart';
import '../tv_state.dart';
import '../tv_theme.dart';

class _PickerNode {
  const _PickerNode({required this.id, required this.name});
  final String id;
  final String name;
}

/// Pantalla inicial (una sola vez tras vincular o actualizar) para preguntar si el usuario
/// quiere elegir una o varias carpetas donde guarda sus fotos y vídeos.
class TvLibrarySetupScreen extends StatefulWidget {
  const TvLibrarySetupScreen({super.key, required this.state});

  final TvAppState state;

  @override
  State<TvLibrarySetupScreen> createState() => _TvLibrarySetupScreenState();
}

class _TvLibrarySetupScreenState extends State<TvLibrarySetupScreen> {
  final FocusNode _pickBtnNode = FocusNode();
  bool _picking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_picking) {
        _pickBtnNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _pickBtnNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_picking) {
      return TvLibraryPickerScreen(
        state: widget.state,
        isOnboarding: true,
        onBackToOffer: () {
          setState(() => _picking = false);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _pickBtnNode.requestFocus();
          });
        },
      );
    }

    return Scaffold(
      backgroundColor: TvPalette.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 760),
              padding: const EdgeInsets.all(28),
            decoration: BoxDecoration(
              color: TvPalette.surface,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: TvPalette.border, width: 1.5),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: TvPalette.folderAmber.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: TvPalette.folderAmber.withValues(alpha: 0.5),
                        ),
                      ),
                      child: const Icon(
                        Icons.photo_library_rounded,
                        color: TvPalette.folderAmber,
                        size: 32,
                      ),
                    ),
                    const SizedBox(width: 16),
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Carpetas de fotos y vídeos',
                            style: TextStyle(
                              fontSize: 25,
                              fontWeight: FontWeight.w800,
                              color: TvPalette.textPrimary,
                            ),
                          ),
                          SizedBox(height: 2),
                          Text(
                            'Configuración rápida recomendada',
                            style: TextStyle(
                              fontSize: 14,
                              color: TvPalette.focusBorder,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 22),
                const Text(
                  '¿Quieres especificar las carpetas donde tienes tus fotos y vídeos?',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: TvPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Puedes elegir una o varias carpetas (por ejemplo, una de Fotos y otra de Vídeos). '
                  'Es mucho más rápido y óptimo que escanear toda Mi unidad, sobre todo al lanzar diapositivas.\n\n'
                  'Si prefieres hacerlo más adelante, siempre podrás cambiarlo en Ajustes.',
                  style: TextStyle(
                    fontSize: 15,
                    color: TvPalette.textSecondary,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 28),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 14,
                    runSpacing: 12,
                    children: [
                      TvActionButton(
                        label: 'No, usar toda Mi unidad',
                        icon: Icons.cloud_outlined,
                        onPressed: () => widget.state.useAllMyDriveLibrary(),
                      ),
                      TvActionButton(
                        label: 'Sí, elegir carpetas',
                        icon: Icons.folder_special_rounded,
                        primary: true,
                        autofocus: true,
                        focusNode: _pickBtnNode,
                        onPressed: () => setState(() => _picking = true),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Selector de múltiples carpetas de Google Drive navegable 100 % con mando Android TV.
/// Permite entrar en subcarpetas o marcar/desmarcar una o varias rutas para la biblioteca multimedia.
class TvLibraryPickerScreen extends StatefulWidget {
  const TvLibraryPickerScreen({
    super.key,
    required this.state,
    this.isOnboarding = false,
    this.onBackToOffer,
  });

  final TvAppState state;
  final bool isOnboarding;
  final VoidCallback? onBackToOffer;

  @override
  State<TvLibraryPickerScreen> createState() => _TvLibraryPickerScreenState();
}

class _TvLibraryPickerScreenState extends State<TvLibraryPickerScreen> {
  final List<_PickerNode> _stack = [const _PickerNode(id: 'root', name: 'Mi unidad')];
  late List<TvFavoriteFolder> _selected;
  List<TvMediaItem> _folders = const [];
  bool _loading = true;
  String? _error;

  final FocusNode _firstSelectNode = FocusNode();
  final FocusNode _saveBtnNode = FocusNode();

  _PickerNode get _current => _stack.last;
  String get _currentPathLabel => _stack.map((e) => e.name).join(' / ');

  @override
  void initState() {
    super.initState();
    _selected = List<TvFavoriteFolder>.from(widget.state.libraryFolders);
    _loadFolders();
  }

  @override
  void dispose() {
    _firstSelectNode.dispose();
    _saveBtnNode.dispose();
    super.dispose();
  }

  bool _isSelected(String folderId) => _selected.any((f) => f.id == folderId);

  void _toggleFolder(TvFavoriteFolder folder) {
    setState(() {
      final idx = _selected.indexWhere((f) => f.id == folder.id);
      if (idx >= 0) {
        _selected.removeAt(idx);
      } else {
        _selected.add(folder);
      }
    });
  }

  Future<void> _loadFolders() async {
    final drive = widget.state.driveService;
    if (drive == null) {
      setState(() {
        _loading = false;
        _error = 'No hay ninguna cuenta vinculada.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await drive.listFolder(
        _current.id,
        customExcludedFolders: widget.state.customExcludedFolders,
        folderPathLabel: _currentPathLabel,
      );
      if (!mounted) return;
      final onlyFolders = items.where((i) => i.isFolder).toList();
      setState(() {
        _folders = onlyFolders;
        _loading = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (onlyFolders.isNotEmpty) {
          _firstSelectNode.requestFocus();
        } else {
          _saveBtnNode.requestFocus();
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'No se pudieron cargar las carpetas: $e';
      });
    }
  }

  Future<void> _enterFolder(TvMediaItem folder) async {
    setState(() {
      _stack.add(_PickerNode(id: folder.id, name: folder.name));
    });
    await _loadFolders();
  }

  Future<void> _goUp() async {
    if (_stack.length <= 1) return;
    setState(() => _stack.removeLast());
    await _loadFolders();
  }

  Future<void> _saveSelection() async {
    await widget.state.setLibraryFolders(_selected);
    if (!mounted) return;
    if (!widget.isOnboarding) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _useAllMyDrive() async {
    await widget.state.useAllMyDriveLibrary();
    if (!mounted) return;
    if (!widget.isOnboarding) {
      Navigator.of(context).pop();
    }
  }

  void _handleBackAction() {
    if (_stack.length > 1) {
      _goUp();
    } else if (widget.isOnboarding && widget.onBackToOffer != null) {
      widget.onBackToOffer!.call();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.goBack) {
      _handleBackAction();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final currentIsSelected = _stack.length > 1 && _isSelected(_current.id);

    return PopScope(
      canPop: _stack.length <= 1 && !widget.isOnboarding,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBackAction();
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleKey,
        child: Scaffold(
          backgroundColor: TvPalette.background,
          body: SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Cabecera
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 12),
                  child: Row(
                    children: [
                      TvActionButton(
                        label: 'Volver',
                        icon: Icons.arrow_back_rounded,
                        compact: true,
                        onPressed: _handleBackAction,
                      ),
                      const SizedBox(width: 14),
                      const Expanded(
                        child: Text(
                          'Elegir carpetas de fotos y vídeos',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 21,
                            fontWeight: FontWeight.w800,
                            color: TvPalette.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      TvActionButton(
                        label: 'Usar toda Mi unidad',
                        icon: Icons.cloud_outlined,
                        compact: true,
                        onPressed: _useAllMyDrive,
                      ),
                      const SizedBox(width: 10),
                      TvActionButton(
                        label: _selected.isEmpty
                            ? 'Guardar (Toda Mi unidad)'
                            : 'Guardar (${_selected.length})',
                        icon: Icons.check_rounded,
                        primary: true,
                        focusNode: _saveBtnNode,
                        compact: true,
                        onPressed: _saveSelection,
                      ),
                    ],
                  ),
                ),

                // Carpetas ya seleccionadas
                if (_selected.isNotEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 10),
                    color: TvPalette.surfaceElevated.withValues(alpha: 0.5),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const Text(
                          'Seleccionadas (pulsa para quitar):',
                          style: TextStyle(
                            fontSize: 13,
                            color: TvPalette.textSecondary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        ..._selected.map(
                          (f) => TvActionButton(
                            label: f.name,
                            icon: Icons.check_circle_rounded,
                            active: true,
                            compact: true,
                            onPressed: () => _toggleFolder(f),
                          ),
                        ),
                      ],
                    ),
                  ),

                // Ruta actual y acción rápida sobre la carpeta abierta
                Container(
                  padding: const EdgeInsets.fromLTRB(24, 10, 24, 10),
                  decoration: const BoxDecoration(
                    color: TvPalette.surface,
                    border: Border.symmetric(
                      horizontal: BorderSide(color: TvPalette.border),
                    ),
                  ),
                  child: Row(
                    children: [
                      if (_stack.length > 1) ...[
                        TvActionButton(
                          label: 'Subir',
                          icon: Icons.arrow_upward_rounded,
                          compact: true,
                          onPressed: _goUp,
                        ),
                        const SizedBox(width: 12),
                      ],
                      Expanded(
                        child: Text(
                          _stack.map((n) => n.name).join('  ›  '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: TvPalette.textPrimary,
                          ),
                        ),
                      ),
                      if (_stack.length > 1) ...[
                        const SizedBox(width: 12),
                        TvActionButton(
                          label: currentIsSelected
                              ? 'Quitar esta carpeta'
                              : 'Añadir esta carpeta',
                          icon: currentIsSelected
                              ? Icons.check_circle_rounded
                              : Icons.add_circle_outline_rounded,
                          active: currentIsSelected,
                          compact: true,
                          onPressed: () => _toggleFolder(
                            TvFavoriteFolder(
                              id: _current.id,
                              name: _current.name,
                              pathLabel: _currentPathLabel,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),

                // Lista de subcarpetas
                Expanded(
                  child: _buildFolderList(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFolderList() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!, style: const TextStyle(color: TvPalette.danger)),
            const SizedBox(height: 16),
            TvActionButton(
              label: 'Reintentar',
              icon: Icons.refresh_rounded,
              primary: true,
              autofocus: true,
              onPressed: _loadFolders,
            ),
          ],
        ),
      );
    }
    if (_folders.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.folder_open_rounded, size: 56, color: TvPalette.textSecondary),
            const SizedBox(height: 12),
            const Text(
              'No hay más subcarpetas aquí.',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            const Text(
              'Puedes añadir esta carpeta arriba o pulsar «Guardar» cuando termines.',
              style: TextStyle(color: TvPalette.textSecondary),
            ),
          ],
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 18),
      itemCount: _folders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (ctx, i) {
        final folder = _folders[i];
        final selected = _isSelected(folder.id);
        final pathLabel = '$_currentPathLabel / ${folder.name}';
        final entry = TvFavoriteFolder(
          id: folder.id,
          name: folder.name,
          pathLabel: pathLabel,
        );

        return Row(
          children: [
            Expanded(
              child: TvFocusableCard(
                onPressed: () => _enterFolder(folder),
                borderRadius: 14,
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                child: Row(
                  children: [
                    Icon(
                      Icons.folder_rounded,
                      color: selected ? TvPalette.success : TvPalette.folderAmber,
                      size: 28,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            folder.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w700,
                              color: TvPalette.textPrimary,
                            ),
                          ),
                          const Text(
                            'Pulsa OK para abrir subcarpetas',
                            style: TextStyle(fontSize: 12, color: TvPalette.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right_rounded,
                      color: TvPalette.textSecondary,
                      size: 24,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            TvActionButton(
              label: selected ? 'Seleccionada' : 'Seleccionar',
              icon: selected ? Icons.check_circle_rounded : Icons.add_rounded,
              active: selected,
              primary: selected,
              autofocus: i == 0,
              focusNode: i == 0 ? _firstSelectNode : null,
              onPressed: () => _toggleFolder(entry),
            ),
          ],
        );
      },
    );
  }
}
