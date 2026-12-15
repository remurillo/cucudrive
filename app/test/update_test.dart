import 'dart:io';
import 'dart:typed_data';

import 'package:cucu_drive/update.dart';
import 'package:flutter_test/flutter_test.dart';

// Manifiesto de prueba firmado con la clave de verdad (test/fixtures/update/). Anuncia la versión 9.9.9
// con un «paquete» de 300 000 bytes (i % 251), que el servidor local de abajo sirve.
final _dir = Directory('test/fixtures/update');
Uint8List _leer(String n) => File('${_dir.path}/$n').readAsBytesSync();
final _paquete = Uint8List.fromList(List.generate(300000, (i) => i % 251));

void main() {
  test('Actualizaciones: comparación de versiones', () {
    expect(isNewerVersion('1.0.2', '1.0.1'), isTrue);
    expect(isNewerVersion('1.0.10', '1.0.9'), isTrue);
    expect(isNewerVersion('2.0', '1.99.99'), isTrue);
    expect(isNewerVersion('1.0.1', '1.0.1'), isFalse);
    expect(isNewerVersion('1.0.0', '1.0.1'), isFalse);
  });

  test('Actualizaciones: acepta el manifiesto firmado y rechaza uno cambiado', () {
    final json = _leer('latest-linux-amd64-deb.json');
    final sig = _leer('latest-linux-amd64-deb.json.sig');
    final m = verifyManifest(json, sig);
    expect(m.version, '9.9.9');
    expect(m.size, 300000);

    final cambiado = Uint8List.fromList(json)..[json.indexOf('9'.codeUnitAt(0))] = '8'.codeUnitAt(0);
    expect(() => verifyManifest(cambiado, sig), throwsException);
    expect(() => verifyManifest(json, Uint8List(64)), throwsException);
  });

  test('Actualizaciones: busca, descarga y comprueba el SHA-256 (y rechaza un paquete cambiado)', () async {
    var paquete = _paquete;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    srv.listen((req) {
      final nombre = req.uri.pathSegments.last;
      final f = File('${_dir.path}/$nombre');
      if (f.existsSync()) {
        req.response.add(f.readAsBytesSync());
      } else if (nombre == 'cucu-drive_9.9.9_amd64.deb') {
        req.response.add(paquete);
      } else {
        req.response.statusCode = 404;
      }
      req.response.close();
    });
    final tmp = await Directory.systemTemp.createTemp('cucu-update-test');
    try {
      final u = Updater(
        supportDir: tmp,
        downloadDir: Directory('${tmp.path}/descargas'),
        server: 'http://127.0.0.1:${srv.port}/',
        platform: 'linux-amd64-deb',
      );
      final info = await u.check();
      expect(info?.version, '9.9.9');
      expect(u.available, isNotNull);
      final f = await u.download(info!);
      expect(await f.length(), 300000);

      // Mismo tamaño, otro contenido: no coincide el SHA-256.
      paquete = Uint8List.fromList(List.generate(300000, (i) => (i + 1) % 251));
      await f.delete();
      await expectLater(u.download(info), throwsException);
      expect(Directory('${tmp.path}/descargas').listSync(), isEmpty);

      // Desactivado: se guarda y se olvida la versión nueva.
      u.setEnabled(false);
      expect(u.available, isNull);
      final otra = Updater(supportDir: tmp, downloadDir: tmp, platform: 'linux-amd64-deb')..start();
      expect(otra.enabled, isFalse);
    } finally {
      await srv.close(force: true);
      await tmp.delete(recursive: true);
    }
  });
}
