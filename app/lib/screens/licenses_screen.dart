import 'package:flutter/foundation.dart' show LicenseEntry, LicenseRegistry;
import 'package:material_ui/material_ui.dart';

import '../i18n.dart';
import '../models.dart';
import '../theme.dart';
import '../widgets.dart';

/// Pantalla propia de Licencias de código abierto completamente en español,
/// leyendo directamente de [LicenseRegistry.licenses] e integrada con el estilo CucuDrive.
class OpenSourceLicensesScreen extends StatefulWidget {
  const OpenSourceLicensesScreen({super.key});

  static Future<void> open(BuildContext context) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const OpenSourceLicensesScreen(),
      ),
    );
  }

  @override
  State<OpenSourceLicensesScreen> createState() => _OpenSourceLicensesScreenState();
}

class _OpenSourceLicensesScreenState extends State<OpenSourceLicensesScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  late final Future<Map<String, List<LicenseEntry>>> _licensesFuture;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _licensesFuture = _loadLicenses();
  }

  Future<Map<String, List<LicenseEntry>>> _loadLicenses() async {
    final grouped = <String, List<LicenseEntry>>{};
    await for (final entry in LicenseRegistry.licenses) {
      for (final pkg in entry.packages) {
        grouped.putIfAbsent(pkg, () => <LicenseEntry>[]).add(entry);
      }
    }
    final sortedKeys = grouped.keys.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return {for (final k in sortedKeys) k: grouped[k]!};
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    return ListenableBuilder(
      listenable: CucuI18n.instance,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: Text(tr('settings.licenses_title')),
        ),
        body: FutureBuilder<Map<String, List<LicenseEntry>>>(
        future: _licensesFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          final allPackages = snapshot.data ?? const <String, List<LicenseEntry>>{};
          final q = _query.trim().toLowerCase();
          final filteredNames = q.isEmpty
              ? allPackages.keys.toList()
              : allPackages.keys.where((name) => name.toLowerCase().contains(q)).toList();

          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: ListView(
                padding: EdgeInsets.symmetric(
                  horizontal: isWide ? 24 : 12,
                  vertical: 14,
                ),
                children: [
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              'CucuDrive',
                              style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: cucuBlue.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                'v$appVersion',
                                style: t.labelSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: cucuBlue,
                                ),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: scheme.tertiaryContainer.withValues(alpha: 0.75),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                'GNU GPLv3',
                                style: t.labelSmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onTertiaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => openExternalUrl(cucuSoftwareUrl),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1),
                            child: Text(
                              tr('settings.about_dev'),
                              style: t.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: scheme.onSurface,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 2),
                        const CucuDriveWebLink(),
                        const SizedBox(height: 2),
                        const CucuDriveGithubLink(),
                        const SizedBox(height: 6),
                        Text(
                          tr('settings.about_copyright'),
                          style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          tr('settings.about_oss_desc'),
                          style: t.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _searchCtrl,
                    onChanged: (v) => setState(() => _query = v),
                    decoration: InputDecoration(
                      hintText: tr('settings.search_licenses_hint'),
                      prefixIcon: const Icon(Icons.search_rounded, size: 20),
                      suffixIcon: _query.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear_rounded, size: 18),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _query = '');
                              },
                            )
                          : null,
                      filled: true,
                      fillColor: scheme.surfaceContainerHigh,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(
                          color: scheme.outlineVariant.withValues(alpha: 0.4),
                        ),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: BorderSide(
                          color: scheme.outlineVariant.withValues(alpha: 0.4),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (filteredNames.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Center(
                        child: Text(
                          allPackages.isEmpty
                              ? 'No hay licencias adicionales registradas en este entorno.'
                              : 'No se encontraron paquetes para «$_query».',
                          style: t.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    )
                  else
                    Container(
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: scheme.outlineVariant.withValues(alpha: 0.45),
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        children: [
                          for (var i = 0; i < filteredNames.length; i++) ...[
                            if (i > 0)
                              Divider(
                                height: 1,
                                thickness: 1,
                                color: scheme.outlineVariant.withValues(alpha: 0.25),
                              ),
                            Builder(
                              builder: (ctx) {
                                final pkgName = filteredNames[i];
                                final entries = allPackages[pkgName]!;
                                final countLabel = entries.length == 1
                                    ? '1 licencia'
                                    : '${entries.length} licencias';
                                return ListTile(
                                  title: Text(
                                    pkgName,
                                    style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                                  ),
                                  subtitle: Text(
                                    countLabel,
                                    style: t.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                                  ),
                                  trailing: const Icon(Icons.chevron_right_rounded),
                                  onTap: () {
                                    Navigator.of(ctx).push<void>(
                                      MaterialPageRoute<void>(
                                        builder: (_) => _PackageLicenseDetailScreen(
                                          packageName: pkgName,
                                          entries: entries,
                                        ),
                                      ),
                                    );
                                  },
                                );
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  const SizedBox(height: 24),
                ],
              ),
            ),
          );
        },
      ),
      ),
    );
  }
}

class _PackageLicenseDetailScreen extends StatelessWidget {
  const _PackageLicenseDetailScreen({
    required this.packageName,
    required this.entries,
  });

  final String packageName;
  final List<LicenseEntry> entries;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(packageName),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView.separated(
            padding: const EdgeInsets.all(16),
            itemCount: entries.length,
            separatorBuilder: (_, _) => const SizedBox(height: 14),
            itemBuilder: (context, index) {
              final paragraphs = entries[index].paragraphs.toList();
              return Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: scheme.outlineVariant.withValues(alpha: 0.45),
                  ),
                ),
                child: SelectionArea(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final p in paragraphs)
                        Padding(
                          padding: EdgeInsets.only(
                            left: p.indent > 0 ? (p.indent * 14.0).clamp(0.0, 42.0) : 0,
                            bottom: 10,
                          ),
                          child: Text(
                            p.text,
                            textAlign: p.indent < 0 ? TextAlign.center : TextAlign.start,
                            style: (p.indent < 0 ? t.bodyMedium : t.bodySmall)?.copyWith(
                              fontWeight: p.indent < 0 ? FontWeight.w700 : FontWeight.normal,
                              height: 1.45,
                              color: scheme.onSurface,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
