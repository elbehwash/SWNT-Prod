import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:swntq_core/swntq_core.dart';

/// The shop's permanent code. Printed for the counter; the customer types the amount after scanning.
class ShopQrTab extends StatelessWidget {
  const ShopQrTab({super.key, required this.api});
  final ApiClient api;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return FutureBuilder<dynamic>(
      future: api.get('/v1/merchant'),
      builder: (context, snap) {
        if (!snap.hasData) return const Center(child: CircularProgressIndicator());
        final d = snap.data as Map<String, dynamic>;
        final merchant = d['merchant'] as Map<String, dynamic>;
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(merchant['name'] as String, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 16),
              Container(
                color: Colors.white,
                padding: const EdgeInsets.all(12),
                child: QrImageView(data: d['staticQr'] as String, size: 260),
              ),
              const SizedBox(height: 8),
              SelectableText(merchant['staticQrCode'] as String, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 16),
              Text(s.t('merchant.staticQrHint'), textAlign: TextAlign.center),
            ]),
          ),
        );
      },
    );
  }
}
