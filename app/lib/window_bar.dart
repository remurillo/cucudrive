import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const _channel = MethodChannel('cucu/window');
String? _last;

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

/// Pinta la barra de título de la ventana (GTK) con el color de la app.
void syncTitleBar(ThemeData t) {
  if (!Platform.isLinux) return;
  final s = t.colorScheme;
  final bg = _hex(s.surfaceContainerLowest);
  final fg = _hex(s.onSurface);
  final dark = t.brightness == Brightness.dark;
  final key = '$bg$fg$dark';
  if (key == _last) return;
  _last = key;
  _channel.invokeMethod('setTitleBar', {'bg': bg, 'fg': fg, 'dark': dark}).catchError((_) => null);
}

void setCloseToBackground(bool enabled) {
  if (!Platform.isLinux) return;
  _channel.invokeMethod('setCloseToBackground', enabled).catchError((_) => null);
}

void quitAppCompletely() {
  if (!Platform.isLinux) return;
  _channel.invokeMethod('quitApp').catchError((_) => null);
}

void requestWindowAttention() {
  if (!Platform.isLinux) return;
  _channel.invokeMethod('attention').catchError((_) => null);
}

enum TrayStatus { ok, syncing, error, paused }

String? _lastTrayStatus;
String? _lastTrayTooltip;

/// Actualiza el icono y tooltip en la bandeja del sistema de Ubuntu (GTK / AppIndicator).
void updateSystemTray({required TrayStatus status, required String tooltip}) {
  if (!Platform.isLinux) return;
  if (_lastTrayStatus == status.name && _lastTrayTooltip == tooltip) return;
  _lastTrayStatus = status.name;
  _lastTrayTooltip = tooltip;
  _channel.invokeMethod('setTrayStatus', {
    'status': status.name,
    'tooltip': tooltip,
  }).catchError((_) => null);
}

typedef WindowRestoredCallback = void Function();
WindowRestoredCallback? _windowRestoredCallback;

typedef DesktopActionCallback = void Function(String action, String payload);
DesktopActionCallback? _desktopActionCallback;

void setOnWindowRestored(WindowRestoredCallback? callback) {
  _windowRestoredCallback = callback;
}

void setOnDesktopActionRequested(DesktopActionCallback? callback) {
  _desktopActionCallback = callback;
}

({String action, String payload})? parseDesktopActionSpec(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  final idx = raw.indexOf(':');
  if (idx <= 0) return null;
  final action = raw.substring(0, idx).trim();
  if (action.isEmpty) return null;
  final payload = raw.substring(idx + 1).trim();
  return (action: action, payload: payload);
}

/// Si CucuDrive se inició desde Nautilus con una acción CLI (`--versions`, `--open-web`,
/// `--copy-link`, `--exclude-folder`, `--sync-now`), devuelve y limpia esa acción pendiente.
Future<({String action, String payload})?> consumePendingDesktopAction() async {
  if (!Platform.isLinux) return null;
  try {
    final res = await _channel.invokeMethod<dynamic>('consumePendingDesktopAction');
    if (res is String) {
      return parseDesktopActionSpec(res);
    }
  } catch (_) {}
  return null;
}

/// Copia texto al portapapeles de forma fiable en Linux incluso si la ventana está en segundo plano
/// (Wayland `wl-copy` / X11 `xclip` / `xsel` + `Clipboard.setData`).
Future<void> copyTextToDesktopClipboard(String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
  } catch (_) {}
  if (!Platform.isLinux || Platform.environment.containsKey('FLUTTER_TEST')) return;
  final isWayland = (Platform.environment['WAYLAND_DISPLAY']?.isNotEmpty ?? false);
  final candidates = isWayland
      ? const [
          ['wl-copy'],
          ['xclip', '-selection', 'clipboard'],
          ['xsel', '--clipboard', '--input'],
        ]
      : const [
          ['xclip', '-selection', 'clipboard'],
          ['xsel', '--clipboard', '--input'],
          ['wl-copy'],
        ];
  for (final cmd in candidates) {
    try {
      final proc = await Process.start(cmd.first, cmd.sublist(1));
      proc.stdin.write(text);
      await proc.stdin.close();
      final code = await proc.exitCode.timeout(const Duration(seconds: 2), onTimeout: () => 1);
      if (code == 0) return;
    } catch (_) {}
  }
}

/// Muestra una notificación de escritorio en Linux (best-effort vía `notify-send` / libnotify).
Future<void> sendDesktopNotification(
  String title,
  String body, {
  String urgency = 'normal',
}) async {
  if (!Platform.isLinux || Platform.environment.containsKey('FLUTTER_TEST')) return;
  try {
    await Process.run('notify-send', [
      '-a',
      'CucuDrive',
      '-i',
      'cucu-drive',
      '-u',
      urgency,
      title,
      body,
    ]);
  } catch (_) {}
}

void _forceFullVisualRepaint() {
  try {
    WidgetsBinding.instance.scheduleFrame();
    RendererBinding.instance.rootPipelineOwner.requestVisualUpdate();
    for (final rv in RendererBinding.instance.renderViews) {
      rv.markNeedsPaint();
    }
  } catch (_) {}
  _windowRestoredCallback?.call();
}

/// Registra el callback cuando el usuario pulsa "Sincronizar ahora" o "Salir" desde el menú
/// de la bandeja y cuando la ventana se restaura desde segundo plano para forzar el repintado inmediato.
void registerTraySyncHandler(
  void Function() onSyncRequested, {
  void Function()? onQuitRequested,
}) {
  if (!Platform.isLinux) return;
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'onTraySyncRequested') {
      onSyncRequested();
    } else if (call.method == 'onAppWillQuit') {
      onQuitRequested?.call();
    } else if (call.method == 'onWindowRestored') {
      _forceFullVisualRepaint();
      Future.delayed(const Duration(milliseconds: 50), _forceFullVisualRepaint);
      Future.delayed(const Duration(milliseconds: 150), _forceFullVisualRepaint);
    } else if (call.method == 'onDesktopActionRequested') {
      final parsed = parseDesktopActionSpec(call.arguments as String?);
      if (parsed != null) {
        _desktopActionCallback?.call(parsed.action, parsed.payload);
      }
    }
    return null;
  });
}
