import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

/// Under the Egypt Post contract, customers top up with cash at any post office: the clerk looks the
/// customer up by phone or national ID, takes the cash, and Egypt Post confirms it to SWNTQ instantly.
class TopUpScreen extends StatefulWidget {
  const TopUpScreen({super.key, required this.api});
  final ApiClient api;

  @override
  State<TopUpScreen> createState() => _TopUpScreenState();
}

class _TopUpScreenState extends State<TopUpScreen> {
  String? _phone;
  final _amount = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    widget.api.me().then((m) {
      if (mounted) setState(() => _phone = m['phone'] as String?);
    }).catchError((_) {});
  }

  /// Debug builds and the browser demo only: plays the clerk against the backend's dev post office.
  Future<void> _simulate() async {
    final amount = Money.parse(_amount.text);
    if (amount == null || amount <= 0) return;
    setState(() => _busy = true);
    try {
      await widget.api.post('/v1/dev/post-office/cash', {'amount': amount});
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(S.of(context).t('topup.done'))));
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final theme = Theme.of(context);
    Widget step(int n, String text) => ListTile(
          contentPadding: EdgeInsets.zero,
          leading: CircleAvatar(child: Text('$n')),
          title: Text(text),
        );
    return Scaffold(
      appBar: AppBar(title: Text(s.t('topup.title'))),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Icon(Icons.local_post_office_outlined, size: 64, color: theme.colorScheme.primary),
          const SizedBox(height: 8),
          Text(s.t('topup.howTitle'), style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          step(1, s.t('topup.how1')),
          step(2, s.t('topup.how2')),
          step(3, s.t('topup.how3')),
          if (_phone != null)
            Card(
              child: ListTile(
                title: Text(s.t('topup.yourPhone')),
                trailing: Text(_phone!, textDirection: TextDirection.ltr, style: theme.textTheme.titleMedium),
              ),
            ),
          if (kDebugMode || AppConfig.demo) ...[
            const Divider(height: 48),
            TextField(
              controller: _amount,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: s.t('topup.amount')),
            ),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: _busy ? null : _simulate, child: Text(s.t('topup.simulate'))),
          ],
        ],
      ),
    );
  }
}
