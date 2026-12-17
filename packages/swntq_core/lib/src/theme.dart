import 'api.dart';
import 'strings.dart';
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart' show GlobalWidgetsLocalizations;

/// Colours taken from the SWNTQ logo: the orange "W", brushed steel letters and their black shadow.
class SwntqBrand {
  /// The logo's orange. Strong enough for fills and accents; text on it is charcoal, not white.
  static const orange = Color(0xFFF47820);
  /// A deeper orange for buttons and links on light backgrounds (white text on it passes WCAG AA).
  static const orangeDeep = Color(0xFFC2570C);
  static const charcoal = Color(0xFF1C1E21);
  static const ink = Color(0xFF111315);
  static const steel = Color(0xFF5B6470);
  static const steelLight = Color(0xFFC9CED4);
  static const silver = Color(0xFFEEF0F2);
}

class SwntqTheme {
  static const seed = SwntqBrand.orange;

  static ThemeData light() => _theme(ColorScheme.fromSeed(seedColor: seed).copyWith(
        primary: SwntqBrand.orangeDeep,
        onPrimary: Colors.white,
        primaryContainer: const Color(0xFFFFE3CF),
        onPrimaryContainer: const Color(0xFF3A1600),
        secondary: SwntqBrand.steel,
        onSecondary: Colors.white,
        secondaryContainer: const Color(0xFFE3E6EA),
        onSecondaryContainer: SwntqBrand.charcoal,
        tertiary: SwntqBrand.charcoal,
        onTertiary: Colors.white,
        surface: const Color(0xFFFAFAFB),
        onSurface: SwntqBrand.ink,
        onSurfaceVariant: const Color(0xFF4A5059),
        surfaceContainerLowest: Colors.white,
        surfaceContainerLow: const Color(0xFFF4F5F6),
        surfaceContainer: SwntqBrand.silver,
        surfaceContainerHigh: const Color(0xFFE7E9EC),
        surfaceContainerHighest: const Color(0xFFE0E3E7),
        outline: const Color(0xFF7D848D),
        outlineVariant: SwntqBrand.steelLight,
      ));

  static ThemeData dark() => _theme(ColorScheme.fromSeed(seedColor: seed, brightness: Brightness.dark).copyWith(
        primary: SwntqBrand.orange,
        onPrimary: SwntqBrand.ink,
        primaryContainer: const Color(0xFF5A2A06),
        onPrimaryContainer: const Color(0xFFFFDCC4),
        secondary: SwntqBrand.steelLight,
        onSecondary: SwntqBrand.ink,
        secondaryContainer: const Color(0xFF34383E),
        onSecondaryContainer: const Color(0xFFE3E6EA),
        tertiary: SwntqBrand.silver,
        onTertiary: SwntqBrand.ink,
        surface: const Color(0xFF141517),
        onSurface: const Color(0xFFE8EAED),
        onSurfaceVariant: const Color(0xFFB9BEC5),
        surfaceContainerLowest: const Color(0xFF0E0F10),
        surfaceContainerLow: SwntqBrand.charcoal,
        surfaceContainer: const Color(0xFF212327),
        surfaceContainerHigh: const Color(0xFF2A2D31),
        surfaceContainerHighest: const Color(0xFF34373C),
        outline: const Color(0xFF8C939C),
        outlineVariant: const Color(0xFF3E4248),
      ));

  static ThemeData _theme(ColorScheme c) => ThemeData(
        colorScheme: c,
        useMaterial3: true,
        scaffoldBackgroundColor: c.surface,
        fontFamilyFallback: arabicFallback,
        inputDecorationTheme: InputDecorationTheme(
          border: const OutlineInputBorder(),
          focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: c.primary, width: 2)),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        ),
        appBarTheme: AppBarTheme(backgroundColor: c.surface, foregroundColor: c.onSurface, surfaceTintColor: Colors.transparent),
      );

  /// The bundled Arabic font, used for any character the default font lacks.
  static const arabicFallback = ['packages/swntq_core/NotoSansArabic'];

  static const locales = [Locale('ar', 'EG'), Locale('en')];
  static const delegates = [
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
  ];
}

/// Shows a translated error from an exception.
void showError(BuildContext context, Object e) {
  final s = S.of(context);
  final msg = e is ApiException ? s.error(e.code, e.message) : e.toString();
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
}

/// The SWNTQ logo (steel letters, orange "W"). [mark] shows only the orange "W", for small spaces.
class SwntqLogo extends StatelessWidget {
  const SwntqLogo({super.key, this.height = 48, this.mark = false});
  final double height;
  final bool mark;
  @override
  Widget build(BuildContext context) => Semantics(
        label: 'SWNTQ',
        image: true,
        child: ExcludeSemantics(
          child: Image.asset(mark ? 'assets/brand/mark.png' : 'assets/brand/logo.png', package: 'swntq_core', height: height, filterQuality: FilterQuality.medium),
        ),
      );
}
