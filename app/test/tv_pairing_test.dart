import 'dart:convert';
import 'dart:io';

import 'package:cucu_drive/screens/qr_pairing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Vinculación CucuDrive TV (buildTvPairingEndpoint & sendSessionToTvEndpoint)', () {
    test('construye endpoint a partir de IP:puerto y código de 6 caracteres', () {
      final uri = buildTvPairingEndpoint(
        addressOrUrl: '192.168.1.44:45678',
        code: 'a7k9p2',
      );
      expect(uri.scheme, 'http');
      expect(uri.host, '192.168.1.44');
      expect(uri.port, 45678);
      expect(uri.path, '/pair');
      expect(uri.queryParameters['token'], 'A7K9P2');
    });

    test('acepta también una URL completa CUCUPAIR:http://...', () {
      final uri = buildTvPairingEndpoint(
        addressOrUrl: 'CUCUPAIR:http://192.168.1.44:45678/pair?token=XYZ123&name=CucuDrive%20TV&type=tv',
        code: '',
      );
      expect(uri.host, '192.168.1.44');
      expect(uri.port, 45678);
      expect(uri.queryParameters['token'], 'XYZ123');
      expect(uri.queryParameters['type'], 'tv');
    });

    test('envía la sesión CUCU1 por HTTP POST local al servidor de la TV', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      String? receivedToken;
      String? receivedSession;

      server.listen((req) async {
        receivedToken = req.uri.queryParameters['token'];
        final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
        receivedSession = body['session'] as String?;
        req.response
          ..statusCode = receivedToken == 'TV9988' ? HttpStatus.ok : HttpStatus.unauthorized
          ..write('ok');
        await req.response.close();
      });

      final endpoint = buildTvPairingEndpoint(
        addressOrUrl: '127.0.0.1:${server.port}',
        code: 'tv9988',
      );
      await sendSessionToTvEndpoint(
        endpoint: endpoint,
        sessionBundle: 'CUCU1:samplePayload',
      );

      expect(receivedToken, 'TV9988');
      expect(receivedSession, 'CUCU1:samplePayload');

      final wrongEndpoint = buildTvPairingEndpoint(
        addressOrUrl: '127.0.0.1:${server.port}',
        code: 'BAD000',
      );
      await expectLater(
        sendSessionToTvEndpoint(
          endpoint: wrongEndpoint,
          sessionBundle: 'CUCU1:samplePayload',
        ),
        throwsException,
      );
    });
  });
}
