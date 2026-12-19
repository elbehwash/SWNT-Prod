import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'home.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(CustomerApp(api: ApiClient(role: AppRole.customer)));
}

class CustomerApp extends StatelessWidget {
  const CustomerApp({super.key, required this.api});
  final ApiClient api;

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'SWNTQ',
        theme: SwntqTheme.light(),
        darkTheme: SwntqTheme.dark(),
        locale: AppConfig.forcedLocale,
        supportedLocales: SwntqTheme.locales,
        localizationsDelegates: SwntqTheme.delegates,
        home: _Gate(api: api),
      );
}

/// Restores the session, then shows sign-in or the wallet.
class _Gate extends StatefulWidget {
  const _Gate({required this.api});
  final ApiClient api;

  @override
  State<_Gate> createState() => _GateState();
}

class _GateState extends State<_Gate> {
  late final Future<bool> _restored = widget.api.restore();
  bool _ready = false;

  @override
  Widget build(BuildContext context) => FutureBuilder<bool>(
        future: _restored,
        builder: (context, snap) {
          if (!snap.hasData) return const Scaffold(body: Center(child: CircularProgressIndicator()));
          if ((snap.data! && widget.api.hasPin) || _ready) {
            return HomeScreen(api: widget.api, onSignedOut: () => setState(() => _ready = false));
          }
          return SignInFlow(
            api: widget.api,
            title: S.of(context).t('app.customer'),
            onDone: () => setState(() => _ready = true),
          );
        },
      );
}
