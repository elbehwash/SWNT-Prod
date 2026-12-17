import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'pos/shell.dart';
import 'register.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(MerchantApp(api: ApiClient(role: AppRole.merchant)));
}

class MerchantApp extends StatelessWidget {
  const MerchantApp({super.key, required this.api});
  final ApiClient api;

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'SWNTQ Business',
        theme: SwntqTheme.light(),
        darkTheme: SwntqTheme.dark(),
        locale: AppConfig.forcedLocale,
        supportedLocales: SwntqTheme.locales,
        localizationsDelegates: SwntqTheme.delegates,
        home: _Gate(api: api),
      );
}

enum _Stage { loading, signIn, register, ready }

class _Gate extends StatefulWidget {
  const _Gate({required this.api});
  final ApiClient api;

  @override
  State<_Gate> createState() => _GateState();
}

class _GateState extends State<_Gate> {
  _Stage _stage = _Stage.loading;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    final ok = await widget.api.restore();
    if (!ok || !widget.api.hasPin) return setState(() => _stage = _Stage.signIn);
    await _checkBusiness();
  }

  Future<void> _checkBusiness() async {
    try {
      await widget.api.get('/v1/merchant');
      setState(() => _stage = _Stage.ready);
    } on ApiException catch (e) {
      setState(() => _stage = e.status == 404 ? _Stage.register : _Stage.signIn);
    }
  }

  @override
  Widget build(BuildContext context) => switch (_stage) {
        _Stage.loading => const Scaffold(body: Center(child: CircularProgressIndicator())),
        _Stage.signIn => SignInFlow(api: widget.api, title: S.of(context).t('app.merchant'), onDone: _checkBusiness),
        _Stage.register => RegisterScreen(api: widget.api, onDone: () => setState(() => _stage = _Stage.ready)),
        _Stage.ready => PosShell(api: widget.api, onSignedOut: () => setState(() => _stage = _Stage.signIn)),
      };
}
