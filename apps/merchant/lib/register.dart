import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'pos/common.dart';

class RegisterScreen extends StatefulWidget {
  const RegisterScreen({super.key, required this.api, required this.onDone});
  final ApiClient api;
  final VoidCallback onDone;

  @override
  State<RegisterScreen> createState() => _RegisterScreenState();
}

class _RegisterScreenState extends State<RegisterScreen> {
  final _name = TextEditingController();
  String _category = 'RESTAURANT';
  bool _busy = false;

  Future<void> _submit() async {
    if (_name.text.trim().isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.api.post('/v1/merchant', {
        'name': _name.text.trim(),
        'category': _category,
      });
      widget.onDone();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(s.t('merchant.register'))),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          TextField(controller: _name, decoration: InputDecoration(labelText: s.t('merchant.name'))),
          const SizedBox(height: 16),
          Text(s.t('merchant.category'), style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final c in ['RESTAURANT', 'CAFE', 'GROCERY', 'PHARMACY', 'RETAIL', 'SERVICES', 'OTHER'])
              ChoiceChip(
                avatar: Icon(businessTypeIcon(c), size: 18),
                label: Text(s.t('cat.$c')),
                selected: _category == c,
                onSelected: (_) => setState(() => _category = c),
              ),
          ]),
          const SizedBox(height: 8),
          Text(
            tr(context, 'This sets up your register and a sample catalog. You can change it later in Settings.',
                'يضبط هذا الكاشير وكتالوجاً تجريبياً. يمكنك تغييره لاحقاً من الإعدادات.'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 24),
          FilledButton(onPressed: _busy ? null : _submit, child: Text(s.t('common.continue'))),
        ],
      ),
    );
  }
}
