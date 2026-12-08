import 'package:flutter/material.dart';

/// Sanctuary Liturgical palette adapted from the supplied Stitch design.
/// Shared legacy names remain for compatibility with audio/QR widgets.
class StudioColors {
  static const background = Color(0xFF0E141B);
  static const canvas = Color(0xFF090F16);
  static const surface = Color(0xFF1A2027);
  static const recessed = Color(0xFF161C23);
  static const elevated = Color(0xFF242A32);
  static const border = Color(0xFF414238);
  static const gold = Color(0xFFF2CA50);
  static const goldLeaf = Color(0xFFD4AF37);
  static const mint = Color(0xFF89D5C1);
  static const bronze = Color(0xFFFFC19D);
  static const yellow = gold;
  static const text = Color(0xFFF4EFEA);
  static const muted = Color(0xFFA5B0BD);
  static const parchment = Color(0xFFD0C5AF);
}

class SermoType {
  static const String editorial = 'Georgia';
  static const String interface = 'Arial';

  static const TextStyle display = TextStyle(
    fontFamily: editorial, fontSize: 38, height: 1.13,
    fontWeight: FontWeight.w600, color: StudioColors.text,
  );
  static const TextStyle heading = TextStyle(
    fontFamily: editorial, fontSize: 29, height: 1.2,
    fontWeight: FontWeight.w600, color: StudioColors.text,
  );
  static const TextStyle title = TextStyle(
    fontFamily: editorial, fontSize: 23, height: 1.24,
    fontWeight: FontWeight.w600, color: StudioColors.text,
  );
  static const TextStyle reading = TextStyle(
    fontFamily: interface, fontSize: 24, height: 1.6,
    color: StudioColors.text,
  );
  static const TextStyle eyebrow = TextStyle(
    fontFamily: interface, fontSize: 14, fontWeight: FontWeight.w700,
    color: StudioColors.gold, letterSpacing: .9,
  );
}

/// Semantic colors are resolved from each widget's actual inherited theme.
/// No mutable global palette: light and dark widgets can coexist in tests.
class StudioPalette {
  const StudioPalette({required this.background, required this.canvas, required this.surface, required this.recessed, required this.elevated, required this.border, required this.gold, required this.goldLeaf, required this.mint, required this.bronze, required this.text, required this.muted, required this.parchment, required this.onAccent});
  final Color background, canvas, surface, recessed, elevated, border, gold, goldLeaf, mint, bronze, text, muted, parchment, onAccent;
  Color get yellow => gold;
  static const light = StudioPalette(
    background: Color(0xFFF7F5EF),
    canvas: Color(0xFFF2EFE6),
    surface: Color(0xFFFFFFFF),
    recessed: Color(0xFFF0EDE4),
    elevated: Color(0xFFE8E4DA),
    border: Color(0xFF77756E),
    gold: Color(0xFF775100),
    goldLeaf: Color(0xFF8B6716),
    mint: Color(0xFF17665A),
    bronze: Color(0xFF9A3D14),
    text: Color(0xFF202722),
    muted: Color(0xFF4B5551),
    parchment: Color(0xFF394742),
    onAccent: Color(0xFFFFFFFF),
  );
  static const dark = StudioPalette(
    background: Color(0xFF0E141B),
    canvas: Color(0xFF090F16),
    surface: Color(0xFF1A2027),
    recessed: Color(0xFF161C23),
    elevated: Color(0xFF242A32),
    border: Color(0xFF777A74),
    gold: Color(0xFFF2CA50),
    goldLeaf: Color(0xFFD4AF37),
    mint: Color(0xFF89D5C1),
    bronze: Color(0xFFFFC19D),
    text: Color(0xFFF4EFEA),
    muted: Color(0xFFBFC8D0),
    parchment: Color(0xFFDDD3C0),
    onAccent: Color(0xFF090F16),
  );
  // Shared widgets accept older constant semantic colors in their public constructors.
  Color resolve(Color value) {
    if (value == StudioColors.background) return background;
    if (value == StudioColors.canvas) return canvas;
    if (value == StudioColors.surface) return surface;
    if (value == StudioColors.recessed) return recessed;
    if (value == StudioColors.elevated) return elevated;
    if (value == StudioColors.border) return border;
    if (value == StudioColors.gold) return gold;
    if (value == StudioColors.goldLeaf) return goldLeaf;
    if (value == StudioColors.mint) return mint;
    if (value == StudioColors.bronze) return bronze;
    if (value == StudioColors.text) return text;
    if (value == StudioColors.muted) return muted;
    if (value == StudioColors.parchment) return parchment;
    return value;
  }
}

class SermoTypography {
  const SermoTypography(this.palette);
  final StudioPalette palette;
  TextStyle get display => SermoType.display.copyWith(color: palette.text);
  TextStyle get heading => SermoType.heading.copyWith(color: palette.text);
  TextStyle get title => SermoType.title.copyWith(color: palette.text);
  TextStyle get reading => SermoType.reading.copyWith(color: palette.text);
  TextStyle get eyebrow => SermoType.eyebrow.copyWith(color: palette.gold);
}

extension StudioThemeContext on BuildContext {
  StudioPalette get studioColors => Theme.of(this).brightness == Brightness.dark ? StudioPalette.dark : StudioPalette.light;
  SermoTypography get sermoType => SermoTypography(studioColors);
}

ThemeData makeStudioTheme({Brightness brightness = Brightness.dark}) {
  final colors = brightness == Brightness.dark ? StudioPalette.dark : StudioPalette.light;
  final type = SermoTypography(colors);
  final scheme = ColorScheme.fromSeed(
    seedColor: colors.gold,
    brightness: brightness,
  ).copyWith(
    surface: colors.surface,
    surfaceContainerLowest: colors.canvas,
    surfaceContainerLow: colors.recessed,
    surfaceContainer: colors.surface,
    surfaceContainerHigh: colors.elevated,
    surfaceContainerHighest: colors.elevated,
    onSurfaceVariant: colors.muted,
    primaryContainer: colors.elevated,
    onPrimaryContainer: colors.text,
    secondaryContainer: colors.elevated,
    onSecondaryContainer: colors.text,
    outlineVariant: colors.border,
    primary: colors.gold,
    onPrimary: colors.onAccent,
    secondary: colors.mint,
    onSecondary: colors.onAccent,
    onSurface: colors.text,
    outline: colors.border,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: colors.background,
    fontFamily: SermoType.interface,
    materialTapTargetSize: MaterialTapTargetSize.padded,
    visualDensity: VisualDensity.standard,
    iconTheme: IconThemeData(color: colors.parchment),
    textTheme: TextTheme(
      displayLarge: type.display,
      headlineLarge: type.heading,
      headlineMedium: type.title,
      bodyLarge: TextStyle(color: colors.text, fontSize: 18, height: 1.55),
      bodyMedium: TextStyle(color: colors.text, fontSize: 16, height: 1.5),
      bodySmall: TextStyle(color: colors.muted, fontSize: 14, height: 1.5),
      titleMedium: TextStyle(color: colors.text, fontSize: 17, fontWeight: FontWeight.w600),
      titleSmall: TextStyle(color: colors.text, fontSize: 15, fontWeight: FontWeight.w600),
      labelLarge: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      labelMedium: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      labelSmall: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: colors.background,
      foregroundColor: colors.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    dividerTheme: DividerThemeData(color: colors.border, thickness: 0.7),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.recessed,
      contentPadding: const EdgeInsets.symmetric(horizontal: 17, vertical: 17),
      hintStyle: TextStyle(color: colors.muted, fontSize: 16),
      labelStyle: TextStyle(color: colors.parchment, fontSize: 16),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colors.goldLeaf, width: 2),
      ),
    ),
    cardTheme: CardThemeData(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.border),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(
      backgroundColor: colors.gold,
      foregroundColor: colors.onAccent,
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
      shape: const StadiumBorder(),
      minimumSize: const Size(48, 48),
      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: .2),
    )),
    elevatedButtonTheme: ElevatedButtonThemeData(style: ElevatedButton.styleFrom(
      backgroundColor: colors.gold,
      foregroundColor: colors.onAccent,
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
      shape: const StadiumBorder(),
      minimumSize: const Size(48, 48),
      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
    )),
    outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(
      foregroundColor: colors.text,
      minimumSize: const Size(48, 48),
      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      side: BorderSide(color: colors.border),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    )),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(
      foregroundColor: colors.gold,
      minimumSize: const Size(48, 48),
      textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
    )),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) =>
        states.contains(WidgetState.selected) ? colors.onAccent : colors.muted),
      trackColor: WidgetStateProperty.resolveWith((states) =>
        states.contains(WidgetState.selected) ? colors.mint : colors.elevated),
    ),
  );
}
