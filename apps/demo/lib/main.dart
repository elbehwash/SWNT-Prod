import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';
import 'package:swntq_customer/main.dart';
import 'package:swntq_merchant/main.dart';

/// One install with both apps for trying SWNTQ on a single phone. Both run against the same built-in test
/// backend (build with --dart-define=DEMO=true), so a sale on the shop side shows up in the customer app.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const DemoSwitcher());
}

class DemoSwitcher extends StatefulWidget {
  const DemoSwitcher({super.key});
  @override
  State<DemoSwitcher> createState() => _DemoSwitcherState();
}

class _DemoSwitcherState extends State<DemoSwitcher> {
  int _app = 0;
  final _customer = CustomerApp(api: ApiClient(role: AppRole.customer));
  final _merchant = MerchantApp(api: ApiClient(role: AppRole.merchant));

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        title: 'SWNTQ Demo',
        theme: SwntqTheme.light(),
        supportedLocales: SwntqTheme.locales,
        localizationsDelegates: SwntqTheme.delegates,
        home: Scaffold(
          body: SafeArea(
            bottom: false,
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                child: SegmentedButton<int>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(value: 0, icon: Icon(Icons.phone_android), label: Text('Customer · العميل')),
                    ButtonSegment(value: 1, icon: Icon(Icons.storefront), label: Text('Shop · المحل')),
                  ],
                  selected: {_app},
                  onSelectionChanged: (v) => setState(() => _app = v.first),
                ),
              ),
              Expanded(
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: true,
                  child: IndexedStack(index: _app, children: [_customer, _merchant]),
                ),
              ),
            ]),
          ),
        ),
      );
}
