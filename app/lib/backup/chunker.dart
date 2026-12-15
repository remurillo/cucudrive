import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Resultado de un bloque generado por [FastCdcChunker].
class DataChunk {
  const DataChunk({
    required this.bytes,
    required this.sha256Hex,
  });

  final Uint8List bytes;
  final String sha256Hex;
  int get size => bytes.length;
}

/// Segmentador por contenido (Content-Defined Chunking — FastCDC con Gear rolling hash).
/// Permite deduplicación por extensiones de datos: insertar o borrar bytes al inicio de
/// un archivo resincroniza los límites de bloque automáticamente para conservar intacta
/// la mayoría de los bloques posteriores.
class FastCdcChunker {
  FastCdcChunker({
    this.minSize = defaultMinSize,
    this.avgSize = defaultAvgSize,
    this.maxSize = defaultMaxSize,
  })  : assert(minSize > 0 && minSize < avgSize && avgSize <= maxSize),
        _maskSmall = _maskForAvg(avgSize << 1),
        _maskLarge = _maskForAvg(avgSize >> 1);

  static const int defaultMinSize = 64 * 1024; // 64 KiB
  static const int defaultAvgSize = 256 * 1024; // 256 KiB
  static const int defaultMaxSize = 1024 * 1024; // 1 MiB

  final int minSize;
  final int avgSize;
  final int maxSize;
  final int _maskSmall;
  final int _maskLarge;

  /// Tabla Gear determinista de 256 constantes de 32 bits (generada con SplitMix32).
  static final Uint32List _gearTable = _buildGearTable();

  static Uint32List _buildGearTable() {
    final table = Uint32List(256);
    var state = 0x9E3779B9;
    for (var i = 0; i < 256; i++) {
      state = (state + 0x9E3779B9) & 0xFFFFFFFF;
      var z = state;
      z = (((z ^ (z >> 16)) * 0x85EBCA6B) & 0xFFFFFFFF);
      z = (((z ^ (z >> 13)) * 0xC2B2AE35) & 0xFFFFFFFF);
      table[i] = (z ^ (z >> 16)) & 0xFFFFFFFF;
    }
    return table;
  }

  /// Calcula una máscara de bits con ~log2(target) bits activos distribuidos para Gear hash.
  static int _maskForAvg(int target) {
    var bits = 0;
    var v = target > 1 ? target : 2;
    while (v > 1) {
      v >>= 1;
      bits++;
    }
    bits = bits.clamp(4, 24);
    // Usamos los bits altos del entero de 32 bits (donde se acumulan más bytes en Gear).
    return ((1 << bits) - 1) << (32 - bits);
  }

  /// Segmenta un archivo en streaming leyendo bloques controlados para no saturar la RAM.
  Stream<DataChunk> chunkFile(File file) async* {
    final raf = await file.open(mode: FileMode.read);
    try {
      final readBuf = Uint8List(maxSize);
      var bufLen = 0;
      var eof = false;

      while (true) {
        if (!eof && bufLen < maxSize) {
          final read = await raf.readInto(readBuf, bufLen, maxSize);
          if (read == 0) {
            eof = true;
          } else {
            bufLen += read;
          }
        }
        if (bufLen == 0) break;

        final cut = _findCutPoint(readBuf, bufLen, isEof: eof);
        final slice = readBuf.sublist(0, cut);
        final hash = sha256.convert(slice).toString();
        yield DataChunk(bytes: slice, sha256Hex: hash);

        final remaining = bufLen - cut;
        if (remaining > 0) {
          readBuf.setRange(0, remaining, readBuf, cut);
        }
        bufLen = remaining;
        if (eof && bufLen == 0) break;
      }
    } finally {
      await raf.close();
    }
  }

  /// Segmenta cualquier flujo de bytes (p. ej. un archivo remoto SFTP) en streaming
  /// produciendo cortes FastCDC idénticos a [chunkFile] sin saturar la memoria RAM.
  Stream<DataChunk> chunkStream(Stream<List<int>> input) async* {
    final readBuf = Uint8List(maxSize);
    var bufLen = 0;

    await for (final packet in input) {
      var offset = 0;
      while (offset < packet.length) {
        final space = maxSize - bufLen;
        final toCopy = (packet.length - offset) < space ? (packet.length - offset) : space;
        readBuf.setRange(bufLen, bufLen + toCopy, packet, offset);
        bufLen += toCopy;
        offset += toCopy;

        if (bufLen == maxSize) {
          final cut = _findCutPoint(readBuf, bufLen, isEof: false);
          final slice = readBuf.sublist(0, cut);
          final hash = sha256.convert(slice).toString();
          yield DataChunk(bytes: slice, sha256Hex: hash);

          final remaining = bufLen - cut;
          if (remaining > 0) {
            readBuf.setRange(0, remaining, readBuf, cut);
          }
          bufLen = remaining;
        }
      }
    }

    // Drenar los bytes finales al llegar a EOF
    while (bufLen > 0) {
      final cut = _findCutPoint(readBuf, bufLen, isEof: true);
      final slice = readBuf.sublist(0, cut);
      final hash = sha256.convert(slice).toString();
      yield DataChunk(bytes: slice, sha256Hex: hash);

      final remaining = bufLen - cut;
      if (remaining > 0) {
        readBuf.setRange(0, remaining, readBuf, cut);
      }
      bufLen = remaining;
    }
  }

  /// Segmenta un buffer en memoria (útil para tests y buffers pequeños).
  List<DataChunk> chunkBytes(Uint8List data) {
    final result = <DataChunk>[];
    var offset = 0;
    while (offset < data.length) {
      final view = Uint8List.sublistView(data, offset);
      final cut = _findCutPoint(view, view.length, isEof: true);
      final slice = Uint8List.fromList(data.sublist(offset, offset + cut));
      result.add(DataChunk(bytes: slice, sha256Hex: sha256.convert(slice).toString()));
      offset += cut;
    }
    return result;
  }

  int _findCutPoint(Uint8List data, int len, {required bool isEof}) {
    if (len <= minSize) {
      return isEof ? len : len;
    }
    final limit = len < maxSize ? len : maxSize;
    final normalLimit = avgSize < limit ? avgSize : limit;
    var fp = 0;

    // Fase 1 (minSize..avgSize): máscara más estricta (normalización FastCDC)
    var i = minSize;
    for (; i < normalLimit; i++) {
      fp = ((fp << 1) + _gearTable[data[i]]) & 0xFFFFFFFF;
      if ((fp & _maskSmall) == 0) {
        return i + 1;
      }
    }

    // Fase 2 (avgSize..maxSize): máscara más permisiva para acotar el máximo
    for (; i < limit; i++) {
      fp = ((fp << 1) + _gearTable[data[i]]) & 0xFFFFFFFF;
      if ((fp & _maskLarge) == 0) {
        return i + 1;
      }
    }

    return limit;
  }
}

/// Utilidades de compresión inteligente Zlib para bloques de backup.
class BackupCompression {
  BackupCompression._();

  static final ZLibCodec _zlib = ZLibCodec(level: 6);

  static const Set<String> _alreadyCompressedExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.heic',
    '.heif',
    '.avif',
    '.gif',
    '.mp4',
    '.m4v',
    '.mkv',
    '.mov',
    '.avi',
    '.webm',
    '.mp3',
    '.m4a',
    '.aac',
    '.ogg',
    '.opus',
    '.flac',
    '.zip',
    '.gz',
    '.tgz',
    '.bz2',
    '.xz',
    '.zst',
    '.7z',
    '.rar',
    '.deb',
    '.apk',
    '.jar',
    '.woff2',
  };

  /// Indica si merece la pena intentar comprimir un archivo según su extensión.
  static bool shouldAttemptCompression(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    return !_alreadyCompressedExtensions.contains(ext);
  }

  /// Comprime `raw` con Zlib solo si realmente reduce al menos un 5 % del tamaño.
  static ({Uint8List data, bool compressed}) compressSmart(
    Uint8List raw, {
    required bool allowCompression,
  }) {
    if (!allowCompression || raw.length < 128) {
      return (data: raw, compressed: false);
    }
    final encoded = Uint8List.fromList(_zlib.encode(raw));
    if (encoded.length < (raw.length * 0.95).floor()) {
      return (data: encoded, compressed: true);
    }
    return (data: raw, compressed: false);
  }

  /// Descomprime un bloque Zlib.
  static Uint8List decompress(Uint8List compressed) {
    return Uint8List.fromList(_zlib.decode(compressed));
  }
}
