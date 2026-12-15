import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Detecta la IP privada LAN (Wi-Fi o Ethernet) de la televisión Android TV.
Future<String?> findTvLocalIpAddress() async {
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

/// Servidor HTTP efímero local en la TV para recibir la sesión `CUCU1:...` desde CucuDrive (móvil o PC)
/// usando el protocolo estándar `CUCUPAIR:` por red local (sin pasar por servidores externos).
class TvPairingServer {
  TvPairingServer._({
    required this.server,
    required this.pairingUrl,
    required this.code,
    required this.localIp,
    required this.port,
  });

  final HttpServer server;
  final String pairingUrl;
  final String code;
  final String localIp;
  final int port;

  String get addressLabel => '$localIp:$port';

  static Future<TvPairingServer?> start({String tvName = 'CucuDrive TV'}) async {
    final ip = await findTvLocalIpAddress();
    if (ip == null) return null;

    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    final code = _generateReadableCode(6);
    final pairingUrl =
        'CUCUPAIR:http://$ip:${server.port}/pair?token=$code&name=${Uri.encodeComponent(tvName)}&type=tv';

    return TvPairingServer._(
      server: server,
      pairingUrl: pairingUrl,
      code: code,
      localIp: ip,
      port: server.port,
    );
  }

  /// Código corto de 6 caracteres legibles (sin 0/O/1/I) para teclear cómodamente desde el PC si se prefiere.
  static String _generateReadableCode(int length) {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rnd = Random.secure();
    return List.generate(length, (_) => chars[rnd.nextInt(chars.length)]).join();
  }

  Future<String?> waitForSession({Duration timeout = const Duration(minutes: 10)}) async {
    try {
      await for (final request in server.timeout(timeout)) {
        final uri = request.uri;
        if (uri.path == '/pair' && request.method == 'POST') {
          final queryToken = (uri.queryParameters['token'] ?? '').trim().toUpperCase();
          if (queryToken != code) {
            request.response
              ..statusCode = HttpStatus.unauthorized
              ..headers.add('Access-Control-Allow-Origin', '*')
              ..write('Código de emparejamiento incorrecto');
            await request.response.close();
            continue;
          }

          final bodyStr = await utf8.decodeStream(request);
          final Map<String, dynamic> bodyJson = jsonDecode(bodyStr) as Map<String, dynamic>;
          final sessionCode = bodyJson['session'] as String?;

          if (sessionCode != null && sessionCode.trim().startsWith('CUCU1:')) {
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.add('Access-Control-Allow-Origin', '*')
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'ok': true, 'device': 'CucuDrive TV'}));
            await request.response.close();
            return sessionCode.trim();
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
