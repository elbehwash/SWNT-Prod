import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

/// The phones signed in to this account. A phone signed in recently has lower payment limits for its first day, and
/// any other phone can be signed out from here (it can then no longer pay or refresh its session).
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key, required this.api});
  final ApiClient api;

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  List<Map<String, dynamic>>? _devices;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final d = (await widget.api.get('/v1/me/devices') as List).cast<Map<String, dynamic>>();
      if (mounted) setState(() { _devices = d; _error = null; });
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final fmt = DateFormat('d MMM y, HH:mm', s.lang);
    String at(Object? v) => v == null ? '' : fmt.format(DateTime.parse(v as String).toLocal());
    return Scaffold(
      appBar: AppBar(title: Text(s.t('devices.title'))),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          Text(s.t('devices.hint'), style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 12),
          if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_devices == null && _error == null) const Center(child: CircularProgressIndicator()),
          for (final d in _devices ?? const <Map<String, dynamic>>[])
            Card(
              child: ListTile(
                leading: Icon(d['current'] == true ? Icons.smartphone : Icons.phone_android_outlined),
                title: Text(d['current'] == true ? s.t('devices.this') : (d['name'] as String? ?? '—')),
                subtitle: Text([
                  '${s.t('devices.since')} ${at(d['createdAt'])}',
                  if (d['restrictedUntil'] != null) '${s.t('devices.limited')} ${at(d['restrictedUntil'])}',
                ].join('\n')),
                isThreeLine: d['restrictedUntil'] != null,
                trailing: d['current'] == true
                    ? null
                    : IconButton(
                        tooltip: s.t('devices.signout'),
                        icon: const Icon(Icons.logout),
                        onPressed: () async {
                          try {
                            await widget.api.delete('/v1/me/devices/${d['id']}');
                          } on ApiException catch (e) {
                            if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
                          }
                          _load();
                        },
                      ),
              ),
            ),
        ]),
      ),
    );
  }
}
