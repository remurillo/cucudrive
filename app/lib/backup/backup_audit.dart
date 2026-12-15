import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Tipo de acción individual registrada en el log de auditoría de una ejecución de plan.
enum AuditEntryAction {
  info('INFO'),
  uploaded('SUBIDO'),
  skippedUnchanged('OMITIDO'),
  excluded('EXCLUIDO'),
  deleted('INACTIVADO'),
  keptMissing('CONSERVADO'),
  restored('RESTAURADO'),
  skippedExisting('OMITIDO_EXISTE'),
  symlink('SYMLINK'),
  hardlink('HARDLINK'),
  metadata('METADATOS'),
  verifiedOk('VERIFICADO'),
  verifiedError('CORRUPTO'),
  paused('PAUSADO'),
  resumed('REANUDADO'),
  warning('AVISO'),
  error('ERROR');

  const AuditEntryAction(this.tag);
  final String tag;

  static AuditEntryAction fromName(String? name) {
    return AuditEntryAction.values.firstWhere(
      (a) => a.name == name,
      orElse: () => AuditEntryAction.info,
    );
  }
}

/// Línea estructurada del registro de auditoría de una ejecución.
class BackupAuditEntry {
  const BackupAuditEntry({
    required this.timestamp,
    required this.action,
    required this.message,
    this.path,
    this.bytes,
  });

  final DateTime timestamp;
  final AuditEntryAction action;
  final String message;
  final String? path;
  final int? bytes;

  Map<String, dynamic> toJson() => {
        't': timestamp.toUtc().toIso8601String(),
        'a': action.name,
        'm': message,
        if (path != null) 'p': path,
        if (bytes != null) 'b': bytes,
      };

  factory BackupAuditEntry.fromJson(Map<String, dynamic> json) {
    return BackupAuditEntry(
      timestamp: DateTime.tryParse(json['t'] as String? ?? '') ?? DateTime.now(),
      action: AuditEntryAction.fromName(json['a'] as String?),
      message: json['m'] as String? ?? '',
      path: json['p'] as String?,
      bytes: json['b'] as int?,
    );
  }

  String toReadableLine() {
    final l = timestamp.toLocal();
    final ts =
        '${l.year}-${l.month.toString().padLeft(2, '0')}-${l.day.toString().padLeft(2, '0')} '
        '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}:${l.second.toString().padLeft(2, '0')}';
    final pathPart = path != null && path!.isNotEmpty ? ' · $path' : '';
    final bytesPart = bytes != null && bytes! > 0 ? ' (${_fmtBytes(bytes!)})' : '';
    return '[$ts] [${action.tag}]$pathPart$bytesPart — $message';
  }

  static String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

/// Escritor en streaming de auditoría por ejecución (`<supportDir>/backups_audit/<eventId>.jsonl`).
/// Escribe en bloque/streaming para mantener el consumo de RAM mínimo incluso con miles de archivos.
class BackupAuditWriter {
  BackupAuditWriter({
    required Directory auditDir,
    required this.eventId,
  }) : _file = File(p.join(auditDir.path, '$eventId.jsonl'));

  final String eventId;
  final File _file;
  final List<String> _buffer = [];
  Future<void> _flushChain = Future<void>.value();
  int _count = 0;
  int _warningCount = 0;
  bool _closed = false;

  /// Número total de entradas registradas en este log.
  int get count => _count;

  /// Número de entradas de tipo [AuditEntryAction.warning] registradas en este log.
  int get warningCount => _warningCount;
  File get file => _file;

  /// Límite de líneas para evitar archivos de gigabytes en backups masivos de millones de ficheros.
  static const int maxLinesPerRun = 25000;
  bool _truncatedNoticeAdded = false;

  void add(
    AuditEntryAction action,
    String message, {
    String? path,
    int? bytes,
  }) {
    if (_closed) return;
    if (action == AuditEntryAction.warning) {
      _warningCount++;
    }
    if (_count >= maxLinesPerRun) {
      if (!_truncatedNoticeAdded) {
        _truncatedNoticeAdded = true;
        final notice = BackupAuditEntry(
          timestamp: DateTime.now().toUtc(),
          action: AuditEntryAction.info,
          message: 'Log limitado a $maxLinesPerRun entradas detalladas para proteger espacio en disco.',
        );
        _buffer.add(jsonEncode(notice.toJson()));
        _count++;
        _scheduleAsyncFlush();
      }
      return;
    }
    final entry = BackupAuditEntry(
      timestamp: DateTime.now().toUtc(),
      action: action,
      message: message,
      path: path,
      bytes: bytes,
    );
    _buffer.add(jsonEncode(entry.toJson()));
    _count++;
    if (_buffer.length >= 200) {
      _scheduleAsyncFlush();
    }
  }

  void _scheduleAsyncFlush() {
    if (_buffer.isEmpty) return;
    final batch = '${_buffer.join('\n')}\n';
    _buffer.clear();
    _flushChain = _flushChain.then((_) async {
      try {
        await _file.parent.create(recursive: true);
        await _file.writeAsString(batch, mode: FileMode.append, flush: false);
      } catch (_) {}
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_buffer.isNotEmpty) {
      final batch = '${_buffer.join('\n')}\n';
      _buffer.clear();
      _flushChain = _flushChain.then((_) async {
        try {
          await _file.parent.create(recursive: true);
          await _file.writeAsString(batch, mode: FileMode.append, flush: true);
        } catch (_) {}
      });
    }
    await _flushChain;
  }

  /// Lee todas las entradas de un archivo de auditoría existente.
  static Future<List<BackupAuditEntry>> loadEntries(Directory auditDir, String eventId) async {
    final file = File(p.join(auditDir.path, '$eventId.jsonl'));
    if (!await file.exists()) return const [];
    try {
      final lines = await file.readAsLines();
      final result = <BackupAuditEntry>[];
      for (final line in lines) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          result.add(BackupAuditEntry.fromJson(jsonDecode(trimmed) as Map<String, dynamic>));
        } catch (_) {}
      }
      return result;
    } catch (_) {
      return const [];
    }
  }

  /// Borra archivos de auditoría que ya no corresponden a ningún evento activo.
  static Future<void> pruneOrphanLogs(Directory auditDir, Set<String> keepEventIds) async {
    try {
      if (!await auditDir.exists()) return;
      await for (final entity in auditDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.endsWith('.jsonl')) continue;
        final id = name.substring(0, name.length - 6);
        if (!keepEventIds.contains(id)) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }
}
