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

void setOnWindowRestored(WindowRestoredCallback? callback) {
  _windowRestoredCallback = callback;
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
    }
    return null;
  });
}
