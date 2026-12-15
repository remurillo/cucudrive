import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../drive_client.dart';
import '../i18n.dart';
import '../models.dart';
import '../sync_engine.dart';
import '../widgets.dart';
import 'qr_pairing.dart';
import 'settings_screen.dart';

enum _OnboardingPath {
  cloudCredentials,
  otherDevice,
}

class OAuthScreen extends StatefulWidget {
  const OAuthScreen({
    super.key,
    required this.state,
    this.embedded = false,
    this.onOpenSync,
    this.onOpenBackups,
  });
  final AppState state;
  final bool embedded;
  final VoidCallback? onOpenSync;
  final VoidCallback? onOpenBackups;

  @override
  State<OAuthScreen> createState() => _OAuthScreenState();
}

class _OAuthScreenState extends State<OAuthScreen> {
  late final TextEditingController _clientIdCtrl;
  late final TextEditingController _clientSecretCtrl;
  late final TextEditingController _remoteFolderCtrl;
  late final TextEditingController _sessionKeyCtrl;
  late final TextEditingController _deviceFolderCtrl;
  bool _deviceFolderTouched = false;
  bool _busy = false;
  bool _showAdvanced = false;
  bool _showManualCredsInOnboarding = false;
  bool _showStep2OtherDevice = false;
  bool _showStep2ChangeCreds = false;
  _OnboardingPath _onboardingPath = _OnboardingPath.cloudCredentials;
  bool _startSyncOnConnect = false;
  String? _feedback;
  bool _isError = false;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    _clientIdCtrl = TextEditingController(text: s.oauthConfig.clientId);
    _clientSecretCtrl = TextEditingController(text: s.oauthConfig.clientSecret);
    _remoteFolderCtrl = TextEditingController(text: s.remoteRootFolderName);
    _sessionKeyCtrl = TextEditingController();
    _deviceFolderCtrl = TextEditingController(text: s.androidDeviceFolderName);
  }

  @override
  void dispose() {
    _clientIdCtrl.dispose();
    _clientSecretCtrl.dispose();
    _remoteFolderCtrl.dispose();
    _sessionKeyCtrl.dispose();
    _deviceFolderCtrl.dispose();
    super.dispose();
  }

  void _selectAndroidDeviceFolder(String value) {
    _deviceFolderTouched = true;
    final clean = AppState.sanitizeAndroidDeviceFolderName(value);
    _deviceFolderCtrl.value = TextEditingValue(
      text: clean,
      selection: TextSelection.collapsed(offset: clean.length),
    );
    s.setAndroidDeviceFolderName(clean);
  }

  Future<void> _copySessionKey() async {
    try {
      final code = s.exportSessionBundleCode();
      await Clipboard.setData(ClipboardData(text: code));
      setState(() {
        _feedback =
            'Clave de sesión copiada al portapapeles. Pégala en el otro dispositivo para vincular tu cuenta sin abrir el navegador.';
        _isError = false;
      });
    } catch (e) {
      setState(() {
        _feedback = '$e';
        _isError = true;
      });
    }
  }

  bool _ensureTermsAccepted() {
    if (s.connectionMode == ConnectionMode.googleDrive || s.termsAccepted) {
      return true;
    }
    setState(() {
      _feedback = tr('legal.accept_required_hint');
      _isError = true;
    });
    return false;
  }

  Future<void> _scanQrCode() async {
    if (!_ensureTermsAccepted()) return;
    try {
      final code = await QrScannerScreen.open(context, state: s);
      if (code == null || code.trim().isEmpty) return;
      _sessionKeyCtrl.text = code.trim();
      await _importSessionFromText();
    } catch (e) {
      if (mounted) {
        setState(() {
          _feedback = 'Error al escanear código QR: $e';
          _isError = true;
        });
      }
    }
  }

  Future<void> _linkCucuDriveTv() async {
    if (!s.hasOAuthTokens) return;
    if (Platform.isAndroid) {
      final mode = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Row(
            children: [
              Icon(Icons.tv_rounded, color: Theme.of(ctx).colorScheme.primary),
              const SizedBox(width: 10),
              const Expanded(child: Text('Vincular CucuDrive TV')),
            ],
          ),
          content: const Text(
            'Abre CucuDrive TV en tu televisión (en la misma red Wi-Fi) y elige cómo enviar tu sesión de solo lectura:',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancelar'),
            ),
            OutlinedButton.icon(
              onPressed: () => Navigator.pop(ctx, 'manual'),
              icon: const Icon(Icons.pin_outlined, size: 18),
              label: const Text('IP y código'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, 'qr'),
              icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
              label: const Text('Escanear QR'),
            ),
          ],
        ),
      );
      if (!mounted || mode == null) return;
      if (mode == 'qr') {
        await QrScannerScreen.open(context, state: s);
        return;
      }
    }

    final ok = await TvPairSenderDialog.show(context, state: s);
    if (ok && mounted) {
      setState(() {
        _feedback =
            '¡CucuDrive TV vinculada con éxito a ${s.accountEmail} en modo solo lectura!';
        _isError = false;
      });
    }
  }

  Future<void> _pairFromMobileQr() async {
    if (!_ensureTermsAccepted()) return;
    try {
      final ok = await QrPairingHostDialog.show(
        context,
        state: s,
        startSyncImmediately: _startSyncOnConnect,
      );
      if ((ok || s.hasOAuthTokens) && mounted) {
        setState(() {
          _feedback = _startSyncOnConnect
              ? '¡PC vinculado con éxito a ${s.accountEmail} desde tu móvil!'
              : '¡PC vinculado a ${s.accountEmail}! La sincronización local queda desactivada hasta que la actives.';
          _isError = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _feedback = 'Error en emparejamiento con el móvil: $e';
          _isError = true;
        });
      }
    }
  }

  Future<void> _exportSessionJsonFile() async {
    try {
      final jsonStr = s.exportSessionBundleJson();
      final bytes = Uint8List.fromList(utf8.encode(jsonStr));
      if (!Platform.isAndroid) {
        final savedUri = await FilePicker.saveFile(
          dialogTitle: 'Guardar archivo de sesión de CucuDrive',
          fileName: 'cucudrive-sesion.json',
          bytes: bytes,
        );
        if (savedUri == null) return;
        final savedPath = savedUri.isScheme('file') ? savedUri.toFilePath() : savedUri.toString();
        setState(() {
          _feedback = 'Archivo de sesión exportado en: $savedPath';
          _isError = false;
        });
        return;
      }
      // En Android guardar en Descargas (NUNCA dentro de s.localSyncPath / DCIM/Camera,
      // porque se subiría el refreshToken en texto plano a Google Drive).
      final downloadDir = Directory('/storage/emulated/0/Download');
      final targetDir = await downloadDir.exists() ? downloadDir : Directory.systemTemp;
      final file = File(p.join(targetDir.path, 'cucudrive-sesion.json'));
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonStr);
      setState(() {
        _feedback = 'Archivo de sesión exportado en: ${file.path}';
        _isError = false;
      });
    } catch (e) {
      setState(() {
        _feedback = 'No se pudo exportar la sesión: $e';
        _isError = true;
      });
    }
  }

  Future<void> _importSessionFromText({bool fromClipboard = false}) async {
    if (!_ensureTermsAccepted()) return;
    try {
      if (fromClipboard || _sessionKeyCtrl.text.trim().isEmpty) {
        final clip = await Clipboard.getData(Clipboard.kTextPlain);
        if (clip?.text != null && clip!.text!.trim().isNotEmpty) {
          _sessionKeyCtrl.text = clip.text!.trim();
        }
      }
      final raw = _sessionKeyCtrl.text.trim();
      if (raw.isEmpty) {
        setState(() {
          _feedback = 'Pega primero la clave de sesión (CUCU1:...) o cárgala desde el portapapeles.';
          _isError = true;
        });
        return;
      }
      setState(() {
        _busy = true;
        _feedback = 'Vinculando cuenta mediante clave de sesión…';
        _isError = false;
      });
      await s.importSessionBundle(raw, startSyncImmediately: _startSyncOnConnect);
      _remoteFolderCtrl.text = s.remoteRootFolderName;
      _clientIdCtrl.text = s.oauthConfig.clientId;
      _clientSecretCtrl.text = s.oauthConfig.clientSecret;
      _sessionKeyCtrl.clear();
      if (mounted) {
        setState(() {
          _busy = false;
          _feedback = _startSyncOnConnect
              ? '¡Dispositivo vinculado con éxito a ${s.accountEmail} sin navegador!'
              : '¡Cuenta ${s.accountEmail} vinculada! La sincronización local permanece desactivada hasta que la actives.';
          _isError = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _feedback = '$e';
          _isError = true;
        });
      }
    }
  }

  Future<void> _importSessionFromFile() async {
    if (!_ensureTermsAccepted()) return;
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: 'Selecciona el archivo cucudrive-sesion.json',
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (files.isEmpty || files.single.path == null) return;
      setState(() {
        _busy = true;
        _feedback = 'Importando archivo de sesión…';
        _isError = false;
      });
      await s.importSessionBundleFile(
        File(files.single.path!),
        startSyncImmediately: _startSyncOnConnect,
      );
      _remoteFolderCtrl.text = s.remoteRootFolderName;
      _clientIdCtrl.text = s.oauthConfig.clientId;
      _clientSecretCtrl.text = s.oauthConfig.clientSecret;
      if (mounted) {
        setState(() {
          _busy = false;
          _feedback = _startSyncOnConnect
              ? '¡Sesión importada con éxito (${s.accountEmail})!'
              : '¡Sesión importada (${s.accountEmail})! La sincronización local queda en espera hasta que la actives.';
          _isError = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _feedback = 'No se pudo importar la sesión: $e';
          _isError = true;
        });
      }
    }
  }

  Future<void> _openGoogleCloudConsole() async {
    final uri = Uri.parse('https://console.cloud.google.com/apis/library/drive.googleapis.com');
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return;
      }
    } catch (_) {}
    if (Platform.isLinux) {
      try {
        await Process.run('xdg-open', [uri.toString()]);
      } catch (_) {}
    }
  }

  Future<void> _pickCredentialsJson() async {
    try {
      final files = await FilePicker.pickFiles(
        dialogTitle: 'Selecciona el archivo credentials.json de Google Cloud',
        type: FileType.custom,
        allowedExtensions: ['json'],
      );
      if (files.isEmpty || files.single.path == null) return;
      final file = File(files.single.path!);
      await s.importCredentialsJsonFile(file);
      _clientIdCtrl.text = s.oauthConfig.clientId;
      _clientSecretCtrl.text = s.oauthConfig.clientSecret;
      setState(() {
        _feedback = 'Archivo credentials.json importado correctamente.';
        _isError = false;
      });
    } catch (e) {
      setState(() {
        _feedback = 'No se pudo importar el JSON: $e';
        _isError = true;
      });
    }
  }

  void _saveManualFields() {
    s.updateOAuthClientConfig(
      OAuthClientConfig(
        clientId: _clientIdCtrl.text.trim(),
        clientSecret: _clientSecretCtrl.text.trim(),
      ),
    );
    s.setRemoteRootFolderName(_remoteFolderCtrl.text.trim());
    setState(() {
      _feedback = 'Preferencias de conexión guardadas.';
      _isError = false;
    });
  }

  Future<void> _authorizeWithGoogle() async {
    if (!_ensureTermsAccepted()) return;
    _saveManualFields();
    setState(() {
      _busy = true;
      _feedback = 'Se ha abierto tu navegador. Inicia sesión en Google y acepta los permisos…';
      _isError = false;
    });
    try {
      await s.connectGoogleDriveInteractive(startSyncImmediately: _startSyncOnConnect);
      if (mounted) {
        setState(() {
          _busy = false;
          _feedback = _startSyncOnConnect
              ? '¡Conectado con éxito a Google Drive (${s.accountEmail})!'
              : '¡Cuenta ${s.accountEmail} conectada! La sincronización local está desactivada hasta que la actives.';
          _isError = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _feedback = '$e';
          _isError = true;
        });
      }
    }
  }

  Future<void> _showOAuthSetupGuideDialog(BuildContext context) async {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    Widget buildStepCard({
      required String title,
      required String body,
      IconData icon = Icons.check_circle_outline_rounded,
      Color? accentColor,
    }) {
      final col = accentColor ?? scheme.primary;
      return Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(13),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: col.withValues(alpha: 0.3)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 18, color: col),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SelectableText(
              body,
              style: t.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.48,
              ),
            ),
          ],
        ),
      );
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.vpn_key_outlined, color: scheme.primary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                tr('account.guide_dialog_title'),
                style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: 620,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('account.guide_dialog_intro'),
                  style: t.bodySmall?.copyWith(color: scheme.onSurface, height: 1.45),
                ),
                const SizedBox(height: 14),
                buildStepCard(
                  title: tr('account.guide_step1_title'),
                  body: tr('account.guide_step1_body'),
                  icon: Icons.looks_one_outlined,
                ),
                buildStepCard(
                  title: tr('account.guide_step2_title'),
                  body: tr('account.guide_step2_body'),
                  icon: Icons.looks_two_outlined,
                ),
                buildStepCard(
                  title: tr('account.guide_step3_title'),
                  body: tr('account.guide_step3_body'),
                  icon: Icons.looks_3_outlined,
                ),
                buildStepCard(
                  title: tr('account.guide_step4_title'),
                  body: tr('account.guide_step4_body'),
                  icon: Icons.looks_4_outlined,
                  accentColor: const Color(0xFFF59E0B),
                ),
                buildStepCard(
                  title: tr('account.guide_step5_title'),
                  body: tr('account.guide_step5_body'),
                  icon: Icons.looks_5_outlined,
                ),
                buildStepCard(
                  title: tr('account.guide_notes_title'),
                  body: tr('account.guide_notes_body'),
                  icon: Icons.lightbulb_outline_rounded,
                  accentColor: const Color(0xFFF59E0B),
                ),
                buildStepCard(
                  title: tr('account.guide_prod_title'),
                  body: tr('account.guide_prod_body'),
                  icon: Icons.verified_outlined,
                  accentColor: const Color(0xFF22C55E),
                ),
              ],
            ),
          ),
        ),
        actions: [
          OutlinedButton.icon(
            onPressed: _openGoogleCloudConsole,
            icon: const Icon(Icons.open_in_new_rounded, size: 17),
            label: Text(tr('account.btn_open_console')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(tr('common.close')),
          ),
        ],
      ),
    );
  }

  Widget _buildQuickLanguagePicker(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final i18n = CucuI18n.instance;
    final langs = i18n.availableLanguages;
    if (langs.length < 2) return const SizedBox.shrink();

    return PopupMenuButton<String>(
      tooltip: tr('settings.language_label'),
      onSelected: (code) => s.setLanguageCode(code),
      itemBuilder: (ctx) => [
        for (final lang in langs)
          PopupMenuItem<String>(
            value: lang.code,
            child: Row(
              children: [
                if (i18n.resolvedCode == lang.code)
                  Icon(Icons.check_rounded, size: 17, color: scheme.primary)
                else
                  const SizedBox(width: 17),
                const SizedBox(width: 8),
                Text(lang.nativeName),
              ],
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.45)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.translate_rounded, size: 15, color: scheme.primary),
            const SizedBox(width: 5),
            Text(
              i18n.resolvedCode.toUpperCase(),
              style: t.labelSmall?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.arrow_drop_down_rounded, size: 16, color: scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  Widget _buildStorageNoticeBox(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline_rounded, size: 17, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr('account.storage_notice'),
              style: t.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStartSyncSwitch(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final es = CucuI18n.instance.isSpanish;
    final title = Platform.isAndroid
        ? (es
            ? 'Empezar a subir automáticamente al vincular'
            : 'Start automatic uploads immediately on link')
        : tr('account.start_sync_switch');
    final subtitle = Platform.isAndroid
        ? (es
            ? 'Desactivado por defecto para que primero elijas carpeta y si subir todo o solo lo nuevo.'
            : 'Off by default so you can first choose folder and whether to upload all or only new media.')
        : tr('account.start_sync_subtitle');
    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
        dense: true,
        value: _startSyncOnConnect,
        onChanged: _busy ? null : (v) => setState(() => _startSyncOnConnect = v),
        title: Text(title),
        subtitle: Text(subtitle),
      ),
    );
  }

  Widget _buildAndroidMediaUploadPrefsCard(BuildContext context, {bool showActionRow = false}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final es = CucuI18n.instance.isSpanish;

    if (!_deviceFolderTouched &&
        _deviceFolderCtrl.text.isEmpty &&
        s.androidDeviceFolderName.isNotEmpty) {
      _deviceFolderCtrl.value = TextEditingValue(
        text: s.androidDeviceFolderName,
        selection: TextSelection.collapsed(offset: s.androidDeviceFolderName.length),
      );
    }

    final defaultDeviceName = s.detectedAndroidDeviceName;
    final existingDriveFolders = s.existingAndroidDeviceFolders
        .where((f) => f.toLowerCase() != defaultDeviceName.toLowerCase())
        .toList();
    final destPreview = s.remoteRootFolderName == '/'
        ? s.androidAutoUploadTargetFolder
        : '${s.remoteRootFolderName}/${s.androidAutoUploadTargetFolder}';

    const folderPresets = <({String labelEs, String labelEn, IconData icon, String path})>[
      (
        labelEs: 'Cámara (DCIM/Camera)',
        labelEn: 'Camera (DCIM/Camera)',
        icon: Icons.photo_camera_outlined,
        path: '/storage/emulated/0/DCIM/Camera',
      ),
      (
        labelEs: 'Capturas',
        labelEn: 'Screenshots',
        icon: Icons.screenshot_outlined,
        path: '/storage/emulated/0/Pictures/Screenshots',
      ),
      (
        labelEs: 'Pictures',
        labelEn: 'Pictures',
        icon: Icons.photo_library_outlined,
        path: '/storage/emulated/0/Pictures',
      ),
      (
        labelEs: 'Vídeos (Movies)',
        labelEn: 'Videos (Movies)',
        icon: Icons.videocam_outlined,
        path: '/storage/emulated/0/Movies',
      ),
    ];

    Widget row({
      required IconData icon,
      required String label,
      required bool isVideo,
      required AndroidMediaUploadPolicy current,
      required ValueChanged<AndroidMediaUploadPolicy> onSelect,
    }) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 17, color: scheme.primary),
              const SizedBox(width: 6),
              Text(label, style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600)),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              ChoiceChip(
                label: Text(es ? (isVideo ? 'Todos' : 'Todas') : 'All'),
                selected: current == AndroidMediaUploadPolicy.all,
                onSelected: _busy ? null : (_) => onSelect(AndroidMediaUploadPolicy.all),
              ),
              ChoiceChip(
                label: Text(
                  es
                      ? (isVideo ? 'Solo nuevos desde ahora' : 'Solo nuevas desde ahora')
                      : 'Only new from now',
                ),
                selected: current == AndroidMediaUploadPolicy.onlyNew,
                onSelected: _busy ? null : (_) => onSelect(AndroidMediaUploadPolicy.onlyNew),
              ),
              ChoiceChip(
                label: Text(es ? 'No subir' : 'Don\'t upload'),
                selected: current == AndroidMediaUploadPolicy.disabled,
                onSelected: _busy ? null : (_) => onSelect(AndroidMediaUploadPolicy.disabled),
              ),
            ],
          ),
        ],
      );
    }

    return Material(
      color: showActionRow
          ? const Color(0xFFF59E0B).withValues(alpha: 0.10)
          : scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: showActionRow
              ? const Color(0xFFF59E0B).withValues(alpha: 0.45)
              : scheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              showActionRow
                  ? (es
                      ? 'Subidas automáticas en espera · Elige qué quieres subir'
                      : 'Automatic uploads on hold · Choose what to upload')
                  : (es ? 'Qué subir desde este móvil' : 'What to upload from this phone'),
              style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 3),
            Text(
              showActionRow
                  ? (es
                      ? 'Tu cuenta ya está vinculada y puedes explorar Drive. No se subirá nada hasta que elijas tus opciones y pulses «Activar subidas automáticas».'
                      : 'Your account is linked and you can browse Drive. Nothing will upload until you pick your options and tap "Start automatic uploads".')
                  : (es
                      ? 'Elige carpeta y si subir lo que ya tienes en el móvil o solo lo nuevo a partir de ahora (podrás cambiarlo también después de vincular).'
                      : 'Choose folder and whether to upload existing files or only new ones from now on (you can also adjust this after linking).'),
              style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Icon(Icons.smartphone_rounded, size: 17, color: scheme.primary),
                const SizedBox(width: 6),
                Text(
                  es ? 'Carpeta de este móvil en Drive' : 'This phone\'s folder in Drive',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _deviceFolderCtrl,
              enabled: !_busy,
              decoration: InputDecoration(
                isDense: true,
                labelText: es ? 'Nombre de la carpeta' : 'Folder name',
                hintText: defaultDeviceName.isNotEmpty
                    ? defaultDeviceName
                    : (es ? 'Ej. Mi Móvil' : 'e.g. My Phone'),
                helperText: es ? 'Destino: $destPreview' : 'Destination: $destPreview',
                helperMaxLines: 2,
                prefixIcon: const Icon(Icons.create_new_folder_outlined, size: 19),
                suffixIcon: _deviceFolderCtrl.text.isNotEmpty
                    ? IconButton(
                        tooltip: es ? 'Vaciar' : 'Clear',
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: _busy ? null : () => _selectAndroidDeviceFolder(''),
                      )
                    : null,
                filled: true,
                fillColor: scheme.surface,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onChanged: (val) {
                _deviceFolderTouched = true;
                s.setAndroidDeviceFolderName(val);
              },
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (defaultDeviceName.isNotEmpty)
                  ChoiceChip(
                    avatar: const Icon(Icons.phone_android_rounded, size: 15),
                    label: Text(
                      es ? 'Por defecto ($defaultDeviceName)' : 'Default ($defaultDeviceName)',
                    ),
                    selected: s.androidDeviceFolderName.toLowerCase() ==
                        defaultDeviceName.toLowerCase(),
                    onSelected: _busy ? null : (_) => _selectAndroidDeviceFolder(defaultDeviceName),
                  ),
                for (final existing in existingDriveFolders)
                  ChoiceChip(
                    avatar: const Icon(Icons.folder_outlined, size: 15),
                    label: Text(existing),
                    selected: s.androidDeviceFolderName.toLowerCase() == existing.toLowerCase(),
                    onSelected: _busy ? null : (_) => _selectAndroidDeviceFolder(existing),
                  ),
                ChoiceChip(
                  avatar: const Icon(Icons.folder_open_rounded, size: 15),
                  label: Text(
                    es ? 'Sin subcarpeta (${AppState.androidAutoUploadFolder})' : 'No subfolder',
                  ),
                  selected: s.androidDeviceFolderName.isEmpty,
                  onSelected: _busy ? null : (_) => _selectAndroidDeviceFolder(''),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(Icons.folder_outlined, size: 17, color: scheme.primary),
                const SizedBox(width: 6),
                Text(
                  es ? 'Carpeta vigilada en el móvil' : 'Watched folder on phone',
                  style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final preset in folderPresets)
                  ChoiceChip(
                    avatar: Icon(preset.icon, size: 15),
                    label: Text(es ? preset.labelEs : preset.labelEn),
                    selected: s.localSyncPath.toLowerCase() == preset.path.toLowerCase(),
                    onSelected: _busy ? null : (_) => s.setLocalSyncPath(preset.path),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            row(
              icon: Icons.photo_outlined,
              label: es ? 'Fotos' : 'Photos',
              isVideo: false,
              current: s.androidPhotoUploadPolicy,
              onSelect: (p) => s.setAndroidPhotoUploadPolicy(p),
            ),
            const SizedBox(height: 10),
            row(
              icon: Icons.videocam_outlined,
              label: es ? 'Vídeos' : 'Videos',
              isVideo: true,
              current: s.androidVideoUploadPolicy,
              onSelect: (p) => s.setAndroidVideoUploadPolicy(p),
            ),
            if (showActionRow) ...[
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: s.wifiOnlyOnAndroid,
                onChanged: s.setWifiOnlyOnAndroid,
                title: Text(es ? 'Subir solo con Wi-Fi' : 'Upload over Wi-Fi only'),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: () {
                      s.setAndroidDeviceFolderName(_deviceFolderCtrl.text);
                      s.setSyncEnabled(true);
                    },
                    icon: const Icon(Icons.cloud_upload_rounded, size: 18),
                    label: Text(
                      es ? 'Activar subidas automáticas' : 'Start automatic uploads',
                    ),
                  ),
                  if (!s.androidAllFilesGranted)
                    OutlinedButton.icon(
                      onPressed: () => s.requestAndroidStoragePermission(),
                      icon: const Icon(Icons.folder_open_rounded, size: 17),
                      label: Text(
                        es ? 'Activar acceso total a archivos' : 'Enable all files access',
                      ),
                    ),
                  if (!s.androidBatteryExempt)
                    OutlinedButton.icon(
                      onPressed: () => s.requestAndroidBatteryExempt(),
                      icon: const Icon(Icons.battery_saver_rounded, size: 17),
                      label: Text(
                        es ? 'Permitir batería sin restricciones' : 'Allow unrestricted battery',
                      ),
                    ),
                  if (!s.androidNotificationsGranted)
                    OutlinedButton.icon(
                      onPressed: () => s.requestAndroidNotificationPermission(),
                      icon: const Icon(Icons.notifications_active_outlined, size: 17),
                      label: Text(
                        es ? 'Activar notificaciones' : 'Enable notifications',
                      ),
                    ),
                  if (s.isHonorOrHuaweiDevice && !s.androidAutoStartAcked)
                    OutlinedButton.icon(
                      onPressed: () => s.openAndroidAutoStartSettings(),
                      icon: const Icon(Icons.rocket_launch_outlined, size: 17),
                      label: Text(
                        es ? 'Inicio de apps (Honor / MagicOS)' : 'App launch (Honor / MagicOS)',
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildTermsAcceptanceCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final accepted = s.termsAccepted;
    final accent = accepted ? const Color(0xFF22C55E) : const Color(0xFFF59E0B);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: accepted ? 0.08 : 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withValues(alpha: 0.42)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _busy
                ? null
                : () {
                    final next = !accepted;
                    s.setTermsAccepted(next);
                    if (next && _isError && _feedback == tr('legal.accept_required_hint')) {
                      setState(() {
                        _feedback = null;
                        _isError = false;
                      });
                    }
                  },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Checkbox(
                    value: accepted,
                    visualDensity: VisualDensity.compact,
                    onChanged: _busy
                        ? null
                        : (v) {
                            final next = v ?? false;
                            s.setTermsAccepted(next);
                            if (next && _isError && _feedback == tr('legal.accept_required_hint')) {
                              setState(() {
                                _feedback = null;
                                _isError = false;
                              });
                            }
                          },
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('legal.accept_checkbox'),
                            style: t.bodySmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: scheme.onSurface,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            tr('legal.accept_subtitle'),
                            style: t.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              height: 1.35,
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
          Padding(
            padding: const EdgeInsets.only(left: 36, top: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 2,
              children: [
                TextButton.icon(
                  onPressed: () => showTermsOfUseDialog(
                    context,
                    showAcceptButton: !s.termsAccepted,
                    onAccept: () {
                      s.setTermsAccepted(true);
                      if (_isError && _feedback == tr('legal.accept_required_hint')) {
                        setState(() {
                          _feedback = null;
                          _isError = false;
                        });
                      }
                    },
                  ),
                  icon: const Icon(Icons.description_outlined, size: 15),
                  label: Text(tr('legal.read_summary')),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    textStyle: t.labelSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton.icon(
                  onPressed: () => openExternalUrl(cucuTermsUrl),
                  icon: const Icon(Icons.open_in_new_rounded, size: 14),
                  label: Text(tr('legal.terms_title')),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    textStyle: t.labelSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton.icon(
                  onPressed: () => openExternalUrl(cucuPrivacyUrl),
                  icon: const Icon(Icons.privacy_tip_outlined, size: 14),
                  label: Text(tr('legal.privacy_short')),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    textStyle: t.labelSmall?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFeedbackBanner(BuildContext context) {
    if (_feedback == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: (_isError ? scheme.error : const Color(0xFF22C55E)).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: (_isError ? scheme.error : const Color(0xFF22C55E)).withValues(alpha: 0.4),
        ),
      ),
      child: Row(
        children: [
          Icon(
            _isError ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
            color: _isError ? scheme.error : const Color(0xFF22C55E),
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _feedback!,
              style: t.bodySmall?.copyWith(color: scheme.onSurface),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildManualCredsFields(BuildContext context, {required bool isOnboarding}) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _clientIdCtrl,
          decoration: InputDecoration(
            labelText: 'Client ID de OAuth 2.0',
            prefixIcon: const Icon(Icons.vpn_key_outlined),
            filled: true,
            fillColor: scheme.surfaceContainerLow,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _clientSecretCtrl,
          obscureText: true,
          decoration: InputDecoration(
            labelText: 'Client Secret',
            prefixIcon: const Icon(Icons.lock_outline_rounded),
            filled: true,
            fillColor: scheme.surfaceContainerLow,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            if (isOnboarding)
              FilledButton.icon(
                onPressed: _busy ? null : _saveManualFields,
                icon: const Icon(Icons.check_rounded, size: 17),
                label: Text(tr('account.btn_save_creds')),
              )
            else ...[
              FilledButton.tonalIcon(
                onPressed: _busy ? null : _pickCredentialsJson,
                icon: const Icon(Icons.upload_file_rounded, size: 17),
                label: const Text('Cargar otro credentials.json'),
              ),
              OutlinedButton(
                onPressed: _busy ? null : _saveManualFields,
                child: const Text('Guardar cambios'),
              ),
              TextButton.icon(
                onPressed: () => _showOAuthSetupGuideDialog(context),
                icon: const Icon(Icons.menu_book_outlined, size: 17),
                label: Text(tr('account.btn_full_guide')),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildImportOtherDeviceBlock(
    BuildContext context, {
    required bool isGoogle,
    bool showStartSyncSwitch = false,
    bool showTermsCard = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final blockedByTerms = !isGoogle && !s.termsAccepted;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showStartSyncSwitch && !isGoogle) ...[
          _buildStartSyncSwitch(context),
          const SizedBox(height: 12),
        ],
        if (Platform.isAndroid && !isGoogle) ...[
          _buildAndroidMediaUploadPrefsCard(context),
          const SizedBox(height: 12),
        ],
        if (showTermsCard && !isGoogle) ...[
          _buildTermsAcceptanceCard(context),
          const SizedBox(height: 14),
        ],
        Text(
          isGoogle ? tr('account.pair_import_another') : tr('account.pair_import_hint'),
          style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _sessionKeyCtrl,
          decoration: InputDecoration(
            labelText: tr('account.session_key_label'),
            hintText: tr('account.session_key_hint'),
            prefixIcon: const Icon(Icons.key_rounded),
            filled: true,
            fillColor: scheme.surfaceContainerLow,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: [
            if (Platform.isAndroid)
              FilledButton.icon(
                onPressed: (_busy || blockedByTerms) ? null : _scanQrCode,
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                label: Text(tr('account.btn_scan_camera')),
              )
            else if (!isGoogle)
              FilledButton.icon(
                onPressed: (_busy || blockedByTerms) ? null : _pairFromMobileQr,
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                label: Text(tr('account.btn_pair_mobile_qr')),
              ),
            FilledButton.tonalIcon(
              onPressed: (_busy || blockedByTerms)
                  ? null
                  : () => _importSessionFromText(
                        fromClipboard: _sessionKeyCtrl.text.trim().isEmpty,
                      ),
              icon: const Icon(Icons.content_paste_go_rounded, size: 18),
              label: Text(tr('account.btn_paste_link')),
            ),
            OutlinedButton.icon(
              onPressed: (_busy || blockedByTerms) ? null : _importSessionFromFile,
              icon: const Icon(Icons.file_open_outlined, size: 17),
              label: Text(tr('account.btn_import_json')),
            ),
          ],
        ),
        if (blockedByTerms) ...[
          const SizedBox(height: 8),
          Text(
            tr('legal.accept_required_hint'),
            style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ],
    );
  }

  /// Estado 1: Sin cuenta vinculada y sin client_id configurado (edición pública primer uso).
  /// Muestra únicamente 2 caminos claros: configurar client_id o vincular desde otro equipo.
  List<Widget> _buildStep1NoCredentialsView(BuildContext context, {required bool isCompact}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    Widget pathOptionCard({
      required _OnboardingPath path,
      required IconData icon,
      required String title,
      required String subtitle,
    }) {
      final selected = _onboardingPath == path;
      return Material(
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.45)
            : scheme.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: selected
                ? scheme.primary
                : scheme.outlineVariant.withValues(alpha: 0.45),
            width: selected ? 1.8 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _onboardingPath = path),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: (selected ? scheme.primary : scheme.onSurfaceVariant)
                        .withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    icon,
                    size: 20,
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: t.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: t.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                  size: 20,
                  color: selected ? scheme.primary : scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      );
    }

    final cloudCard = pathOptionCard(
      path: _OnboardingPath.cloudCredentials,
      icon: Icons.vpn_key_outlined,
      title: tr('account.onboarding_path_cloud_title'),
      subtitle: tr('account.onboarding_path_cloud_sub'),
    );
    final deviceCard = pathOptionCard(
      path: _OnboardingPath.otherDevice,
      icon: Icons.qr_code_scanner_rounded,
      title: tr('account.onboarding_path_device_title'),
      subtitle: tr('account.onboarding_path_device_sub'),
    );

    return [
      // Cabecera limpia de bienvenida
      Container(
        margin: EdgeInsets.symmetric(horizontal: isCompact ? 12 : 16, vertical: 8),
        padding: EdgeInsets.all(isCompact ? 16 : 20),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.45),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.cloud_sync_rounded, size: 25, color: scheme.primary),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('account.onboarding_title'),
                        style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        tr('account.onboarding_subtitle'),
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _buildQuickLanguagePicker(context),
              ],
            ),
            const SizedBox(height: 12),
            _buildStorageNoticeBox(context),
          ],
        ),
      ),

      _buildFeedbackBanner(context),

      // Selector de los 2 caminos
      Padding(
        padding: EdgeInsets.symmetric(horizontal: isCompact ? 12 : 16, vertical: 6),
        child: isCompact
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  cloudCard,
                  const SizedBox(height: 8),
                  deviceCard,
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: cloudCard),
                  const SizedBox(width: 10),
                  Expanded(child: deviceCard),
                ],
              ),
      ),

      // Contenido exclusivo del camino elegido
      if (_onboardingPath == _OnboardingPath.cloudCredentials)
        SectionCard(
          title: tr('account.byo_title'),
          subtitle: tr('account.byo_subtitle'),
          padding: const EdgeInsets.all(16),
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('account.byo_steps'),
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.5),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: _busy ? null : _pickCredentialsJson,
                      icon: const Icon(Icons.upload_file_rounded, size: 18),
                      label: Text(tr('account.btn_import_creds')),
                    ),
                    OutlinedButton.icon(
                      onPressed: _openGoogleCloudConsole,
                      icon: const Icon(Icons.open_in_new_rounded, size: 17),
                      label: Text(tr('account.btn_open_console')),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: () => _showOAuthSetupGuideDialog(context),
                      icon: const Icon(Icons.menu_book_outlined, size: 17),
                      label: Text(tr('account.btn_full_guide')),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextButton.icon(
                  onPressed: () => setState(
                    () => _showManualCredsInOnboarding = !_showManualCredsInOnboarding,
                  ),
                  icon: Icon(
                    _showManualCredsInOnboarding
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                  ),
                  label: Text(tr('account.onboarding_manual_toggle')),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    visualDensity: VisualDensity.compact,
                  ),
                ),
                if (_showManualCredsInOnboarding) ...[
                  const SizedBox(height: 10),
                  _buildManualCredsFields(context, isOnboarding: true),
                ],
              ],
            ),
          ],
        )
      else
        SectionCard(
          title: tr('account.pair_section_title'),
          subtitle: tr('account.pair_section_subtitle'),
          padding: const EdgeInsets.all(16),
          children: [
            _buildImportOtherDeviceBlock(
              context,
              isGoogle: false,
              showStartSyncSwitch: true,
              showTermsCard: true,
            ),
          ],
        ),
    ];
  }

  /// Estado 2: Ya hay credenciales OAuth listas, falta autorizar Google Drive (o reconectar).
  List<Widget> _buildStep2ReadyToConnectView(BuildContext context, {required bool isCompact}) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    return [
      Container(
        margin: EdgeInsets.symmetric(horizontal: isCompact ? 12 : 16, vertical: 8),
        padding: EdgeInsets.all(isCompact ? 16 : 22),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: (s.isSessionExpired ? const Color(0xFFF59E0B) : scheme.primary)
                .withValues(alpha: 0.45),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 50,
                  height: 50,
                  decoration: BoxDecoration(
                    color: (s.isSessionExpired ? const Color(0xFFF59E0B) : scheme.primary)
                        .withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    s.isSessionExpired ? Icons.lock_clock_rounded : Icons.cloud_sync_rounded,
                    size: 26,
                    color: s.isSessionExpired ? const Color(0xFFF59E0B) : scheme.primary,
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            s.isSessionExpired
                                ? tr('status.session_expired')
                                : tr('account.onboarding_step2_title'),
                            style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          StatusPill(
                            label: s.isSessionExpired
                                ? tr('status.session_expired')
                                : tr('account.onboarding_step2_badge'),
                            icon: s.isSessionExpired
                                ? Icons.warning_amber_rounded
                                : Icons.check_circle_outline_rounded,
                            color: s.isSessionExpired
                                ? const Color(0xFFF59E0B)
                                : const Color(0xFF22C55E),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        s.isSessionExpired
                            ? tr('account.session_expired_desc')
                            : tr('account.public_ready_desc'),
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _buildQuickLanguagePicker(context),
              ],
            ),
            const SizedBox(height: 12),
            _buildStorageNoticeBox(context),
            const SizedBox(height: 12),
            _buildStartSyncSwitch(context),
            if (Platform.isAndroid) ...[
              const SizedBox(height: 12),
              _buildAndroidMediaUploadPrefsCard(context),
            ],
            const SizedBox(height: 12),
            _buildTermsAcceptanceCard(context),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                FilledButton.icon(
                  onPressed: (_busy || !s.termsAccepted) ? null : _authorizeWithGoogle,
                  icon: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.open_in_browser_rounded, size: 19),
                  label: Text(
                    _busy
                        ? tr('account.btn_waiting')
                        : (s.isSessionExpired
                            ? tr('account.btn_reconnect')
                            : tr('account.btn_connect')),
                  ),
                ),
                if (Platform.isAndroid)
                  FilledButton.tonalIcon(
                    onPressed: (_busy || !s.termsAccepted) ? null : _scanQrCode,
                    icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                    label: Text(tr('account.btn_scan_qr')),
                  )
                else
                  FilledButton.tonalIcon(
                    onPressed: (_busy || !s.termsAccepted) ? null : _pairFromMobileQr,
                    icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                    label: Text(tr('account.btn_pair_mobile')),
                  ),
              ],
            ),
            if (!s.termsAccepted) ...[
              const SizedBox(height: 8),
              Text(
                tr('legal.accept_required_hint'),
                style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),

      _buildFeedbackBanner(context),

      // Opción secundaria plegable: vincular con clave CUCU1: o archivo .json
      Padding(
        padding: EdgeInsets.symmetric(horizontal: isCompact ? 12 : 16, vertical: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextButton.icon(
              onPressed: () => setState(() => _showStep2OtherDevice = !_showStep2OtherDevice),
              icon: Icon(
                _showStep2OtherDevice ? Icons.expand_less_rounded : Icons.key_rounded,
                size: 18,
              ),
              label: Text(tr('account.onboarding_other_device_toggle')),
            ),
            if (_showStep2OtherDevice)
              SectionCard(
                title: tr('account.pair_section_title'),
                subtitle: tr('account.pair_section_subtitle'),
                padding: const EdgeInsets.all(16),
                children: [
                  _buildImportOtherDeviceBlock(context, isGoogle: false),
                ],
              ),
            TextButton.icon(
              onPressed: () => setState(() => _showStep2ChangeCreds = !_showStep2ChangeCreds),
              icon: Icon(
                _showStep2ChangeCreds ? Icons.expand_less_rounded : Icons.vpn_key_outlined,
                size: 18,
              ),
              label: Text(tr('account.onboarding_change_creds')),
              style: TextButton.styleFrom(foregroundColor: scheme.onSurfaceVariant),
            ),
            if (_showStep2ChangeCreds)
              SectionCard(
                title: 'CREDENCIALES OAUTH 2.0 (GOOGLE CLOUD)',
                subtitle: s.oauthConfig.clientId,
                padding: const EdgeInsets.all(16),
                children: [
                  _buildManualCredsFields(context, isOnboarding: false),
                ],
              ),
          ],
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    final content = ListenableBuilder(
      listenable: Listenable.merge([s, CucuI18n.instance]),
      builder: (context, _) {
        final mode = s.connectionMode;
        final isGoogle = mode == ConnectionMode.googleDrive;
        final isCompact = MediaQuery.sizeOf(context).width < 600;

        // Flujo progresivo limpio cuando aún no hay cuenta vinculada
        if (!isGoogle) {
          final children = !s.oauthConfig.isValid
              ? _buildStep1NoCredentialsView(context, isCompact: isCompact)
              : _buildStep2ReadyToConnectView(context, isCompact: isCompact);
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 680),
              child: ListView(
                padding: const EdgeInsets.symmetric(vertical: 14),
                children: children,
              ),
            ),
          );
        }

        // Estado 3: Cuenta vinculada y operativa (vista completa)
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 14),
              children: [
                // Cabecera principal de cuenta conectada
                Container(
                  margin: EdgeInsets.symmetric(horizontal: isCompact ? 12 : 16, vertical: 8),
                  padding: EdgeInsets.all(isCompact ? 16 : 22),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 54,
                            height: 54,
                            decoration: BoxDecoration(
                              color: const Color(0xFF22C55E).withValues(alpha: 0.14),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.cloud_done_rounded,
                              size: 28,
                              color: Color(0xFF22C55E),
                            ),
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      s.accountName,
                                      style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                                    ),
                                    StatusPill(
                                      label: s.isSessionExpired
                                          ? tr('status.session_expired')
                                          : tr('status.connected'),
                                      icon: s.isSessionExpired
                                          ? Icons.warning_amber_rounded
                                          : Icons.verified_rounded,
                                      color: s.isSessionExpired
                                          ? const Color(0xFFF59E0B)
                                          : const Color(0xFF22C55E),
                                      tooltip: s.isSessionExpired
                                          ? tr('account.session_expired_desc')
                                          : mode.tooltip,
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  tr('account.space_used', {
                                    'email': s.accountEmail,
                                    'used': formatBytes(s.storageUsedBytes),
                                    'total': formatBytes(s.storageTotalBytes),
                                  }),
                                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      Text(
                        s.isSessionExpired
                            ? tr('account.session_expired_desc')
                            : tr('account.connected_desc'),
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                      const SizedBox(height: 10),
                      _buildStorageNoticeBox(context),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          if (widget.onOpenSync != null)
                            FilledButton.icon(
                              onPressed: widget.onOpenSync,
                              icon: Icon(
                                Platform.isAndroid
                                    ? Icons.folder_rounded
                                    : Icons.cloud_sync_rounded,
                                size: 18,
                              ),
                              label: Text(
                                Platform.isAndroid
                                    ? tr('nav.files')
                                    : tr('account.btn_go_sync'),
                              ),
                            ),
                          if (widget.onOpenBackups != null)
                            FilledButton.tonalIcon(
                              onPressed: widget.onOpenBackups,
                              icon: const Icon(Icons.backup_rounded, size: 18),
                              label: Text(tr('account.btn_go_backups')),
                            ),
                          FilledButton.tonalIcon(
                            onPressed: () => QrShowSessionDialog.show(context, state: s),
                            icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                            label: Text(tr('account.btn_show_qr')),
                          ),
                          FilledButton.tonalIcon(
                            onPressed: _busy ? null : _linkCucuDriveTv,
                            icon: const Icon(Icons.tv_rounded, size: 18),
                            label: const Text('Vincular CucuDrive TV'),
                          ),
                          OutlinedButton.icon(
                            onPressed: (_busy || !s.oauthConfig.isValid) ? null : _authorizeWithGoogle,
                            icon: _busy
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.open_in_browser_rounded, size: 18),
                            label: Text(
                              _busy
                                  ? tr('account.btn_waiting')
                                  : (s.isSessionExpired
                                      ? tr('account.btn_reconnect')
                                      : tr('account.btn_change')),
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: _busy ? null : () => s.disconnectGoogleAccount(),
                            icon: const Icon(Icons.logout_rounded, size: 17),
                            label: Text(tr('account.btn_logout')),
                          ),
                        ],
                      ),
                      if (Platform.isAndroid && s.uploadOnlyMode && !s.syncEnabled) ...[
                        const SizedBox(height: 14),
                        _buildAndroidMediaUploadPrefsCard(context, showActionRow: true),
                      ],
                      if (!Platform.isAndroid && !s.syncEnabled) ...[
                        const SizedBox(height: 14),
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF59E0B).withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tr('account.waiting_sync_title'),
                                style: t.labelLarge?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                tr('account.waiting_sync_desc'),
                                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  FilledButton.icon(
                                    onPressed: () => s.setSyncEnabled(true),
                                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                                    label: Text(tr('account.btn_start_sync_now')),
                                  ),
                                  OutlinedButton.icon(
                                    onPressed: () => SettingsScreen.showAddOmittedFolderDialog(context, s),
                                    icon: const Icon(Icons.tune_rounded, size: 17),
                                    label: Text(tr('sync.choose_folders_first')),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (!Platform.isAndroid) ...[
                        const SizedBox(height: 16),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: scheme.outlineVariant.withValues(alpha: 0.35),
                            ),
                          ),
                          child: isCompact
                              ? Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Icon(Icons.folder_off_outlined, color: scheme.primary, size: 22),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                tr('account.selective_title'),
                                                style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                s.omittedFolders.isEmpty
                                                    ? tr('account.selective_empty')
                                                    : tr('account.selective_list', {'folders': s.omittedFolders.join(', ')}),
                                                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 10),
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: FilledButton.tonalIcon(
                                        onPressed: () => SettingsScreen.showAddOmittedFolderDialog(context, s),
                                        icon: const Icon(Icons.tune_rounded, size: 16),
                                        label: Text(s.omittedFolders.isEmpty ? tr('account.btn_choose_folders') : tr('common.add')),
                                      ),
                                    ),
                                  ],
                                )
                              : Row(
                                  children: [
                                    Icon(Icons.folder_off_outlined, color: scheme.primary, size: 22),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            tr('account.selective_title'),
                                            style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            s.omittedFolders.isEmpty
                                                ? tr('account.selective_empty')
                                                : tr('account.selective_list', {'folders': s.omittedFolders.join(', ')}),
                                            style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    FilledButton.tonalIcon(
                                      onPressed: () => SettingsScreen.showAddOmittedFolderDialog(context, s),
                                      icon: const Icon(Icons.tune_rounded, size: 16),
                                      label: Text(s.omittedFolders.isEmpty ? tr('account.btn_choose_folders') : tr('common.add')),
                                    ),
                                  ],
                                ),
                        ),
                      ],
                    ],
                  ),
                ),

                _buildFeedbackBanner(context),

                SectionCard(
                  title: tr('account.pair_section_title'),
                  subtitle: tr('account.pair_section_subtitle'),
                  padding: const EdgeInsets.all(16),
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr('account.pair_from_here', {'email': s.accountEmail}),
                          style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 10,
                          runSpacing: 8,
                          children: [
                            FilledButton.icon(
                              onPressed: () => QrShowSessionDialog.show(context, state: s),
                              icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                              label: Text(tr('account.btn_show_qr_mobile')),
                            ),
                            FilledButton.tonalIcon(
                              onPressed: _busy ? null : _linkCucuDriveTv,
                              icon: const Icon(Icons.tv_rounded, size: 18),
                              label: const Text('Vincular CucuDrive TV'),
                            ),
                            FilledButton.tonalIcon(
                              onPressed: _busy ? null : _copySessionKey,
                              icon: const Icon(Icons.copy_rounded, size: 17),
                              label: Text(tr('account.btn_copy_key')),
                            ),
                            OutlinedButton.icon(
                              onPressed: _busy ? null : _exportSessionJsonFile,
                              icon: const Icon(Icons.download_rounded, size: 17),
                              label: Text(tr('account.btn_save_json')),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        const Divider(height: 1),
                        const SizedBox(height: 14),
                        _buildImportOtherDeviceBlock(context, isGoogle: true),
                      ],
                    ),
                  ],
                ),

                SectionCard(
                  title: tr('account.dest_title'),
                  subtitle: tr('account.dest_subtitle'),
                  padding: const EdgeInsets.all(16),
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: TextField(
                                controller: _remoteFolderCtrl,
                                decoration: InputDecoration(
                                  labelText: 'Carpeta remota en Drive',
                                  helperText: 'Usa "/" para toda Mi unidad (CucuDrive Backups se excluye automáticamente)',
                                  helperMaxLines: 2,
                                  hintText: 'CucuDrive',
                                  prefixIcon: const Icon(Icons.folder_special_outlined),
                                  filled: true,
                                  fillColor: scheme.surfaceContainerLow,
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: FilledButton.tonal(
                                onPressed: _busy ? null : _saveManualFields,
                                child: const Text('Aplicar'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final preset in Platform.isAndroid
                                ? const ['CucuDrive', '/']
                                : const ['CucuDrive', 'Subidas automáticas', '/'])
                              ActionChip(
                                label: Text(preset == '/' ? 'Toda Mi unidad (/)' : preset),
                                onPressed: () {
                                  _remoteFolderCtrl.text = preset;
                                  _saveManualFields();
                                },
                              ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),

                SectionCard(
                  title: 'CREDENCIALES OAUTH 2.0 (GOOGLE CLOUD)',
                  subtitle: 'Usando tus credenciales propias de Google Cloud',
                  children: [
                    ResponsiveActionTile(
                      leading: Icon(
                        Icons.verified_user_outlined,
                        color: scheme.primary,
                      ),
                      title: const Text('Credenciales OAuth propias configuradas'),
                      subtitle: Text(
                        s.oauthConfig.clientId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      action: TextButton.icon(
                        onPressed: () => setState(() => _showAdvanced = !_showAdvanced),
                        icon: Icon(
                          _showAdvanced ? Icons.expand_less : Icons.expand_more,
                          size: 18,
                        ),
                        label: Text(_showAdvanced ? 'Ocultar' : 'Editar'),
                      ),
                    ),
                    if (_showAdvanced)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                        child: _buildManualCredsFields(context, isOnboarding: false),
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );

    if (widget.embedded) return content;
    return Scaffold(
      appBar: AppBar(title: const Text('Conexión con Google Drive')),
      body: content,
    );
  }
}
