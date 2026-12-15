import 'backup_models.dart';

/// Resultado de evaluar la retención Activo / Inactivo sobre el índice de versiones.
class VersionRetentionEvaluation {
  const VersionRetentionEvaluation({
    required this.keptByPath,
    required this.expiredVersions,
    required this.keptVersionsCount,
  });

  final Map<String, List<FileVersionRecord>> keptByPath;
  final List<FileVersionRecord> expiredVersions;
  final int keptVersionsCount;
}

/// Evaluador determinista de retención por ciclo de vida **Activo / Inactivo** de cada archivo:
/// - **Activo** (`deactivatedAt == null`, el archivo sigue existiendo en el PC): **nunca caduca**.
/// - **Inactivo por modificación** (sustituido por una versión más nueva):
///   se limita por `maxVersionsExists` y `retainExtraDays` contando **desde `deactivatedAt`**.
/// - **Inactivo por eliminación** (el archivo dejó de existir en el PC):
///   la última copia se conserva durante `retainOnlyDays` contando **desde `deactivatedAt`**
///   (el día en que se detectó el borrado), y las versiones extra anteriores hasta `maxVersionsDeleted`
///   y `retainExtraDays`.
class RetentionEngine {
  RetentionEngine._();

  static VersionRetentionEvaluation evaluateFileVersions({
    required BackupVersionIndex index,
    required RetentionPolicy policy,
    DateTime? now,
  }) {
    final refNow = (now ?? DateTime.now()).toUtc();
    final keptByPath = <String, List<FileVersionRecord>>{};
    final expired = <FileVersionRecord>[];
    var keptTotal = 0;

    for (final kv in index.versionsByPath.entries) {
      final path = kv.key;
      final versions = List<FileVersionRecord>.from(kv.value)
        // Ordenar más reciente primero (la versión activa siempre queda primera)
        ..sort((a, b) {
          if (a.isActive != b.isActive) return a.isActive ? -1 : 1;
          return b.backedUpAt.compareTo(a.backedUpAt);
        });

      if (versions.isEmpty) continue;

      if (policy.isUnlimited) {
        keptByPath[path] = versions;
        keptTotal += versions.length;
        continue;
      }

      final hasActive = versions.any((v) => v.isActive);
      final keptForPath = <FileVersionRecord>[];

      if (hasActive) {
        // Caso A: el archivo EXISTE en el PC.
        // Regla inviolable: la versión activa jamás caduca.
        for (final v in versions) {
          if (v.isActive) {
            keptForPath.add(v);
            continue;
          }
          // Versión inactiva por modificación
          final withinCount = policy.maxVersionsExists == null ||
              keptForPath.length < policy.maxVersionsExists!;
          final withinDays = policy.retainExtraDays == null ||
              v.deactivatedAt == null ||
              !refNow.isAfter(
                v.deactivatedAt!.toUtc().add(Duration(days: policy.retainExtraDays!)),
              );

          if (withinCount && withinDays) {
            keptForPath.add(v);
          } else {
            expired.add(v);
          }
        }
      } else {
        // Caso B: el archivo fue ELIMINADO del PC (todas sus versiones son inactivas).
        if (policy.maxVersionsDeleted == 0) {
          expired.addAll(versions);
        } else {
          for (var i = 0; i < versions.length; i++) {
            final v = versions[i];
            final deact = (v.deactivatedAt ?? v.backedUpAt).toUtc();

            if (i == 0) {
              // Última versión del archivo borrado -> aplica `retainOnlyDays` desde la fecha de borrado
              final withinOnlyDays = policy.retainOnlyDays == null ||
                  !refNow.isAfter(deact.add(Duration(days: policy.retainOnlyDays!)));
              if (withinOnlyDays) {
                keptForPath.add(v);
              } else {
                expired.add(v);
              }
            } else {
              // Versiones anteriores adicionales de un archivo borrado -> `maxVersionsDeleted` + `retainExtraDays`
              final withinCount = policy.maxVersionsDeleted == null ||
                  keptForPath.length < policy.maxVersionsDeleted!;
              final withinExtraDays = policy.retainExtraDays == null ||
                  !refNow.isAfter(deact.add(Duration(days: policy.retainExtraDays!)));
              if (withinCount && withinExtraDays) {
                keptForPath.add(v);
              } else {
                expired.add(v);
              }
            }
          }
        }
      }

      if (keptForPath.isNotEmpty) {
        keptByPath[path] = keptForPath;
        keptTotal += keptForPath.length;
      }
    }

    return VersionRetentionEvaluation(
      keptByPath: keptByPath,
      expiredVersions: expired,
      keptVersionsCount: keptTotal,
    );
  }
}
