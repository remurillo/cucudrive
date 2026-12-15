// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 Robert Eduardo Murillo Orellana

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'screens/tv_home_screen.dart';
import 'screens/tv_library_picker_screen.dart';
import 'screens/tv_pairing_screen.dart';
import 'screens/tv_pin_screen.dart';
import 'tv_state.dart';
import 'tv_theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // En Android TV el foco tradicional por mando (D-Pad) debe estar SIEMPRE activo
  // para que el borde de selección sea visible desde el primer fotograma.
  FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
  TvRemoteBridge.ensureInitialized();
  SystemChrome.setPreferredOrientations(const [
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  runApp(const CucuDriveTvApp());
}

class CucuDriveTvApp extends StatefulWidget {
  const CucuDriveTvApp({super.key, this.stateOverride});

  final TvAppState? stateOverride;

  @override
  State<CucuDriveTvApp> createState() => _CucuDriveTvAppState();
}

class _CucuDriveTvAppState extends State<CucuDriveTvApp> with WidgetsBindingObserver {
  late final TvAppState _state;
  late final bool _ownsState;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    TvRemoteBridge.ensureInitialized();
    WidgetsBinding.instance.addObserver(this);
    if (widget.stateOverride != null) {
      _state = widget.stateOverride!;
      _ownsState = false;
    } else {
      _state = TvAppState();
      _ownsState = true;
      _state.init();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _state.handleAppResumed();
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      _state.touchActivity();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_ownsState) {
      _state.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CucuDrive',
      debugShowCheckedModeBanner: false,
      theme: buildTvTheme(),
      shortcuts: kTvAppShortcuts,
      home: ListenableBuilder(
        listenable: _state,
        builder: (context, _) {
          if (!_state.initialized) {
            return const Scaffold(
              backgroundColor: TvPalette.background,
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text(
                      'Iniciando CucuDrive...',
                      style: TextStyle(color: TvPalette.textSecondary, fontSize: 16),
                    ),
                  ],
                ),
              ),
            );
          }

          if (!_state.isLinked) {
            return TvPairingScreen(state: _state);
          }

          if (_state.pendingOptionalPinSetup) {
            return TvPinOfferScreen(state: _state);
          }

          if (_state.isLocked) {
            return TvPinScreen(
              mode: TvPinMode.unlock,
              title: 'Introduce tu PIN de 4 dígitos',
              subtitle: 'CucuDrive está protegido con código PIN.',
              onVerifyPin: _state.verifyAndUnlockPin,
            );
          }

          if (_state.needsLibrarySetup) {
            return TvLibrarySetupScreen(state: _state);
          }

          return TvHomeScreen(state: _state);
        },
      ),
    );
  }
}
