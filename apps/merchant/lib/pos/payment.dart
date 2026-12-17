import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';
import 'receipt.dart';

/// Takes payment for an order: cash (with change), SWNTQ QR scanned from the customer app, or several payments
/// (split equally between guests, or part cash part QR). Fully paid: the receipt is issued with the next number.
class PaymentScreen extends StatefulWidget {
  const PaymentScreen({super.key, required this.pos, required this.draft, required this.events, this.offline = false});
  final PosClient pos;
  final OrderDraft draft;
  final EventStream events;
  /// No connection: cash only, recorded on this device and synced later.
  final bool offline;
  @override
  State<PaymentScreen> createState() => _PaymentScreenState();
}

class _PaymentScreenState extends State<PaymentScreen> {
  late Map<String, dynamic> _order = widget.draft.server ?? {
    'id': widget.draft.id, 'total': widget.draft.totals(widget.pos.taxRules).total, 'paid': 0, 'status': 'DRAFT', 'payments': [],
    'number': 0, 'lines': [],
  };
  String _method = 'CASH';
  final _amount = TextEditingController();
  final _tendered = TextEditingController();
  int _parts = 1;
  bool _busy = false;
  Map<String, dynamic>? _qr;
  StreamSubscription<ServerEvent>? _sub;
  Timer? _poll;
  bool _offlinePaid = false;

  int get _due => (_order['total'] as int) - (_order['paid'] as int);
  int get _payAmount => parseEgp(_amount.text) ?? _due;
  int get _tenderedValue => parseEgp(_tendered.text) ?? _payAmount;

  @override
  void initState() {
    super.initState();
    _resetAmount();
    _sub = widget.events.events.where((e) => e.name == 'payment').listen((e) {
      if (_qr != null && e.json['intentId'] == _qr!['intentId']) _refresh();
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _poll?.cancel();
    super.dispose();
  }

  void _resetAmount() {
    final parts = PosPricing.splitEvenly(_due, _parts.clamp(1, 50));
    _amount.text = (parts.first / 100).toStringAsFixed(2);
    _tendered.text = '';
  }

  Future<void> _refresh() async {
    try {
      final o = (await widget.pos.api.get('/v1/pos/orders/${_order['id']}') as Map).cast<String, dynamic>();
      if (!mounted) return;
      final paidMore = (o['paid'] as int) > (_order['paid'] as int);
      setState(() {
        _order = o;
        if (paidMore) {
          _qr = null;
          _poll?.cancel();
          if (_parts > 1) _parts--;
          _resetAmount();
        }
      });
    } catch (_) {}
  }

  Future<void> _payCash() async {
    final amount = _payAmount;
    if (amount <= 0 || amount > _due) return toast(context, tr(context, 'Enter up to the amount due', 'أدخل مبلغًا لا يزيد عن المستحق'));
    if (_tenderedValue < amount) return toast(context, tr(context, 'Cash received is less than the amount', 'النقدية المستلمة أقل من المبلغ'));
    setState(() => _busy = true);
    try {
      final r = await widget.pos.payCash(_order['id'] as String, newId(), amount, _tenderedValue);
      if (r == null) {
        // Queued offline.
        setState(() {
          _order = {..._order, 'paid': (_order['paid'] as int) + amount,
            'payments': [...(_order['payments'] as List), {'method': 'CASH', 'amount': amount, 'tendered': _tenderedValue, 'change': _tenderedValue - amount}]};
          if ((_order['paid'] as int) >= (_order['total'] as int)) _offlinePaid = true;
          if (_parts > 1) _parts--;
          _resetAmount();
        });
      } else {
        setState(() {
          _order = r;
          if (_parts > 1) _parts--;
          _resetAmount();
        });
      }
      final change = _tenderedValue - amount;
      if (change > 0 && mounted) {
        await showDialog<void>(context: context, builder: (ctx) => AlertDialog(
          icon: const Icon(Icons.payments, size: 40),
          title: Text(tr(ctx, 'Change', 'الباقي')),
          content: Text(egp(ctx, change), textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.displaySmall),
          actions: [FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(120, 44)), onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'OK', 'تمام')))],
        ));
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  final _credit = TextEditingController();

  /// Store credit from an earlier return (exchanges): spends up to the code's balance.
  Future<void> _payCredit() async {
    final code = _credit.text.trim();
    if (code.isEmpty) return toast(context, tr(context, 'Enter the store credit code', 'أدخل كود الرصيد'));
    setState(() => _busy = true);
    try {
      final r = (await widget.pos.api.post('/v1/pos/orders/${_order['id']}/credit', {'id': newId(), 'code': code}) as Map).cast<String, dynamic>();
      setState(() {
        _order = r;
        _credit.clear();
        _resetAmount();
      });
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _requestQr() async {
    final amount = _payAmount;
    if (amount <= 0 || amount > _due) return toast(context, tr(context, 'Enter up to the amount due', 'أدخل مبلغًا لا يزيد عن المستحق'));
    setState(() => _busy = true);
    try {
      final r = (await widget.pos.api.post('/v1/pos/orders/${_order['id']}/qr', {'amount': amount}) as Map).cast<String, dynamic>();
      setState(() => _qr = r);
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 4), (_) => _refresh());
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final paid = _order['status'] == 'PAID' || _offlinePaid;
    if (paid) return _done();
    final theme = Theme.of(context);
    final wide = isWide(context);
    final left = ListView(padding: const EdgeInsets.all(20), children: [
      Text(tr(context, 'Amount due', 'المستحق'), style: theme.textTheme.titleMedium),
      Text(egp(context, _due), style: theme.textTheme.displaySmall?.copyWith(fontWeight: FontWeight.w800)),
      if ((_order['paid'] as int) > 0) Text(tr(context, 'Paid so far ${egp(context, _order['paid'] as int)} of ${egp(context, _order['total'] as int)}',
          'تم دفع ${egp(context, _order['paid'] as int)} من ${egp(context, _order['total'] as int)}')),
      const SizedBox(height: 16),
      if (widget.pos.useTables) Row(children: [
        Text(tr(context, 'Split equally', 'قسّم بالتساوي')),
        const SizedBox(width: 12),
        IconButton.outlined(onPressed: _parts > 1 ? () => setState(() { _parts--; _resetAmount(); }) : null, icon: const Icon(Icons.remove)),
        Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: Text(tr(context, '$_parts guest(s)', '$_parts فرد'), style: theme.textTheme.titleMedium)),
        IconButton.outlined(onPressed: _parts < 20 ? () => setState(() { _parts++; _resetAmount(); }) : null, icon: const Icon(Icons.add)),
      ]),
      const SizedBox(height: 12),
      AmountField(controller: _amount, label: tr(context, 'This payment', 'هذه الدفعة'), onChanged: (_) => setState(() {})),
      const SizedBox(height: 16),
      SegmentedButton<String>(
        segments: [
          ButtonSegment(value: 'CASH', icon: const Icon(Icons.payments_outlined), label: Text(tr(context, 'Cash', 'كاش'))),
          ButtonSegment(value: 'SWNTQ', icon: const Icon(Icons.qr_code_2), label: Text(tr(context, 'SWNTQ app', 'تطبيق سونتك')), enabled: !widget.offline),
          ButtonSegment(value: 'CREDIT', icon: const Icon(Icons.card_giftcard), label: Text(tr(context, 'Store credit', 'رصيد المحل')), enabled: !widget.offline),
        ],
        selected: {_method},
        onSelectionChanged: (v) => setState(() { _method = v.first; _qr = null; }),
      ),
      if (widget.offline)
        Padding(padding: const EdgeInsets.only(top: 8), child: Text(tr(context, 'No connection: cash only. It is saved on this device and synced later.', 'لا يوجد اتصال: كاش فقط، ويُحفظ على الجهاز ويتزامن لاحقًا.'))),
      const SizedBox(height: 16),
      for (final p in (_order['payments'] as List).cast<Map>())
        ListTile(
          dense: true,
          leading: Icon(switch (p['method']) { 'CASH' => Icons.payments_outlined, 'CREDIT' => Icons.card_giftcard, _ => Icons.qr_code_2 }),
          title: Text('${switch (p['method']) { 'CASH' => tr(context, 'Cash', 'كاش'), 'CREDIT' => tr(context, 'Store credit', 'رصيد المحل'), _ => 'SWNTQ' }}  ${egp(context, p['amount'] as int)}'),
          subtitle: p['change'] != null && (p['change'] as int) > 0 ? Text(tr(context, 'Change ${egp(context, p['change'] as int)}', 'الباقي ${egp(context, p['change'] as int)}')) : null,
        ),
    ]);
    final right = Padding(padding: const EdgeInsets.all(20), child: switch (_method) { 'CASH' => _cashPane(), 'CREDIT' => _creditPane(), _ => _qrPane() });
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, 'Payment · #${_order['number']}', 'الدفع · #${_order['number']}'))),
      body: wide
          ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [Expanded(child: left), const VerticalDivider(width: 1), Expanded(child: right)])
          : ListView(children: [SizedBox(height: 480, child: left), right]),
    );
  }

  Widget _cashPane() {
    final amount = _payAmount;
    final quick = <int>{amount, for (final n in [5000, 10000, 20000, 50000]) if (n > amount) n}.take(5);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      AmountField(controller: _tendered, label: tr(context, 'Cash received', 'النقدية المستلمة'), onChanged: (_) => setState(() {})),
      const SizedBox(height: 12),
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final q in quick)
          ActionChip(label: Text(q == amount ? tr(context, 'Exact', 'المبلغ بالظبط') : egp(context, q)),
              onPressed: () => setState(() => _tendered.text = (q / 100).toStringAsFixed(2))),
      ]),
      const SizedBox(height: 16),
      if (_tenderedValue > amount)
        Text(tr(context, 'Change: ${egp(context, _tenderedValue - amount)}', 'الباقي: ${egp(context, _tenderedValue - amount)}'),
            style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: PosColors.brand)),
      const SizedBox(height: 16),
      FilledButton.icon(
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60), backgroundColor: PosColors.brand),
        onPressed: _busy ? null : _payCash,
        icon: const Icon(Icons.check),
        label: Text(tr(context, 'Take ${egp(context, amount)} cash', 'استلم ${egp(context, amount)} كاش')),
      ),
    ]);
  }

  Widget _creditPane() => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(tr(context, 'For an exchange: the code printed on the return slip (CR-…). The credit pays up to its balance; take the rest in cash or SWNTQ.',
            'للاستبدال: الكود المطبوع على إيصال المرتجع (CR-…). الرصيد يغطي لحد قيمته، والباقي كاش أو سونتك.')),
        const SizedBox(height: 16),
        TextField(controller: _credit, textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(labelText: tr(context, 'Store credit code', 'كود الرصيد'), prefixIcon: const Icon(Icons.card_giftcard))),
        const SizedBox(height: 16),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60), backgroundColor: PosColors.brand),
          onPressed: _busy ? null : _payCredit,
          icon: const Icon(Icons.check),
          label: Text(tr(context, 'Use store credit', 'استخدم الرصيد')),
        ),
      ]);

  Widget _qrPane() {
    if (_qr == null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(tr(context, 'The customer scans this code with the SWNTQ app and confirms with their PIN. SWNTQ pays it to your Egypt Post account on the next working day.',
            'العميل يمسح الكود بتطبيق سونتك ويؤكد برقمه السري، وسونتك تحوّل المبلغ لحسابك في البريد المصري يوم العمل التالي.')),
        const SizedBox(height: 16),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(60), backgroundColor: PosColors.brand),
          onPressed: _busy ? null : _requestQr,
          icon: const Icon(Icons.qr_code_2),
          label: Text(tr(context, 'Show QR for ${egp(context, _payAmount)}', 'اعرض كود بـ ${egp(context, _payAmount)}')),
        ),
      ]);
    }
    return Column(children: [
      Text(tr(context, 'Ask the customer to scan', 'اطلب من العميل مسح الكود'), style: Theme.of(context).textTheme.titleMedium),
      const SizedBox(height: 12),
      Container(color: Colors.white, padding: const EdgeInsets.all(12), child: QrImageView(data: _qr!['qr'] as String, size: 240)),
      const SizedBox(height: 8),
      Text(egp(context, _qr!['amount'] as int), style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: 12),
      const LinearProgressIndicator(),
      const SizedBox(height: 8),
      Text(tr(context, 'Waiting for payment…', 'في انتظار الدفع…')),
      TextButton(onPressed: () => setState(() { _qr = null; _poll?.cancel(); }), child: Text(tr(context, 'Cancel', 'إلغاء'))),
    ]);
  }

  Widget _done() => Scaffold(
        appBar: AppBar(automaticallyImplyLeading: false, title: Text(tr(context, 'Paid', 'تم الدفع'))),
        body: ListView(padding: const EdgeInsets.all(20), children: [
          Icon(Icons.check_circle, size: 80, color: Colors.green.shade600),
          const SizedBox(height: 8),
          if (_offlinePaid)
            Text(tr(context, 'Saved on this device. The receipt number is issued when it syncs.', 'محفوظ على الجهاز. رقم الإيصال يصدر عند المزامنة.'), textAlign: TextAlign.center)
          else
            Center(child: Receipt(order: _order, merchantName: widget.pos.merchant?['name'] as String? ?? '', settings: widget.pos.settings)),
          const SizedBox(height: 20),
          Center(
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(260, 56), backgroundColor: PosColors.brand),
              onPressed: () => Navigator.pop(context, true),
              icon: const Icon(Icons.add),
              label: Text(tr(context, 'New sale', 'بيع جديد')),
            ),
          ),
        ]),
      );
}
