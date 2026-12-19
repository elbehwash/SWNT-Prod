import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import '../home.dart';
import 'appointments.dart';
import 'backoffice/backoffice.dart';
import 'common.dart';
import 'floor.dart';
import 'kitchen.dart';
import 'orders.dart';
import 'session.dart';

/// The merchant's point of sale: floor plan and register, orders (with online orders to accept), kitchen screen,
/// cash drawer, wallet and back office. On a wide screen (tablet, the merchant website) the sections sit in a side
/// rail; on a phone, in a bottom bar.
class PosShell extends StatefulWidget {
  const PosShell({super.key, required this.api, required this.onSignedOut, this.initialSection});
  final ApiClient api;
  final VoidCallback onSignedOut;
  /// `?view=kitchen` or `?view=office` in the page address opens that section (the browser demo uses it).
  final String? initialSection;

  @override
  State<PosShell> createState() => _PosShellState();
}

enum Section { floor, calendar, orders, kitchen, cash, wallet, office }

class _PosShellState extends State<PosShell> {
  late final PosClient pos = PosClient(widget.api, AppConfig.demo ? Demo.secrets('merchant-pos') : SecureSecretStore());
  late final EventStream events = EventStream(widget.api, '/v1/merchant/events')..start();
  Section _section = Section.floor;
  Object? _error;
  bool _ready = false;
  int _waitingOnline = 0;
  StreamSubscription<ServerEvent>? _sub;

  @override
  void initState() {
    super.initState();
    _section = switch (widget.initialSection ?? Uri.base.queryParameters['view']) {
      'kitchen' => Section.kitchen,
      'calendar' => Section.calendar,
      'office' => Section.office,
      'orders' => Section.orders,
      _ => Section.floor,
    };
    _start();
    _sub = events.events.listen((e) {
      if (e.name == 'order_submitted' || e.name == 'order_cancelled') {
        _countOnline();
        if (e.name == 'order_submitted' && mounted) {
          toast(context, tr(context, 'New order from the SWNTQ app #${e.json['number']}', 'طلب جديد من تطبيق سونتك #${e.json['number']}'));
        }
      }
    });
  }

  Future<void> _start() async {
    try {
      await pos.start();
      pos.addListener(_changed);
      setState(() => _ready = true);
      _countOnline();
      if (pos.staff?['hasPin'] != true && pos.role == 'OWNER' && mounted) _askOwnerPin();
    } catch (e) {
      setState(() => _error = e);
    }
  }

  void _changed() => mounted ? setState(() {}) : null;

  Future<void> _countOnline() async {
    try {
      final list = await widget.api.get('/v1/pos/orders?status=SUBMITTED&limit=50') as List;
      if (mounted) setState(() => _waitingOnline = list.length);
    } catch (_) {}
  }

  Future<void> _askOwnerPin() async {
    final pin = TextEditingController();
    final name = TextEditingController(text: pos.staff?['name'] == 'Owner' ? '' : pos.staff?['name'] as String?);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr(ctx, 'Set your POS PIN', 'اختر رقمك السري للكاشير')),
        content: SizedBox(
          width: 380,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(tr(ctx, 'Managers use this PIN to approve voids, refunds and discounts on any device, and to sign in on a shared tablet.',
                'يستخدمه المدير للموافقة على الإلغاء والاسترداد والخصومات، وللدخول على تابلت مشترك.')),
            const SizedBox(height: 12),
            TextField(controller: name, decoration: InputDecoration(labelText: tr(ctx, 'Your name', 'اسمك'))),
            const SizedBox(height: 12),
            TextField(controller: pin, obscureText: true, maxLength: 6, keyboardType: TextInputType.number,
                decoration: InputDecoration(labelText: tr(ctx, 'PIN (4 to 6 digits)', 'رقم سري (٤ إلى ٦ أرقام)'))),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr(ctx, 'Later', 'لاحقًا'))),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(120, 44)),
            onPressed: () async {
              try {
                await widget.api.put('/v1/pos/staff/${pos.staff!['id']}', {
                  'pin': pin.text,
                  if (name.text.trim().isNotEmpty) 'name': name.text.trim(),
                });
                await pos.refreshMe();
                if (ctx.mounted) Navigator.pop(ctx);
              } catch (e) {
                if (ctx.mounted) showError(ctx, e);
              }
            },
            child: Text(tr(ctx, 'Save', 'حفظ')),
          ),
        ],
      ),
    );
  }

  Future<void> _switchUser() async {
    final changed = await Navigator.of(context).push<bool>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => LockScreen(pos: pos)));
    if (changed == true) setState(() {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    events.close();
    pos.removeListener(_changed);
    pos.dispose();
    super.dispose();
  }

  List<(Section, IconData, String)> _sections(BuildContext c) => [
        (Section.floor, pos.useTables ? Icons.table_restaurant_outlined : Icons.point_of_sale, tr(c, 'Register', 'الكاشير')),
        if (pos.useAppointments) (Section.calendar, Icons.calendar_month_outlined, tr(c, 'Calendar', 'المواعيد')),
        (Section.orders, Icons.receipt_long_outlined, tr(c, 'Orders', 'الطلبات')),
        if (pos.useKitchen) (Section.kitchen, pos.businessType == 'CAFE' ? Icons.local_cafe_outlined : Icons.soup_kitchen_outlined, prepName(c, pos)),
        if (pos.atLeast('CASHIER')) (Section.cash, Icons.point_of_sale_outlined, tr(c, 'Cash drawer', 'الدرج')),
        if (pos.atLeast('MANAGER')) (Section.wallet, Icons.account_balance_wallet_outlined, tr(c, 'Payouts', 'المستحقات')),
        if (pos.atLeast('MANAGER')) (Section.office, Icons.dashboard_customize_outlined, tr(c, 'Back office', 'الإدارة')),
      ];

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Scaffold(body: EmptyState(icon: Icons.cloud_off, text: '$_error', action: FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size(160, 48)),
        onPressed: () { setState(() => _error = null); _start(); }, child: Text(tr(context, 'Try again', 'حاول مرة أخرى')))));
    }
    if (!_ready) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final sections = _sections(context);
    if (!sections.any((s) => s.$1 == _section)) _section = Section.floor;
    // Settings may turn tables, the kitchen screen or the calendar on and off.
    final index = sections.indexWhere((s) => s.$1 == _section);
    final body = switch (_section) {
      Section.floor => pos.useTables ? FloorScreen(pos: pos, events: events) : CounterScreen(pos: pos, events: events),
      Section.calendar => AppointmentsScreen(pos: pos, events: events),
      Section.orders => OrdersScreen(pos: pos, events: events, onChanged: _countOnline),
      Section.kitchen => KitchenScreen(pos: pos, events: events),
      Section.cash => SessionScreen(pos: pos),
      Section.wallet => HomeScreen(api: widget.api, onSignedOut: widget.onSignedOut, embedded: true),
      Section.office => BackOffice(pos: pos),
    };
    final wide = isWide(context);
    final top = _TopBar(pos: pos, onSwitchUser: _switchUser, onSignOut: () async {
      await pos.lock();
      await widget.api.signOut();
      widget.onSignedOut();
    });
    Widget badge(Section s, Widget icon) =>
        s == Section.orders && _waitingOnline > 0 ? Badge(label: Text('$_waitingOnline'), child: icon) : icon;
    if (wide) {
      return Scaffold(
        body: Row(children: [
          NavigationRail(
            backgroundColor: PosColors.brandDark,
            selectedIndex: index,
            labelType: NavigationRailLabelType.all,
            indicatorColor: PosColors.amber,
            selectedIconTheme: const IconThemeData(color: PosColors.brandDark),
            unselectedIconTheme: const IconThemeData(color: Colors.white70),
            selectedLabelTextStyle: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
            unselectedLabelTextStyle: const TextStyle(color: Colors.white70),
            leading: const Padding(padding: EdgeInsets.symmetric(vertical: 16), child: _Logo()),
            destinations: [
              for (final s in sections) NavigationRailDestination(icon: badge(s.$1, Icon(s.$2)), label: Text(s.$3)),
            ],
            onDestinationSelected: (i) => setState(() => _section = sections[i].$1),
          ),
          Expanded(child: Column(children: [top, Expanded(child: body)])),
        ]),
      );
    }
    return Scaffold(
      body: SafeArea(child: Column(children: [top, Expanded(child: body)])),
      bottomNavigationBar: NavigationBar(
        selectedIndex: index,
        labelBehavior: NavigationDestinationLabelBehavior.onlyShowSelected,
        destinations: [for (final s in sections) NavigationDestination(icon: badge(s.$1, Icon(s.$2)), label: s.$3)],
        onDestinationSelected: (i) => setState(() => _section = sections[i].$1),
      ),
    );
  }
}

class _Logo extends StatelessWidget {
  const _Logo();
  @override
  Widget build(BuildContext context) => const Padding(padding: EdgeInsets.symmetric(vertical: 4), child: SwntqLogo(mark: true, height: 34));
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.pos, required this.onSwitchUser, required this.onSignOut});
  final PosClient pos;
  final VoidCallback onSwitchUser;
  final VoidCallback onSignOut;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = pos.session;
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(children: [
          if (!isWide(context)) const Padding(padding: EdgeInsetsDirectional.only(end: 10), child: SwntqLogo(mark: true, height: 26)),
          Expanded(
            child: Text(pos.merchant?['name'] as String? ?? '', overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          ),
          if (!pos.online || pos.queue.isNotEmpty)
            Tooltip(
              message: tr(context, '${pos.queue.length} change(s) waiting to sync. They are kept on this device.',
                  '${pos.queue.length} تغيير في انتظار المزامنة، محفوظة على الجهاز.'),
              child: ActionChip(
                avatar: const Icon(Icons.cloud_off, size: 18),
                label: Text(tr(context, 'Offline · ${pos.queue.length}', 'بدون إنترنت · ${pos.queue.length}')),
                onPressed: pos.sync,
              ),
            ),
          if (pos.problems.isNotEmpty)
            IconButton(
              tooltip: tr(context, 'Sync problems', 'مشاكل المزامنة'),
              icon: Badge(label: Text('${pos.problems.length}'), child: const Icon(Icons.sync_problem, color: PosColors.danger)),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text(tr(ctx, 'Changes the server refused', 'تغييرات رفضها الخادم')),
                  content: SizedBox(width: 420, child: ListView(shrinkWrap: true, children: [
                    for (final p in pos.problems) ListTile(dense: true, title: Text('${p['method']} ${p['path']}'), subtitle: Text('${p['error']}')),
                  ])),
                  actions: [TextButton(onPressed: () { pos.clearProblems(); Navigator.pop(ctx); }, child: Text(tr(ctx, 'Clear', 'مسح')))],
                ),
              ),
            ),
          const SizedBox(width: 8),
          if (session != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: Chip(
                avatar: const Icon(Icons.lock_open, size: 16),
                label: Text(tr(context, 'Session #${session['number']}', 'جلسة #${session['number']}')),
              ),
            ),
          ActionChip(
            avatar: CircleAvatar(backgroundColor: PosColors.brand, child: Text(((pos.staff?['name'] as String?) ?? '?').characters.first,
                style: const TextStyle(color: Colors.white, fontSize: 12))),
            label: Text('${pos.staff?['name'] ?? ''} · ${roleName(context, pos.role)}'),
            onPressed: onSwitchUser,
          ),
          PopupMenuButton<String>(
            onSelected: (v) => v == 'out' ? onSignOut() : onSwitchUser(),
            itemBuilder: (c) => [
              PopupMenuItem(value: 'switch', child: Text(tr(c, 'Switch staff member', 'تبديل الموظف'))),
              PopupMenuItem(value: 'out', child: Text(tr(c, 'Sign out of this device', 'تسجيل الخروج من الجهاز'))),
            ],
          ),
        ]),
      ),
    );
  }
}

/// Shared tablet: each staff member taps their name and types their POS PIN. The owner can always come back.
class LockScreen extends StatefulWidget {
  const LockScreen({super.key, required this.pos});
  final PosClient pos;
  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  List<Map<String, dynamic>> _staff = [];
  Map<String, dynamic>? _chosen;
  String _pin = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    widget.pos.api.get('/v1/pos/staff').then((l) {
      if (mounted) setState(() => _staff = (l as List).cast<Map<String, dynamic>>().where((s) => s['active'] == true).toList());
    });
  }

  Future<void> _tap(String d) async {
    if (_busy || _chosen == null) return;
    if (d == '<') return setState(() => _pin = _pin.isEmpty ? '' : _pin.substring(0, _pin.length - 1));
    if (d == 'ok') {
      if (_pin.length < 4) return;
      setState(() => _busy = true);
      try {
        await widget.pos.unlock(_chosen!['id'] as String, _pin);
        if (mounted) Navigator.pop(context, true);
      } catch (e) {
        if (mounted) showError(context, e);
      } finally {
        if (mounted) setState(() { _busy = false; _pin = ''; });
      }
      return;
    }
    if (_pin.length < 6) setState(() => _pin += d);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      backgroundColor: PosColors.brandDark,
      appBar: AppBar(backgroundColor: PosColors.brandDark, foregroundColor: Colors.white, title: Text(tr(context, 'Who is working?', 'مين شغال؟'))),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(padding: const EdgeInsets.all(24), children: [
            Wrap(spacing: 12, runSpacing: 12, alignment: WrapAlignment.center, children: [
              for (final s in _staff)
                ChoiceChip(
                  selected: _chosen?['id'] == s['id'],
                  showCheckmark: false,
                  selectedColor: PosColors.amber,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  avatar: CircleAvatar(child: Text((s['name'] as String).characters.first)),
                  label: Text('${s['name']}\n${roleName(context, s['role'] as String)}'),
                  onSelected: s['hasPin'] == true ? (_) => setState(() { _chosen = s; _pin = ''; }) : null,
                ),
            ]),
            const SizedBox(height: 24),
            if (_chosen != null) ...[
              Text(tr(context, 'PIN for ${_chosen!['name']}', 'الرقم السري لـ ${_chosen!['name']}'), textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(color: Colors.white)),
              const SizedBox(height: 8),
              Text(List.filled(_pin.length, '●').join(' ').padRight(1), textAlign: TextAlign.center,
                  style: theme.textTheme.headlineMedium?.copyWith(color: Colors.white, letterSpacing: 6)),
              const SizedBox(height: 16),
              Center(
                child: SizedBox(
                  width: 300,
                  child: Directionality(
                    textDirection: TextDirection.ltr,
                    child: GridView.count(
                      crossAxisCount: 3, shrinkWrap: true, mainAxisSpacing: 10, crossAxisSpacing: 10, childAspectRatio: 1.5,
                      physics: const NeverScrollableScrollPhysics(),
                      children: [
                        for (final d in ['1', '2', '3', '4', '5', '6', '7', '8', '9', '<', '0', 'ok'])
                          FilledButton.tonal(
                            style: FilledButton.styleFrom(minimumSize: Size.zero, backgroundColor: d == 'ok' ? PosColors.amber : Colors.white12,
                                foregroundColor: d == 'ok' ? PosColors.brandDark : Colors.white),
                            onPressed: () => _tap(d),
                            child: d == '<' ? Icon(Icons.backspace_outlined, semanticLabel: tr(context, 'Delete', 'مسح')) : d == 'ok' ? Icon(Icons.login, semanticLabel: tr(context, 'Sign in', 'دخول')) : Text(d, style: const TextStyle(fontSize: 22)),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 24),
            TextButton(
              onPressed: () async {
                await widget.pos.lock();
                await widget.pos.refreshMe();
                if (context.mounted) Navigator.pop(context, true);
              },
              child: Text(tr(context, 'Back to the owner account on this device', 'رجوع لحساب المالك على هذا الجهاز'), style: const TextStyle(color: Colors.white70)),
            ),
          ]),
        ),
      ),
    );
  }
}
