import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../tv_models.dart';
import '../tv_state.dart';
import '../tv_theme.dart';
import '../tv_thumbnail_cache.dart';

/// Visor a pantalla completa de fotos y vídeos con modo Diapositivas, marco digital
/// (Ken Burns, fecha/reloj), rotación/zoom de fotos y control de vídeo ±10s por mando TV.
class TvViewerScreen extends StatefulWidget {
  const TvViewerScreen({
    super.key,
    required this.state,
    required this.items,
    this.initialIndex = 0,
    this.startSlideshow = false,
    this.title = '',
  });

  final TvAppState state;
  final List<TvMediaItem> items;
  final int initialIndex;
  final bool startSlideshow;
  final String title;

  @override
  State<TvViewerScreen> createState() => _TvViewerScreenState();
}

class _TvViewerScreenState extends State<TvViewerScreen>
    with SingleTickerProviderStateMixin {
  static const List<int> _intervals = [4, 6, 8, 12, 20, 30];
  static const List<String> _monthNamesEs = [
    'Enero',
    'Febrero',
    'Marzo',
    'Abril',
    'Mayo',
    'Junio',
    'Julio',
    'Agosto',
    'Septiembre',
    'Octubre',
    'Noviembre',
    'Diciembre',
  ];

  late List<TvMediaItem> _playlist;
  late int _currentIndex;
  late bool _slideshowPlaying;
  late int _intervalSeconds;
  late bool _shuffled;

  // Controles visuales locales de la foto actual (solo lectura, no modifican Drive)
  int _rotationQuarterTurns = 0;
  bool _zoomed = false;

  Map<String, String> _authHeaders = const {};
  bool _headersLoaded = false;

  bool _hudVisible = true;
  Timer? _hudHideTimer;
  Timer? _slideshowTimer;
  Timer? _clockTimer;
  DateTime _now = DateTime.now();

  VideoPlayerController? _videoController;
  bool _videoLoading = false;
  String? _videoError;
  bool _videoCompletedHandled = false;
  bool _videoEnded = false;
  late final AnimationController _nextPulseController;

  final FocusNode _rootFocusNode = FocusNode();
  final FocusNode _backBtnNode = FocusNode();
  final FocusNode _prevBtnNode = FocusNode();
  final FocusNode _seekBackNode = FocusNode();
  final FocusNode _playPauseNode = FocusNode();
  final FocusNode _seekForwardNode = FocusNode();
  final FocusNode _nextBtnNode = FocusNode();
  final FocusNode _intervalBtnNode = FocusNode();
  final FocusNode _shuffleBtnNode = FocusNode();
  final FocusNode _rotateBtnNode = FocusNode();
  final FocusNode _zoomBtnNode = FocusNode();

  List<FocusNode> get _bottomHudNodes {
    if (_playlist.isEmpty) return const [];
    if (_currentItem.isVideo) {
      return [
        _prevBtnNode,
        _seekBackNode,
        _playPauseNode,
        _seekForwardNode,
        _nextBtnNode,
        _intervalBtnNode,
        _shuffleBtnNode,
      ];
    }
    return [
      _prevBtnNode,
      _playPauseNode,
      _nextBtnNode,
      _intervalBtnNode,
      _shuffleBtnNode,
      _rotateBtnNode,
      _zoomBtnNode,
    ];
  }

  TvMediaItem get _currentItem => _playlist[_currentIndex];

  @override
  void initState() {
    super.initState();
    _nextPulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _intervalSeconds = widget.state.slideshowIntervalSeconds;
    _slideshowPlaying = widget.startSlideshow;
    _shuffled = widget.startSlideshow && widget.state.slideshowOrder == TvSlideshowOrder.shuffle;
    _playlist = _buildInitialPlaylist();
    _currentIndex = widget.startSlideshow
        ? 0
        : widget.initialIndex.clamp(0, max(0, _playlist.length - 1));

    _enableWakelock();
    TvRemoteBridge.pushInterceptor(_handleRemoteAction);
    _loadAuthAndStart();
    _scheduleHudHide();
    if (widget.state.showClockOverlay) {
      _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (mounted) setState(() => _now = DateTime.now());
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _hudVisible && _playlist.isNotEmpty) {
        _playPauseNode.requestFocus();
      }
    });
  }

  bool _moveHudFocus(String direction) {
    final bottom = _bottomHudNodes;
    final bottomIdx = bottom.indexWhere((n) => n.hasFocus);
    final onBack = _backBtnNode.hasFocus;

    if (direction == 'left') {
      if (bottomIdx > 0) {
        bottom[bottomIdx - 1].requestFocus();
        return true;
      }
      if (bottomIdx == 0 || onBack) return true;
      _playPauseNode.requestFocus();
      return true;
    }

    if (direction == 'right') {
      if (bottomIdx >= 0 && bottomIdx < bottom.length - 1) {
        bottom[bottomIdx + 1].requestFocus();
        return true;
      }
      if (bottomIdx == bottom.length - 1 || onBack) return true;
      _playPauseNode.requestFocus();
      return true;
    }

    if (direction == 'up') {
      if (!onBack) _backBtnNode.requestFocus();
      return true;
    }

    if (direction == 'down') {
      if (onBack) {
        _playPauseNode.requestFocus();
        return true;
      }
      if (bottomIdx >= 0) {
        _hideHudNow();
        return true;
      }
      _playPauseNode.requestFocus();
      return true;
    }

    return false;
  }

  void _hideHudNow() {
    _hudHideTimer?.cancel();
    if (_hudVisible) {
      setState(() => _hudVisible = false);
    }
    _rootFocusNode.requestFocus();
  }

  bool _handleRemoteAction(String action) {
    if (_playlist.isEmpty) return false;
    if (action == 'play_pause') {
      _toggleSlideshow();
      return true;
    }
    if (!_hudVisible) {
      if (action == 'right') {
        _goNext();
        return true;
      }
      if (action == 'left') {
        _goPrevious();
        return true;
      }
      if (action == 'select' || action == 'up' || action == 'down') {
        _showHud(focusControls: true);
        return true;
      }
      return false;
    }

    _scheduleHudHide();
    if (action == 'left' || action == 'right' || action == 'up' || action == 'down') {
      return _moveHudFocus(action);
    }
    if (action == 'select') {
      final onAnyHudButton = _backBtnNode.hasFocus || _bottomHudNodes.any((n) => n.hasFocus);
      if (!onAnyHudButton) {
        _playPauseNode.requestFocus();
        return true;
      }
      return false;
    }
    return false;
  }

  List<TvMediaItem> _buildInitialPlaylist() {
    final copy = List<TvMediaItem>.from(widget.items);
    if (!widget.startSlideshow) return copy;
    switch (widget.state.slideshowOrder) {
      case TvSlideshowOrder.newestFirst:
        copy.sort((a, b) {
          final ta = a.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final tb = b.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return tb.compareTo(ta);
        });
      case TvSlideshowOrder.oldestFirst:
        copy.sort((a, b) {
          final ta = a.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final tb = b.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return ta.compareTo(tb);
        });
      case TvSlideshowOrder.alphabetical:
        copy.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      case TvSlideshowOrder.shuffle:
        copy.shuffle(Random());
    }
    return copy;
  }

  Future<void> _enableWakelock() async {
    try {
      await WakelockPlus.enable();
    } catch (_) {}
  }

  Future<void> _disableWakelock() async {
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }

  Future<void> _loadAuthAndStart() async {
    try {
      final drive = widget.state.driveService;
      if (drive != null) {
        final headers = await drive.getAuthHeaders();
        if (!mounted) return;
        setState(() {
          _authHeaders = headers;
          _headersLoaded = true;
        });
      } else {
        setState(() => _headersLoaded = true);
      }
      await _prepareCurrentMedia();
    } catch (_) {
      if (mounted) {
        setState(() => _headersLoaded = true);
      }
    }
  }

  Future<void> _prepareCurrentMedia() async {
    widget.state.touchActivity();
    _slideshowTimer?.cancel();
    await _disposeVideo();

    if (!mounted || _playlist.isEmpty) return;

    final item = _currentItem;
    if (item.isVideo) {
      await _initVideo(item);
    } else {
      _prefetchNextPhoto();
      if (_slideshowPlaying) {
        _startPhotoSlideTimer();
      }
    }
  }

  void _prefetchNextPhoto() {
    if (_playlist.length < 2 || !_headersLoaded) return;
    final drive = widget.state.driveService;
    if (drive == null) return;
    final nextItem = _playlist[(_currentIndex + 1) % _playlist.length];
    if (!nextItem.isPhoto) return;
    try {
      final uri = drive.mediaContentUri(nextItem.id).toString();
      precacheImage(
        NetworkImage(uri, headers: _authHeaders),
        context,
        onError: (_, _) {},
      );
    } catch (_) {}
  }

  void _startPhotoSlideTimer() {
    _slideshowTimer?.cancel();
    if (!_slideshowPlaying || _playlist.length <= 1) return;
    _slideshowTimer = Timer(Duration(seconds: _intervalSeconds), () {
      if (mounted && _slideshowPlaying) {
        _goNext();
      }
    });
  }

  Future<void> _initVideo(TvMediaItem item) async {
    final drive = widget.state.driveService;
    if (drive == null) return;
    _nextPulseController.stop();
    setState(() {
      _videoLoading = true;
      _videoError = null;
      _videoCompletedHandled = false;
      _videoEnded = false;
    });

    try {
      final headers = await drive.getAuthHeaders();
      if (!mounted) return;
      _authHeaders = headers;
      final uri = drive.mediaContentUri(item.id);
      final controller = VideoPlayerController.networkUrl(uri, httpHeaders: headers);
      _videoController = controller;
      await controller.initialize();
      if (!mounted || _videoController != controller) {
        await controller.dispose();
        return;
      }
      await _syncVideoVolume(controller);
      controller.addListener(_onVideoTick);
      await controller.play();
      setState(() => _videoLoading = false);
      if (_hudVisible && !_videoEnded) {
        _scheduleHudHide();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _videoLoading = false;
        _videoError = 'No se pudo reproducir el vídeo: $e';
      });
      if (_slideshowPlaying) {
        _startPhotoSlideTimer();
      }
    }
  }

  Future<void> _syncVideoVolume(VideoPlayerController c) async {
    try {
      final muted = _slideshowPlaying && widget.state.slideshowMuteVideos;
      await c.setVolume(muted ? 0.0 : 1.0);
    } catch (_) {}
  }

  void _onVideoTick() {
    final c = _videoController;
    if (c == null || !c.value.isInitialized) return;
    final maxSec = widget.state.slideshowMaxVideoSeconds;
    if (_slideshowPlaying &&
        !_videoCompletedHandled &&
        maxSec > 0 &&
        c.value.position.inSeconds >= maxSec) {
      _videoCompletedHandled = true;
      _goNext();
      return;
    }
    if (!_videoCompletedHandled &&
        c.value.duration > Duration.zero &&
        c.value.position >= c.value.duration - const Duration(milliseconds: 250) &&
        !c.value.isPlaying) {
      _videoCompletedHandled = true;
      if (_slideshowPlaying) {
        _goNext();
      } else if (mounted) {
        _hudHideTimer?.cancel();
        _nextPulseController.repeat(reverse: true);
        setState(() {
          _hudVisible = true;
          _videoEnded = true;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _videoEnded) {
            if (_playlist.length > 1) {
              _nextBtnNode.requestFocus();
            } else {
              _playPauseNode.requestFocus();
            }
          }
        });
      }
    } else if (mounted && _hudVisible) {
      setState(() {});
    }
  }

  Future<void> _replayCurrentVideo({bool enableSlideshow = false}) async {
    final c = _videoController;
    if (c == null || !c.value.isInitialized) return;
    _nextPulseController.stop();
    setState(() {
      _videoEnded = false;
      _videoCompletedHandled = false;
      if (enableSlideshow) _slideshowPlaying = true;
    });
    await _syncVideoVolume(c);
    await c.seekTo(Duration.zero);
    await c.play();
    _showHud();
  }

  Future<void> _seekRelative(Duration delta) async {
    _showHud();
    final c = _videoController;
    if (c == null || !c.value.isInitialized) return;
    final dur = c.value.duration;
    var target = c.value.position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (dur > Duration.zero && target > dur) target = dur;
    _nextPulseController.stop();
    setState(() {
      _videoEnded = false;
      _videoCompletedHandled = false;
    });
    await c.seekTo(target);
    if (mounted) setState(() {});
  }

  Future<void> _disposeVideo() async {
    final c = _videoController;
    _videoController = null;
    if (c != null) {
      c.removeListener(_onVideoTick);
      try {
        await c.dispose();
      } catch (_) {}
    }
  }

  void _showHud({bool focusControls = false}) {
    if (!_hudVisible) {
      setState(() => _hudVisible = true);
    }
    if (focusControls) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _hudVisible) {
          _playPauseNode.requestFocus();
        }
      });
    }
    _scheduleHudHide();
  }

  void _scheduleHudHide() {
    _hudHideTimer?.cancel();
    if (_videoEnded) return;
    _hudHideTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _hudVisible && !_videoEnded) {
        setState(() => _hudVisible = false);
        _rootFocusNode.requestFocus();
      }
    });
  }

  void _goNext() {
    if (_playlist.length <= 1) return;
    _nextPulseController.stop();
    setState(() {
      _currentIndex = (_currentIndex + 1) % _playlist.length;
      _rotationQuarterTurns = 0;
      _zoomed = false;
      _videoEnded = false;
    });
    if (_hudVisible) {
      _scheduleHudHide();
    }
    _prepareCurrentMedia();
  }

  void _goPrevious() {
    if (_playlist.length <= 1) return;
    _nextPulseController.stop();
    setState(() {
      _currentIndex = (_currentIndex - 1 + _playlist.length) % _playlist.length;
      _rotationQuarterTurns = 0;
      _zoomed = false;
      _videoEnded = false;
    });
    if (_hudVisible) {
      _scheduleHudHide();
    }
    _prepareCurrentMedia();
  }

  void _rotatePhoto() {
    _showHud();
    if (!_currentItem.isPhoto) return;
    setState(() {
      _rotationQuarterTurns = (_rotationQuarterTurns + 1) % 4;
    });
  }

  void _toggleZoom() {
    _showHud();
    if (!_currentItem.isPhoto) return;
    setState(() {
      _zoomed = !_zoomed;
      if (_zoomed && _slideshowPlaying) {
        _slideshowPlaying = false;
        _slideshowTimer?.cancel();
      }
    });
  }

  void _toggleSlideshow() {
    _showHud();
    if (_currentItem.isVideo && _videoController != null && _videoController!.value.isInitialized) {
      if (_videoEnded) {
        _replayCurrentVideo(enableSlideshow: true);
        return;
      }
      final playing = _videoController!.value.isPlaying;
      if (playing) {
        _videoController!.pause();
        setState(() => _slideshowPlaying = false);
      } else {
        _videoController!.play();
        setState(() => _slideshowPlaying = true);
      }
      _syncVideoVolume(_videoController!);
      return;
    }

    setState(() {
      _slideshowPlaying = !_slideshowPlaying;
      if (_slideshowPlaying) _zoomed = false;
    });
    if (_slideshowPlaying) {
      _startPhotoSlideTimer();
    } else {
      _slideshowTimer?.cancel();
    }
  }

  void _cycleInterval() {
    _showHud();
    final idx = _intervals.indexOf(_intervalSeconds);
    final next = _intervals[(idx + 1) % _intervals.length];
    setState(() => _intervalSeconds = next);
    widget.state.updateSlideshowPrefs(intervalSeconds: next);
    if (_slideshowPlaying && _currentItem.isPhoto) {
      _startPhotoSlideTimer();
    }
  }

  void _toggleShuffle() {
    _showHud();
    final current = _currentItem;
    setState(() {
      _shuffled = !_shuffled;
      if (_shuffled) {
        final rest = _playlist.where((e) => e.id != current.id).toList()..shuffle(Random());
        _playlist = [current, ...rest];
        _currentIndex = 0;
      } else {
        _playlist = List<TvMediaItem>.from(widget.items);
        _currentIndex = max(0, _playlist.indexWhere((e) => e.id == current.id));
      }
    });
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.goBack) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlayPause || key == LogicalKeyboardKey.space) {
      _toggleSlideshow();
      return KeyEventResult.handled;
    }
    if (!_hudVisible) {
      if (key == LogicalKeyboardKey.arrowRight) {
        _goNext();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowLeft) {
        _goPrevious();
        return KeyEventResult.handled;
      }
      if (isTvConfirmKey(key) ||
          key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.arrowDown) {
        _showHud(focusControls: true);
        return KeyEventResult.handled;
      }
    } else {
      _scheduleHudHide();
      if (key == LogicalKeyboardKey.arrowLeft) {
        _moveHudFocus('left');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowRight) {
        _moveHudFocus('right');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        _moveHudFocus('up');
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowDown) {
        _moveHudFocus('down');
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    TvRemoteBridge.popInterceptor(_handleRemoteAction);
    _hudHideTimer?.cancel();
    _slideshowTimer?.cancel();
    _clockTimer?.cancel();
    _disposeVideo();
    _disableWakelock();
    _rootFocusNode.dispose();
    _backBtnNode.dispose();
    _prevBtnNode.dispose();
    _seekBackNode.dispose();
    _playPauseNode.dispose();
    _seekForwardNode.dispose();
    _nextBtnNode.dispose();
    _intervalBtnNode.dispose();
    _shuffleBtnNode.dispose();
    _rotateBtnNode.dispose();
    _zoomBtnNode.dispose();
    _nextPulseController.dispose();
    super.dispose();
  }

  String _formatDate(DateTime? dt) {
    if (dt == null) return '';
    final d = dt.toLocal();
    return '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';
  }

  String _formatFrameMonthYear(DateTime? dt) {
    if (dt == null) return '';
    final d = dt.toLocal();
    return '${_monthNamesEs[d.month - 1]} ${d.year}';
  }

  String _formatClock(DateTime dt) {
    final l = dt.toLocal();
    return '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
  }

  String _formatDuration(Duration d) {
    final total = d.inSeconds < 0 ? 0 : d.inSeconds;
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    if (_playlist.isEmpty) {
      return Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('No hay fotos ni vídeos para mostrar.'),
              const SizedBox(height: 16),
              TvActionButton(
                label: 'Volver',
                icon: Icons.arrow_back_rounded,
                autofocus: true,
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
      );
    }

    final item = _currentItem;
    final frameDate = _formatFrameMonthYear(item.modifiedAt);
    final videoVal = _videoController?.value;

    return Focus(
      focusNode: _rootFocusNode,
      skipTraversal: true,
      onKeyEvent: _handleKey,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _showHud,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Contenido principal: foto o vídeo
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 450),
                child: item.isVideo ? _buildVideoView(item) : _buildPhotoView(item),
              ),

              // Overlays discretos del modo Marco digital (solo cuando el HUD está oculto)
              if (!_hudVisible && widget.state.showPhotoDateOverlay && frameDate.isNotEmpty)
                Positioned(
                  left: 28,
                  bottom: 24,
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        frameDate,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                          shadows: [Shadow(color: Colors.black87, blurRadius: 6)],
                        ),
                      ),
                    ),
                  ),
                ),
              if (!_hudVisible && widget.state.showClockOverlay)
                Positioned(
                  right: 28,
                  bottom: 24,
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _formatClock(_now),
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.0,
                          color: Colors.white,
                          shadows: [Shadow(color: Colors.black87, blurRadius: 6)],
                        ),
                      ),
                    ),
                  ),
                ),

              // Icono central discreto de Play + sugerencia sutil al finalizar un vídeo
              if (_videoEnded && item.isVideo)
                IgnorePointer(
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 82,
                          height: 82,
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.62),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.75),
                              width: 2.2,
                            ),
                          ),
                          child: const Icon(
                            Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 48,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: const Text(
                            'Usa «Iniciar diapositivas» si quieres reproducir el siguiente vídeo automáticamente',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 13,
                              color: TvPalette.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

              // HUD superior e inferior con auto-ocultado
              IgnorePointer(
                ignoring: !_hudVisible,
                child: AnimatedOpacity(
                  opacity: _hudVisible ? 1 : 0,
                  duration: const Duration(milliseconds: 220),
                  child: Stack(
                    children: [
                      // Degradado superior
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(28, 22, 28, 32),
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [Color(0xD8000000), Colors.transparent],
                            ),
                          ),
                          child: Row(
                            children: [
                              TvActionButton(
                                label: 'Volver',
                                icon: Icons.arrow_back_rounded,
                                focusNode: _backBtnNode,
                                compact: true,
                                onPressed: () => Navigator.of(context).pop(),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 19,
                                        fontWeight: FontWeight.w700,
                                        color: Colors.white,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      [
                                        if ((item.folderPathLabel ?? '').isNotEmpty)
                                          item.folderPathLabel!,
                                        if (widget.title.isNotEmpty &&
                                            (item.folderPathLabel ?? '').isEmpty)
                                          widget.title,
                                        if (item.modifiedAt != null) _formatDate(item.modifiedAt),
                                      ].join('  ·  '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        color: TvPalette.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 14),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                decoration: BoxDecoration(
                                  color: Colors.black54,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: Colors.white24),
                                ),
                                child: Text(
                                  '${_currentIndex + 1} / ${_playlist.length}',
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      // Degradado inferior con controles de presentación / vídeo / foto
                      Positioned(
                        bottom: 0,
                        left: 0,
                        right: 0,
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(24, 36, 24, 24),
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              colors: [Color(0xE0000000), Colors.transparent],
                            ),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (item.isVideo &&
                                  _videoController != null &&
                                  videoVal != null &&
                                  videoVal.isInitialized) ...[
                                Row(
                                  children: [
                                    Text(
                                      _formatDuration(videoVal.position),
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: Colors.white,
                                      ),
                                    ),
                                    const Spacer(),
                                    if (_slideshowPlaying && widget.state.slideshowMuteVideos)
                                      const Padding(
                                        padding: EdgeInsets.only(right: 10),
                                        child: Icon(
                                          Icons.volume_off_rounded,
                                          size: 16,
                                          color: TvPalette.textSecondary,
                                        ),
                                      ),
                                    Text(
                                      _formatDuration(videoVal.duration),
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: TvPalette.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                VideoProgressIndicator(
                                  _videoController!,
                                  allowScrubbing: false,
                                  colors: const VideoProgressColors(
                                    playedColor: TvPalette.focusBorder,
                                    bufferedColor: Colors.white24,
                                    backgroundColor: Colors.white12,
                                  ),
                                ),
                                const SizedBox(height: 14),
                              ],
                              Wrap(
                                spacing: 10,
                                runSpacing: 8,
                                alignment: WrapAlignment.center,
                                children: [
                                  TvActionButton(
                                    label: 'Anterior',
                                    icon: Icons.skip_previous_rounded,
                                    focusNode: _prevBtnNode,
                                    compact: true,
                                    onPressed: _goPrevious,
                                  ),
                                  if (item.isVideo)
                                    TvActionButton(
                                      label: '-10s',
                                      icon: Icons.replay_10_rounded,
                                      focusNode: _seekBackNode,
                                      compact: true,
                                      onPressed: () => _seekRelative(const Duration(seconds: -10)),
                                    ),
                                  TvActionButton(
                                    label: _slideshowPlaying
                                        ? 'Pausar presentación'
                                        : 'Iniciar diapositivas',
                                    icon: _slideshowPlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    primary: true,
                                    autofocus: true,
                                    focusNode: _playPauseNode,
                                    compact: true,
                                    onPressed: _toggleSlideshow,
                                  ),
                                  if (item.isVideo)
                                    TvActionButton(
                                      label: '+10s',
                                      icon: Icons.forward_10_rounded,
                                      focusNode: _seekForwardNode,
                                      compact: true,
                                      onPressed: () => _seekRelative(const Duration(seconds: 10)),
                                    ),
                                  AnimatedBuilder(
                                    animation: _nextPulseController,
                                    builder: (ctx, child) {
                                      if (!_videoEnded || _playlist.length <= 1) {
                                        return child!;
                                      }
                                      final t = _nextPulseController.value;
                                      return Opacity(
                                        opacity: 0.65 + (0.35 * t),
                                        child: Transform.scale(
                                          scale: 1.0 + (0.06 * t),
                                          child: child,
                                        ),
                                      );
                                    },
                                    child: TvActionButton(
                                      label: 'Siguiente',
                                      icon: Icons.skip_next_rounded,
                                      primary: _videoEnded && _playlist.length > 1,
                                      focusNode: _nextBtnNode,
                                      compact: true,
                                      onPressed: _goNext,
                                    ),
                                  ),
                                  TvActionButton(
                                    label: '${_intervalSeconds}s',
                                    icon: Icons.timer_outlined,
                                    focusNode: _intervalBtnNode,
                                    compact: true,
                                    onPressed: _cycleInterval,
                                  ),
                                  TvActionButton(
                                    label: _shuffled ? 'Aleatorio: Sí' : 'Aleatorio: No',
                                    icon: Icons.shuffle_rounded,
                                    active: _shuffled,
                                    focusNode: _shuffleBtnNode,
                                    compact: true,
                                    onPressed: _toggleShuffle,
                                  ),
                                  if (item.isPhoto) ...[
                                    TvActionButton(
                                      label: 'Rotar',
                                      icon: Icons.rotate_right_rounded,
                                      active: _rotationQuarterTurns != 0,
                                      focusNode: _rotateBtnNode,
                                      compact: true,
                                      onPressed: _rotatePhoto,
                                    ),
                                    TvActionButton(
                                      label: _zoomed ? 'Zoom 1×' : 'Zoom 2×',
                                      icon: _zoomed
                                          ? Icons.zoom_out_rounded
                                          : Icons.zoom_in_rounded,
                                      active: _zoomed,
                                      focusNode: _zoomBtnNode,
                                      compact: true,
                                      onPressed: _toggleZoom,
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ),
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
    );
  }

  Widget _buildPhotoView(TvMediaItem item) {
    final drive = widget.state.driveService;
    if (!_headersLoaded || drive == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final fullUrl = drive.mediaContentUri(item.id).toString();
    final thumbUrl = item.highResThumbnailUrl;

    Widget content = Stack(
      fit: StackFit.expand,
      children: [
        if (thumbUrl != null)
          TvCachedThumbnail(
            fileId: item.id,
            url: thumbUrl,
            headers: _authHeaders,
            cache: widget.state.thumbnailCache,
            fit: BoxFit.contain,
            placeholder: const SizedBox.shrink(),
          ),
        Image.network(
          fullUrl,
          headers: _authHeaders,
          fit: BoxFit.contain,
          loadingBuilder: (ctx, child, progress) {
            if (progress == null) return child;
            return Stack(
              fit: StackFit.expand,
              children: [
                child,
                if (thumbUrl == null) const Center(child: CircularProgressIndicator()),
              ],
            );
          },
          errorBuilder: (_, _, _) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.photo_outlined,
                  color: TvPalette.textSecondary,
                  size: 72,
                ),
                const SizedBox(height: 12),
                Text(
                  item.name,
                  style: const TextStyle(color: TvPalette.textSecondary, fontSize: 18),
                ),
              ],
            ),
          ),
        ),
      ],
    );

    if (_rotationQuarterTurns != 0) {
      content = RotatedBox(quarterTurns: _rotationQuarterTurns, child: content);
    }

    if (_zoomed) {
      content = ClipRect(
        child: AnimatedScale(
          scale: 2.0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          child: content,
        ),
      );
    } else if (widget.state.kenBurnsEnabled) {
      content = ClipRect(
        child: TweenAnimationBuilder<double>(
          key: ValueKey('kb_${item.id}_$_currentIndex'),
          tween: Tween<double>(begin: 1.0, end: 1.08),
          duration: Duration(seconds: max(4, _intervalSeconds)),
          curve: Curves.easeInOut,
          builder: (_, scale, child) => Transform.scale(scale: scale, child: child),
          child: content,
        ),
      );
    }

    return Container(
      key: ValueKey('photo_${item.id}'),
      color: Colors.black,
      alignment: Alignment.center,
      child: content,
    );
  }

  Widget _buildVideoView(TvMediaItem item) {
    return Container(
      key: ValueKey('video_${item.id}'),
      color: Colors.black,
      alignment: Alignment.center,
      child: _videoError != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.videocam_off_rounded, color: TvPalette.danger, size: 64),
                const SizedBox(height: 14),
                Text(
                  _videoError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: TvPalette.textPrimary),
                ),
              ],
            )
          : (_videoLoading ||
                  _videoController == null ||
                  !_videoController!.value.isInitialized)
              ? const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 14),
                    Text(
                      'Cargando vídeo...',
                      style: TextStyle(color: TvPalette.textSecondary),
                    ),
                  ],
                )
              : AspectRatio(
                  aspectRatio: _videoController!.value.aspectRatio > 0
                      ? _videoController!.value.aspectRatio
                      : 16 / 9,
                  child: VideoPlayer(_videoController!),
                ),
    );
  }
}
