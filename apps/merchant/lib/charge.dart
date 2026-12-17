import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:swntq_core/swntq_core.dart';

/// The cashier types an amount and shows a one-time QR. The screen turns green the moment the
/// customer pays (live event), or offers a new code when it expires.
class ChargeTab extends StatefulWidget {
  const ChargeTab({super.key, required this.api, required this.events});
  final ApiClient api;
  final EventStream events;

  @override
  State<ChargeTab> createState() => _ChargeTabState();
}

class _ChargeTabState extends State<ChargeTab> {
  String _digits = '';
  final _note = TextEditingController();
  bool _busy = false;

  int get _amount => _digits.isEmpty ? 0 : int.parse(_digits);

  void _tap(String d) {
    if (_digits.length >= 8 || (_digits.isEmpty && d == '0')) return;
    setState(() => _digits += d);
  }

  Future<void> _charge() async {
    setState(() => _busy = true);
    try {
      final intent = await widget.api.post('/v1/merchant/payment-intents', {
        'amount': _amount,
        if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
      }) as Map<String, dynamic>;
      if (!mounted) return;
      final paid = await Navigator.of(context).push<bool>(
        MaterialPageRoute(builder: (_) => _QrScreen(api: widget.api, events: widget.events, intent: intent)),
      );
      if (paid == true) {
        setState(() {
          _digits = '';
          _note.clear();
        });
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    Widget key(String label, VoidCallback onTap, {IconData? icon}) => Expanded(
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: SizedBox(
              height: 64,
              child: OutlinedButton(
                onPressed: onTap,
                child: icon != null ? Icon(icon) : Text(label, style: Theme.of(context).textTheme.headlineSmall),
              ),
            ),
          ),
        );
    Widget row(List<String> ds) => Row(children: [for (final d in ds) key(d, () => _tap(d))]);
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          const Spacer(),
          Text(Money.format(_amount, locale: s.lang),
              key: const Key('amount'), style: Theme.of(context).textTheme.displayMedium),
          const SizedBox(height: 12),
          TextField(controller: _note, decoration: InputDecoration(labelText: s.t('merchant.note'), isDense: true)),
          const Spacer(),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Column(children: [
              row(['1', '2', '3']),
              row(['4', '5', '6']),
              row(['7', '8', '9']),
              Row(children: [
                key('00', () => _tap('00'.substring(0, _digits.isEmpty ? 0 : 2))),
                key('0', () => _tap('0')),
                key('', () => setState(() => _digits = _digits.isEmpty ? '' : _digits.substring(0, _digits.length - 1)),
                    icon: Icons.backspace_outlined),
              ]),
            ]),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _amount > 0 && !_busy ? _charge : null,
            child: Text('${s.t('merchant.charge')} ${Money.format(_amount, locale: s.lang)}'),
          ),
        ],
      ),
    );
  }
}

class _QrScreen extends StatefulWidget {
  const _QrScreen({required this.api, required this.events, required this.intent});
  final ApiClient api;
  final EventStream events;
  final Map<String, dynamic> intent;

  @override
  State<_QrScreen> createState() => _QrScreenState();
}

class _QrScreenState extends State<_QrScreen> {
  StreamSubscription<ServerEvent>? _sub;
  Timer? _timer;
  bool _paid = false;
  String? _payer;
  late final DateTime _expires = DateTime.parse(widget.intent['expiresAt'] as String);

  @override
  void initState() {
    super.initState();
    _sub = widget.events.events.where((e) => e.name == 'payment').listen((e) {
      final data = e.json;
      if (data['intentId'] == widget.intent['id']) {
        setState(() {
          _paid = true;
          _payer = data['payerName'] as String?;
        });
      }
    });
    // Each second: update the countdown; every 5 seconds also poll, in case the live stream dropped.
    _timer = Timer.periodic(const Duration(seconds: 1), (t) async {
      if (_paid) return;
      if (t.tick % 5 == 0) {
        try {
          final i = await widget.api.get('/v1/merchant/payment-intents/${widget.intent['id']}');
          if ((i as Map)['status'] == 'PAID' && mounted) setState(() => _paid = true);
        } catch (_) {}
      }
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final theme = Theme.of(context);
    final left = _expires.difference(DateTime.now()).inSeconds;
    final amount = Money.format(widget.intent['amount'] as int, locale: s.lang);

    if (_paid) {
      return Scaffold(
        backgroundColor: Colors.green.shade600,
        body: SafeArea(
          child: Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.check_circle, color: Colors.white, size: 120),
              Text(s.t('merchant.received'), style: theme.textTheme.headlineMedium?.copyWith(color: Colors.white)),
              Text(amount, style: theme.textTheme.displaySmall?.copyWith(color: Colors.white)),
              if (_payer != null) Text(_payer!, style: const TextStyle(color: Colors.white)),
              const SizedBox(height: 32),
              FilledButton.tonal(onPressed: () => Navigator.pop(context, true), child: Text(s.t('common.done'))),
            ]),
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(amount)),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(s.t('merchant.showQr'), style: theme.textTheme.titleMedium),
            const SizedBox(height: 16),
            if (left > 0)
              Container(
                color: Colors.white,
                padding: const EdgeInsets.all(12),
                child: QrImageView(data: widget.intent['qr'] as String, size: 260),
              )
            else
              Text(s.t('merchant.expired'), style: theme.textTheme.titleLarge),
            const SizedBox(height: 16),
            if (left > 0) ...[
              const LinearProgressIndicator(),
              const SizedBox(height: 8),
              Text('${s.t('merchant.waiting')}  ${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}'),
            ],
            const SizedBox(height: 24),
            OutlinedButton(
              onPressed: () async {
                try {
                  await widget.api.delete('/v1/merchant/payment-intents/${widget.intent['id']}');
                } catch (_) {}
                if (context.mounted) Navigator.pop(context, false);
              },
              child: Text(s.t('common.cancel')),
            ),
          ]),
        ),
      ),
    );
  }
}
