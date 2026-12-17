import 'dart:ui' show Locale;

/// Build-time settings. Override with --dart-define, e.g.
/// `flutter run --dart-define=API_BASE_URL=https://api.swntq.eg`.
class AppConfig {
  /// 10.0.2.2 is the host machine as seen from the Android emulator.
  static const apiBaseUrl = String.fromEnvironment('API_BASE_URL', defaultValue: 'http://10.0.2.2:8080');

  /// Browser demo: the apps run against a built-in test backend (no server). Never set for real builds.
  static const demo = bool.fromEnvironment('DEMO');

  /// `?lang=ar` or `?lang=en` in the page address picks the language (used by the browser demo);
  /// otherwise the app follows the phone's language.
  static Locale? get forcedLocale {
    final lang = Uri.base.queryParameters['lang'];
    return lang == 'ar' || lang == 'en' ? Locale(lang!) : null;
  }
}
