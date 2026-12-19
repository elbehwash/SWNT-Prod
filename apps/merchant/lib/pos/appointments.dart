import 'dart:async';

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:swntq_core/swntq_core.dart';

import 'common.dart';
import 'order.dart';

/// Services (salon, barber, clinic): the day's appointments for each staff member who takes bookings. Bookings come
/// from the SWNTQ app or are made here at the counter. When the visit is over, "Check out" makes the bill to pay.
class AppointmentsScreen extends StatefulWidget {
  const AppointmentsScreen({super.key, required this.pos, required this.events});
  final PosClient pos;
  final EventStream events;
  @override
  State<AppointmentsScreen> createState() => _AppointmentsScreenState();
}

class _AppointmentsScreenState extends State<AppointmentsScreen> {
  DateTime _day = DateUtils.dateOnly(DateTime.now());
  List<Map<String, dynamic>>? _list;
  List<Map<String, dynamic>> _staff = [];
  StreamSubscription<ServerEvent>? _sub;
  Timer? _timer;

  String get _date => DateFormat('yyyy-MM-dd').format(_day);

  @override
  void initState() {
    super.initState();
    _load();
    _sub = widget.events.events.where((e) => e.name == 'appointments').listen((_) => _load());
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _load());
  }

  @override
  void dispose() {
    _sub?.cancel();
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final list = (await widget.pos.api.get('/v1/pos/appointments?date=$_date') as List).cast<Map<String, dynamic>>();
      final staff = (await widget.pos.api.get('/v1/pos/staff') as List).cast<Map<String, dynamic>>().where((s) => s['bookable'] == true && s['active'] == true).toList();
      if (mounted) setState(() { _list = list; _staff = staff; });
    } catch (e) {
      if (mounted) setState(() => _list ??= []);
    }
  }

  void _shift(int days) {
    setState(() { _day = _day.add(Duration(days: days)); _list = null; });
    _load();
  }

  Future<void> _status(Map<String, dynamic> a, String status) async {
    try {
      await widget.pos.api.post('/v1/pos/appointments/${a['id']}/status', {'status': status});
      _load();
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _checkout(Map<String, dynamic> a) async {
    try {
      final o = (await widget.pos.api.post('/v1/pos/appointments/${a['id']}/checkout', {}) as Map).cast<String, dynamic>();
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => OrderScreen(pos: widget.pos, draft: OrderDraft.fromJson(o), events: widget.events)));
      _load();
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _new() async {
    final services = (widget.pos.menu?.products ?? []).where((p) => p.isService && !p.archived && p.available).toList();
    if (services.isEmpty || _staff.isEmpty) {
      toast(context, tr(context, 'Add a service and a staff member who takes bookings first (Back office).', 'أضف خدمة وموظف يستقبل الحجوزات أولًا (الإدارة).'));
      return;
    }
    final ok = await showDialog<bool>(context: context, builder: (_) => _NewAppointment(pos: widget.pos, day: _day, services: services, staff: _staff));
    if (ok == true) _load();
  }

  @override
  Widget build(BuildContext context) {
    final list = _list;
    final lang = S.of(context).lang;
    final wide = isWide(context);
    final today = DateUtils.isSameDay(_day, DateTime.now());
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 12, 4),
        child: Row(children: [
          IconButton(tooltip: tr(context, 'Previous day', 'اليوم السابق'), onPressed: () => _shift(-1), icon: const Icon(Icons.chevron_left)),
          Text(DateFormat.MMMEd(lang).format(_day), style: Theme.of(context).textTheme.titleMedium),
          IconButton(tooltip: tr(context, 'Next day', 'اليوم التالي'), onPressed: () => _shift(1), icon: const Icon(Icons.chevron_right)),
          if (!today) TextButton(onPressed: () => _shift(DateUtils.dateOnly(DateTime.now()).difference(_day).inDays), child: Text(tr(context, 'Today', 'اليوم'))),
          const Spacer(),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(160, 44), backgroundColor: PosColors.brand),
            onPressed: _new,
            icon: const Icon(Icons.add),
            label: Text(tr(context, 'New appointment', 'موعد جديد')),
          ),
        ]),
      ),
      const Divider(height: 1),
      Expanded(
        child: list == null
            ? const Center(child: CircularProgressIndicator())
            : list.isEmpty
                ? EmptyState(icon: Icons.event_available, text: tr(context, 'No appointments on this day.', 'لا توجد مواعيد في هذا اليوم.'))
                : wide && _staff.length > 1
                    ? Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        for (final st in _staff)
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                              Padding(
                                padding: const EdgeInsets.all(10),
                                child: Row(children: [
                                  CircleAvatar(radius: 14, backgroundColor: PosColors.brand,
                                      child: Text((st['name'] as String).characters.first, style: const TextStyle(color: Colors.white, fontSize: 12))),
                                  const SizedBox(width: 8),
                                  Text(st['name'] as String, style: const TextStyle(fontWeight: FontWeight.w700)),
                                ]),
                              ),
                              Expanded(
                                child: ListView(padding: const EdgeInsets.symmetric(horizontal: 6), children: [
                                  for (final a in list.where((a) => a['staffId'] == st['id'])) _tile(a, showStaff: false),
                                ]),
                              ),
                            ]),
                          ),
                      ])
                    : ListView(padding: const EdgeInsets.all(8), children: [for (final a in list) _tile(a, showStaff: true)]),
      ),
    ]);
  }

  Widget _tile(Map<String, dynamic> a, {required bool showStaff}) {
    final start = DateTime.parse(a['startsAt'] as String).toLocal();
    final end = DateTime.parse(a['endsAt'] as String).toLocal();
    final status = a['status'] as String;
    final closed = status == 'CANCELLED' || status == 'NO_SHOW';
    final color = switch (status) {
      'ARRIVED' => PosColors.busy,
      'DONE' => PosColors.free,
      'CANCELLED' || 'NO_SHOW' => Colors.black12,
      _ => Theme.of(context).colorScheme.surface,
    };
    return Card(
      color: color,
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Text('${DateFormat.Hm().format(start)}–${DateFormat.Hm().format(end)}', style: const TextStyle(fontWeight: FontWeight.w800)),
            const SizedBox(width: 8),
            if (a['channel'] == 'ONLINE') Tooltip(message: tr(context, 'Booked in the SWNTQ app', 'حجز من تطبيق سونتك'), child: const Icon(Icons.phone_iphone, size: 16)),
            const Spacer(),
            Text(appointmentStatusName(context, status), style: TextStyle(fontSize: 12, color: closed ? Colors.black45 : null)),
          ]),
          Text('${a['serviceName']}${showStaff ? ' · ${a['staffName']}' : ''}', style: TextStyle(decoration: closed ? TextDecoration.lineThrough : null)),
          Text([a['customerName'] ?? tr(context, 'Walk-in', 'بدون حجز'), if (a['customerPhone'] != null) a['customerPhone'], if (a['note'] != null) '“${a['note']}”'].join(' · '),
              style: const TextStyle(color: Colors.black54)),
          if (!closed && status != 'DONE')
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(spacing: 6, runSpacing: 6, children: [
                if (status == 'BOOKED') ActionChip(avatar: const Icon(Icons.how_to_reg, size: 18), label: Text(tr(context, 'Arrived', 'وصل')), onPressed: () => _status(a, 'ARRIVED')),
                ActionChip(
                  avatar: const Icon(Icons.point_of_sale, size: 18, color: Colors.white),
                  backgroundColor: PosColors.brand,
                  labelStyle: const TextStyle(color: Colors.white),
                  label: Text(tr(context, 'Check out ${egp(context, a['price'] as int? ?? 0)}', 'الحساب ${egp(context, a['price'] as int? ?? 0)}')),
                  onPressed: () => _checkout(a),
                ),
                if (status == 'BOOKED') ActionChip(label: Text(tr(context, 'No-show', 'لم يحضر')), onPressed: () => _status(a, 'NO_SHOW')),
                ActionChip(label: Text(tr(context, 'Cancel', 'إلغاء')), onPressed: () => _status(a, 'CANCELLED')),
              ]),
            ),
          if (status == 'DONE' && a['orderId'] != null)
            TextButton.icon(onPressed: () => _checkout(a), icon: const Icon(Icons.receipt_long, size: 18), label: Text(tr(context, 'Bill', 'الفاتورة'))),
        ]),
      ),
    );
  }
}

class _NewAppointment extends StatefulWidget {
  const _NewAppointment({required this.pos, required this.day, required this.services, required this.staff});
  final PosClient pos;
  final DateTime day;
  final List<PosProduct> services;
  final List<Map<String, dynamic>> staff;
  @override
  State<_NewAppointment> createState() => _NewAppointmentState();
}

class _NewAppointmentState extends State<_NewAppointment> {
  late PosProduct _service = widget.services.first;
  late Map<String, dynamic> _staff = widget.staff.first;
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _note = TextEditingController();
  DateTime? _time;
  final _id = newId();
  bool _busy = false;

  /// Start times on the day: within opening hours (09:00 to 21:00 when none are set), every slot length.
  List<DateTime> get _times {
    final s = widget.pos.settings;
    final hours = ((s['openingHours'] as Map?)?['${widget.day.weekday}'] as List?)?.cast<String>();
    int mins(String hhmm) => int.parse(hhmm.substring(0, 2)) * 60 + int.parse(hhmm.substring(3, 5));
    final open = hours == null ? 9 * 60 : mins(hours[0]);
    var close = hours == null ? 21 * 60 : mins(hours[1]);
    if (close <= open) close = 24 * 60;
    final step = s['slotMinutes'] as int? ?? 30;
    final length = _service.durationMinutes ?? 30;
    final now = DateTime.now();
    return [
      for (var t = open; t + length <= close; t += step)
        if (widget.day.add(Duration(minutes: t)).isAfter(now)) widget.day.add(Duration(minutes: t)),
    ];
  }

  Future<void> _save() async {
    if (_name.text.trim().isEmpty || _time == null) {
      toast(context, tr(context, 'Enter the customer name and choose a time', 'أدخل اسم العميل واختر الوقت'));
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.pos.api.post('/v1/pos/appointments', {
        'id': _id, 'staffId': _staff['id'], 'productId': _service.id, 'startsAt': _time!.toUtc().toIso8601String(),
        'customerName': _name.text.trim(), if (_phone.text.trim().isNotEmpty) 'customerPhone': _phone.text.trim(),
        if (_note.text.trim().isNotEmpty) 'note': _note.text.trim(),
      });
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final times = _times;
    return AlertDialog(
      title: Text(tr(context, 'New appointment · ${DateFormat.MMMEd(S.of(context).lang).format(widget.day)}', 'موعد جديد · ${DateFormat.MMMEd(S.of(context).lang).format(widget.day)}')),
      content: SizedBox(
        width: 480,
        child: ListView(shrinkWrap: true, children: [
          DropdownButtonFormField<PosProduct>(
            initialValue: _service,
            decoration: InputDecoration(labelText: tr(context, 'Service', 'الخدمة')),
            items: [for (final p in widget.services) DropdownMenuItem(value: p, child: Text('${p.name} · ${p.durationMinutes} min · ${egp(context, p.price)}'))],
            onChanged: (v) => setState(() { _service = v!; _time = null; }),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<Map<String, dynamic>>(
            initialValue: _staff,
            decoration: InputDecoration(labelText: tr(context, 'With', 'مع')),
            items: [for (final s in widget.staff) DropdownMenuItem(value: s, child: Text(s['name'] as String))],
            onChanged: (v) => setState(() => _staff = v!),
          ),
          const SizedBox(height: 12),
          Text(tr(context, 'Time', 'الوقت'), style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 6),
          if (times.isEmpty) Text(tr(context, 'No times left on this day.', 'لا توجد أوقات متاحة في هذا اليوم.')),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final t in times)
              ChoiceChip(showCheckmark: false, label: Text(DateFormat.Hm().format(t)), selected: _time == t, onSelected: (_) => setState(() => _time = t)),
          ]),
          const SizedBox(height: 12),
          TextField(controller: _name, decoration: InputDecoration(labelText: tr(context, 'Customer name', 'اسم العميل'))),
          TextField(controller: _phone, keyboardType: TextInputType.phone, decoration: InputDecoration(labelText: tr(context, 'Mobile (optional)', 'الموبايل (اختياري)'))),
          TextField(controller: _note, decoration: InputDecoration(labelText: tr(context, 'Note (optional)', 'ملاحظة (اختياري)'))),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr(context, 'Cancel', 'إلغاء'))),
        FilledButton(style: FilledButton.styleFrom(minimumSize: const Size(120, 44)), onPressed: _busy ? null : _save, child: Text(tr(context, 'Book', 'احجز'))),
      ],
    );
  }
}
