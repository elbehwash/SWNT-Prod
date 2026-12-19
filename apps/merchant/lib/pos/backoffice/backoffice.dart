import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../common.dart';
import 'eta_admin.dart';
import 'links_admin.dart';
import 'menu_admin.dart';
import 'reports.dart';
import 'settings_admin.dart';
import 'staff_admin.dart';
import 'stock_admin.dart';
import 'tables_admin.dart';
import 'verification_admin.dart';

/// The back office: what the owner or a manager sets up and checks. The same screens run in the merchant app on a
/// tablet and as the merchant website (Flutter web).
class BackOffice extends StatefulWidget {
  const BackOffice({super.key, required this.pos});
  final PosClient pos;

  @override
  State<BackOffice> createState() => _BackOfficeState();
}

class _BackOfficeState extends State<BackOffice> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final food = widget.pos.businessType == 'RESTAURANT' || widget.pos.businessType == 'CAFE';
    final tabs = <(IconData, String, Widget Function())>[
      (food ? Icons.restaurant_menu : Icons.category_outlined, food ? tr(context, 'Menu', 'المنيو') : tr(context, 'Products', 'الأصناف'), () => MenuAdmin(pos: widget.pos)),
      (Icons.inventory_2_outlined, tr(context, 'Stock', 'المخزون'), () => StockAdmin(pos: widget.pos)),
      if (widget.pos.useTables) (Icons.table_restaurant_outlined, tr(context, 'Tables', 'الطاولات'), () => TablesAdmin(pos: widget.pos)),
      (Icons.badge_outlined, tr(context, 'Staff', 'الموظفون'), () => StaffAdmin(pos: widget.pos)),
      (Icons.insights_outlined, tr(context, 'Sales', 'المبيعات'), () => SalesReport(pos: widget.pos)),
      (Icons.link, tr(context, 'Payment links', 'روابط الدفع'), () => LinksAdmin(pos: widget.pos)),
      if (widget.pos.atLeast('OWNER')) (Icons.verified_user_outlined, tr(context, 'Verification', 'التوثيق'), () => VerificationAdmin(pos: widget.pos)),
      if (widget.pos.atLeast('OWNER')) (Icons.receipt_long_outlined, tr(context, 'E-receipts', 'الإيصال الإلكتروني'), () => EtaAdmin(pos: widget.pos)),
      (Icons.point_of_sale_outlined, tr(context, 'Sessions', 'الورديات'), () => SessionsHistory(pos: widget.pos)),
      (Icons.fact_check_outlined, tr(context, 'Audit log', 'سجل العمليات'), () => AuditLog(pos: widget.pos)),
      (Icons.tune, tr(context, 'Settings', 'الإعدادات'), () => SettingsAdmin(pos: widget.pos)),
    ];
    // Buttons size to their label here (dialogs opened from these pages inherit this).
    return compactButtons(context, Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Material(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(children: [
            for (var i = 0; i < tabs.length; i++)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 8),
                child: ChoiceChip(
                  avatar: Icon(tabs[i].$1, size: 18),
                  label: Text(tabs[i].$2),
                  selected: _tab.clamp(0, tabs.length - 1) == i,
                  onSelected: (_) => setState(() => _tab = i),
                ),
              ),
          ]),
        ),
      ),
      const Divider(height: 1),
      Expanded(child: KeyedSubtree(key: ValueKey('${tabs.length}-$_tab'), child: tabs[_tab.clamp(0, tabs.length - 1)].$3())),
    ]));
  }
}

/// Loads a JSON value from the server and shows a spinner, the error with a retry, or [builder].
class Loader<T> extends StatefulWidget {
  const Loader({super.key, required this.load, required this.builder});
  final Future<T> Function() load;
  final Widget Function(BuildContext context, T data, VoidCallback reload) builder;

  @override
  State<Loader<T>> createState() => _LoaderState<T>();
}

class _LoaderState<T> extends State<Loader<T>> {
  T? _data;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      final d = await widget.load();
      if (mounted) setState(() { _data = d; _error = null; });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null && _data == null) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(_error is ApiException ? (_error as ApiException).message : '$_error', textAlign: TextAlign.center),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: _reload, child: Text(tr(context, 'Try again', 'حاول مرة أخرى'))),
        ]),
      );
    }
    if (_data == null) return const Center(child: CircularProgressIndicator());
    return widget.builder(context, _data as T, _reload);
  }
}

/// Keeps back-office pages a readable width on the website.
class OfficePage extends StatelessWidget {
  const OfficePage({super.key, required this.children, this.maxWidth = 1100});
  final List<Widget> children;
  final double maxWidth;
  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: ListView(padding: const EdgeInsets.only(bottom: 48), children: children),
        ),
      );
}
