import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../models.dart';
import '../sync_engine.dart';
import '../widgets.dart';

class PhotoGalleryViewer extends StatefulWidget {
  const PhotoGalleryViewer({
    super.key,
    required this.photos,
    required this.initialIndex,
    required this.state,
    this.onInfoPressed,
  });

  final List<SyncEntry> photos;
  final int initialIndex;
  final AppState state;
  final void Function(SyncEntry entry)? onInfoPressed;

  static void open(
    BuildContext context, {
    required List<SyncEntry> photos,
    required int initialIndex,
    required AppState state,
    void Function(SyncEntry entry)? onInfoPressed,
  }) {
    if (photos.isEmpty) return;
    Navigator.of(context).push(
      PageRouteBuilder<void>(
        opaque: false,
        barrierColor: Colors.black,
        pageBuilder: (ctx, anim, _) => FadeTransition(
          opacity: anim,
          child: PhotoGalleryViewer(
            photos: photos,
            initialIndex: initialIndex.clamp(0, photos.length - 1),
            state: state,
            onInfoPressed: onInfoPressed,
          ),
        ),
      ),
    );
  }

  @override
  State<PhotoGalleryViewer> createState() => _PhotoGalleryViewerState();
}

class _PhotoGalleryViewerState extends State<PhotoGalleryViewer> {
  late final PageController _pageCtrl;
  late int _currentIndex;
  bool _showOverlays = true;
  bool _isDownloading = false;

  SyncEntry get _currentEntry => widget.photos[_currentIndex];

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _pageCtrl = PageController(initialPage: widget.initialIndex);
  }

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  File? _findLocalFile(SyncEntry entry) {
    if (Platform.isAndroid && widget.state.uploadOnlyMode) {
      final subRel = widget.state.extractLocalCameraRelPath(entry.relativePath);
      if (subRel != null) {
        final camFile = File(p.joinAll([widget.state.localSyncPath, ...subRel.split('/')]));
        if (camFile.existsSync()) return camFile;
      }
      final downloadDir = widget.state.androidStorageGranted
          ? Directory('/storage/emulated/0/Download/CucuDrive')
          : Directory(p.join(widget.state.supportDir.path, 'cache_drive'));
      final dlFile = File(p.joinAll([downloadDir.path, ...entry.relativePath.split('/')]));
      if (dlFile.existsSync() && dlFile.lengthSync() == entry.size) return dlFile;
      return null;
    }
    final pcFile = File(p.joinAll([widget.state.localSyncPath, ...entry.relativePath.split('/')]));
    if (pcFile.existsSync()) return pcFile;
    return null;
  }

  void _nextPhoto() {
    if (_currentIndex < widget.photos.length - 1) {
      _pageCtrl.nextPage(
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _prevPhoto() {
    if (_currentIndex > 0) {
      _pageCtrl.previousPage(
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
    }
  }

  Future<void> _openWithExternalViewer() async {
    final entry = _currentEntry;
    setState(() => _isDownloading = true);
    try {
      final file = await widget.state.ensureLocalFileForOpen(entry);
      if (file != null && mounted) {
        if (Platform.isAndroid) {
          await widget.state.openAndroidFileWithSystem(file);
        } else {
          try {
            await Process.run('xdg-open', [file.path]);
          } catch (_) {}
        }
      }
    } finally {
      if (mounted) setState(() => _isDownloading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;

    return Scaffold(
      backgroundColor: Colors.black,
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: GestureDetector(
          onTap: () => setState(() => _showOverlays = !_showOverlays),
          behavior: HitTestBehavior.opaque,
          child: Stack(
            children: [
              // 1. Carrusel de fotos a pantalla completa
              PageView.builder(
                controller: _pageCtrl,
                itemCount: widget.photos.length,
                onPageChanged: (idx) => setState(() => _currentIndex = idx),
                physics: const BouncingScrollPhysics(),
                itemBuilder: (context, index) {
                  final entry = widget.photos[index];
                  final local = _findLocalFile(entry);
                  final hasThumb = entry.thumbnailLink != null && entry.thumbnailLink!.isNotEmpty;

                  Widget imageWidget;
                  if (local != null) {
                    imageWidget = Image.file(
                      local,
                      fit: BoxFit.contain,
                    );
                  } else if (hasThumb) {
                    imageWidget = Image.network(
                      entry.thumbnailLink!,
                      fit: BoxFit.contain,
                      loadingBuilder: (ctx, child, progress) {
                        if (progress == null) return child;
                        return const Center(
                          child: CircularProgressIndicator(color: Colors.white70),
                        );
                      },
                      errorBuilder: (context, error, stackTrace) => _buildErrorPlaceholder(entry),
                    );
                  } else {
                    imageWidget = _buildErrorPlaceholder(entry);
                  }

                  return InteractiveViewer(
                    minScale: 0.8,
                    maxScale: 4.5,
                    child: Center(child: imageWidget),
                  );
                },
              ),

              // 2. Flecha izquierda (anterior)
              if (_showOverlays && _currentIndex > 0)
                Positioned(
                  left: 14,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: IconButton.filledTonal(
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black54,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.all(12),
                      ),
                      onPressed: _prevPhoto,
                      icon: const Icon(Icons.chevron_left_rounded, size: 28),
                    ),
                  ),
                ),

              // 3. Flecha derecha (siguiente)
              if (_showOverlays && _currentIndex < widget.photos.length - 1)
                Positioned(
                  right: 14,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: IconButton.filledTonal(
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black54,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.all(12),
                      ),
                      onPressed: _nextPhoto,
                      icon: const Icon(Icons.chevron_right_rounded, size: 28),
                    ),
                  ),
                ),

              // 4. Barra superior (con degradado oscuro para legibilidad)
              AnimatedPositioned(
                duration: const Duration(milliseconds: 200),
                top: _showOverlays ? 0 : -100,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.fromLTRB(
                    12,
                    MediaQuery.paddingOf(context).top + 6,
                    12,
                    14,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.black87, Colors.transparent],
                    ),
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: 'Volver',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _currentEntry.name,
                              style: t.titleMedium?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${formatShortTime(_currentEntry.modifiedAt)} · ${formatBytes(_currentEntry.size)} · Foto ${_currentIndex + 1} de ${widget.photos.length}',
                              style: t.bodySmall?.copyWith(color: Colors.white70),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      if (widget.onInfoPressed != null)
                        IconButton(
                          tooltip: 'Ver detalles técnicos (MD5)',
                          onPressed: () => widget.onInfoPressed!(_currentEntry),
                          icon: const Icon(Icons.info_outline_rounded, color: Colors.white),
                        ),
                      IconButton(
                        tooltip: 'Abrir en visor del sistema',
                        onPressed: _isDownloading ? null : _openWithExternalViewer,
                        icon: _isDownloading
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.open_in_new_rounded, color: Colors.white),
                      ),
                    ],
                  ),
                ),
              ),

              // 5. Barra inferior (contador rápido y botón de abrir)
              AnimatedPositioned(
                duration: const Duration(milliseconds: 200),
                bottom: _showOverlays ? 0 : -80,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    12,
                    16,
                    MediaQuery.paddingOf(context).bottom + 12,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [Colors.black87, Colors.transparent],
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.white12,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          '${_currentIndex + 1} / ${widget.photos.length}',
                          style: t.labelMedium?.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(foregroundColor: Colors.white),
                        onPressed: _openWithExternalViewer,
                        icon: const Icon(Icons.fullscreen_rounded, size: 20),
                        label: const Text('Abrir original'),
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

  Widget _buildErrorPlaceholder(SyncEntry entry) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.broken_image_rounded, size: 64, color: Colors.white38),
        const SizedBox(height: 12),
        Text(
          'No se pudo previsualizar ${entry.name}',
          style: const TextStyle(color: Colors.white70),
        ),
      ],
    );
  }
}
