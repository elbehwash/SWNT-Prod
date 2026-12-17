import 'package:intl/intl.dart';

/// Amounts are whole piastres (1 EGP = 100 piastres), as the backend stores them.
class Money {
  static String format(int piastres, {String locale = 'en'}) {
    final egp = piastres / 100;
    if (locale == 'ar') return '${NumberFormat('#,##0.00', 'ar_EG').format(egp)} ج.م';
    return 'EGP ${NumberFormat('#,##0.00', 'en').format(egp)}';
  }

  /// Plain amount for an input field: 1250 -> "12.50", 1200 -> "12".
  static String plain(int piastres) => piastres % 100 == 0 ? '${piastres ~/ 100}' : (piastres / 100).toStringAsFixed(2);

  /// Parses user input such as "120.5" or "١٢٠٫٥" into piastres. Returns null if invalid.
  static int? parse(String input) {
    const arabic = '٠١٢٣٤٥٦٧٨٩';
    var s = input.trim().replaceAll('٫', '.').replaceAll(',', '');
    for (var i = 0; i < 10; i++) {
      s = s.replaceAll(arabic[i], '$i');
    }
    final m = RegExp(r'^(\d{1,7})(?:\.(\d{1,2}))?$').firstMatch(s);
    if (m == null) return null;
    final whole = int.parse(m.group(1)!);
    final frac = int.parse((m.group(2) ?? '0').padRight(2, '0'));
    return whole * 100 + frac;
  }
}
