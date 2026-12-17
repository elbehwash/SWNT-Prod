import 'dart:async';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

class SalesTab extends StatefulWidget {
  const SalesTab({super.key, required this.api, required this.events});
  final ApiClient api;
  final EventStream events;

  @override
  State<SalesTab> createState() => _SalesTabState();
}

class _SalesTabState extends State<SalesTab> {
  Map<String, dynamic>? _dash;
  Map<String, dynamic>? _link;
  bool _linkLoaded = false;
  List<dynamic> _payments = [];
  StreamSubscription<ServerEvent>? _sub;

  @override
  void initState() {
    super.initState();
    _load();
    _sub = widget.events.events.where((e) => e.name == 'payment').listen((_) => _load());
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final d = await widget.api.get('/v1/merchant');
      final p = await widget.api.get('/v1/merchant/payments?limit=50');
      final l = await widget.api.get('/v1/egypt-post/link') as Map<String, dynamic>;
      if (!mounted) return;
      setState(() {
        _link = l['link'] as Map<String, dynamic>?;
        _linkLoaded = true;
        _dash = d as Map<String, dynamic>;
        _payments = p as List<dynamic>;
      });
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  /// Browser demo only: runs the 07:00 next-working-day settlement now.
  Future<void> _settle() async {
    final s = S.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final r = await widget.api.post('/v1/demo/settle', {}) as Map<String, dynamic>;
      final parts = ['${s.t('demo.settled')}: ${Money.format(r['settled'] as int, locale: s.lang)}'];
      if (r['payout'] != null) {
        parts.add('${s.t('demo.paidOut')} ${r['payout']['destination']}: ${Money.format(r['payout']['amount'] as int, locale: s.lang)}');
      } else if (r['linked'] == false) {
        parts.add(s.t('demo.notLinkedPayout'));
      } else if (r['payoutError'] != null) {
        parts.add('${s.t('demo.payoutFailed')}: ${s.error(r['payoutError'] as String, r['payoutError'] as String)}');
      }
      messenger.showSnackBar(SnackBar(content: Text(parts.join('\n'))));
    } catch (e) {
      if (mounted) showError(context, e);
    }
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final d = _dash;
    String m(String k) => d == null ? '…' : Money.format(d[k] as int, locale: s.lang);
    Widget stat(String label, String value) => Expanded(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(label, style: Theme.of(context).textTheme.labelLarge),
                const SizedBox(height: 4),
                Text(value, style: Theme.of(context).textTheme.titleLarge),
              ]),
            ),
          ),
        );
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(children: [
            stat('${s.t('merchant.today')} (${d?['todayCount'] ?? 0})', m('todayGross')),
            stat(s.t('merchant.fee'), m('todayFees')),
          ]),
          Row(children: [
            stat(s.t('merchant.pending'), m('pendingBalance')),
            stat(s.t('merchant.available'), m('availableBalance')),
          ]),
          if (d?['lastPayout'] != null)
            Card(
              child: ListTile(
                leading: const Icon(Icons.account_balance),
                title: Text('${s.t('merchant.lastPayout')}: ${Money.format(d!['lastPayout']['amount'] as int, locale: s.lang)}'),
                subtitle: Text('${d['lastPayout']['destination']} · '
                    '${DateFormat.yMMMd(s.lang).add_jm().format(DateTime.parse(d['lastPayout']['at'] as String).toLocal())}'),
              ),
            ),
          if (widget.api.demoBackend != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: OutlinedButton.icon(
                icon: const Icon(Icons.schedule),
                label: Text(s.t('demo.settle')),
                onPressed: _settle,
              ),
            ),
          if (_linkLoaded && _link == null)
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: ListTile(
                leading: const Icon(Icons.warning_amber),
                title: Text(s.t('ep.notLinked')),
                subtitle: Text(s.t('ep.whyMerchant')),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => EgyptPostLinkScreen(api: widget.api)),
                  );
                  _load();
                },
              ),
            ),
          const SizedBox(height: 16),
          Text(s.t('merchant.payments'), style: Theme.of(context).textTheme.titleMedium),
          for (final p in _payments.cast<Map<String, dynamic>>())
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const CircleAvatar(child: Icon(Icons.payments_outlined)),
              title: Text(Money.format(p['amount'] as int, locale: s.lang)),
              subtitle: Text([
                if (p['payerName'] != null) p['payerName'],
                DateFormat.jm(s.lang).format(DateTime.parse(p['at'] as String).toLocal()),
              ].join(' · ')),
              trailing: Text('${s.t('merchant.fee')} ${Money.format(p['fee'] as int, locale: s.lang)}'),
            ),
        ],
      ),
    );
  }
}
