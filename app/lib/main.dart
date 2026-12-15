// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 Robert Eduardo Murillo Orellana

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show LicenseEntryWithLineBreaks, LicenseRegistry;
// ignore: deprecated_member_use
import 'package:flutter/material.dart' as fm show DefaultMaterialLocalizations;
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'i18n.dart';
import 'screens/home.dart';
import 'sync_engine.dart';
import 'theme.dart';
import 'update.dart';
import 'window_bar.dart';

/// Resuelve el directorio de datos local en Linux (`~/.local/share/cucudrive`, o bajo
/// `$XDG_DATA_HOME` si está definido) y lo crea si todavía no existe.
Future<Directory> resolveLinuxSupportDir({String? xdgDataHome, String? homeDir}) async {
  final home = homeDir ?? Platform.environment['HOME'] ?? '.';
  final dataBase = (xdgDataHome != null && xdgDataHome.trim().isNotEmpty)
      ? xdgDataHome.trim()
      : ((Platform.environment['XDG_DATA_HOME']?.trim().isNotEmpty ?? false)
          ? Platform.environment['XDG_DATA_HOME']!.trim()
          : p.join(home, '.local', 'share'));

  final target = Directory(p.join(dataBase, 'cucudrive'));
  if (!target.existsSync()) {
    await target.create(recursive: true);
  }
  return target;
}

void _registerThirdPartySystemLicenses() {
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      ['cucudrive-nautilus (GNOME Files / Nautilus extension)'],
      'SPDX-License-Identifier: GPL-2.0-or-later\n\n'
      'Copyright (C) 2026 CucuSoftware (cucusoftware.com / cucudrive.com)\n\n'
      'The optional standalone Python extension installed at '
      '/usr/share/nautilus-python/extensions/cucudrive-nautilus.py integrates with '
      'GNOME Files (Nautilus) via nautilus-python to display sync status emblems '
      'on files and folders by reading a local JSON state file.\n\n'
      'This standalone extension is free software; you can redistribute it and/or '
      'modify it under the terms of the GNU General Public License as published by '
      'the Free Software Foundation; either version 2 of the License, or (at your '
      'option) any later version.\n\n'
      'This program is distributed in the hope that it will be useful, but WITHOUT '
      'ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or '
      'FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for '
      'more details: https://www.gnu.org/licenses/old-licenses/gpl-2.0.html',
    );
    yield const LicenseEntryWithLineBreaks(
      ['GNOME Nautilus / nautilus-python'],
      'SPDX-License-Identifier: GPL-2.0-or-later\n\n'
      'Optional runtime integration on Linux desktops (Debian, Ubuntu, Fedora) via '
      'python3-nautilus / nautilus-python.\n'
      'Project: https://gitlab.gnome.org/GNOME/nautilus-python',
    );
    yield const LicenseEntryWithLineBreaks(
      ['GLib / GIO'],
      'SPDX-License-Identifier: LGPL-2.1-or-later\n\n'
      'CucuDrive invokes the system `gio` utility on Linux to apply and clear '
      'custom folder icons (metadata::custom-icon) for the synced folder.\n'
      'Project: https://gitlab.gnome.org/GNOME/glib',
    );
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _registerThirdPartySystemLicenses();
  try {
    final supportDir = Platform.isLinux
        ? await resolveLinuxSupportDir()
        : await getApplicationSupportDirectory();
    final Directory defaultSyncDir;
    if (Platform.isAndroid) {
      defaultSyncDir = Directory('/storage/emulated/0/DCIM/Camera');
    } else {
      final home = Platform.environment['HOME'] ?? supportDir.path;
      defaultSyncDir = Directory(
        Platform.environment['CUCU_DRIVE_DIR'] ?? p.join(home, 'CucuDrive'),
      );
    }

    final state = AppState(
      supportDir: supportDir,
      defaultSyncDir: defaultSyncDir,
    );
    await state.init();

    // Captura global de errores no controlados en UI y zona raíz para diagnóstico
    final prevFlutterOnError = FlutterError.onError;
    FlutterError.onError = (FlutterErrorDetails details) {
      state.logExternal('[FLUTTER ERROR] ${details.exceptionAsString()}');
      prevFlutterOnError?.call(details);
    };
    ui.PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
      final topLines = stack.toString().split('\n').take(6).join(' | ');
      state.logExternal('[DART ERROR] $error :: $topLines');
      return false;
    };
    appUpdater = Updater(
      supportDir: supportDir,
      downloadDir: Directory(p.join((await getTemporaryDirectory()).path, 'actualizacion')),
    )..start();

    final shot = Platform.environment['CUCU_SCREENSHOT'];
    if (shot != null && shot.isNotEmpty) {
      runApp(
        RepaintBoundary(
          key: _shotKey,
          child: CucuDriveApp(state: state),
        ),
      );
      _screenshotAndExit(shot);
    } else {
      runApp(CucuDriveApp(state: state));
    }
  } catch (e) {
    runApp(_StartupError(error: '$e'));
  }
}

final _shotKey = GlobalKey();

Future<void> _screenshotAndExit(String path) async {
  await Future<void>.delayed(const Duration(seconds: 4));
  final boundary = _shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  await File(path).writeAsBytes(png!.buffer.asUint8List());
  exit(0);
}

class CucuDriveApp extends StatelessWidget {
  const CucuDriveApp({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([state, CucuI18n.instance]),
      builder: (context, _) {
        final (light, dark, mode) = buildThemes(state.theme, state.accent);
        final effectiveDark =
            mode == ThemeMode.dark ||
            (mode == ThemeMode.system &&
                WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark);
        syncTitleBar(effectiveDark ? dark : light);
        return MaterialApp(
          title: 'CucuDrive',
          debugShowCheckedModeBanner: false,
          theme: light,
          darkTheme: dark,
          themeMode: mode,
          localizationsDelegates: const [fm.DefaultMaterialLocalizations.delegate],
          home: HomeScreen(state: state),
        );
      },
    );
  }
}

class _StartupError extends StatelessWidget {
  const _StartupError({required this.error});
  final String error;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: cucuTheme(Brightness.dark),
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              'No se pudo iniciar CucuDrive:\n\n$error',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ),
    );
  }
}
