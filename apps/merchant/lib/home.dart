import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'charge.dart';
import 'sales.dart';
import 'shop_qr.dart';

/// Three tabs: take a payment, today's sales, and the printable shop QR.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.api, required this.onSignedOut, this.embedded = false});
  final ApiClient api;
  final VoidCallback onSignedOut;
  /// Inside the point of sale: a quick charge, the day's wallet payments and the shop QR, without sign-out.
  final bool embedded;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late final EventStream _events = EventStream(widget.api, '/v1/merchant/events')..start();
  int _tab = 0;

  @override
  void dispose() {
    _events.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.embedded ? tr(context, 'Payouts and quick charge', 'المستحقات والتحصيل السريع') : s.t('app.merchant')),
        automaticallyImplyLeading: false,
        actions: [
          IconButton(
            tooltip: s.t('ep.title'),
            icon: const Icon(Icons.account_balance_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => EgyptPostLinkScreen(api: widget.api)),
            ),
          ),
          if (!widget.embedded) IconButton(
            tooltip: s.t('common.signout'),
            icon: const Icon(Icons.logout),
            onPressed: () async {
              await widget.api.signOut();
              widget.onSignedOut();
            },
          ),
        ],
      ),
      body: IndexedStack(index: _tab, children: [
        ChargeTab(api: widget.api, events: _events),
        SalesTab(api: widget.api, events: _events),
        ShopQrTab(api: widget.api),
      ]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          NavigationDestination(icon: const Icon(Icons.point_of_sale), label: s.t('merchant.charge')),
          NavigationDestination(icon: const Icon(Icons.receipt_long), label: s.t('merchant.today')),
          NavigationDestination(icon: const Icon(Icons.qr_code_2), label: s.t('merchant.staticQr')),
        ],
      ),
    );
  }
}
