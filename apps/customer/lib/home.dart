import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'scan.dart';
import 'shops.dart';
import 'topup.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.api, required this.onSignedOut});
  final ApiClient api;
  final VoidCallback onSignedOut;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  Map<String, dynamic>? _wallet;
  List<dynamic> _history = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final w = await widget.api.get('/v1/wallet');
      final h = await widget.api.get('/v1/wallet/transactions?limit=30');
      if (!mounted) return;
      setState(() {
        _wallet = w as Map<String, dynamic>;
        _history = h as List<dynamic>;
      });
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _open(Widget screen) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final balance = _wallet?['balance'] as int?;
    return Scaffold(
      appBar: AppBar(
        title: Semantics(label: s.t('app.customer'), child: const ExcludeSemantics(child: SwntqLogo(height: 34))),
        actions: [
          IconButton(
            tooltip: s.t('common.signout'),
            icon: const Icon(Icons.logout),
            onPressed: () async {
              await widget.api.signOut();
              widget.onSignedOut();
            },
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(s.t('wallet.balance'), style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    Text(
                      balance == null ? '…' : Money.format(balance, locale: s.lang),
                      key: const Key('balance'),
                      style: Theme.of(context).textTheme.displaySmall,
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(children: [
              Expanded(
                child: FilledButton.icon(
                  icon: const Icon(Icons.qr_code_scanner),
                  label: Text(s.t('wallet.pay')),
                  onPressed: () => _open(ScanScreen(api: widget.api, egyptPost: _wallet?['egyptPost'] as Map<String, dynamic>?)),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  icon: const Icon(Icons.add),
                  label: Text(s.t('wallet.topup')),
                  onPressed: () => _open(TopUpScreen(api: widget.api)),
                ),
              ),
            ]),
            const SizedBox(height: 12),
            Card(
              color: Theme.of(context).colorScheme.secondaryContainer,
              child: ListTile(
                key: const Key('order-food'),
                leading: const Icon(Icons.storefront),
                title: Text(tr(context, 'Shops: order and book', 'المحلات: اطلب واحجز')),
                subtitle: Text(tr(context, 'Restaurants, cafés, grocery, pharmacies, shops and services', 'مطاعم وكافيهات وبقالة وصيدليات ومحلات وخدمات')),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _open(ShopsScreen(api: widget.api, egyptPost: _wallet?['egyptPost'] as Map<String, dynamic>?)),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              child: ListTile(
                leading: const Icon(Icons.account_balance_outlined),
                title: Text(s.t('ep.title')),
                subtitle: Text(_wallet?['egyptPost'] == null
                    ? s.t('ep.notLinked')
                    : '${_wallet!['egyptPost']['accountMasked']} · ${s.t('ep.mandate.${_wallet!['egyptPost']['mandateStatus']}')}'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _open(EgyptPostLinkScreen(api: widget.api)),
              ),
            ),
            const SizedBox(height: 24),
            Text(s.t('wallet.history'), style: Theme.of(context).textTheme.titleMedium),
            if (_history.isEmpty)
              Padding(padding: const EdgeInsets.all(24), child: Center(child: Text(s.t('wallet.empty')))),
            for (final line in _history) _HistoryTile(line as Map<String, dynamic>),
          ],
        ),
      ),
    );
  }
}

class _HistoryTile extends StatelessWidget {
  const _HistoryTile(this.line);
  final Map<String, dynamic> line;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final incoming = line['side'] == 'CREDIT';
    final amount = line['amount'] as int;
    final at = DateTime.parse(line['at'] as String).toLocal();
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: CircleAvatar(child: Icon(incoming ? Icons.south_west : Icons.north_east)),
      title: Text(line['type'] == 'PAYMENT' ? (line['description'] as String? ?? '') : s.t('tx.${line['type']}')),
      subtitle: Text(DateFormat.yMMMd(s.lang).add_jm().format(at)),
      trailing: Text(
        '${incoming ? '+' : '−'}${Money.format(amount, locale: s.lang)}',
        style: TextStyle(color: incoming ? Colors.green.shade700 : null, fontWeight: FontWeight.w600),
      ),
    );
  }
}
