import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

/// Umbral a partir del cual el cálculo MD5 se delega a un Isolate secundario
/// para no congelar la interfaz de Flutter con archivos grandes.
const int _isolateMd5ThresholdBytes = 4 * 1024 * 1024;

Future<String> _computeMd5InIsolate(String path) async {
  final digest = await md5.bind(File(path).openRead()).first;
  return digest.toString().toLowerCase();
}

/// Caché en memoria de hashes MD5 indexada por ruta absoluta + tamaño + mtime
/// para evitar releer archivos del disco que no se han modificado.
class Md5Cache {
  final Map<String, ({int size, int mtimeMs, String md5})> _cache = {};

  Future<String> hashFile(File file) async {
    final path = file.path;
    for (var attempt = 0; attempt < 2; attempt++) {
      final statBefore = await file.stat();
      final size = statBefore.size;
      final mtimeMs = statBefore.modified.millisecondsSinceEpoch;

      final cached = _cache[path];
      if (cached != null && cached.size == size && cached.mtimeMs == mtimeMs) {
        return cached.md5;
      }

      final String hex;
      if (size > _isolateMd5ThresholdBytes) {
        hex = await Isolate.run(() => _computeMd5InIsolate(path));
      } else {
        final digest = await md5.bind(file.openRead()).first;
        hex = digest.toString().toLowerCase();
      }

      // Verificar que el archivo no fue modificado mientras se calculaba su MD5
      final statAfter = await file.stat();
      if (statAfter.size == size && statAfter.modified.millisecondsSinceEpoch == mtimeMs) {
        _cache[path] = (size: size, mtimeMs: mtimeMs, md5: hex);
        return hex;
      }
      _cache.remove(path);
      if (attempt == 1) {
        return hex;
      }
    }
    throw StateError('No se pudo calcular el hash MD5 de $path');
  }

  void seed(String path, {required int size, required int mtimeMs, required String md5}) {
    if (md5.isEmpty) return;
    _cache[path] = (size: size, mtimeMs: mtimeMs, md5: md5);
  }

  void invalidate(String path) => _cache.remove(path);

  void clear() => _cache.clear();
}
