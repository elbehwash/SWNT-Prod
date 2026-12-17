import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';

/// Scans a product barcode with the device camera. A USB or Bluetooth scanner needs no screen: it types into the
/// register's search box and presses Enter. In the browser demo there is no camera, so the shop's own barcodes are
/// listed to tap, with a scale label for each item sold by weight. Pops with the code.
class ScanSheet extends StatefulWidget {
  const ScanSheet({super.key, required this.pos});
  final PosClient pos;
  @override
  State<ScanSheet> createState() => _ScanSheetState();
}

class _ScanSheetState extends State<ScanSheet> {
  late final bool _demo = widget.pos.api.demoBackend != null;
  late final _controller = MobileScannerController(
    formats: const [BarcodeFormat.ean13, BarcodeFormat.ean8, BarcodeFormat.upcA, BarcodeFormat.code128, BarcodeFormat.qrCode],
    autoStart: !_demo,
  );
  bool _done = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _pick(String code) {
    if (_done) return;
    _done = true;
    Navigator.pop(context, code);
  }

  /// EAN-13 check digit, for the demo's scale labels.
  static String _ean(String body12) {
    var sum = 0;
    for (var i = 0; i < 12; i++) {
      sum += int.parse(body12[i]) * (i.isOdd ? 3 : 1);
    }
    return '$body12${(10 - sum % 10) % 10}';
  }

  @override
  Widget build(BuildContext context) {
    final menu = widget.pos.menu ?? PosMenu([], []);
    final codes = <(String, String)>[
      for (final p in menu.products.where((p) => !p.archived)) ...[
        if (p.isWeighed && p.barcode != null) (_ean('${p.barcode}01250'), tr(context, '${p.name} · scale label 1.250 kg', '${p.name} · ملصق ميزان ١٫٢٥٠ كجم'))
        else if (p.barcode != null) (p.barcode!, p.name),
        for (final v in p.variants)
          if (v['barcode'] != null) (v['barcode'] as String, '${p.name} · ${_variantName(p, v['key'] as String)}'),
      ],
    ];
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.75,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
            child: Text(tr(context, 'Scan a barcode', 'امسح الباركود'), style: Theme.of(context).textTheme.titleLarge),
          ),
          if (!_demo)
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: MobileScanner(controller: _controller, onDetect: (c) {
                  final v = c.barcodes.firstOrNull?.rawValue;
                  if (v != null) _pick(v);
                }),
              ),
            )
          else ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Text(tr(context, 'Demo: no camera here. Tap a code as if you scanned it.', 'تجربة: لا توجد كاميرا. اضغط على كود كأنك مسحته.')),
            ),
            Expanded(
              child: codes.isEmpty
                  ? EmptyState(icon: Icons.qr_code_scanner, text: tr(context, 'No products have a barcode yet.', 'لا توجد منتجات لها باركود بعد.'))
                  : ListView(children: [
                      for (final (code, label) in codes)
                        ListTile(dense: true, leading: const Icon(Icons.qr_code), title: Text(label), subtitle: Text(code), onTap: () => _pick(code)),
                    ]),
            ),
          ],
        ]),
      ),
    );
  }
}

String _variantName(PosProduct p, String key) => [
      for (final part in key.split(','))
        if (p.options.where((g) => g.id == part.split(':').first).firstOrNull?.options.where((o) => o.id == part.split(':').last).firstOrNull case final o?) o.name,
    ].join(' · ');

/// Variant choices from a variant key ("size:m,colour:black").
List<Chosen> chosenFromKey(String key) => [
      for (final part in key.split(',').where((e) => e.contains(':'))) Chosen(part.split(':').first, part.split(':').last),
    ];
