import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../tv_state.dart';
import '../tv_theme.dart';

enum TvPinMode {
  unlock,
  verify,
  create,
}

/// Pantalla de código PIN de 4 dígitos optimizada para mando de Android TV.
class TvPinScreen extends StatefulWidget {
  const TvPinScreen({
    super.key,
    required this.mode,
    required this.title,
    this.subtitle,
    this.onVerifyPin,
    this.onPinCreated,
    this.onCancel,
    this.allowCancel = false,
    this.cancelLabel = 'Cancelar',
  });

  final TvPinMode mode;
  final String title;
  final String? subtitle;
  final bool Function(String pin)? onVerifyPin;
  final Future<void> Function(String pin)? onPinCreated;
  final VoidCallback? onCancel;
  final bool allowCancel;
  final String cancelLabel;

  @override
  State<TvPinScreen> createState() => _TvPinScreenState();
}

class _TvPinScreenState extends State<TvPinScreen> {
  String _entered = '';
  String? _firstStepPin;
  String? _error;
  bool _saving = false;
  final FocusNode _firstDigitNode = FocusNode();

  @override
  void initState() {
    super.initState();
    TvRemoteBridge.pushInterceptor(_handleRemoteAction);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_firstDigitNode.hasFocus) {
        _firstDigitNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    TvRemoteBridge.popInterceptor(_handleRemoteAction);
    _firstDigitNode.dispose();
    super.dispose();
  }

  bool _handleRemoteAction(String action) {
    if (action.startsWith('digit_') && action.length == 7) {
      _appendDigit(action.substring(6));
      return true;
    }
    if (action == 'backspace') {
      _backspace();
      return true;
    }
    return false;
  }

  void _appendDigit(String digit) {
    if (_saving || _entered.length >= 4) return;
    setState(() {
      _entered += digit;
      _error = null;
    });
    if (_entered.length == 4) {
      _submitCurrent();
    }
  }

  void _backspace() {
    if (_saving || _entered.isEmpty) return;
    setState(() {
      _entered = _entered.substring(0, _entered.length - 1);
      _error = null;
    });
  }

  void _clear() {
    if (_saving) return;
    setState(() {
      _entered = '';
      _error = null;
    });
  }

  Future<void> _submitCurrent() async {
    if (_entered.length != 4) return;

    if (widget.mode == TvPinMode.create) {
      if (_firstStepPin == null) {
        setState(() {
          _firstStepPin = _entered;
          _entered = '';
          _error = null;
        });
        return;
      }
      if (_firstStepPin != _entered) {
        setState(() {
          _firstStepPin = null;
          _entered = '';
          _error = 'Los códigos PIN no coinciden. Vuelve a introducirlo.';
        });
        return;
      }
      setState(() => _saving = true);
      try {
        await widget.onPinCreated?.call(_entered);
      } finally {
        if (mounted) setState(() => _saving = false);
      }
      return;
    }

    final ok = widget.onVerifyPin?.call(_entered) ?? false;
    if (!ok && mounted) {
      setState(() {
        _entered = '';
        _error = 'Código PIN incorrecto. Inténtalo de nuevo.';
      });
    }
  }

  KeyEventResult _handleHardwareNumberKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final digitMap = <LogicalKeyboardKey, String>{
      LogicalKeyboardKey.digit0: '0',
      LogicalKeyboardKey.numpad0: '0',
      LogicalKeyboardKey.digit1: '1',
      LogicalKeyboardKey.numpad1: '1',
      LogicalKeyboardKey.digit2: '2',
      LogicalKeyboardKey.numpad2: '2',
      LogicalKeyboardKey.digit3: '3',
      LogicalKeyboardKey.numpad3: '3',
      LogicalKeyboardKey.digit4: '4',
      LogicalKeyboardKey.numpad4: '4',
      LogicalKeyboardKey.digit5: '5',
      LogicalKeyboardKey.numpad5: '5',
      LogicalKeyboardKey.digit6: '6',
      LogicalKeyboardKey.numpad6: '6',
      LogicalKeyboardKey.digit7: '7',
      LogicalKeyboardKey.numpad7: '7',
      LogicalKeyboardKey.digit8: '8',
      LogicalKeyboardKey.numpad8: '8',
      LogicalKeyboardKey.digit9: '9',
      LogicalKeyboardKey.numpad9: '9',
    };
    final d = digitMap[key];
    if (d != null) {
      _appendDigit(d);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace || key == LogicalKeyboardKey.delete) {
      _backspace();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.goBack) {
      if (widget.allowCancel) {
        widget.onCancel?.call();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final isConfirmStep = widget.mode == TvPinMode.create && _firstStepPin != null;
    final effectiveTitle = isConfirmStep ? 'Confirma tu PIN de 4 dígitos' : widget.title;
    final effectiveSubtitle = isConfirmStep
        ? 'Introduce el mismo código una segunda vez para guardarlo.'
        : (widget.subtitle ??
            'Usa las flechas del mando o los números para introducir el PIN.');

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _handleHardwareNumberKey,
      child: Scaffold(
        backgroundColor: TvPalette.background,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 860),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // Columna izquierda: estado, puntos del PIN y mensajes
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(right: 36),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 52,
                                  height: 52,
                                  decoration: BoxDecoration(
                                    color: TvPalette.primary.withValues(alpha: 0.18),
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: TvPalette.primary.withValues(alpha: 0.5),
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.lock_rounded,
                                    color: TvPalette.focusBorder,
                                    size: 28,
                                  ),
                                ),
                                const SizedBox(width: 14),
                                const Text(
                                  'CucuDrive',
                                  style: TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                    color: TvPalette.textPrimary,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 24),
                            Text(
                              effectiveTitle,
                              style: Theme.of(context).textTheme.headlineLarge,
                            ),
                            const SizedBox(height: 10),
                            Text(
                              effectiveSubtitle,
                              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                                    color: TvPalette.textSecondary,
                                  ),
                            ),
                            const SizedBox(height: 28),
                            // Indicadores de los 4 dígitos
                            Row(
                              children: List.generate(4, (i) {
                                final filled = i < _entered.length;
                                return AnimatedContainer(
                                  duration: const Duration(milliseconds: 140),
                                  width: 56,
                                  height: 64,
                                  margin: const EdgeInsets.only(right: 14),
                                  decoration: BoxDecoration(
                                    color: filled
                                        ? TvPalette.primary.withValues(alpha: 0.25)
                                        : TvPalette.surface,
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: _error != null
                                          ? TvPalette.danger
                                          : (filled
                                              ? TvPalette.focusBorder
                                              : TvPalette.border),
                                      width: 2,
                                    ),
                                  ),
                                  alignment: Alignment.center,
                                  child: filled
                                      ? Container(
                                          width: 16,
                                          height: 16,
                                          decoration: const BoxDecoration(
                                            color: TvPalette.textPrimary,
                                            shape: BoxShape.circle,
                                          ),
                                        )
                                      : null,
                                );
                              }),
                            ),
                            const SizedBox(height: 18),
                            SizedBox(
                              height: 44,
                              child: _error != null
                                  ? Row(
                                      children: [
                                        const Icon(
                                          Icons.error_outline_rounded,
                                          color: TvPalette.danger,
                                          size: 20,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            _error!,
                                            style: const TextStyle(
                                              color: TvPalette.danger,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ],
                                    )
                                  : (_saving
                                      ? const Row(
                                          children: [
                                            SizedBox(
                                              width: 18,
                                              height: 18,
                                              child: CircularProgressIndicator(strokeWidth: 2),
                                            ),
                                            SizedBox(width: 10),
                                            Text('Guardando PIN...'),
                                          ],
                                        )
                                      : const SizedBox.shrink()),
                            ),
                            if (widget.allowCancel) ...[
                              const SizedBox(height: 12),
                              TvActionButton(
                                label: widget.cancelLabel,
                                icon: Icons.arrow_back_rounded,
                                onPressed: widget.onCancel,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    // Columna derecha: teclado numérico grande para mando TV
                    SizedBox(
                      width: 320,
                      child: FocusTraversalGroup(
                        policy: OrderedTraversalPolicy(),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildRow(['1', '2', '3'], autofocusFirst: true),
                            const SizedBox(height: 12),
                            _buildRow(['4', '5', '6']),
                            const SizedBox(height: 12),
                            _buildRow(['7', '8', '9']),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                Expanded(
                                  child: _PinKeyButton(
                                    label: 'Limpiar',
                                    icon: Icons.clear_all_rounded,
                                    onPressed: _clear,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: _PinKeyButton(
                                    label: '0',
                                    isDigit: true,
                                    onPressed: () => _appendDigit('0'),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: _PinKeyButton(
                                    label: 'Borrar',
                                    icon: Icons.backspace_outlined,
                                    onPressed: _backspace,
                                  ),
                                ),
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
          ),
        ),
      ),
    );
  }

  Widget _buildRow(List<String> digits, {bool autofocusFirst = false}) {
    return Row(
      children: [
        for (int i = 0; i < digits.length; i++) ...[
          if (i > 0) const SizedBox(width: 12),
          Expanded(
            child: _PinKeyButton(
              label: digits[i],
              isDigit: true,
              autofocus: autofocusFirst && i == 0,
              focusNode: autofocusFirst && i == 0 ? _firstDigitNode : null,
              onPressed: () => _appendDigit(digits[i]),
            ),
          ),
        ],
      ],
    );
  }
}

class _PinKeyButton extends StatelessWidget {
  const _PinKeyButton({
    required this.label,
    required this.onPressed,
    this.icon,
    this.isDigit = false,
    this.autofocus = false,
    this.focusNode,
  });

  final String label;
  final VoidCallback onPressed;
  final IconData? icon;
  final bool isDigit;
  final bool autofocus;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 70,
      child: TvFocusableCard(
        autofocus: autofocus,
        focusNode: focusNode,
        onPressed: onPressed,
        borderRadius: 14,
        scaleOnFocus: 1.07,
        child: Center(
          child: isDigit
              ? Text(
                  label,
                  style: const TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w700,
                    color: TvPalette.textPrimary,
                  ),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (icon != null)
                      Icon(icon, size: 22, color: TvPalette.textSecondary),
                    const SizedBox(height: 2),
                    Text(
                      label,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: TvPalette.textSecondary,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

/// Pantalla dedicada tras vincular la TV por primera vez para ofrecer la creación opcional del PIN.
/// Al ser una pantalla de primer nivel (y no un AlertDialog sobre TvPairingScreen), el foco D-Pad
/// queda garantizado y nunca se pierde al cambiar de estado.
class TvPinOfferScreen extends StatefulWidget {
  const TvPinOfferScreen({super.key, required this.state});

  final TvAppState state;

  @override
  State<TvPinOfferScreen> createState() => _TvPinOfferScreenState();
}

class _TvPinOfferScreenState extends State<TvPinOfferScreen> {
  final FocusNode _createBtnNode = FocusNode();
  bool _creatingPin = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_creatingPin) {
        _createBtnNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _createBtnNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_creatingPin) {
      return TvPinScreen(
        mode: TvPinMode.create,
        title: 'Crea un PIN de 4 dígitos',
        subtitle: 'Este código se pedirá al abrir CucuDrive o al entrar en Ajustes.',
        allowCancel: true,
        cancelLabel: 'Omitir por ahora',
        onCancel: () => widget.state.dismissOptionalPinSetup(),
        onPinCreated: (pin) async {
          await widget.state.setPin(pin);
        },
      );
    }

    return Scaffold(
      backgroundColor: TvPalette.background,
      body: SafeArea(
        child: Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 740),
            margin: const EdgeInsets.all(24),
            padding: const EdgeInsets.all(32),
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
                        color: TvPalette.success.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: TvPalette.success.withValues(alpha: 0.5)),
                      ),
                      child: const Icon(
                        Icons.check_circle_rounded,
                        color: TvPalette.success,
                        size: 32,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '¡Televisión vinculada!',
                            style: TextStyle(
                              fontSize: 26,
                              fontWeight: FontWeight.w800,
                              color: TvPalette.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            widget.state.accountEmail,
                            style: const TextStyle(
                              fontSize: 15,
                              color: TvPalette.focusBorder,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                const Text(
                  '¿Quieres proteger CucuDrive con un PIN de 4 dígitos?',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: TvPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Como esta tele puede usarla cualquiera en el salón, puedes activar un código numérico de 4 dígitos. También podrás activarlo o cambiarlo más tarde desde Ajustes.',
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
                        label: 'Ahora no',
                        icon: Icons.arrow_forward_rounded,
                        onPressed: () => widget.state.dismissOptionalPinSetup(),
                      ),
                      TvActionButton(
                        label: 'Crear PIN de 4 dígitos',
                        icon: Icons.pin_rounded,
                        primary: true,
                        autofocus: true,
                        focusNode: _createBtnNode,
                        onPressed: () => setState(() => _creatingPin = true),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
