import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ed25519_edwards/ed25519_edwards.dart' as ed;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

/// Versión de CucuDrive TV inyectada al compilar (`--dart-define=APP_VERSION=...`).
const String tvAppVersion = String.fromEnvironment('APP_VERSION', defaultValue: '1.1.5');

/// Servidor oficial de actualizaciones de CucuDrive (mismo endpoint que PC y móvil).
const String tvUpdateServer =
    String.fromEnvironment('UPDATE_SERVER', defaultValue: 'https://repo.cucudrive.com/app/');

/// Clave pública Ed25519 oficial de CucuDrive (idéntica a `app/lib/update.dart`).
const String tvUpdatePublicKey =
    '68a88183a556b1ccb2e1ff6b49aee1acb7e435e46735a310574947d008fc89c1';

const int _maxTvPackageBytes = 300 << 20;

/// Plataforma de actualizaciones para CucuDrive TV (`latest-android-tv.json`).
String? tvUpdatePlatform() {
  final forced = Platform.environment['CUCU_TV_UPDATE_PLATFORM'];
  if (forced != null && forced.isNotEmpty) return forced;
  if (!kReleaseMode) return null;
  if (Platform.isAndroid) return 'android-tv';
  return null;
}

List<int> _versionParts(String v) {
  final l = v.trim().split(RegExp(r'[.+-]')).take(3).map((x) => int.tryParse(x) ?? 0).toList();
  while (l.length < 3) {
    l.add(0);
  }
  return l;
}

/// ¿Es [nueva] estrictamente posterior a [actual]?
bool isNewerTvVersion(String nueva, String actual) {
  final a = _versionParts(nueva);
  final b = _versionParts(actual);
  for (var i = 0; i < 3; i++) {
    if (a[i] != b[i]) return a[i] > b[i];
  }
  return false;
}

Uint8List _hexToBytes(String h) => Uint8List.fromList([
      for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16),
    ]);

class TvUpdateInfo {
  const TvUpdateInfo({
    required this.version,
    required this.notes,
    required this.name,
    required this.sha256,
    required this.size,
  });

  final String version;
  final String notes;
  final String name;
  final String sha256;
  final int size;
}

/// Verifica la firma Ed25519 del manifiesto JSON y valida nombre, SHA-256 y tamaño.
TvUpdateInfo verifyTvManifest(
  Uint8List jsonBytes,
  Uint8List sigBytes, {
  String publicKey = tvUpdatePublicKey,
}) {
  if (sigBytes.length != 64 || !ed.verify(ed.PublicKey(_hexToBytes(publicKey)), jsonBytes, sigBytes)) {
    throw Exception('La firma de la actualización no es válida.');
  }
  final m = jsonDecode(utf8.decode(jsonBytes));
  if (m is! Map || m['version'] is! String || m['file'] is! Map) {
    throw Exception('Manifiesto de actualización dañado.');
  }
  final f = m['file'] as Map;
  final name = f['name'];
  final hash = f['sha256'];
  final size = f['size'];
  final nameOk = name is String && RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$').hasMatch(name);
  if (!nameOk ||
      hash is! String ||
      !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hash) ||
      size is! int ||
      size <= 0 ||
      size > _maxTvPackageBytes) {
    throw Exception('Manifiesto de actualización dañado.');
  }
  return TvUpdateInfo(
    version: m['version'] as String,
    notes: '${m['notes'] ?? ''}',
    name: name,
    sha256: hash.toLowerCase(),
    size: size,
  );
}

/// Comprueba y descarga actualizaciones firmadas de CucuDrive TV desde `repo.cucudrive.com/app/`.
class TvUpdater extends ChangeNotifier {
  TvUpdater({
    required this.supportDir,
    required this.downloadDir,
    this.server = tvUpdateServer,
    this.currentVersion = tvAppVersion,
    this.publicKey = tvUpdatePublicKey,
    String? platform,
  }) : platform = platform ?? tvUpdatePlatform();

  final Directory supportDir;
  final Directory downloadDir;
  final String server;
  final String currentVersion;
  final String publicKey;
  final String? platform;

  TvUpdateInfo? available;
  DateTime? lastCheck;
  String? lastError;
  bool enabled = true;
  bool checking = false;
  bool installing = false;
  double? progress;

  Timer? _firstTimer;
  Timer? _periodicTimer;

  bool get supported => platform != null;
  File get _prefsFile => File(p.join(supportDir.path, 'tv_updates.json'));

  void start() {
    try {
      if (_prefsFile.existsSync()) {
        enabled = (jsonDecode(_prefsFile.readAsStringSync()) as Map)['enabled'] != false;
      }
    } catch (_) {
      enabled = true;
    }
    _schedule();
  }

  void _schedule() {
    _firstTimer?.cancel();
    _periodicTimer?.cancel();
    _firstTimer = _periodicTimer = null;
    if (!supported || !enabled) return;
    _firstTimer = Timer(const Duration(seconds: 3), () => check().catchError((_) => null));
    _periodicTimer = Timer.periodic(const Duration(hours: 6), (_) => check().catchError((_) => null));
  }

  void setEnabled(bool on) {
    enabled = on;
    if (!on) available = null;
    try {
      _prefsFile.parent.createSync(recursive: true);
      _prefsFile.writeAsStringSync(jsonEncode({'enabled': on}));
    } catch (_) {}
    _schedule();
    notifyListeners();
  }

  Future<Uint8List> _fetch(http.Client client, String url, int maxBytes) async {
    final resp = await client.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
    if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
    if (resp.bodyBytes.length > maxBytes) throw Exception('Respuesta demasiado grande.');
    return resp.bodyBytes;
  }

  Future<TvUpdateInfo?> check() async {
    final plat = platform;
    if (plat == null) return null;
    checking = true;
    lastError = null;
    notifyListeners();

    final client = http.Client();
    try {
      final jsonBytes = await _fetch(client, '${server}latest-$plat.json', 64 << 10);
      final sigBytes = await _fetch(client, '${server}latest-$plat.json.sig', 1 << 10);
      final manifest = verifyTvManifest(jsonBytes, sigBytes, publicKey: publicKey);
      available = isNewerTvVersion(manifest.version, currentVersion) ? manifest : null;
      lastError = null;
      return available;
    } catch (e) {
      lastError = '$e'.replaceFirst('Exception: ', '');
      rethrow;
    } finally {
      checking = false;
      lastCheck = DateTime.now();
      client.close();
      notifyListeners();
    }
  }

  @visibleForTesting
  Future<File> download(TvUpdateInfo u) => _download(u);

  Future<File> _download(TvUpdateInfo u) async {
    await downloadDir.create(recursive: true);
    final dest = File(p.join(downloadDir.path, u.name));
    final part = File('${dest.path}.part');
    final client = http.Client();
    IOSink? out;
    try {
      final resp = await client.send(http.Request('GET', Uri.parse('$server${u.name}')));
      if (resp.statusCode != 200) throw Exception('HTTP ${resp.statusCode}');
      out = part.openWrite();
      final sink = _TvDigestSink();
      final hasher = sha256.startChunkedConversion(sink);
      var downloaded = 0;
      await for (final chunk in resp.stream) {
        downloaded += chunk.length;
        if (downloaded > u.size) {
          throw Exception('La descarga es más grande de lo esperado.');
        }
        hasher.add(chunk);
        out.add(chunk);
        progress = downloaded / u.size;
        notifyListeners();
      }
      await out.close();
      out = null;
      hasher.close();
      if (downloaded != u.size || sink.value.toString() != u.sha256) {
        throw Exception('La descarga no coincide con la versión firmada.');
      }
      return await part.rename(dest.path);
    } catch (_) {
      await out?.close();
      if (await part.exists()) await part.delete();
      rethrow;
    } finally {
      client.close();
    }
  }

  /// Descarga el APK verificado y abre el instalador nativo de Android TV.
  Future<void> install() async {
    final u = available;
    if (u == null || installing) return;
    installing = true;
    progress = 0;
    lastError = null;
    notifyListeners();
    try {
      final apkFile = await _download(u);
      final res = await const MethodChannel('com.cucudrive.tv/updater')
          .invokeMethod<String>('installApk', apkFile.path);
      if (res == 'permission') {
        throw Exception(
          'Activa el permiso para instalar aplicaciones en CucuDrive (se acaba de abrir el ajuste) y vuelve a pulsar «Descargar e instalar».',
        );
      }
      if (res != 'ok') {
        throw Exception('No se pudo abrir el instalador de Android TV.');
      }
    } catch (e) {
      lastError = '$e'.replaceFirst('Exception: ', '');
      rethrow;
    } finally {
      installing = false;
      progress = null;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _firstTimer?.cancel();
    _periodicTimer?.cancel();
    super.dispose();
  }
}

class _TvDigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
