import 'package:material_ui/material_ui.dart';

/// Colores del icono: azul marino, azul claro y el naranja del pico.
const cucuNavy = Color(0xFF0D2C6E);
const cucuBlue = Color(0xFF4A9BEA);
const cucuBeak = Color(0xFFF2A033);

/// Aspecto general de la app.
enum ThemeChoice {
  cucumail('CucuMail', 'Azul noche con tarjetas pizarra, como CucuMail'),
  azulnoche('Azul noche', 'Fondo casi negro y paneles azul grisáceo'),
  claro('Claro', 'Fondo blanco y barra azul marino'),
  noche('Noche', 'Oscuro, con los colores de CucuChat'),
  sistema('Automático', 'Claro de día y Noche si el sistema está en modo oscuro');

  const ThemeChoice(this.label, this.description);
  final String label;
  final String description;

  static ThemeChoice parse(String? s) =>
      ThemeChoice.values.firstWhere((t) => t.name == s, orElse: () => ThemeChoice.cucumail);
}

/// Color de acento (botones, selección, indicadores): los de CucuMail y el azul del icono.
class Accent {
  const Accent(this.id, this.label, this.color);
  final String id;
  final String label;
  final Color color;
}

const accents = [
  Accent('acero', 'Azul acero', Color(0xFF8FA9D1)),
  Accent('cucu', 'Azul Cucu', cucuBlue),
  Accent('violeta', 'Violeta', Color(0xFF7655D9)),
  Accent('morado', 'Morado', Color(0xFF7C3AED)),
  Accent('rosa', 'Rosa', Color(0xFFEC4899)),
  Accent('azul', 'Azul', Color(0xFF3B82F6)),
  Accent('ambar', 'Ámbar', Color(0xFFF59E0B)),
  Accent('verde', 'Verde', Color(0xFF287B59)),
  Accent('terracota', 'Terracota', Color(0xFFD97742)),
];

Accent accentById(String? id) => accents.firstWhere((a) => a.id == id, orElse: () => accents.first);

class _Panels {
  const _Panels({
    required this.fondo,
    required this.panel,
    required this.tarjeta,
    required this.borde,
    required this.texto,
    required this.fuerte,
    required this.tenue,
  });
  final Color fondo, panel, tarjeta, borde, texto, fuerte, tenue;
}

// CucuMail: azul noche, tarjetas pizarra.
const _cucuMailPanels = _Panels(
  fondo: Color(0xFF0F172A),
  panel: Color(0xFF111C33),
  tarjeta: Color(0xFF1E293B),
  borde: Color(0xFF334155),
  texto: Color(0xFFE2E8F0),
  fuerte: Color(0xFFF8FAFC),
  tenue: Color(0xFF94A3B8),
);

// Azul noche: fondo casi negro azulado, paneles azul grisáceo.
const _azulNochePanels = _Panels(
  fondo: Color(0xFF0E1621),
  panel: Color(0xFF17212B),
  tarjeta: Color(0xFF182533),
  borde: Color(0xFF232E3C),
  texto: Color(0xFFF1F3F5),
  fuerte: Color(0xFFFFFFFF),
  tenue: Color(0xFF708499),
);

const _rojo = Color(0xFFEF4444);
const _apagado = Color(0xFF6F8FBF);
const _contadorTexto = Color(0xFFDBE5F3);

Color _onColor(Color c) =>
    ThemeData.estimateBrightnessForColor(c) == Brightness.dark ? Colors.white : const Color(0xFF0F172A);

ThemeData _panels(_Panels p, Accent a, {Color? accentOverride, Color? ownOverride}) {
  final accent = accentOverride ?? a.color;
  final own = ownOverride ?? Color.lerp(accent, p.fondo, 0.55)!;
  final scheme = ColorScheme.fromSeed(seedColor: accent, brightness: Brightness.dark).copyWith(
    primary: accent,
    onPrimary: _onColor(accent),
    primaryContainer: own,
    onPrimaryContainer: p.fuerte,
    secondary: accent,
    onSecondary: _onColor(accent),
    secondaryContainer: Color.lerp(accent, p.fondo, 0.75),
    onSecondaryContainer: p.fuerte,
    tertiary: cucuBeak,
    surface: p.fondo,
    onSurface: p.texto,
    onSurfaceVariant: p.tenue,
    surfaceContainerLowest: p.fondo,
    surfaceContainerLow: p.panel,
    surfaceContainer: p.panel,
    surfaceContainerHigh: p.tarjeta,
    surfaceContainerHighest: p.tarjeta,
    outline: p.borde,
    outlineVariant: p.borde,
    error: _rojo,
  );
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    scaffoldBackgroundColor: p.fondo,
    dividerColor: p.borde.withValues(alpha: 0.5),
    appBarTheme: AppBarTheme(backgroundColor: p.panel, foregroundColor: p.fuerte, elevation: 0),
    dialogTheme: DialogThemeData(backgroundColor: p.tarjeta),
    cardTheme: CardThemeData(color: p.tarjeta),
    popupMenuTheme: PopupMenuThemeData(color: p.tarjeta),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: accent,
      foregroundColor: _onColor(accent),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.tarjeta,
      contentTextStyle: TextStyle(color: p.texto),
    ),
    badgeTheme: BadgeThemeData(
      backgroundColor: Color.alphaBlend(_apagado.withValues(alpha: 0.28), p.panel),
      textColor: _contadorTexto,
      textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
    ),
  );
}

ThemeData _classic(Brightness b, Accent a) {
  final cucu = a.id == 'cucu';
  final scheme = ColorScheme.fromSeed(
    seedColor: cucu ? cucuNavy : a.color,
    brightness: b,
    secondary: a.color,
    tertiary: cucuBeak,
  );
  final bar = cucu ? cucuNavy : Color.lerp(a.color, Colors.black, 0.35)!;
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    appBarTheme: AppBarTheme(
      backgroundColor: b == Brightness.light ? bar : scheme.surfaceContainer,
      foregroundColor: Colors.white,
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: a.color,
      foregroundColor: _onColor(a.color),
    ),
    badgeTheme: BadgeThemeData(
      backgroundColor: scheme.secondaryContainer,
      textColor: scheme.onSecondaryContainer,
      textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
    ),
  );
}

/// (tema claro, tema oscuro, modo) para MaterialApp.
(ThemeData, ThemeData, ThemeMode) buildThemes(ThemeChoice t, Accent a) {
  switch (t) {
    case ThemeChoice.cucumail:
      final m = _panels(_cucuMailPanels, a);
      return (m, m, ThemeMode.dark);
    case ThemeChoice.azulnoche:
      final d = a.id == 'acero'
          ? _panels(_azulNochePanels, a, accentOverride: const Color(0xFF5288C1), ownOverride: const Color(0xFF2B5278))
          : _panels(_azulNochePanels, a);
      return (d, d, ThemeMode.dark);
    case ThemeChoice.claro:
      return (_classic(Brightness.light, a), _classic(Brightness.dark, a), ThemeMode.light);
    case ThemeChoice.noche:
      return (_classic(Brightness.light, a), _classic(Brightness.dark, a), ThemeMode.dark);
    case ThemeChoice.sistema:
      return (_classic(Brightness.light, a), _classic(Brightness.dark, a), ThemeMode.system);
  }
}

ThemeData cucuTheme(Brightness b) => _classic(b, accentById('cucu'));
