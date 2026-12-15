import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../tv_pairing_server.dart';
import '../tv_state.dart';
import '../tv_theme.dart';

/// Pantalla de vinculación inicial de CucuDrive TV por red local (Wi-Fi/Ethernet).
/// Muestra un código QR para escanear desde CucuDrive móvil y la IP + código de 6 caracteres
/// para vincular cómodamente desde CucuDrive en PC.
class TvPairingScreen extends StatefulWidget {
  const TvPairingScreen({
    super.key,
    required this.state,
    this.isRelinking = false,
    this.onDone,
  });

  final TvAppState state;
  final bool isRelinking;
  final VoidCallback? onDone;

  @override
  State<TvPairingScreen> createState() => _TvPairingScreenState();
}

class _TvPairingScreenState extends State<TvPairingScreen> {
  TvPairingServer? _server;
  bool _starting = true;
  String? _error;
  String _statusMessage = 'Iniciando servicio de vinculación en red local...';
  bool _linkedSuccess = false;

  @override
  void initState() {
    super.initState();
    _startPairingServer();
  }

  @override
  void dispose() {
    _server?.close();
    super.dispose();
  }

  Future<void> _startPairingServer() async {
    await _server?.close();
    if (!mounted) return;
    setState(() {
      _starting = true;
      _error = null;
      _statusMessage = 'Detectando red Wi-Fi / Ethernet local...';
    });

    try {
      final server = await TvPairingServer.start();
      if (!mounted) {
        await server?.close();
        return;
      }
      if (server == null) {
        setState(() {
          _starting = false;
          _error = 'No se ha detectado conexión Wi-Fi ni Ethernet en la televisión.';
        });
        return;
      }
      setState(() {
        _server = server;
        _starting = false;
        _statusMessage = 'Esperando vinculación desde CucuDrive (móvil o PC)...';
      });
      _listenForSession(server);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _error = 'No se pudo iniciar la vinculación local: $e';
      });
    }
  }

  Future<void> _listenForSession(TvPairingServer server) async {
    final rawSession = await server.waitForSession();
    await server.close();
    if (!mounted) return;
    if (rawSession == null) {
      setState(() {
        _error = 'El código QR ha caducado. Pulsa «Generar nuevo código» para reintentar.';
      });
      return;
    }

    try {
      await widget.state.importSessionBundle(
        rawSession,
        promptOptionalPin: !widget.isRelinking,
      );
      if (!mounted) return;
      setState(() {
        _linkedSuccess = true;
        _statusMessage = '¡Cuenta vinculada: ${widget.state.accountEmail}!';
      });
      widget.onDone?.call();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'La sesión recibida no es válida: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final server = _server;
    final compactTv = MediaQuery.sizeOf(context).height < 620;

    return Scaffold(
      backgroundColor: TvPalette.background,
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: compactTv ? 32 : 48,
            vertical: compactTv ? 20 : 32,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Cabecera
              Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: Image.asset(
                      'assets/icon.png',
                      width: 52,
                      height: 52,
                      errorBuilder: (_, _, _) => Container(
                        width: 52,
                        height: 52,
                        color: TvPalette.primary,
                        child: const Icon(Icons.tv_rounded, color: Colors.white),
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Text(
                            'CucuDrive',
                            style: TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.w800,
                              color: TvPalette.textPrimary,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: TvPalette.folderAmber.withValues(alpha: 0.2),
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(
                                color: TvPalette.folderAmber.withValues(alpha: 0.65),
                              ),
                            ),
                            child: const Text(
                              'BETA',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.9,
                                color: TvPalette.folderAmber,
                              ),
                            ),
                          ),
                        ],
                      ),
                      Text(
                        'Visor de fotos y vídeos en modo solo lectura',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontSize: 15),
                      ),
                    ],
                  ),
                  const Spacer(),
                  if (widget.isRelinking)
                    TvActionButton(
                      label: 'Volver',
                      icon: Icons.arrow_back_rounded,
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                ],
              ),
              const SizedBox(height: 28),
              // Contenido principal en 2 columnas
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // Columna izquierda: QR y dirección local
                    Expanded(
                      flex: 5,
                      child: Container(
                        padding: EdgeInsets.all(compactTv ? 18 : 28),
                        decoration: BoxDecoration(
                          color: TvPalette.surface,
                          borderRadius: BorderRadius.circular(24),
                          border: Border.all(color: TvPalette.border, width: 1.5),
                        ),
                        child: SingleChildScrollView(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              if (_starting) ...[
                                const CircularProgressIndicator(),
                                const SizedBox(height: 18),
                                Text(_statusMessage),
                              ] else if (_linkedSuccess) ...[
                                const Icon(
                                  Icons.check_circle_rounded,
                                  color: TvPalette.success,
                                  size: 84,
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  _statusMessage,
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    fontSize: 22,
                                    fontWeight: FontWeight.w700,
                                    color: TvPalette.textPrimary,
                                  ),
                                ),
                              ] else if (server != null && _error == null) ...[
                                Container(
                                  padding: EdgeInsets.all(compactTv ? 12 : 16),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: QrImageView(
                                    data: server.pairingUrl,
                                    version: QrVersions.auto,
                                    size: compactTv ? 168 : 220,
                                    backgroundColor: Colors.white,
                                  ),
                                ),
                                SizedBox(height: compactTv ? 12 : 20),
                                const Text(
                                  'Vinculación desde PC (sin cámara):',
                                  style: TextStyle(
                                    color: TvPalette.textSecondary,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 12,
                                  runSpacing: 8,
                                  alignment: WrapAlignment.center,
                                  children: [
                                    _InfoPill(
                                      label: 'Dirección TV',
                                      value: server.addressLabel,
                                    ),
                                    _InfoPill(
                                      label: 'Código',
                                      value: server.code,
                                      highlight: true,
                                    ),
                                  ],
                                ),
                              ] else ...[
                                const Icon(
                                  Icons.wifi_off_rounded,
                                  color: TvPalette.danger,
                                  size: 64,
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  _error ?? 'Error al iniciar la vinculación.',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(
                                    color: TvPalette.textPrimary,
                                    fontSize: 16,
                                  ),
                                ),
                                const SizedBox(height: 20),
                                TvActionButton(
                                  label: 'Generar nuevo código',
                                  icon: Icons.refresh_rounded,
                                  primary: true,
                                  autofocus: true,
                                  onPressed: _startPairingServer,
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 36),
                    // Columna derecha: instrucciones paso a paso
                    Expanded(
                      flex: 6,
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                          Text(
                            'Vincula tu cuenta en segundos',
                            style: Theme.of(context).textTheme.headlineLarge,
                          ),
                          const SizedBox(height: 10),
                          const Text(
                            'Sin escribir contraseñas con el mando. La sesión se transfiere directamente por tu red Wi-Fi local.',
                            style: TextStyle(
                              fontSize: 16,
                              color: TvPalette.textSecondary,
                              height: 1.4,
                            ),
                          ),
                          const SizedBox(height: 26),
                          const _PairingStep(
                            number: '1',
                            title: 'Abre CucuDrive en tu móvil o PC',
                            description:
                                'Asegúrate de estar conectado a la misma red Wi-Fi que la televisión.',
                          ),
                          const SizedBox(height: 16),
                          const _PairingStep(
                            number: '2',
                            title: 'Pulsa «Vincular CucuDrive TV»',
                            description:
                                'Lo encontrarás en Ajustes / Cuenta Google Drive dentro de CucuDrive.',
                          ),
                          const SizedBox(height: 16),
                          const _PairingStep(
                            number: '3',
                            title: 'Escanea el QR o escribe el código',
                            description:
                                'Desde el móvil escanea el QR; desde el PC introduce la Dirección TV y el Código de 6 caracteres.',
                          ),
                          const SizedBox(height: 26),
                          Row(
                            children: [
                              if (!_starting && _error == null && !_linkedSuccess) ...[
                                const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.2,
                                    color: TvPalette.focusBorder,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    _statusMessage,
                                    style: const TextStyle(
                                      color: TvPalette.focusBorder,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                              if (!_starting && !_linkedSuccess)
                                TvActionButton(
                                  label: 'Nuevo código',
                                  icon: Icons.refresh_rounded,
                                  autofocus: _error == null,
                                  onPressed: _startPairingServer,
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
            ],
          ),
        ),
      ),
    );
  }
}

class _InfoPill extends StatelessWidget {
  const _InfoPill({
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: highlight
            ? TvPalette.primary.withValues(alpha: 0.22)
            : TvPalette.background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: highlight ? TvPalette.focusBorder : TvPalette.border,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 11, color: TvPalette.textSecondary),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: highlight ? 20 : 15,
              fontWeight: FontWeight.w800,
              letterSpacing: highlight ? 2.5 : 0.4,
              color: TvPalette.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _PairingStep extends StatelessWidget {
  const _PairingStep({
    required this.number,
    required this.title,
    required this.description,
  });

  final String number;
  final String title;
  final String description;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 34,
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: TvPalette.primary.withValues(alpha: 0.2),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: TvPalette.primary.withValues(alpha: 0.55)),
          ),
          child: Text(
            number,
            style: const TextStyle(
              fontWeight: FontWeight.w800,
              color: TvPalette.focusBorder,
              fontSize: 16,
            ),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: TvPalette.textPrimary,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                description,
                style: const TextStyle(
                  fontSize: 14,
                  color: TvPalette.textSecondary,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
