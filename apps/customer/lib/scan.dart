import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:swntq_core/swntq_core.dart';

import 'pay.dart';
import 'shops.dart';

/// Scans a merchant QR (static shop code, a one-time payment request or a payment link) and opens the payment screen.
class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key, required this.api, this.egyptPost, this.initialCode});
  final ApiClient api;
  final Map<String, dynamic>? egyptPost;
  /// A payment link to open at once (the app was started from the link).
  final String? initialCode;

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  late final _controller = MobileScannerController(formats: const [BarcodeFormat.qrCode], autoStart: widget.api.demoBackend == null);
  bool _handling = false;

  @override
  void initState() {
    super.initState();
    final code = widget.initialCode;
    if (code != null) WidgetsBinding.instance.addPostFrameCallback((_) => _handle(code));
  }

  /// A shop or payment QR, or a payment link (https://pay.swntq.com/l/CODE) shared by WhatsApp or SMS.
  static bool _isSwntq(String v) => v.startsWith('swntq://') || RegExp(r'/l/[A-Za-z0-9]{16}/?$').hasMatch(v);

  Future<void> _handle(String code) async {
    if (_handling) return;
    _handling = true;
    try {
      if (code.startsWith('swntq://table/')) {
        // A restaurant table: open its menu; the order goes to this table.
        final t = (await widget.api.post('/v1/shops/table', {'qr': code}) as Map).cast<String, dynamic>();
        if (!mounted) return;
        await _controller.stop();
        if (!mounted) return;
        await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
          builder: (_) => ShopMenuScreen(api: widget.api, code: t['shopCode'] as String, tableQr: t['tableQr'] as String, tableName: t['tableName'] as String?, egyptPost: widget.egyptPost),
        ));
        return;
      }
      final payee = await widget.api.post('/v1/qr/resolve', {'qr': code}) as Map<String, dynamic>;
      if (!mounted) return;
      await _controller.stop();
      if (!mounted) return;
      await Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(builder: (_) => PayScreen(api: widget.api, payee: payee, egyptPost: widget.egyptPost)),
      );
    } catch (e) {
      if (mounted) showError(context, e);
      await Future<void>.delayed(const Duration(seconds: 2));
      _handling = false;
    }
  }

  /// For emulators without a camera: paste the code text.
  Future<void> _paste() async {
    final c = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: TextField(controller: c, decoration: const InputDecoration(hintText: 'swntq://pay/… · https://pay.swntq.com/l/…')),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('OK'))],
      ),
    );
    if (code != null && code.isNotEmpty) _handle(code);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(s.t('scan.title')),
        actions: [IconButton(onPressed: _paste, icon: const Icon(Icons.keyboard))],
      ),
      body: widget.api.demoBackend != null
          ? _DemoCodes(backend: widget.api.demoBackend!, onPick: _handle)
          : MobileScanner(
              controller: _controller,
              onDetect: (capture) {
                final v = capture.barcodes.firstOrNull?.rawValue;
                if (v != null && _isSwntq(v)) _handle(v);
              },
            ),
    );
  }
}

/// Browser demo only: a camera cannot see the merchant app next to it, so list what is on its screen.
class _DemoCodes extends StatefulWidget {
  const _DemoCodes({required this.backend, required this.onPick});
  final DemoBackend backend;
  final void Function(String qr) onPick;

  @override
  State<_DemoCodes> createState() => _DemoCodesState();
}

class _DemoCodesState extends State<_DemoCodes> {
  late final _sub = widget.backend.storage.changes.listen((_) => setState(() {}));

  @override
  void initState() {
    super.initState();
    _sub;
  }

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final codes = widget.backend.scannableCodes();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(s.t('demo.scanTitle'), style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        if (codes.isEmpty) Padding(padding: const EdgeInsets.all(24), child: Text(s.t('demo.scanNone'))),
        for (final c in codes)
          Card(
            child: ListTile(
              leading: Icon(c.table != null ? Icons.table_restaurant_outlined : c.amount == null ? Icons.qr_code_2 : Icons.receipt_long),
              title: Text(c.merchantName),
              subtitle: Text(c.table != null
                  ? tr(context, 'Table ${c.table} QR: order from the table', 'كود طاولة ${c.table}: اطلب من الطاولة')
                  : c.amount == null ? s.t('demo.shopCode') : '${s.t('demo.request')} · ${Money.format(c.amount!, locale: s.lang)}'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => widget.onPick(c.qr),
            ),
          ),
      ],
    );
  }
}
