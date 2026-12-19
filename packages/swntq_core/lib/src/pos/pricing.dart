/// Order arithmetic in piastres: the same rules as the backend (backend/src/main/kotlin/com/swntq/pos/Pricing.kt),
/// so the POS shows correct totals while offline. The server's numbers are the ones that count.
class PosPricing {
  static int pct(int amount, int bps) => bps == 0 ? 0 : _floorDiv(amount * bps + 5000, 10000);

  /// [unit] KG: [qty] is grams and [unitPrice] is per kg.
  static int lineTotal(int unitPrice, int qty, int discountBps, [String unit = 'EACH']) {
    final gross = unit == 'KG' ? _floorDiv(unitPrice * qty + 500, 1000) : unitPrice * qty;
    return gross - pct(gross, discountBps);
  }

  static PosTotals totals(List<int> lineTotals, int discountBps, bool dineIn, PosTaxRules r) {
    final subtotal = lineTotals.fold<int>(0, (a, b) => a + b);
    final discount = pct(subtotal, discountBps);
    final net = subtotal - discount;
    final service = dineIn ? pct(net, r.serviceBps) : 0;
    if (r.pricesIncludeTax) {
      final total = net + service;
      final tax = r.taxBps == 0 ? 0 : _floorDiv(total * r.taxBps + (10000 + r.taxBps) ~/ 2, 10000 + r.taxBps);
      return PosTotals(subtotal, discount, service, tax, total);
    }
    final tax = pct(net + service, r.taxBps);
    return PosTotals(subtotal, discount, service, tax, net + service + tax);
  }

  /// Equal split: what each of [parts] guests pays; the first ones absorb the leftover piastres.
  static List<int> splitEvenly(int amount, int parts) {
    final base = amount ~/ parts;
    final extra = amount % parts;
    return List.generate(parts, (i) => base + (i < extra ? 1 : 0));
  }

  static int _floorDiv(int a, int b) => (a / b).floor();
}

class PosTaxRules {
  const PosTaxRules({this.pricesIncludeTax = true, this.taxBps = 1400, this.serviceBps = 0});
  factory PosTaxRules.fromJson(Map<String, dynamic> j) => PosTaxRules(
        pricesIncludeTax: j['pricesIncludeTax'] as bool? ?? true,
        taxBps: j['taxBps'] as int? ?? 1400,
        serviceBps: j['serviceBps'] as int? ?? 0,
      );
  final bool pricesIncludeTax;
  final int taxBps;
  final int serviceBps;
}

class PosTotals {
  const PosTotals(this.subtotal, this.discount, this.serviceCharge, this.tax, this.total);
  final int subtotal;
  final int discount;
  final int serviceCharge;
  final int tax;
  final int total;
}
