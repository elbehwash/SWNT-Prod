import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'strings.dart';
import 'theme.dart';

/// Links the user's Egypt Post current account and shows the debit mandate status.
/// Customers need it to pay from that account; merchants need it to receive payouts.
class EgyptPostLinkScreen extends StatefulWidget {
  const EgyptPostLinkScreen({super.key, required this.api});
  final ApiClient api;

  @override
  State<EgyptPostLinkScreen> createState() => _EgyptPostLinkScreenState();
}

class _EgyptPostLinkScreenState extends State<EgyptPostLinkScreen> {
  final _nid = TextEditingController();
  final _account = TextEditingController();
  Map<String, dynamic>? _link;
  bool _busy = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r = await widget.api.get('/v1/egypt-post/link') as Map<String, dynamic>;
      if (mounted) setState(() => _link = r['link'] as Map<String, dynamic>?);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _loaded = true);
    }
  }

  Future<void> _run(Future<dynamic> Function() fn) async {
    setState(() => _busy = true);
    try {
      final r = await fn();
      if (mounted) setState(() => _link = r as Map<String, dynamic>);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final merchant = widget.api.role == AppRole.merchant;
    return Scaffold(
      appBar: AppBar(title: Text(s.t('ep.title'))),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text(s.t(merchant ? 'ep.whyMerchant' : 'ep.why')),
                const SizedBox(height: 16),
                if (_link != null) ...[
                  Card(
                    child: ListTile(
                      leading: Icon(
                        _link!['mandateStatus'] == 'ACTIVE' ? Icons.verified : Icons.hourglass_top,
                        color: _link!['mandateStatus'] == 'ACTIVE' ? Colors.green : null,
                      ),
                      title: Text('${s.t('ep.linked')}: ${_link!['accountMasked']}'),
                      subtitle: Text(s.t('ep.mandate.${_link!['mandateStatus']}')),
                    ),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    onPressed: _busy ? null : () => _run(() => widget.api.post('/v1/egypt-post/link/refresh', {})),
                    child: Text(s.t('ep.refresh')),
                  ),
                  const Divider(height: 48),
                ],
                TextField(
                  controller: _nid,
                  keyboardType: TextInputType.number,
                  maxLength: 14,
                  textDirection: TextDirection.ltr,
                  decoration: InputDecoration(labelText: s.t('ep.nationalId')),
                ),
                TextField(
                  controller: _account,
                  keyboardType: TextInputType.number,
                  textDirection: TextDirection.ltr,
                  decoration: InputDecoration(labelText: s.t('ep.account')),
                ),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () => _run(() => widget.api.post('/v1/egypt-post/link', {
                            'nationalId': _nid.text.trim(),
                            'accountNumber': _account.text.trim(),
                          })),
                  child: Text(s.t('ep.link')),
                ),
              ],
            ),
    );
  }
}
