import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../api.dart';
import '../device_keys.dart';
import 'models.dart';
import 'pricing.dart';

/// The point of sale's connection to SWNTQ, with an offline queue (test case SYS-01).
///
/// Orders, kitchen sends and cash payments go through [run]. If the network is down they are kept in a queue on the
/// device, in order, and replayed when it comes back. Every queued call is idempotent on the server (ids chosen by the
/// device), so a replay never creates a second order or records a payment twice. Paying by SWNTQ QR needs a connection.
class PosClient extends ChangeNotifier {
  PosClient(this.api, this.store);
  final ApiClient api;
  final SecretStore store;

  static const _queueKey = 'swntq.pos.queue';
  static const _menuKey = 'swntq.pos.menu';
  static const _staffKey = 'swntq.pos.staff';
  static const _problemsKey = 'swntq.pos.problems';

  Map<String, dynamic>? me;
  PosMenu? menu;
  List<Map<String, dynamic>> queue = [];
  List<Map<String, dynamic>> problems = [];
  bool online = true;
  Timer? _timer;
  bool _syncing = false;

  Map<String, dynamic>? get staff => (me?['staff'] as Map?)?.cast();
  Map<String, dynamic>? get merchant => (me?['merchant'] as Map?)?.cast();
  Map<String, dynamic> get settings => ((me?['settings'] as Map?) ?? {}).cast();
  Map<String, dynamic>? get session => (me?['session'] as Map?)?.cast();
  PosTaxRules get taxRules => PosTaxRules.fromJson(settings);
  /// RESTAURANT, CAFE, GROCERY, PHARMACY, RETAIL, SERVICES or OTHER.
  String get businessType => settings['businessType'] as String? ?? 'RESTAURANT';
  bool get useTables => settings['useTables'] as bool? ?? true;
  bool get useKitchen => settings['useKitchen'] as bool? ?? true;
  bool get useAppointments => settings['useAppointments'] as bool? ?? false;
  String get role => staff?['role'] as String? ?? 'OWNER';
  bool atLeast(String r) => _rank(role) >= _rank(r);
  static int _rank(String r) => const ['KITCHEN', 'WAITER', 'CASHIER', 'MANAGER', 'OWNER'].indexOf(r);

  Future<void> start() async {
    queue = _decodeList(await store.read(_queueKey));
    problems = _decodeList(await store.read(_problemsKey));
    final cachedMenu = await store.read(_menuKey);
    if (cachedMenu != null) menu = PosMenu.fromJson(jsonDecode(cachedMenu) as Map<String, dynamic>);
    api.staffToken = await store.read(_staffKey);
    try {
      await refreshMe();
    } on ApiException catch (e) {
      if (e.code == 'staff_signed_out' || e.code == 'staff_inactive') {
        await lock();
        await refreshMe();
      } else if (e.status != 0) {
        rethrow;
      }
    }
    try {
      await refreshMenu();
    } catch (_) {}
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => sync());
    unawaited(sync());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> refreshMe() async {
    me = (await api.get('/v1/pos/me') as Map).cast();
    online = true;
    notifyListeners();
  }

  Future<PosMenu> refreshMenu() async {
    final j = (await api.get('/v1/pos/menu') as Map).cast<String, dynamic>();
    menu = PosMenu.fromJson(j);
    await store.write(_menuKey, jsonEncode(j));
    notifyListeners();
    return menu!;
  }

  // ------------------------------------------------------------------ staff on a shared device

  Future<void> unlock(String staffId, String pin) async {
    api.staffToken = null;
    final r = (await api.post('/v1/pos/staff/unlock', {'staffId': staffId, 'pin': pin}) as Map).cast<String, dynamic>();
    api.staffToken = r['token'] as String;
    await store.write(_staffKey, api.staffToken!);
    await refreshMe();
  }

  /// Back to the owner (the account signed in on the device).
  Future<void> lock() async {
    api.staffToken = null;
    await store.delete(_staffKey);
  }

  // ------------------------------------------------------------------ calls that work offline

  /// Runs a POS call; when there is no connection and [queueable], keeps it for later and returns null.
  Future<dynamic> run(String method, String path, Object body, {bool queueable = true}) async {
    if (queue.isNotEmpty && queueable) {
      // Keep the order of operations: anything after a queued call waits behind it.
      await sync();
      if (queue.isNotEmpty) return _enqueue(method, path, body);
    }
    try {
      final r = method == 'PUT' ? await api.put(path, body) : await api.post(path, body);
      _setOnline(true);
      return r;
    } on ApiException catch (e) {
      if (e.status == 0 && queueable) return _enqueue(method, path, body);
      if (e.status == 0) _setOnline(false);
      rethrow;
    }
  }

  Future<Map<String, dynamic>?> saveOrder(OrderDraft d, {Map<String, dynamic>? approval}) async =>
      _map(await run('PUT', '/v1/pos/orders/${d.id}', d.toInput(approval: approval)));

  Future<Map<String, dynamic>?> sendToKitchen(String orderId) async => _map(await run('POST', '/v1/pos/orders/$orderId/send', {}));

  Future<Map<String, dynamic>?> payCash(String orderId, String paymentId, int amount, int tendered) async =>
      _map(await run('POST', '/v1/pos/orders/$orderId/payments', {'id': paymentId, 'amount': amount, 'tendered': tendered}));

  Future<dynamic> _enqueue(String method, String path, Object body) async {
    queue.add({'method': method, 'path': path, 'body': body, 'at': DateTime.now().toUtc().toIso8601String()});
    await store.write(_queueKey, jsonEncode(queue));
    _setOnline(false);
    return null;
  }

  /// Replays queued calls in order. A call the server refuses is moved to [problems] for a manager to look at.
  Future<void> sync() async {
    if (_syncing || queue.isEmpty) return;
    _syncing = true;
    try {
      while (queue.isNotEmpty) {
        final item = queue.first;
        try {
          if (item['method'] == 'PUT') {
            await api.put(item['path'] as String, item['body'] as Object);
          } else {
            await api.post(item['path'] as String, item['body'] as Object);
          }
        } on ApiException catch (e) {
          if (e.status == 0) {
            _setOnline(false);
            return;
          }
          problems.add({...item, 'error': e.message, 'code': e.code});
          await store.write(_problemsKey, jsonEncode(problems));
        }
        queue.removeAt(0);
        await store.write(_queueKey, jsonEncode(queue));
        notifyListeners();
      }
      _setOnline(true);
    } finally {
      _syncing = false;
    }
  }

  Future<void> clearProblems() async {
    problems = [];
    await store.delete(_problemsKey);
    notifyListeners();
  }

  /// Orders created or changed on this device that the server has not received yet.
  List<String> get pendingOrderIds => {
        for (final q in queue)
          if (RegExp(r'^/v1/pos/orders/([^/]+)').firstMatch(q['path'] as String) case final m?) m.group(1)!,
      }.toList();

  void _setOnline(bool v) {
    if (online != v) {
      online = v;
      notifyListeners();
    } else if (!v) {
      notifyListeners();
    }
  }

  Map<String, dynamic>? _map(dynamic r) => r == null ? null : (r as Map).cast<String, dynamic>();

  static List<Map<String, dynamic>> _decodeList(String? raw) =>
      raw == null ? [] : [for (final e in jsonDecode(raw) as List) (e as Map).cast<String, dynamic>()];
}
