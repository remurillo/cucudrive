import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'models.dart' show appVersion;

/// Actualizaciones de CucuDrive fuera de las tiendas, como en CucuChat y CucuMail.
///
/// El servidor oficial (repo.cucudrive.com) sirve en /app/ un
/// manifiesto por plataforma: `latest-<plataforma>.json` firmado con Ed25519 (`.sig`, 64 bytes), con la
/// versión y el SHA-256 del paquete. El .deb/.rpm (sincroniza el PC) y el APK (sube la cámara y explora la
/// nube) son programas distintos: cada uno tiene su manifiesto y se publican por separado
/// (packaging/publish.sh). La clave privada solo está en el PC de quien publica; aquí va la pública.
/// Sin firma válida no se hace caso al manifiesto, y lo descargado tiene que coincidir con su SHA-256.
const updateServer = String.fromEnvironment('UPDATE_SERVER', defaultValue: 'https://repo.cucudrive.com/app/');

/// Formato de paquete Linux inyectado al compilar (`deb` por defecto, `rpm` en Fedora).
const linuxPkgFormat = String.fromEnvironment('LINUX_PKG', defaultValue: 'deb');

/// True únicamente en la compilación destinada a Google Play Store (`--dart-define=PLAY_STORE=true`),
/// donde las actualizaciones las gestiona Google Play y no se descargan ni instalan APKs propios.
const isPlayStoreBuild = bool.fromEnvironment('PLAY_STORE', defaultValue: false);

/// Clave pública Ed25519 con la que se firman las versiones.
const updatePublicKey = '68a88183a556b1ccb2e1ff6b49aee1acb7e435e46735a310574947d008fc89c1';

const _debDir = '/opt/cucu-drive/';
const _maxPackage = 300 << 20;

/// Plataforma de esta instalación, o null si no se actualiza sola (depuración, compilada a mano…).
/// Mantiene el sufijo `-public` en los manifiestos de `repo.cucudrive.com/app/` por compatibilidad
/// con todas las instalaciones existentes.
String? updatePlatform() {
  if (isPlayStoreBuild) return null;
  final forced = Platform.environment['CUCU_UPDATE_PLATFORM'];
  if (forced != null && forced.isNotEmpty) return forced;
  if (!kReleaseMode) return null;
  if (Platform.isAndroid) return 'android-arm64-public';
  if (Platform.isLinux && Platform.resolvedExecutable.startsWith(_debDir)) {
    return 'linux-amd64-$linuxPkgFormat-public';
  }
  return null;
}

/// "1.14.3" → [1, 14, 3]; lo que no es número cuenta como 0.
List<int> _parts(String v) {
  final l = v.trim().split(RegExp(r'[.+-]')).take(3).map((x) => int.tryParse(x) ?? 0).toList();
  while (l.length < 3) {
    l.add(0);
  }
  return l;
}

/// ¿Es [nueva] posterior a [actual]?
bool isNewerVersion(String nueva, String actual) {
  final a = _parts(nueva), b = _parts(actual);
  for (var i = 0; i < 3; i++) {
    if (a[i] != b[i]) return a[i] > b[i];
  }
  return false;
}

Uint8List _hex(String h) =>
    Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);

class UpdateInfo {
  const UpdateInfo({required this.version, required this.notes, required this.name, required this.sha256, required this.size});
  final String version;
  final String notes;
  final String name;
  final String sha256;
  final int size;
}

/// Comprueba la firma y lee el manifiesto. Lanza una excepción si algo no cuadra.
UpdateInfo verifyManifest(Uint8List json, Uint8List sig, {String publicKey = updatePublicKey}) {
  if (sig.length != 64 || !ed.verify(ed.PublicKey(_hex(publicKey)), json, sig)) {
    throw Exception('la firma de la actualización no es válida');
  }
  final m = jsonDecode(utf8.decode(json));
  if (m is! Map || m['version'] is! String || m['file'] is! Map) throw Exception('manifiesto de actualización dañado');
  final f = m['file'] as Map;
  final name = f['name'], hash = f['sha256'], size = f['size'];
  final nameOk = name is String && RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$').hasMatch(name);
  if (!nameOk || hash is! String || !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hash) || size is! int || size <= 0 || size > _maxPackage) {
    throw Exception('manifiesto de actualización dañado');
  }
  return UpdateInfo(version: m['version'] as String, notes: '${m['notes'] ?? ''}', name: name, sha256: hash.toLowerCase(), size: size);
}

/// Busca versión nueva al arrancar (al minuto) y cada 6 horas, salvo que se desactive en Ajustes.
class Updater extends ChangeNotifier {
  Updater({required this.supportDir, required this.downloadDir, this.server = updateServer, String? platform})
      : platform = platform ?? updatePlatform();

  final Directory supportDir;
  final Directory downloadDir;
  final String server;
  final String? platform;

  UpdateInfo? available;
  DateTime? lastCheck;
  String? lastError;
  bool enabled = true;
  bool installing = false;
  double? progress;
  Timer? _timer;
  Timer? _first;

  bool get supported => platform != null;
  File get _prefs => File(p.join(supportDir.path, 'actualizaciones.json'));

  void start() {
    try {
      enabled = (jsonDecode(_prefs.readAsStringSync()) as Map)['enabled'] != false;
    } catch (_) {
      enabled = true;
    }
    _schedule();
  }

  void _schedule() {
    _first?.cancel();
    _timer?.cancel();
    _first = _timer = null;
    if (!supported || !enabled) return;
    _first = Timer(const Duration(minutes: 1), () => check().catchError((_) => null));
    _timer = Timer.periodic(const Duration(hours: 6), (_) => check().catchError((_) => null));
  }

  void setEnabled(bool on) {
    enabled = on;
    if (!on) available = null;
    try {
      _prefs.parent.createSync(recursive: true);
      _prefs.writeAsStringSync(jsonEncode({'enabled': on}));
    } catch (_) {}
    _schedule();
    notifyListeners();
  }

  Future<Uint8List> _fetch(http.Client c, String url, int max) async {
    final r = await c.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    if (r.bodyBytes.length > max) throw Exception('respuesta demasiado grande');
    return r.bodyBytes;
  }

  /// Devuelve la versión nueva, o null si está al día.
  Future<UpdateInfo?> check() async {
    final plat = platform;
    if (plat == null) return null;
    final c = http.Client();
    try {
      final json = await _fetch(c, '${server}latest-$plat.json', 64 << 10);
      final sig = await _fetch(c, '${server}latest-$plat.json.sig', 1 << 10);
      final m = verifyManifest(json, sig);
      available = isNewerVersion(m.version, appVersion) ? m : null;
      lastError = null;
      return available;
    } catch (e) {
      lastError = '$e';
      debugPrint('cucu: actualización: $e');
      rethrow;
    } finally {
      lastCheck = DateTime.now();
      c.close();
      notifyListeners();
    }
  }

  /// Descarga el paquete comprobando tamaño y SHA-256. Devuelve la ruta.
  @visibleForTesting
  Future<File> download(UpdateInfo u) => _download(u);

  Future<File> _download(UpdateInfo u) async {
    await downloadDir.create(recursive: true);
    final dest = File(p.join(downloadDir.path, u.name));
    final part = File('${dest.path}.part');
    final c = http.Client();
    IOSink? out;
    try {
      final r = await c.send(http.Request('GET', Uri.parse('$server${u.name}')));
      if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
      out = part.openWrite();
      final sink = _DigestSink();
      final hasher = sha256.startChunkedConversion(sink);
      var n = 0;
      await for (final chunk in r.stream) {
        n += chunk.length;
        if (n > u.size) throw Exception('la descarga es más grande de lo esperado');
        hasher.add(chunk);
        out.add(chunk);
        progress = n / u.size;
        notifyListeners();
      }
      await out.close();
      out = null;
      hasher.close();
      if (n != u.size || sink.value.toString() != u.sha256) {
        throw Exception('la descarga no coincide con la versión firmada');
      }
      return await part.rename(dest.path);
    } catch (_) {
      await out?.close();
      if (await part.exists()) await part.delete();
      rethrow;
    } finally {
      c.close();
    }
  }

  /// Descarga, comprueba e instala. En el PC pide la contraseña (pkexec) y vuelve a abrir CucuDrive;
  /// en Android abre el instalador del sistema (hay que pulsar «Actualizar»).
  Future<void> install() async {
    if (isPlayStoreBuild) return;
    final u = available;
    if (u == null || installing) return;
    installing = true;
    progress = 0;
    notifyListeners();
    try {
      final file = await _download(u);
      if (Platform.isAndroid) {
        final r = await const MethodChannel('cucu/android').invokeMethod<String>('installApk', file.path);
        if (r == 'permission') {
          throw Exception('Permite a CucuDrive instalar aplicaciones (se acaba de abrir el ajuste) y vuelve a pulsar «Actualizar».');
        }
        if (r != 'ok') throw Exception('no se pudo abrir el instalador');
        return;
      }
      // apt-get (Ubuntu/Debian) o dnf (Fedora) instalan el paquete local y resuelven dependencias.
      final pkgCmd = linuxPkgFormat == 'rpm'
          ? ['dnf', 'install', '-y', file.path]
          : ['apt-get', 'install', '-y', file.path];
      final r = await Process.run('pkexec', pkgCmd);
      try {
        await file.delete();
      } catch (_) {}
      if (r.exitCode == 126 || r.exitCode == 127) throw Exception('instalación cancelada');
      if (r.exitCode != 0) throw Exception('no se pudo instalar: ${r.stderr}'.trim());
      // Arranca la versión nueva cuando esta haya cerrado.
      await Process.start('sh', ['-c', 'sleep 2; exec ${_debDir}cucu_drive'], mode: ProcessStartMode.detached);
      exit(0);
    } finally {
      installing = false;
      progress = null;
      notifyListeners();
    }
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// El de la app (lo crea main.dart); null en los tests.
Updater? appUpdater;
