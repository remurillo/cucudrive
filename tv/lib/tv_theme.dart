import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

class TvPalette {
  static const Color background = Color(0xFF0A0F1D);
  static const Color surface = Color(0xFF131C31);
  static const Color surfaceElevated = Color(0xFF1C2947);
  static const Color border = Color(0xFF263659);
  static const Color primary = Color(0xFF3B82F6);
  static const Color focusBorder = Color(0xFF60A5FA);
  static const Color folderAmber = Color(0xFFF59E0B);
  static const Color success = Color(0xFF10B981);
  static const Color danger = Color(0xFFEF4444);
  static const Color textPrimary = Color(0xFFF8FAFC);
  static const Color textSecondary = Color(0xFF94A3B8);
}

ThemeData buildTvTheme() {
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    scaffoldBackgroundColor: TvPalette.background,
    colorScheme: const ColorScheme.dark(
      primary: TvPalette.primary,
      secondary: TvPalette.focusBorder,
      surface: TvPalette.surface,
      error: TvPalette.danger,
    ),
    textTheme: const TextTheme(
      headlineLarge: TextStyle(
        fontSize: 32,
        fontWeight: FontWeight.w700,
        color: TvPalette.textPrimary,
        letterSpacing: -0.3,
      ),
      headlineMedium: TextStyle(
        fontSize: 24,
        fontWeight: FontWeight.w700,
        color: TvPalette.textPrimary,
      ),
      titleLarge: TextStyle(
        fontSize: 20,
        fontWeight: FontWeight.w600,
        color: TvPalette.textPrimary,
      ),
      titleMedium: TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: TvPalette.textPrimary,
      ),
      bodyLarge: TextStyle(
        fontSize: 16,
        color: TvPalette.textPrimary,
      ),
      bodyMedium: TextStyle(
        fontSize: 14,
        color: TvPalette.textSecondary,
      ),
    ),
  );
}

/// Comprueba si la tecla pulsada corresponde al botón OK / Seleccionar de un mando Android TV.
bool isTvConfirmKey(LogicalKeyboardKey key) {
  return key == LogicalKeyboardKey.select ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.gameButtonA ||
      key == LogicalKeyboardKey.space;
}

/// Mapa global de atajos D-Pad para MaterialApp en Android TV / escritorio.
final Map<ShortcutActivator, Intent> kTvAppShortcuts = {
  ...WidgetsApp.defaultShortcuts,
  const SingleActivator(LogicalKeyboardKey.select): const ActivateIntent(),
  const SingleActivator(LogicalKeyboardKey.enter): const ActivateIntent(),
  const SingleActivator(LogicalKeyboardKey.numpadEnter): const ActivateIntent(),
  const SingleActivator(LogicalKeyboardKey.gameButtonA): const ActivateIntent(),
  const SingleActivator(LogicalKeyboardKey.arrowUp):
      const DirectionalFocusIntent(TraversalDirection.up),
  const SingleActivator(LogicalKeyboardKey.arrowDown):
      const DirectionalFocusIntent(TraversalDirection.down),
  const SingleActivator(LogicalKeyboardKey.arrowLeft):
      const DirectionalFocusIntent(TraversalDirection.left),
  const SingleActivator(LogicalKeyboardKey.arrowRight):
      const DirectionalFocusIntent(TraversalDirection.right),
};

typedef TvRemoteInterceptor = bool Function(String action);

/// Puente directo entre `MainActivity.dispatchKeyEvent` (Android TV nativo) y el árbol
/// de foco de Flutter. Garantiza respuesta inmediata del mando D-Pad en cualquier Android TV
/// independientemente del foco nativo de `FlutterView` o del mapa de teclas del fabricante.
class TvRemoteBridge {
  static const MethodChannel _channel = MethodChannel('com.cucudrive.tv/remote');
  static bool _initialized = false;

  static final Map<FocusNode, VoidCallback> _cardActions = {};
  static final List<FocusNode> _registeredOrder = [];
  static final List<TvRemoteInterceptor> _interceptors = [];

  static void ensureInitialized() {
    if (_initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'key' && call.arguments is String) {
        handleAction(call.arguments as String);
      }
    });
  }

  static void registerCard(FocusNode node, VoidCallback? onPressed) {
    if (onPressed == null) {
      unregisterCard(node);
      return;
    }
    _cardActions[node] = onPressed;
    if (!_registeredOrder.contains(node)) {
      _registeredOrder.add(node);
    }
  }

  static void unregisterCard(FocusNode node) {
    _cardActions.remove(node);
    _registeredOrder.remove(node);
  }

  static void pushInterceptor(TvRemoteInterceptor interceptor) {
    _interceptors.add(interceptor);
  }

  static void popInterceptor(TvRemoteInterceptor interceptor) {
    _interceptors.remove(interceptor);
  }

  static FocusNode? _findFallbackFocusableNode() {
    final activeScope = FocusManager.instance.primaryFocus?.enclosingScope;
    // Preferir nodos del FocusScope activo (ej. diálogo o ruta superior visible).
    if (activeScope != null) {
      for (final node in _registeredOrder) {
        if (node.canRequestFocus &&
            node.context != null &&
            node.enclosingScope == activeScope) {
          return node;
        }
      }
    }
    // Si no hay coincidencia exacta de scope, tomar el último nodo interactivo montado.
    for (int i = _registeredOrder.length - 1; i >= 0; i--) {
      final node = _registeredOrder[i];
      if (node.canRequestFocus && node.context != null) {
        return node;
      }
    }
    return null;
  }

  static void handleAction(String action) {
    // 1) Dar prioridad a interceptores activos (ej. visor de fotos/vídeos o teclado numérico PIN).
    for (int i = _interceptors.length - 1; i >= 0; i--) {
      if (_interceptors[i](action)) return;
    }

    final primary = FocusManager.instance.primaryFocus;
    final hasCardFocus = primary != null && _cardActions.containsKey(primary);

    // 2) Si ningún botón/tarjeta tiene foco aún, recuperar foco automáticamente en el primero.
    if (!hasCardFocus) {
      final fallback = _findFallbackFocusableNode();
      fallback?.requestFocus();
      return;
    }

    // 3) Activar la tarjeta/botón actualmente enfocado al pulsar OK / Select / Enter.
    if (action == 'select') {
      _cardActions[primary]?.call();
      return;
    }

    // 4) Navegación direccional 2D con respaldo secuencial para no quedarse bloqueado en bordes.
    switch (action) {
      case 'up':
        if (!primary.focusInDirection(TraversalDirection.up)) {
          primary.previousFocus();
        }
      case 'down':
        if (!primary.focusInDirection(TraversalDirection.down)) {
          primary.nextFocus();
        }
      case 'left':
        if (!primary.focusInDirection(TraversalDirection.left)) {
          primary.previousFocus();
        }
      case 'right':
        if (!primary.focusInDirection(TraversalDirection.right)) {
          primary.nextFocus();
        }
    }
  }
}

/// Contenedor navegable con mando Android TV (D-Pad): borde luminoso siempre visible
/// al tener foco real, ligero zoom, activación directa con OK/Select/Enter
/// y desplazamiento automático para mantener visible el elemento enfocado.
class TvFocusableCard extends StatefulWidget {
  const TvFocusableCard({
    super.key,
    required this.child,
    this.onPressed,
    this.autofocus = false,
    this.focusNode,
    this.borderRadius = 16,
    this.color = TvPalette.surface,
    this.focusedColor = TvPalette.surfaceElevated,
    this.padding = EdgeInsets.zero,
    this.scaleOnFocus = 1.04,
    this.onFocusChange,
  });

  final Widget child;
  final VoidCallback? onPressed;
  final bool autofocus;
  final FocusNode? focusNode;
  final double borderRadius;
  final Color color;
  final Color focusedColor;
  final EdgeInsetsGeometry padding;
  final double scaleOnFocus;
  final ValueChanged<bool>? onFocusChange;

  @override
  State<TvFocusableCard> createState() => _TvFocusableCardState();
}

class _TvFocusableCardState extends State<TvFocusableCard> {
  FocusNode? _ownedNode;
  bool _focused = false;
  bool _hovered = false;

  FocusNode get _effectiveNode => widget.focusNode ?? (_ownedNode ??= FocusNode());

  @override
  void initState() {
    super.initState();
    TvRemoteBridge.registerCard(_effectiveNode, widget.onPressed);
    _focused = _effectiveNode.hasFocus;
  }

  @override
  void didUpdateWidget(covariant TvFocusableCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode && oldWidget.focusNode != null) {
      TvRemoteBridge.unregisterCard(oldWidget.focusNode!);
    }
    TvRemoteBridge.registerCard(_effectiveNode, widget.onPressed);
  }

  @override
  void dispose() {
    TvRemoteBridge.unregisterCard(_effectiveNode);
    _ownedNode?.dispose();
    super.dispose();
  }

  void _handleFocus(bool hasFocus) {
    if (_focused != hasFocus) {
      setState(() => _focused = hasFocus);
    }
    widget.onFocusChange?.call(hasFocus);
    if (hasFocus && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _focused) {
          try {
            Scrollable.ensureVisible(
              context,
              alignment: 0.35,
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
            );
          } catch (_) {}
        }
      });
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (widget.onPressed == null) return KeyEventResult.ignored;
    if (event is KeyDownEvent && isTvConfirmKey(event.logicalKey)) {
      widget.onPressed!.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final active = _focused || _hovered;
    return AnimatedScale(
      scale: _focused ? widget.scaleOnFocus : 1.0,
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOutCubic,
      child: Focus(
        focusNode: _effectiveNode,
        autofocus: widget.autofocus,
        canRequestFocus: widget.onPressed != null,
        onFocusChange: _handleFocus,
        onKeyEvent: _handleKeyEvent,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            onTap: () {
              if (widget.onPressed != null) {
                _effectiveNode.requestFocus();
                widget.onPressed!.call();
              }
            },
            behavior: HitTestBehavior.opaque,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 140),
              padding: widget.padding,
              decoration: BoxDecoration(
                color: active ? widget.focusedColor : widget.color,
                borderRadius: BorderRadius.circular(widget.borderRadius),
                border: Border.all(
                  color: _focused
                      ? TvPalette.focusBorder
                      : (_hovered
                          ? TvPalette.primary.withValues(alpha: 0.65)
                          : TvPalette.border),
                  width: _focused ? 3.5 : 1.2,
                ),
                boxShadow: _focused
                    ? [
                        BoxShadow(
                          color: TvPalette.focusBorder.withValues(alpha: 0.55),
                          blurRadius: 20,
                          spreadRadius: 2,
                        ),
                      ]
                    : const [],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(widget.borderRadius - 2),
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Botón estilizado para barras y acciones del mando de TV.
class TvActionButton extends StatelessWidget {
  const TvActionButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.primary = false,
    this.active = false,
    this.danger = false,
    this.autofocus = false,
    this.focusNode,
    this.compact = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool primary;
  final bool active;
  final bool danger;
  final bool autofocus;
  final FocusNode? focusNode;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final Color bg;
    final Color focusedBg;
    if (danger) {
      bg = TvPalette.danger.withValues(alpha: 0.22);
      focusedBg = TvPalette.danger;
    } else if (primary) {
      bg = TvPalette.primary;
      focusedBg = const Color(0xFF2563EB);
    } else if (active) {
      bg = TvPalette.primary.withValues(alpha: 0.28);
      focusedBg = TvPalette.primary;
    } else {
      bg = TvPalette.surface;
      focusedBg = TvPalette.surfaceElevated;
    }

    return TvFocusableCard(
      onPressed: onPressed,
      autofocus: autofocus,
      focusNode: focusNode,
      borderRadius: 12,
      color: bg,
      focusedColor: focusedBg,
      scaleOnFocus: 1.06,
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 14 : 18,
        vertical: compact ? 10 : 12,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: compact ? 18 : 20, color: TvPalette.textPrimary),
            if (label.isNotEmpty) const SizedBox(width: 8),
          ],
          if (label.isNotEmpty)
            Text(
              label,
              style: TextStyle(
                fontSize: compact ? 14 : 15,
                fontWeight: FontWeight.w600,
                color: TvPalette.textPrimary,
              ),
            ),
        ],
      ),
    );
  }
}
