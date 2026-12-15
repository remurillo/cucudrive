import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'i18n.dart';

/// Tarjeta agrupada con bordes redondeados y estilo sereno.
class SectionCard extends StatelessWidget {
  const SectionCard({
    super.key,
    this.title,
    this.subtitle,
    this.trailing,
    required this.children,
    this.padding = const EdgeInsets.symmetric(vertical: 4),
    this.margin = const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
  });

  final String? title;
  final String? subtitle;
  final Widget? trailing;
  final List<Widget> children;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    final resolvedInputMargin = margin.resolve(Directionality.of(context));
    final isFlushHorizontal = resolvedInputMargin.left == 0 && resolvedInputMargin.right == 0;
    final effectiveMargin = isFlushHorizontal
        ? margin
        : (isCompact ? const EdgeInsets.symmetric(horizontal: 12, vertical: 6) : margin);
    final headerPadding = isFlushHorizontal
        ? const EdgeInsets.fromLTRB(4, 14, 4, 6)
        : (isCompact
            ? const EdgeInsets.fromLTRB(16, 14, 16, 6)
            : const EdgeInsets.fromLTRB(28, 16, 24, 6));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title != null)
          Padding(
            padding: headerPadding,
            child: isCompact && trailing != null
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title!,
                        style: t.labelLarge?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.3,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle!,
                          style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerRight,
                        child: trailing!,
                      ),
                    ],
                  )
                : Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title!,
                              style: t.labelLarge?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.3,
                              ),
                            ),
                            if (subtitle != null) ...[
                              const SizedBox(height: 2),
                              Text(
                                subtitle!,
                                style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (trailing != null) ...[
                        const SizedBox(width: 8),
                        trailing!,
                      ],
                    ],
                  ),
          ),
        Container(
          margin: effectiveMargin,
          child: Material(
            color: scheme.surfaceContainerHigh,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: padding,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < children.length; i++) ...[
                    if (i > 0)
                      Divider(
                        height: 1,
                        indent: isCompact ? 16 : 56,
                        endIndent: 16,
                        color: scheme.outlineVariant.withValues(alpha: 0.35),
                      ),
                    children[i],
                  ],
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Fila adaptable: en escritorio muestra el botón/selector a la derecha (`trailing`);
/// en móvil (< 600 px) deja que el título y subtítulo ocupen todo el ancho (1–2 líneas limpias)
/// y coloca el control debajo alineado con el texto.
class ResponsiveActionTile extends StatelessWidget {
  const ResponsiveActionTile({
    super.key,
    required this.leading,
    required this.title,
    this.subtitle,
    required this.action,
    this.onTap,
  });

  final Widget leading;
  final Widget title;
  final Widget? subtitle;
  final Widget action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final isCompact = MediaQuery.sizeOf(context).width < 600;
    if (!isCompact) {
      return ListTile(
        leading: leading,
        title: title,
        subtitle: subtitle,
        trailing: action,
        onTap: onTap,
      );
    }

    final t = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final content = Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: leading,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    DefaultTextStyle.merge(
                      style: t.bodyLarge?.copyWith(fontWeight: FontWeight.w500) ??
                          const TextStyle(fontSize: 15, fontWeight: FontWeight.w500),
                      child: title,
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 3),
                      DefaultTextStyle.merge(
                        style: t.bodySmall?.copyWith(color: scheme.onSurfaceVariant) ??
                            TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
                        child: subtitle!,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.only(left: 38),
            child: action,
          ),
        ],
      ),
    );

    if (onTap == null) return content;
    return InkWell(onTap: onTap, child: content);
  }
}

/// Píldora de estado o etiqueta compacta.
class StatusPill extends StatelessWidget {
  const StatusPill({
    super.key,
    required this.label,
    this.icon,
    this.color,
    this.backgroundColor,
    this.onTap,
    this.tooltip,
  });

  final String label;
  final IconData? icon;
  final Color? color;
  final Color? backgroundColor;
  final VoidCallback? onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final effectiveColor = color ?? scheme.primary;
    final effectiveBg = backgroundColor ?? effectiveColor.withValues(alpha: 0.12);
    Widget pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: effectiveBg,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: effectiveColor.withValues(alpha: 0.25)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: effectiveColor),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: effectiveColor,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    if (onTap != null) {
      pill = InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: onTap,
        child: pill,
      );
    }
    if (tooltip != null && tooltip!.isNotEmpty) {
      return Tooltip(message: tooltip!, child: pill);
    }
    return pill;
  }
}

/// Avatar redondo de 52 px para representar una carpeta o fichero con el
/// indicador semántico de sincronización en la esquina inferior derecha.
class FileAvatar extends StatelessWidget {
  const FileAvatar({
    super.key,
    required this.name,
    required this.isFolder,
    required this.badgeIcon,
    required this.badgeColor,
    required this.badgeTooltip,
    this.thumbnailLink,
    this.localThumbnailFile,
    this.showBadge = true,
    this.size = 52,
  });

  final String name;
  final bool isFolder;
  final IconData badgeIcon;
  final Color badgeColor;
  final String badgeTooltip;
  final String? thumbnailLink;
  final File? localThumbnailFile;
  final bool showBadge;
  final double size;

  static (IconData, Color) _iconFor(String name, bool isFolder) {
    if (isFolder) return (Icons.folder_rounded, const Color(0xFFF2A033));
    final lower = name.toLowerCase();
    if (lower.endsWith('.pdf')) return (Icons.picture_as_pdf_rounded, const Color(0xFFE17076));
    if (lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.heic') ||
        lower.endsWith('.gif')) {
      return (Icons.image_rounded, const Color(0xFF6EC9CB));
    }
    if (lower.endsWith('.mp4') || lower.endsWith('.mkv') || lower.endsWith('.webm')) {
      return (Icons.movie_rounded, const Color(0xFFA695E7));
    }
    if (lower.endsWith('.zip') || lower.endsWith('.tar') || lower.endsWith('.gz') || lower.endsWith('.xz')) {
      return (Icons.folder_zip_rounded, const Color(0xFFF59E0B));
    }
    if (lower.endsWith('.md') || lower.endsWith('.txt') || lower.endsWith('.doc') || lower.endsWith('.docx')) {
      return (Icons.description_rounded, const Color(0xFF4A9BEA));
    }
    if (lower.endsWith('.xls') || lower.endsWith('.xlsx') || lower.endsWith('.csv')) {
      return (Icons.table_chart_rounded, const Color(0xFF4ADE80));
    }
    return (Icons.insert_drive_file_rounded, const Color(0xFF8FA9D1));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, tint) = _iconFor(name, isFolder);
    final badgeSize = (size * 0.36).clamp(16.0, 22.0);

    Widget content;
    final hasLocal = localThumbnailFile != null && localThumbnailFile!.existsSync();
    final hasNetwork = thumbnailLink != null && thumbnailLink!.isNotEmpty;

    if (!isFolder && (hasLocal || hasNetwork)) {
      content = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: size,
          height: size,
          child: hasLocal
              ? Image.file(
                  localThumbnailFile!,
                  fit: BoxFit.cover,
                  cacheWidth: (size * 2).round(),
                  errorBuilder: (context, error, stackTrace) => _buildFallbackIcon(icon, tint),
                )
              : Image.network(
                  thumbnailLink!,
                  fit: BoxFit.cover,
                  cacheWidth: (size * 2).round(),
                  errorBuilder: (context, error, stackTrace) => _buildFallbackIcon(icon, tint),
                  loadingBuilder: (context, child, progress) {
                    if (progress == null) return child;
                    return Container(
                      color: tint.withValues(alpha: 0.12),
                      alignment: Alignment.center,
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: tint,
                        ),
                      ),
                    );
                  },
                ),
        ),
      );
    } else {
      content = _buildFallbackIcon(icon, tint);
    }

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          content,
          if (showBadge && !isFolder)
            Positioned(
              right: -1,
              bottom: -1,
              child: Tooltip(
                message: badgeTooltip,
                child: Container(
                  width: badgeSize,
                  height: badgeSize,
                  decoration: BoxDecoration(
                    color: badgeColor,
                    shape: BoxShape.circle,
                    border: Border.all(color: scheme.surface, width: 2),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    badgeIcon,
                    size: badgeSize * 0.62,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildFallbackIcon(IconData icon, Color tint) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        color: tint.withValues(alpha: 0.16),
        border: Border.all(color: tint.withValues(alpha: 0.32)),
      ),
      alignment: Alignment.center,
      child: Icon(icon, color: tint, size: size * 0.48),
    );
  }
}

String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var val = bytes.toDouble();
  var idx = 0;
  while (val >= 1024 && idx < units.length - 1) {
    val /= 1024;
    idx++;
  }
  final decimals = idx == 0 ? 0 : (val < 10 ? 1 : 0);
  return '${val.toStringAsFixed(decimals)} ${units[idx]}';
}

String formatShortTime(DateTime dt) {
  final now = DateTime.now();
  final local = dt.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  if (now.year == local.year && now.month == local.month && now.day == local.day) {
    return '$hh:$mm';
  }
  final dd = local.day.toString().padLeft(2, '0');
  final mo = local.month.toString().padLeft(2, '0');
  return '$dd/$mo $hh:$mm';
}

const String cucuWebsiteUrl = 'https://cucudrive.com';
const String cucuSoftwareUrl = 'https://cucusoftware.com';
const String cucuGithubUrl = 'https://github.com/remurillo/cucudrive';
const String cucuTermsUrl = 'https://cucudrive.com/condiciones';
const String cucuPrivacyUrl = 'https://cucudrive.com/privacidad';

/// Abre una URL externa en el navegador predeterminado (con respaldo `xdg-open` en Linux).
Future<void> openExternalUrl(String url) async {
  final uri = Uri.parse(url);
  try {
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
      return;
    }
  } catch (_) {}
  if (Platform.isLinux) {
    try {
      await Process.start('xdg-open', [uri.toString()], mode: ProcessStartMode.detached);
    } catch (_) {}
  }
}

/// Abre `https://cucudrive.com` en el navegador predeterminado (con respaldo `xdg-open` en Linux).
Future<void> openCucuDriveWebsite() => openExternalUrl(cucuWebsiteUrl);

/// Muestra un resumen claro de las Condiciones de uso dentro de la app
/// con acceso directo al texto completo en `cucudrive.com/condiciones` y `/privacidad`.
Future<void> showTermsOfUseDialog(
  BuildContext context, {
  bool showAcceptButton = false,
  VoidCallback? onAccept,
}) async {
  final scheme = Theme.of(context).colorScheme;
  final t = Theme.of(context).textTheme;

  Widget bulletCard({
    required IconData icon,
    required String title,
    required String body,
    Color? accent,
  }) {
    final col = accent ?? scheme.primary;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: col.withValues(alpha: 0.3)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 19, color: col),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: t.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  body,
                  style: t.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    height: 1.42,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Row(
        children: [
          Icon(Icons.description_outlined, color: scheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              tr('legal.terms_dialog_title'),
              style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr('legal.terms_dialog_intro'),
                style: t.bodySmall?.copyWith(color: scheme.onSurface, height: 1.45),
              ),
              const SizedBox(height: 12),
              bulletCard(
                icon: Icons.warning_amber_rounded,
                title: tr('legal.terms_p1_title'),
                body: tr('legal.terms_p1_body'),
                accent: const Color(0xFFF59E0B),
              ),
              bulletCard(
                icon: Icons.shield_outlined,
                title: tr('legal.terms_p2_title'),
                body: tr('legal.terms_p2_body'),
                accent: const Color(0xFFF59E0B),
              ),
              bulletCard(
                icon: Icons.lock_outline_rounded,
                title: tr('legal.terms_p3_title'),
                body: tr('legal.terms_p3_body'),
              ),
              bulletCard(
                icon: Icons.cloud_outlined,
                title: tr('legal.terms_p4_title'),
                body: tr('legal.terms_p4_body'),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: () => openExternalUrl(cucuPrivacyUrl),
          icon: const Icon(Icons.privacy_tip_outlined, size: 16),
          label: Text(tr('legal.privacy_short')),
        ),
        OutlinedButton.icon(
          onPressed: () => openExternalUrl(cucuTermsUrl),
          icon: const Icon(Icons.open_in_new_rounded, size: 16),
          label: Text(tr('legal.open_full_web')),
        ),
        if (showAcceptButton && onAccept != null)
          FilledButton.icon(
            onPressed: () {
              onAccept();
              Navigator.of(ctx).pop();
            },
            icon: const Icon(Icons.check_rounded, size: 17),
            label: Text(tr('legal.btn_accept_terms')),
          )
        else
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(tr('common.close')),
          ),
      ],
    ),
  );
}

/// Enlace clicable limpio hacia `https://cucudrive.com`.
class CucuDriveWebLink extends StatelessWidget {
  const CucuDriveWebLink({super.key, this.centered = false});
  final bool centered;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: openCucuDriveWebsite,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: centered ? MainAxisAlignment.center : MainAxisAlignment.start,
          children: [
            Text(
              'cucudrive.com',
              style: t.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
                color: scheme.primary,
                decoration: TextDecoration.underline,
                decorationColor: scheme.primary,
              ),
            ),
            const SizedBox(width: 4),
            Icon(Icons.open_in_new_rounded, size: 13, color: scheme.primary),
          ],
        ),
      ),
    );
  }
}

/// Enlace clicable limpio hacia el repositorio oficial en GitHub.
class CucuDriveGithubLink extends StatelessWidget {
  const CucuDriveGithubLink({super.key, this.centered = false});
  final bool centered;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => openExternalUrl(cucuGithubUrl),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: centered ? MainAxisAlignment.center : MainAxisAlignment.start,
          children: [
            Icon(Icons.code_rounded, size: 14, color: scheme.primary),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                'github.com/remurillo/cucudrive',
                overflow: TextOverflow.ellipsis,
                style: t.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.primary,
                  decoration: TextDecoration.underline,
                  decorationColor: scheme.primary,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Icon(Icons.open_in_new_rounded, size: 13, color: scheme.primary),
          ],
        ),
      ),
    );
  }
}
