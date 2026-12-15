import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../sync_engine.dart';
import '../theme.dart';
import '../widgets.dart';

/// Helper para obtener la dirección IP local del dispositivo en la red Wi-Fi o Ethernet.
Future<String?> findLocalIpAddress() async {
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        final ip = addr.address;
        if (ip.startsWith('192.168.') || ip.startsWith('10.') || ip.startsWith('172.')) {
          return ip;
        }
      }
    }
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        if (!addr.isLoopback) return addr.address;
      }
    }
  } catch (_) {}
  return null;
}

/// Diálogo modal que muestra el código QR de la sesión actual de CucuDrive (CUCU1:...).
/// Permite que otro dispositivo (como un teléfono o portátil) escanee la pantalla para conectarse.
class QrShowSessionDialog extends StatelessWidget {
  const QrShowSessionDialog({
    super.key,
    required this.sessionCode,
    required this.accountEmail,
    required this.folderName,
  });

  final String sessionCode;
  final String accountEmail;
  final String folderName;

  static Future<void> show(
    BuildContext context, {
    required AppState state,
  }) async {
    final code = state.exportSessionBundleCode();
    await showDialog<void>(
      context: context,
      builder: (ctx) => QrShowSessionDialog(
        sessionCode: code,
        accountEmail: state.accountEmail,
        folderName: state.remoteRootFolderName,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    return AlertDialog(
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.qr_code_2_rounded, color: scheme.primary, size: 24),
          ),
          const SizedBox(width: 12),
          const Expanded(child: Text('Vincular con código QR')),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Apunta con la cámara de CucuDrive desde tu móvil a este código para vincularlo al instante sin navegador ni contraseñas.',
              style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.15),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: QrImageView(
                  data: sessionCode,
                  version: QrVersions.auto,
                  size: 240,
                  backgroundColor: Colors.white,
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Color(0xFF0F172A),
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Color(0xFF0F172A),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              alignment: WrapAlignment.center,
              children: [
                StatusPill(
                  label: accountEmail,
                  icon: Icons.account_circle_rounded,
                  color: const Color(0xFF22C55E),
                ),
                StatusPill(
                  label: 'Carpeta: $folderName',
                  icon: Icons.folder_rounded,
                  color: cucuBlue,
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: sessionCode));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Clave de sesión copiada al portapapeles.')),
            );
          },
          icon: const Icon(Icons.copy_rounded, size: 16),
          label: const Text('Copiar clave'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cerrar'),
        ),
      ],
    );
  }
}

/// Servidor efímero local de emparejamiento para cuando un PC nuevo arranca sin sesión
/// y muestra un código QR en pantalla para que el móvil (con CucuDrive ya iniciado) lo escanee.
class LocalPairingSession {
  LocalPairingSession._({
    required this.server,
    required this.pairingUrl,
    required this.token,
    required this.localIp,
    required this.port,
  });

  final HttpServer server;
  final String pairingUrl;
  final String token;
  final String localIp;
  final int port;

  static Future<LocalPairingSession?> start() async {
    final ip = await findLocalIpAddress();
    if (ip == null) return null;

    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    final token = _generateRandomToken(16);
    final pcName = Platform.localHostname;
    final pairingUrl =
        'CUCUPAIR:http://$ip:${server.port}/pair?token=$token&name=${Uri.encodeComponent(pcName)}';

    return LocalPairingSession._(
      server: server,
      pairingUrl: pairingUrl,
      token: token,
      localIp: ip,
      port: server.port,
    );
  }

  static String _generateRandomToken(int length) {
    const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final rnd = Random.secure();
    return List.generate(length, (_) => chars[rnd.nextInt(chars.length)]).join();
  }

  Future<String?> waitForSession({Duration timeout = const Duration(minutes: 5)}) async {
    try {
      await for (final request in server.timeout(timeout)) {
        final uri = request.uri;
        if (uri.path == '/pair' && request.method == 'POST') {
          final queryToken = uri.queryParameters['token'];
          if (queryToken != token) {
            request.response
              ..statusCode = HttpStatus.unauthorized
              ..headers.add('Access-Control-Allow-Origin', '*')
              ..write('Token no válido');
            await request.response.close();
            continue;
          }

          final bodyStr = await utf8.decodeStream(request);
          final Map<String, dynamic> bodyJson = jsonDecode(bodyStr) as Map<String, dynamic>;
          final sessionCode = bodyJson['session'] as String?;

          if (sessionCode != null && sessionCode.startsWith('CUCU1:')) {
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.add('Access-Control-Allow-Origin', '*')
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'ok': true}));
            await request.response.close();
            return sessionCode;
          }

          request.response
            ..statusCode = HttpStatus.badRequest
            ..headers.add('Access-Control-Allow-Origin', '*')
            ..write('Formato de sesión no válido');
          await request.response.close();
        } else if (request.method == 'OPTIONS') {
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.add('Access-Control-Allow-Origin', '*')
            ..headers.add('Access-Control-Allow-Methods', 'POST, OPTIONS')
            ..headers.add('Access-Control-Allow-Headers', 'Content-Type');
          await request.response.close();
        } else {
          request.response
            ..statusCode = HttpStatus.notFound
            ..close();
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> close() async {
    try {
      await server.close(force: true);
    } catch (_) {}
  }
}

/// Diálogo modal para el PC nuevo: muestra el QR de emparejamiento directo estilo WhatsApp Web.
class QrPairingHostDialog extends StatefulWidget {
  const QrPairingHostDialog({
    super.key,
    required this.state,
    this.startSyncImmediately = true,
  });
  final AppState state;
  final bool startSyncImmediately;

  static Future<bool> show(
    BuildContext context, {
    required AppState state,
    bool startSyncImmediately = true,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => QrPairingHostDialog(
        state: state,
        startSyncImmediately: startSyncImmediately,
      ),
    );
    return result ?? false;
  }

  @override
  State<QrPairingHostDialog> createState() => _QrPairingHostDialogState();
}

class _QrPairingHostDialogState extends State<QrPairingHostDialog> {
  LocalPairingSession? _session;
  bool _loading = true;
  String? _error;
  bool _success = false;

  @override
  void initState() {
    super.initState();
    _startServer();
  }

  Future<void> _startServer() async {
    try {
      final session = await LocalPairingSession.start();
      if (!mounted) {
        session?.close();
        return;
      }
      if (session == null) {
        setState(() {
          _loading = false;
          _error =
              'No se pudo detectar la IP de red local (Wi-Fi/Ethernet) en este equipo. Asegúrate de estar conectado a la misma red que tu móvil.';
        });
        return;
      }

      setState(() {
        _session = session;
        _loading = false;
      });

      _listenForPhone(session);
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Error iniciando el emparejador local: $e';
        });
      }
    }
  }

  Future<void> _listenForPhone(LocalPairingSession session) async {
    final sessionCode = await session.waitForSession();
    if (!mounted) return;

    if (sessionCode != null) {
      setState(() => _success = true);
      try {
        await widget.state.importSessionBundle(
          sessionCode,
          startSyncImmediately: widget.startSyncImmediately,
        );
        if (mounted) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
          if (mounted) Navigator.pop(context, true);
        }
      } catch (e) {
        if (mounted) {
          setState(() {
            _success = false;
            _error = 'Error al aplicar las credenciales recibidas: $e';
          });
        }
      }
    }
  }

  @override
  void dispose() {
    _session?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    return AlertDialog(
      title: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: cucuBlue.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.qr_code_scanner_rounded, color: cucuBlue, size: 24),
          ),
          const SizedBox(width: 12),
          const Expanded(child: Text('Vincular desde tu móvil')),
        ],
      ),
      content: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_loading) ...[
                const SizedBox(height: 24),
                const CircularProgressIndicator(),
                const SizedBox(height: 16),
                const Text('Iniciando emparejamiento seguro en red local…'),
                const SizedBox(height: 24),
              ] else if (_error != null) ...[
                const Icon(Icons.error_outline_rounded, color: Colors.red, size: 48),
                const SizedBox(height: 12),
                Text(_error!, style: t.bodySmall?.copyWith(color: scheme.error)),
                const SizedBox(height: 12),
              ] else if (_success) ...[
                const SizedBox(height: 20),
                const Icon(Icons.check_circle_rounded, color: Color(0xFF22C55E), size: 56),
                const SizedBox(height: 14),
                Text(
                  '¡Emparejamiento completado!',
                  style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                Text(
                  'Credenciales recibidas desde tu móvil. Iniciando sesión…',
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 20),
              ] else if (_session != null) ...[
                Text(
                  '1. Abre la app CucuDrive en tu móvil.\n2. Pulsa en «Escanear código QR» y enfoca esta pantalla.',
                  style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.15),
                        blurRadius: 18,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: QrImageView(
                      data: _session!.pairingUrl,
                      version: QrVersions.auto,
                      size: 240,
                      backgroundColor: Colors.white,
                      eyeStyle: const QrEyeStyle(
                        eyeShape: QrEyeShape.square,
                        color: Color(0xFF0F172A),
                      ),
                      dataModuleStyle: const QrDataModuleStyle(
                        dataModuleShape: QrDataModuleShape.square,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Esperando escaneo en red Wi-Fi…',
                      style: t.labelSmall?.copyWith(
                        color: cucuBlue,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'IP local: ${_session!.localIp}:${_session!.port}',
                  style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontSize: 11),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (!_success)
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancelar'),
          )
        else
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
      ],
    );
  }
}

/// Pantalla completa de escáner de cámara para leer códigos QR de CucuDrive en Android.
class QrScannerScreen extends StatefulWidget {
  const QrScannerScreen({super.key, required this.state});
  final AppState state;

  static Future<String?> open(BuildContext context, {required AppState state}) async {
    return Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => QrScannerScreen(state: state)),
    );
  }

  @override
  State<QrScannerScreen> createState() => _QrScannerScreenState();
}

class _QrScannerScreenState extends State<QrScannerScreen> {
  final MobileScannerController _controller = MobileScannerController(
    detectionSpeed: DetectionSpeed.normal,
    facing: CameraFacing.back,
    torchEnabled: false,
  );
  bool _hasProcessed = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _handleBarcode(String raw) async {
    if (_hasProcessed) return;
    final trimmed = raw.trim();

    // Caso A: Código de sesión directa (CUCU1:...) o JSON de sesión
    if (trimmed.startsWith('CUCU1:') || (trimmed.startsWith('{') && trimmed.contains('cucudrive_session'))) {
      _hasProcessed = true;
      HapticFeedback.mediumImpact();
      Navigator.pop(context, trimmed);
      return;
    }

    // Caso B: Código de emparejamiento de un PC nuevo (CUCUPAIR:http://192.168.x.x:PORT/pair?token=...)
    if (trimmed.startsWith('CUCUPAIR:')) {
      _hasProcessed = true;
      HapticFeedback.mediumImpact();
      final urlStr = trimmed.substring('CUCUPAIR:'.length).trim();
      final uri = Uri.tryParse(urlStr);
      if (uri == null) {
        _hasProcessed = false;
        return;
      }

      final pcName = uri.queryParameters['name'] ?? 'PC CucuDrive';
      final isTv = (uri.queryParameters['type'] ?? '').toLowerCase() == 'tv';
      if (!widget.state.hasOAuthTokens) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Este móvil no tiene una sesión de Google Drive activa para compartir. Inicia sesión primero.',
            ),
          ),
        );
        _hasProcessed = false;
        return;
      }

      // Preguntar confirmación antes de transmitir la sesión por Wi-Fi
      final confirm = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dCtx) => AlertDialog(
          title: Row(
            children: [
              Icon(isTv ? Icons.tv_rounded : Icons.computer_rounded, color: cucuBlue),
              const SizedBox(width: 10),
              Expanded(child: Text('Vincular con $pcName')),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                isTv
                    ? '¿Quieres vincular esta televisión en modo solo lectura para ver tus fotos y vídeos de Google Drive?'
                    : '¿Quieres iniciar sesión automáticamente en este equipo usando tu cuenta de Google Drive?',
                style: Theme.of(dCtx).textTheme.bodyMedium,
              ),
              const SizedBox(height: 12),
              StatusPill(
                label: widget.state.accountEmail,
                icon: Icons.account_circle_rounded,
                color: const Color(0xFF22C55E),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dCtx, false),
              child: const Text('Cancelar'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(dCtx, true),
              icon: const Icon(Icons.check_rounded, size: 18),
              label: Text(isTv ? 'Vincular esta TV' : 'Vincular este PC'),
            ),
          ],
        ),
      );

      if (confirm != true || !mounted) {
        _hasProcessed = false;
        return;
      }

      // Enviar la clave de sesión al PC o TV por la red local
      try {
        final sessionBundle = widget.state.exportSessionBundleCode();
        final response = await http
            .post(
              uri,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'session': sessionBundle}),
            )
            .timeout(const Duration(seconds: 10));

        if (response.statusCode == HttpStatus.ok) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('¡$pcName vinculado con éxito a tu cuenta!'),
              backgroundColor: const Color(0xFF22C55E),
            ),
          );
          Navigator.pop(context, null);
          return;
        } else {
          throw Exception('El dispositivo respondió con error HTTP ${response.statusCode}');
        }
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error al enviar la sesión: $e'),
            backgroundColor: Colors.red,
          ),
        );
        _hasProcessed = false;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('Escanear QR de CucuDrive'),
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: 'Linterna / Flash',
            icon: const Icon(Icons.flash_on_rounded),
            onPressed: () => _controller.toggleTorch(),
          ),
          IconButton(
            tooltip: 'Cambiar cámara',
            icon: const Icon(Icons.cameraswitch_rounded),
            onPressed: () => _controller.switchCamera(),
          ),
        ],
      ),
      body: Stack(
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: (capture) {
              for (final barcode in capture.barcodes) {
                final raw = barcode.rawValue;
                if (raw != null && raw.isNotEmpty) {
                  _handleBarcode(raw);
                  break;
                }
              }
            },
          ),

          // Overlay de visor con esquinas transparentes
          Center(
            child: Container(
              width: 260,
              height: 260,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white.withValues(alpha: 0.8), width: 2.5),
                borderRadius: BorderRadius.circular(24),
              ),
            ),
          ),

          // Texto de ayuda en la parte inferior
          Positioned(
            bottom: 40,
            left: 24,
            right: 24,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(16),
              ),
              child: const Text(
                'Enfoca el código QR mostrado en tu Android TV, PC u otro móvil para vincular la sesión automáticamente.',
                style: TextStyle(color: Colors.white, fontSize: 13),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Construye el endpoint HTTP de emparejamiento de CucuDrive TV a partir de `IP:puerto` + código
/// o de una cadena completa `CUCUPAIR:http://...`.
Uri buildTvPairingEndpoint({required String addressOrUrl, required String code}) {
  final raw = addressOrUrl.trim();
  if (raw.isEmpty) {
    throw const FormatException('Introduce la dirección IP:puerto mostrada en la televisión.');
  }

  if (raw.toUpperCase().startsWith('CUCUPAIR:')) {
    final parsed = Uri.tryParse(raw.substring('CUCUPAIR:'.length).trim());
    if (parsed == null || parsed.host.isEmpty) {
      throw const FormatException('La URL CUCUPAIR no es válida.');
    }
    return parsed;
  }

  if (raw.startsWith('http://') || raw.startsWith('https://')) {
    final parsed = Uri.tryParse(raw);
    if (parsed == null || parsed.host.isEmpty) {
      throw const FormatException('La dirección introducida no es válida.');
    }
    if (parsed.path == '/pair' && (parsed.queryParameters['token'] ?? '').isNotEmpty) {
      return parsed;
    }
    final cleanCode = code.trim().toUpperCase();
    if (cleanCode.isEmpty) {
      throw const FormatException('Introduce el código de 6 caracteres mostrado en la TV.');
    }
    return parsed.replace(path: '/pair', queryParameters: {'token': cleanCode});
  }

  final cleanCode = code.trim().toUpperCase();
  if (cleanCode.isEmpty) {
    throw const FormatException('Introduce el código de 6 caracteres mostrado en la TV.');
  }
  final parsed = Uri.tryParse('http://$raw/pair?token=${Uri.encodeQueryComponent(cleanCode)}');
  if (parsed == null || parsed.host.isEmpty || parsed.port == 0) {
    throw const FormatException(
      'Formato de dirección incorrecto. Ejemplo: 192.168.1.50:41234',
    );
  }
  return parsed;
}

/// Envía la sesión `CUCU1:...` a una televisión con CucuDrive TV abierta en la misma red local.
Future<void> sendSessionToTvEndpoint({
  required Uri endpoint,
  required String sessionBundle,
  http.Client? client,
}) async {
  final owned = client == null;
  final httpClient = client ?? http.Client();
  try {
    final response = await httpClient
        .post(
          endpoint,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({'session': sessionBundle}),
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode == HttpStatus.unauthorized) {
      throw Exception('El código de 6 caracteres no coincide con el mostrado en la TV.');
    }
    if (response.statusCode != HttpStatus.ok) {
      throw Exception('La TV respondió con error HTTP ${response.statusCode}.');
    }
  } finally {
    if (owned) httpClient.close();
  }
}

/// Diálogo para vincular CucuDrive TV por red local (Wi-Fi) desde PC o de forma manual en móvil.
class TvPairSenderDialog extends StatefulWidget {
  const TvPairSenderDialog({super.key, required this.state});
  final AppState state;

  static Future<bool> show(BuildContext context, {required AppState state}) async {
    final res = await showDialog<bool>(
      context: context,
      builder: (_) => TvPairSenderDialog(state: state),
    );
    return res == true;
  }

  @override
  State<TvPairSenderDialog> createState() => _TvPairSenderDialogState();
}

class _TvPairSenderDialogState extends State<TvPairSenderDialog> {
  final _addressCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _addressCtrl.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  Future<void> _sendToTv() async {
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final endpoint = buildTvPairingEndpoint(
        addressOrUrl: _addressCtrl.text,
        code: _codeCtrl.text,
      );
      final bundle = widget.state.exportSessionBundleCode();
      await sendSessionToTvEndpoint(endpoint: endpoint, sessionBundle: bundle);
      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = '$e'.replaceFirst('Exception: ', '').replaceFirst('FormatException: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.tv_rounded, color: scheme.primary),
          const SizedBox(width: 10),
          const Expanded(child: Text('Vincular CucuDrive TV')),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Abre CucuDrive TV en tu Android TV (en la misma red Wi-Fi) e introduce la Dirección TV y el Código de 6 caracteres que aparecen debajo del QR.',
                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
              ),
              const SizedBox(height: 12),
              StatusPill(
                label: '${widget.state.accountEmail} (solo lectura en TV)',
                icon: Icons.verified_user_outlined,
                color: const Color(0xFF22C55E),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _addressCtrl,
                enabled: !_sending,
                decoration: InputDecoration(
                  labelText: 'Dirección TV (IP:puerto)',
                  hintText: 'Ej. 192.168.1.50:41234',
                  prefixIcon: const Icon(Icons.wifi_rounded),
                  filled: true,
                  fillColor: scheme.surfaceContainerLow,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _codeCtrl,
                enabled: !_sending,
                textCapitalization: TextCapitalization.characters,
                decoration: InputDecoration(
                  labelText: 'Código de 6 caracteres',
                  hintText: 'Ej. A7K9P2',
                  prefixIcon: const Icon(Icons.pin_outlined),
                  filled: true,
                  fillColor: scheme.surfaceContainerLow,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onSubmitted: (_) {
                  if (!_sending) _sendToTv();
                },
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _error!,
                    style: t.bodySmall?.copyWith(color: scheme.onErrorContainer),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _sending ? null : () => Navigator.pop(context, false),
          child: const Text('Cancelar'),
        ),
        FilledButton.icon(
          onPressed: _sending ? null : _sendToTv,
          icon: _sending
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.cast_connected_rounded, size: 18),
          label: Text(_sending ? 'Vinculando…' : 'Vincular TV'),
        ),
      ],
    );
  }
}
