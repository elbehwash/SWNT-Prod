import 'pricing.dart';

/// Menu, floor plan and order shapes, as the backend's /v1/pos API serves them.

/// [units]: stock units one of these takes (pharmacy: a box = 3 strips).
class OptionChoice {
  OptionChoice(this.id, this.name, this.price, [this.units = 1]);
  factory OptionChoice.fromJson(Map<String, dynamic> j) =>
      OptionChoice(j['id'] as String, j['name'] as String, j['price'] as int? ?? 0, j['units'] as int? ?? 1);
  final String id;
  String name;
  int price;
  int units;
  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'price': price, if (units != 1) 'units': units};
}

/// The business types a merchant picks at sign-up. Each sets up the register differently.
const businessTypes = ['RESTAURANT', 'CAFE', 'GROCERY', 'PHARMACY', 'RETAIL', 'SERVICES', 'OTHER'];

/// "1.250 kg" for weighed items (quantities in grams), the plain count otherwise.
String qtyLabel(int qty, String unit) {
  if (unit != 'KG') return '$qty';
  final kg = qty / 1000;
  return '${kg.toStringAsFixed(qty % 1000 == 0 ? 0 : (qty % 100 == 0 ? 1 : 3))} kg';
}

/// "size:m,colour:black": the chosen variant options in the product's group order (the key of its variant stock).
String variantKey(List<OptionGroup> groups, List<Chosen> chosen) => [
      for (final g in groups.where((g) => g.isVariant))
        if (chosen.where((c) => c.group == g.id).firstOrNull case final c?) '${g.id}:${c.option}',
    ].join(',');

/// What a scanned code is: a product (and its variant), or a weighed item from a scale label.
/// Scale labels (EAN-13 starting with 2): "2" + 6-digit item code + 5-digit grams + check digit; the product's barcode is
/// the first 7 digits.
({PosProduct product, String? variantKey, int? grams})? lookupBarcode(PosMenu menu, String raw) {
  final code = raw.trim();
  if (code.isEmpty) return null;
  for (final p in menu.products) {
    if (p.archived) continue;
    if (p.barcode == code) return (product: p, variantKey: null, grams: null);
    for (final v in p.variants) {
      if (v['barcode'] == code) return (product: p, variantKey: v['key'] as String, grams: null);
    }
  }
  if (RegExp(r'^2\d{12}$').hasMatch(code)) {
    final prefix = code.substring(0, 7);
    final grams = int.parse(code.substring(7, 12));
    for (final p in menu.products) {
      if (!p.archived && p.isWeighed && p.barcode == prefix && grams > 0) return (product: p, variantKey: null, grams: grams);
    }
  }
  return null;
}

/// A variant group (choose exactly one, e.g. size) or a modifier group (choose up to [max], e.g. extras).
class OptionGroup {
  OptionGroup(this.id, this.name, this.min, this.max, this.options);
  factory OptionGroup.fromJson(Map<String, dynamic> j) => OptionGroup(j['id'] as String, j['name'] as String, j['min'] as int? ?? 0,
      j['max'] as int? ?? 1, [for (final o in (j['options'] as List? ?? [])) OptionChoice.fromJson((o as Map).cast())]);
  final String id;
  String name;
  int min;
  int max;
  final List<OptionChoice> options;
  bool get isVariant => min == 1 && max == 1;
  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'min': min, 'max': max, 'options': [for (final o in options) o.toJson()]};
}

class PosCategory {
  PosCategory(this.id, this.name, this.color, this.sort, this.active);
  factory PosCategory.fromJson(Map<String, dynamic> j) =>
      PosCategory(j['id'] as String, j['name'] as String, j['color'] as String?, j['sort'] as int? ?? 0, j['active'] as bool? ?? true);
  final String id;
  final String name;
  final String? color;
  final int sort;
  final bool active;
}

class PosProduct {
  PosProduct(this.json);
  final Map<String, dynamic> json;
  String get id => json['id'] as String;
  String? get categoryId => json['categoryId'] as String?;
  String get name => json['name'] as String;
  String? get description => json['description'] as String?;
  int get price => json['price'] as int;
  String get station => json['station'] as String? ?? 'KITCHEN';
  bool get available => json['available'] as bool? ?? true;
  bool get online => json['online'] as bool? ?? true;
  bool get trackStock => json['trackStock'] as bool? ?? false;
  int? get stockQty => json['stockQty'] as int?;
  bool get archived => json['archived'] as bool? ?? false;
  String? get barcode => json['barcode'] as String?;
  String? get sku => json['sku'] as String?;
  List<OptionGroup> get options => [for (final g in (json['options'] as List? ?? [])) OptionGroup.fromJson((g as Map).cast())];
  bool get hasOptions => (json['options'] as List? ?? []).isNotEmpty;
  /// GOOD or SERVICE (has a duration and can be booked).
  String get kind => json['kind'] as String? ?? 'GOOD';
  bool get isService => kind == 'SERVICE';
  /// EACH, or KG: sold by weight, price per kg, quantities in grams.
  String get unit => json['unit'] as String? ?? 'EACH';
  bool get isWeighed => unit == 'KG';
  bool get trackBatches => json['trackBatches'] as bool? ?? false;
  bool get needsPrescription => json['needsPrescription'] as bool? ?? false;
  int? get reorderLevel => json['reorderLevel'] as int?;
  int? get durationMinutes => json['durationMinutes'] as int?;
  /// Stock and barcode per variant combination: [{key, barcode, stock}].
  List<Map<String, dynamic>> get variants => [for (final v in (json['variants'] as List? ?? [])) (v as Map).cast<String, dynamic>()];
  bool get stockByVariant => trackStock && variants.isNotEmpty;
  /// Stock left for the variant [key] (or the product), null when not tracked.
  int? stockFor(String key) {
    if (!trackStock) return null;
    if (stockByVariant) return variants.where((v) => v['key'] == key).firstOrNull?['stock'] as int? ?? 0;
    return stockQty ?? 0;
  }
  bool get lowStock => trackStock && reorderLevel != null && (stockQty ?? 0) <= reorderLevel!;
}

class PosMenu {
  PosMenu(this.categories, this.products);
  factory PosMenu.fromJson(Map<String, dynamic> j) => PosMenu(
        [for (final c in (j['categories'] as List? ?? [])) PosCategory.fromJson((c as Map).cast())],
        [for (final p in (j['products'] as List? ?? [])) PosProduct((p as Map).cast())],
      );
  final List<PosCategory> categories;
  final List<PosProduct> products;
  PosProduct? product(String id) => products.where((p) => p.id == id).firstOrNull;
}

/// A chosen option on a line: group id + choice id.
class Chosen {
  const Chosen(this.group, this.option);
  final String group;
  final String option;
  Map<String, dynamic> toJson() => {'group': group, 'option': option};
  @override
  bool operator ==(Object other) => other is Chosen && other.group == group && other.option == option;
  @override
  int get hashCode => Object.hash(group, option);
}

/// Unit price and label of a product with its chosen options (same rules as the server).
({int unitPrice, String label, List<Map<String, dynamic>> snapshot, int units}) priceWithOptions(PosProduct p, List<Chosen> chosen) {
  var unit = p.price;
  var units = 1;
  final variants = <String>[];
  final snapshot = <Map<String, dynamic>>[];
  for (final g in p.options) {
    for (final c in chosen.where((c) => c.group == g.id)) {
      final o = g.options.where((o) => o.id == c.option).firstOrNull;
      if (o == null) continue;
      unit += o.price;
      units *= o.units;
      snapshot.add({'group': g.id, 'groupName': g.name, 'option': o.id, 'name': o.name, 'price': o.price, 'variant': g.isVariant});
      if (g.isVariant) variants.add(o.name);
    }
  }
  return (unitPrice: unit, label: variants.isEmpty ? p.name : '${p.name} (${variants.join(', ')})', snapshot: snapshot, units: units);
}

/// A line on the device's copy of an order.
class DraftLine {
  DraftLine({required this.id, required this.productId, required this.name, required this.unitPrice, this.qty = 1,
      this.options = const [], this.optionLabels = const [], this.note, this.discountBps = 0, this.sentQty = 0, this.voided = false,
      this.station = 'KITCHEN', this.refundedQty = 0, this.unit = 'EACH', this.rx});
  final String id;
  final String productId;
  String name;
  int unitPrice;
  int qty;
  List<Chosen> options;
  List<String> optionLabels;
  String? note;
  int discountBps;
  int sentQty;
  int refundedQty;
  bool voided;
  String station;
  /// EACH or KG (then [qty] is grams and [unitPrice] is per kg).
  String unit;
  /// Prescription reference for prescription items.
  String? rx;

  int get total => PosPricing.lineTotal(unitPrice, qty, discountBps, unit);
  bool get weighed => unit == 'KG';
  String get qtyText => qtyLabel(qty, unit);
  bool get unsent => qty > sentQty;

  Map<String, dynamic> toInput() => {
        'id': id, 'productId': productId, 'qty': qty, 'options': [for (final o in options) o.toJson()],
        if (note != null && note!.isNotEmpty) 'note': note, 'discountBps': discountBps, 'rx': ?rx,
      };

  factory DraftLine.fromJson(Map<String, dynamic> j) {
    final opts = [for (final o in (j['options'] as List? ?? [])) (o as Map).cast<String, dynamic>()];
    return DraftLine(
      id: j['id'] as String, productId: j['productId'] as String, name: j['name'] as String, unitPrice: j['unitPrice'] as int,
      qty: j['qty'] as int, options: [for (final o in opts) Chosen(o['group'] as String, o['option'] as String)],
      optionLabels: [for (final o in opts) if (o['variant'] != true) o['name'] as String],
      note: j['note'] as String?, discountBps: j['discountBps'] as int? ?? 0, sentQty: j['sentQty'] as int? ?? 0,
      voided: j['voided'] as bool? ?? false, station: j['station'] as String? ?? 'KITCHEN', refundedQty: j['refundedQty'] as int? ?? 0,
      unit: j['unit'] as String? ?? 'EACH', rx: j['rxRef'] as String?,
    );
  }
}

/// The device's copy of an order: edited locally, priced locally, saved to the server (or queued when offline).
class OrderDraft {
  OrderDraft({required this.id, this.service = 'DINE_IN', this.tableId, this.tableName, this.guests, this.note, this.discountBps = 0,
      List<DraftLine>? lines, this.server, this.customerName}) : lines = lines ?? [];
  final String id;
  String service;
  String? tableId;
  String? tableName;
  int? guests;
  String? note;
  int discountBps;
  /// The customer's name (counter sales, appointments).
  String? customerName;
  final List<DraftLine> lines;
  /// The last copy the server returned (status, payments, receipt number); null while only local.
  Map<String, dynamic>? server;

  List<DraftLine> get live => lines.where((l) => !l.voided).toList();
  String get status => server?['status'] as String? ?? 'DRAFT';
  int get paid => server?['paid'] as int? ?? 0;
  int get number => server?['number'] as int? ?? 0;
  bool get hasUnsent => live.any((l) => l.unsent && l.station != 'NONE');
  PosTotals totals(PosTaxRules r) => PosPricing.totals([for (final l in live) l.total], discountBps, service == 'DINE_IN', r);

  Map<String, dynamic> toInput({Map<String, dynamic>? approval}) => {
        'service': service, if (tableId != null) 'tableId': tableId, if (guests != null) 'guests': guests,
        if (note != null && note!.isNotEmpty) 'note': note, 'discountBps': discountBps,
        'lines': [for (final l in live) l.toInput()],
        'customerName': ?customerName,
        'approval': ?approval,
      };

  factory OrderDraft.fromJson(Map<String, dynamic> j) => OrderDraft(
        id: j['id'] as String, service: j['service'] as String, tableId: j['tableId'] as String?, tableName: j['tableName'] as String?,
        guests: j['guests'] as int?, note: j['note'] as String?, discountBps: j['discountBps'] as int? ?? 0,
        lines: [for (final l in (j['lines'] as List? ?? [])) DraftLine.fromJson((l as Map).cast())], server: j,
        customerName: j['customerName'] as String?,
      );
}
