part of 'demo_backend.dart';

/// The point of sale and customer ordering, for the browser demo. Same API and rules as the backend's
/// com.swntq.pos package where a tester can see them: roles and manager approval, server pricing, kitchen tickets,
/// voids, split bills, cash and QR payments, gapless receipt numbers, refunds, sessions with X/Z reports, online
/// orders with an acceptance deadline, and an audit log.
const _notFound = Object();
const _ranks = ['KITCHEN', 'WAITER', 'CASHIER', 'MANAGER', 'OWNER'];

extension _Pos on DemoBackend {
  // ------------------------------------------------------------------ state

  Map<String, dynamic> _pos(Map<String, dynamic> s, String merchantId) {
    final all = (s['pos'] ??= <String, dynamic>{}) as Map<String, dynamic>;
    final p = (all[merchantId] ??= <String, dynamic>{
      'settings': <String, dynamic>{
        'pricesIncludeTax': true, 'taxBps': 1400, 'serviceBps': 0, 'discountApprovalBps': 1000, 'dayStartHour': 4,
        'onlineOrdering': false, 'acceptMinutes': 5, 'openingHours': <String, dynamic>{}, 'receiptHeader': null,
        'receiptFooter': null, 'taxRegistrationNo': null,
      },
      'staff': <dynamic>[], 'categories': <dynamic>[], 'products': <dynamic>[], 'floors': <dynamic>[], 'tables': <dynamic>[],
      'sessions': <dynamic>[], 'moves': <dynamic>[], 'orders': <String, dynamic>{}, 'tickets': <dynamic>[], 'counters': <String, dynamic>{},
      'audit': <dynamic>[],
    }) as Map<String, dynamic>;
    // Added for every business type; filled in for shops saved by an older demo too.
    final type = ((s['merchants'] as Map)[merchantId] as Map?)?['category'] as String? ?? 'RESTAURANT';
    final t = businessTypes.contains(type) ? type : 'OTHER';
    final settings = p['settings'] as Map<String, dynamic>;
    settings.putIfAbsent('businessType', () => t);
    settings.putIfAbsent('useTables', () => t == 'RESTAURANT');
    settings.putIfAbsent('useKitchen', () => t == 'RESTAURANT' || t == 'CAFE');
    settings.putIfAbsent('useAppointments', () => t == 'SERVICES');
    settings.putIfAbsent('slotMinutes', () => 30);
    settings.putIfAbsent('expiryWarnDays', () => 60);
    for (final k in ['batches', 'stockMoves', 'credits', 'appointments']) {
      p.putIfAbsent(k, () => <dynamic>[]);
    }
    return p;
  }

  List<Map<String, dynamic>> _list(Map<String, dynamic> p, String k) => (p[k] as List).cast<Map<String, dynamic>>();
  String _now() => DateTime.now().toUtc().toIso8601String();
  int _next(Map<String, dynamic> p, String name) {
    final c = p['counters'] as Map<String, dynamic>;
    c[name] = ((c[name] as int?) ?? 0) + 1;
    return c[name] as int;
  }

  void _audit(Map<String, dynamic> p, Map<String, dynamic>? staff, String action, String entity, String? id, [Map<String, dynamic>? data]) {
    final a = p['audit'] as List;
    a.add({
      'id': a.length + 1, 'staffName': staff?['name'] ?? 'System', 'action': action, 'entity': entity, 'entityId': id,
      'data': {...?data}..removeWhere((k, v) => v == null), 'at': _now(),
    });
    if (a.length > 500) a.removeRange(0, a.length - 500);
  }

  void _notice(Map<String, dynamic> s, String merchantId, String name, Map<String, dynamic> data) {
    s['seq'] = (s['seq'] as int) + 1;
    (s['events'] as List).add({'seq': s['seq'], 'merchantId': merchantId, 'name': name, 'data': data});
  }

  Map<String, dynamic> _staffView(Map<String, dynamic> st) => {
        'id': st['id'], 'merchantId': st['merchantId'], 'name': st['name'], 'role': st['role'], 'active': st['active'],
        'hasPin': (st['pin'] as String? ?? '').isNotEmpty, 'bookable': st['bookable'] == true,
      };

  // ------------------------------------------------------------------ routing

  Future<Object?> _posRoute(String method, String path, Map<String, String> q, Map<String, dynamic>? b, Map<String, dynamic> s,
      Map<String, dynamic> m, String? staffToken) async {
    final p = _pos(s, m['id'] as String);
    final staffList = _list(p, 'staff');
    if (staffList.where((x) => x['role'] == 'OWNER').isEmpty) {
      staffList.add({'id': _id(s, 'st'), 'merchantId': m['id'], 'name': 'Owner', 'role': 'OWNER', 'pin': '', 'active': true, 'wrong': 0});
    }
    Map<String, dynamic> actor;
    if (staffToken != null && staffToken.startsWith('staff.')) {
      final st = staffList.where((x) => x['id'] == staffToken.substring(6)).firstOrNull;
      if (st == null || st['active'] != true) throw _Err(401, 'staff_signed_out', 'Sign in with your PIN again');
      actor = st;
    } else {
      actor = staffList.firstWhere((x) => x['role'] == 'OWNER');
    }
    final r = await _posDispatch(method, path, q, b ?? {}, s, m, p, actor);
    if (!identical(r, _notFound)) _save(s);
    return identical(r, _notFound) ? throw _Err(404, 'not_found', 'Not found: $method $path') : r;
  }

  void _require(Map<String, dynamic> actor, String role) {
    if (_ranks.indexOf(actor['role'] as String) < _ranks.indexOf(role)) {
      throw _Err(403, 'role_required', 'Only a ${role.toLowerCase()} or above can do this');
    }
  }

  Map<String, dynamic> _approve(Map<String, dynamic> p, Map<String, dynamic> actor, String role, Map<String, dynamic>? approval, String what) {
    if (_ranks.indexOf(actor['role'] as String) >= _ranks.indexOf(role)) return actor;
    if (approval == null) throw _Err(403, 'approval_required', 'A manager must approve: $what');
    final st = _list(p, 'staff').where((x) => x['id'] == approval['staffId']).firstOrNull;
    if (st == null || _ranks.indexOf(st['role'] as String) < _ranks.indexOf(role)) throw _Err(403, 'approval_required', 'This person cannot approve it');
    _checkStaffPin(st, approval['pin'] as String? ?? '');
    _audit(p, actor, 'APPROVAL', 'staff', st['id'] as String, {'approver': st['name'], 'for': what});
    return st;
  }

  void _checkStaffPin(Map<String, dynamic> st, String pin) {
    final locked = st['lockedUntil'] as String?;
    if (locked != null && DateTime.parse(locked).isAfter(DateTime.now())) throw _Err(403, 'pin_locked', 'Too many wrong PINs. Try again in 15 minutes');
    if ((st['pin'] as String? ?? '').isNotEmpty && st['pin'] == pin) {
      st['wrong'] = 0;
      return;
    }
    st['wrong'] = ((st['wrong'] as int?) ?? 0) + 1;
    if ((st['wrong'] as int) >= 5) {
      st['wrong'] = 0;
      st['lockedUntil'] = DateTime.now().add(const Duration(minutes: 15)).toIso8601String();
    }
    throw _Err(403, 'wrong_pin', 'Wrong PIN');
  }

  void _validPin(String pin) {
    if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) throw _Err(400, 'weak_pin', 'The POS PIN is 4 to 6 digits');
    if (pin.split('').toSet().length == 1 || '0123456789'.contains(pin) || '9876543210'.contains(pin)) {
      throw _Err(400, 'weak_pin', 'Choose a PIN that is not repeated or sequential');
    }
  }

  Map<String, dynamic>? _openSession(Map<String, dynamic> p, Map<String, dynamic> actor) =>
      _list(p, 'sessions').where((x) => x['staffId'] == actor['id'] && x['status'] == 'OPEN').firstOrNull;

  Future<Object?> _posDispatch(String method, String path, Map<String, String> q, Map<String, dynamic> b, Map<String, dynamic> s,
      Map<String, dynamic> m, Map<String, dynamic> p, Map<String, dynamic> actor) async {
    final key = '$method $path';
    final settings = p['settings'] as Map<String, dynamic>;
    RegExpMatch? match(String re) => RegExp('^$re\$').firstMatch(path);

    switch (key) {
      case 'GET /v1/pos/me':
        return {'staff': _staffView(actor), 'merchant': {'id': m['id'], 'name': m['name'], 'category': m['category']}, 'settings': settings,
          'session': _sessionView(p, _openSession(p, actor))};
      case 'GET /v1/pos/staff':
        return [for (final st in _list(p, 'staff')) _staffView(st)];
      case 'POST /v1/pos/staff':
        _require(actor, 'MANAGER');
        final role = b['role'] as String? ?? 'CASHIER';
        if (_ranks.indexOf(role) >= 3 && actor['role'] != 'OWNER') throw _Err(403, 'role_required', 'Only the owner can add managers');
        final name = (b['name'] as String? ?? '').trim();
        if (name.isEmpty) throw _Err(400, 'invalid_name', 'Enter a name');
        if (b['pin'] != null || b['bookable'] != true) _validPin(b['pin'] as String? ?? '');
        final st = {'id': _id(s, 'st'), 'merchantId': m['id'], 'name': name, 'role': role, 'pin': b['pin'] ?? '', 'active': true, 'wrong': 0,
          'bookable': b['bookable'] == true};
        _list(p, 'staff').add(st);
        _audit(p, actor, 'STAFF_ADDED', 'staff', st['id'] as String, {'name': name, 'role': role});
        return _staffView(st);
      case 'POST /v1/pos/staff/unlock':
        final st = _list(p, 'staff').where((x) => x['id'] == b['staffId'] && x['active'] == true).firstOrNull;
        if (st == null) throw _Err(404, 'not_found', 'Staff member not found');
        if ((st['pin'] as String? ?? '').isEmpty) throw _Err(403, 'pin_not_set', 'Set a POS PIN for ${st['name']} first');
        try {
          _checkStaffPin(st, b['pin'] as String? ?? '');
        } on _Err {
          _save(s);
          rethrow;
        }
        _audit(p, st, 'STAFF_SIGNED_IN', 'staff', st['id'] as String);
        return {'token': 'staff.${st['id']}', 'staff': _staffView(st)};
      case 'GET /v1/pos/settings':
        return settings;
      case 'PUT /v1/pos/settings':
        _require(actor, 'MANAGER');
        for (final k in settings.keys.toList()) {
          if (b.containsKey(k)) settings[k] = b[k];
        }
        _audit(p, actor, 'SETTINGS_CHANGED', 'settings', null, {'onlineOrdering': settings['onlineOrdering'], 'taxBps': settings['taxBps']});
        return settings;
      case 'GET /v1/pos/menu':
        return _menu(p, archived: q['archived'] == 'true');
      case 'POST /v1/pos/menu/sample':
        _require(actor, 'MANAGER');
        if (_list(p, 'products').isNotEmpty) throw _Err(400, 'menu_not_empty', 'The sample can only be loaded into an empty catalog');
        await _sample(s, p, actor);
        return _menu(p);
      case 'POST /v1/pos/categories':
        _require(actor, 'MANAGER');
        final c = {'id': _id(s, 'c'), 'name': b['name'], 'color': b['color'], 'sort': b['sort'] ?? 0, 'active': b['active'] ?? true};
        _list(p, 'categories').add(c);
        _audit(p, actor, 'CATEGORY_ADDED', 'category', c['id'] as String, {'name': b['name']});
        return c;
      case 'POST /v1/pos/products':
        _require(actor, 'MANAGER');
        return _saveProduct(s, p, actor, null, b);
      case 'GET /v1/pos/floors':
        return _floors(p);
      case 'POST /v1/pos/floors':
        _require(actor, 'MANAGER');
        final f = {'id': _id(s, 'f'), 'name': b['name'], 'sort': b['sort'] ?? 0, 'active': true};
        _list(p, 'floors').add(f);
        _audit(p, actor, 'FLOOR_ADDED', 'floor', f['id'] as String, {'name': b['name']});
        return {...f, 'tables': []};
      case 'POST /v1/pos/tables':
        _require(actor, 'MANAGER');
        final t = {
          'id': _id(s, 't'), 'floorId': b['floorId'], 'name': b['name'], 'seats': b['seats'] ?? 4, 'shape': b['shape'] ?? 'SQUARE',
          'x': b['x'] ?? 0, 'y': b['y'] ?? 0, 'qr': 'swntq://table/${_id(s, 'Q').toUpperCase()}', 'active': true,
        };
        _list(p, 'tables').add(t);
        _audit(p, actor, 'TABLE_ADDED', 'table', t['id'] as String, {'name': b['name']});
        return t;
      case 'GET /v1/pos/sessions/current':
        return {'session': _sessionView(p, _openSession(p, actor))};
      case 'GET /v1/pos/sessions':
        _require(actor, 'MANAGER');
        return [for (final x in _list(p, 'sessions').reversed) _sessionView(p, x)];
      case 'POST /v1/pos/sessions':
        _require(actor, 'CASHIER');
        final open = _openSession(p, actor);
        if (open != null) return _sessionView(p, open);
        final x = {
          'id': _id(s, 'ss'), 'number': _next(p, 'SESSION'), 'staffId': actor['id'], 'staffName': actor['name'],
          'businessDate': _businessDate(settings), 'status': 'OPEN', 'openingCash': b['openingCash'] as int? ?? 0, 'openedAt': _now(),
        };
        _list(p, 'sessions').add(x);
        _audit(p, actor, 'SESSION_OPENED', 'session', x['id'] as String, {'number': x['number'], 'openingCash': x['openingCash']});
        return _sessionView(p, x);
      case 'GET /v1/pos/orders':
        final statuses = q['status']?.split(',');
        final date = q['date'];
        return (p['orders'] as Map).values
            .cast<Map<String, dynamic>>()
            .where((o) => statuses == null || statuses.contains(o['status']))
            .where((o) => date == null || (o['businessDate'] ?? (o['createdAt'] as String).substring(0, 10)) == date)
            .toList()
            .reversed
            .take(int.tryParse(q['limit'] ?? '') ?? 100)
            .map((o) => _orderView(s, p, o))
            .toList();
      case 'GET /v1/pos/kitchen':
        return _kitchen(p, q['station']);
      case 'GET /v1/pos/audit':
        _require(actor, 'MANAGER');
        return (p['audit'] as List).reversed.take(int.tryParse(q['limit'] ?? '') ?? 100).toList();
      case 'GET /v1/pos/audit/verify':
        return {'rows': (p['audit'] as List).length, 'intact': true, 'brokenAt': null};
      case 'GET /v1/pos/reports/sales':
        _require(actor, 'MANAGER');
        return _sales(p, q['from']!, q['to']!);
      case 'GET /v1/pos/stock':
        return _stockItems(p);
      case 'GET /v1/pos/stock/alerts':
        final all = _stockItems(p);
        return {
          'low': [for (final i in all) if (i['low'] == true) i],
          'expiring': [for (final i in all) if ((i['batches'] as List).any((b) => (b as Map)['expiringSoon'] == true)) i],
          'expired': [for (final i in all) if ((i['batches'] as List).any((b) => (b as Map)['expired'] == true)) i],
        };
      case 'GET /v1/pos/stock/moves':
        return [
          for (final mv in _list(p, 'stockMoves').reversed)
            if (q['productId'] == null || mv['productId'] == q['productId']) mv,
        ].take(int.tryParse(q['limit'] ?? '') ?? 100).toList();
      case 'POST /v1/pos/stock/receive':
        return _receive(s, p, actor, b);
      case 'POST /v1/pos/stock/adjust':
        return _adjust(p, actor, b);
      case 'GET /v1/pos/appointments':
        final from = DateTime.parse(q['date']!);
        final to = from.add(Duration(days: int.tryParse(q['days'] ?? '') ?? 1));
        return [
          for (final a in _list(p, 'appointments')..sort((a, b) => (a['startsAt'] as String).compareTo(b['startsAt'] as String)))
            if (!_cairo(a['startsAt'] as String).isBefore(from) && _cairo(a['startsAt'] as String).isBefore(to)) _apptView(s, p, a),
        ];
      case 'POST /v1/pos/appointments':
        _require(actor, 'WAITER');
        final existing = _list(p, 'appointments').where((a) => a['id'] == b['id']).firstOrNull;
        if (existing != null) return _apptView(s, p, existing);
        if ((b['customerName'] as String? ?? '').trim().isEmpty) throw _Err(400, 'name_required', "Enter the customer's name");
        final a = _book(s, p, b['id'] as String, b['staffId'] as String, b['productId'] as String, b['startsAt'] as String, null,
            (b['customerName'] as String).trim(), b['customerPhone'] as String?, 'POS', b['note'] as String?);
        _audit(p, actor, 'APPOINTMENT_BOOKED', 'appointment', a['id'] as String, {'at': a['startsAt']});
        _notice(s, m['id'] as String, 'appointments', {'appointmentId': a['id']});
        return _apptView(s, p, a);
    }
    if (match(r'/v1/pos/barcode/([^/]+)') case final mm?) {
      final found = lookupBarcode(PosMenu.fromJson(_menu(p)), Uri.decodeComponent(mm.group(1)!));
      if (found == null || found.grams != null) throw _Err(404, 'not_found', 'Barcode not found');
      return {'product': found.product.json, 'variantKey': found.variantKey};
    }
    if (match(r'/v1/pos/credits/([^/]+)') case final mm?) {
      final c = _list(p, 'credits').where((c) => c['code'] == mm.group(1)!.trim().toUpperCase()).firstOrNull;
      if (c == null) throw _Err(404, 'not_found', 'Store credit not found');
      return c;
    }
    if (match(r'/v1/pos/appointments/([^/]+)/(status|checkout)') case final mm?) {
      final a = _list(p, 'appointments').where((a) => a['id'] == mm.group(1)).firstOrNull ?? (throw _Err(404, 'not_found', 'Appointment not found'));
      if (mm.group(2) == 'status') {
        _require(actor, 'WAITER');
        final status = b['status'] as String? ?? '';
        if (!['BOOKED', 'ARRIVED', 'CANCELLED', 'NO_SHOW'].contains(status)) throw _Err(400, 'invalid_status', 'Unknown status');
        if (['DONE', 'CANCELLED'].contains(a['status'])) throw _Err(409, 'appointment_closed', 'This appointment is ${(a['status'] as String).toLowerCase()}');
        a['status'] = status;
        _audit(p, actor, 'APPOINTMENT_$status', 'appointment', a['id'] as String);
        _notice(s, m['id'] as String, 'appointments', {'appointmentId': a['id']});
        return _apptView(s, p, a);
      }
      _require(actor, 'CASHIER');
      if (a['orderId'] != null) return _orderView(s, p, (p['orders'] as Map)[a['orderId']] as Map<String, dynamic>);
      if (a['status'] == 'CANCELLED') throw _Err(409, 'appointment_closed', 'This appointment was cancelled');
      final view = _apptView(s, p, a);
      final orderId = _id(s, 'o');
      final o = await _orderAction('PUT', orderId, null, {
        'service': 'TAKEAWAY', 'customerName': a['customerName'],
        'note': [ '${view['serviceName']} with ${view['staffName']}', ?a['note'] ].join(' · '),
        'lines': [{'id': _id(s, 'l'), 'productId': a['productId'], 'qty': 1}],
      }, s, m, p, actor);
      a['status'] = 'DONE';
      a['orderId'] = orderId;
      _audit(p, actor, 'APPOINTMENT_DONE', 'appointment', a['id'] as String);
      return o;
    }

    if (match(r'/v1/pos/staff/([^/]+)') case final mm? when method == 'PUT') {
      final st = _list(p, 'staff').where((x) => x['id'] == mm.group(1)).firstOrNull ?? (throw _Err(404, 'not_found', 'Staff member not found'));
      if (st['id'] != actor['id']) _require(actor, 'MANAGER');
      if (st['role'] == 'OWNER' && (b['active'] == false || (b['role'] != null && b['role'] != 'OWNER'))) {
        throw _Err(409, 'owner_required', 'The owner cannot be removed or demoted');
      }
      if (b['pin'] != null) _validPin(b['pin'] as String);
      for (final k in ['name', 'role', 'active', 'pin', 'bookable']) {
        if (b[k] != null) st[k] = b[k];
      }
      if (b['pin'] != null) st['wrong'] = 0;
      _audit(p, actor, 'STAFF_CHANGED', 'staff', st['id'] as String, {'name': b['name'], 'role': b['role'], 'active': b['active'], 'pinChanged': b['pin'] != null});
      return _staffView(st);
    }
    if (match(r'/v1/pos/categories/([^/]+)') case final mm? when method == 'PUT') {
      _require(actor, 'MANAGER');
      final c = _list(p, 'categories').firstWhere((x) => x['id'] == mm.group(1), orElse: () => throw _Err(404, 'not_found', 'Category not found'));
      for (final k in ['name', 'color', 'sort', 'active']) {
        if (b.containsKey(k)) c[k] = b[k];
      }
      return c;
    }
    if (match(r'/v1/pos/products/([^/]+)') case final mm? when method == 'PUT') {
      _require(actor, 'MANAGER');
      return _saveProduct(s, p, actor, mm.group(1), b);
    }
    if (match(r'/v1/pos/products/([^/]+)/availability') case final mm?) {
      _require(actor, 'CASHIER');
      final pr = _list(p, 'products').firstWhere((x) => x['id'] == mm.group(1), orElse: () => throw _Err(404, 'not_found', 'Product not found'));
      pr['available'] = b['available'];
      _audit(p, actor, b['available'] == true ? 'PRODUCT_BACK' : 'PRODUCT_SOLD_OUT', 'product', pr['id'] as String, {'name': pr['name']});
      return pr;
    }
    if (match(r'/v1/pos/floors/([^/]+)') case final mm? when method == 'PUT') {
      _require(actor, 'MANAGER');
      final f = _list(p, 'floors').firstWhere((x) => x['id'] == mm.group(1), orElse: () => throw _Err(404, 'not_found', 'Floor not found'));
      f['name'] = b['name'] ?? f['name'];
      if (q['active'] == 'false') f['active'] = false;
      return f;
    }
    if (match(r'/v1/pos/tables/([^/]+)') case final mm? when method == 'PUT') {
      _require(actor, 'MANAGER');
      final t = _list(p, 'tables').firstWhere((x) => x['id'] == mm.group(1), orElse: () => throw _Err(404, 'not_found', 'Table not found'));
      for (final k in ['floorId', 'name', 'seats', 'shape', 'x', 'y', 'active']) {
        if (b.containsKey(k)) t[k] = b[k];
      }
      return t;
    }
    if (match(r'/v1/pos/sessions/([^/]+)/(report|cash|close)') case final mm?) {
      final x = _list(p, 'sessions').firstWhere((e) => e['id'] == mm.group(1), orElse: () => throw _Err(404, 'not_found', 'Session not found'));
      if (x['staffId'] != actor['id']) _require(actor, 'MANAGER');
      switch (mm.group(2)) {
        case 'report':
          return _report(p, x);
        case 'cash':
          if (x['status'] != 'OPEN') throw _Err(409, 'session_closed', 'This session is closed');
          final kind = b['kind'] as String;
          final amount = b['amount'] as int;
          if ((b['reason'] as String? ?? '').trim().isEmpty) throw _Err(400, 'reason_required', 'Enter a reason');
          final approver = kind == 'OUT' ? _approve(p, actor, 'MANAGER', (b['approval'] as Map?)?.cast(), 'taking cash out of the drawer') : null;
          if (kind == 'OUT' && _expected(p, x) < amount) throw _Err(422, 'drawer_short', 'There is not enough cash in the drawer');
          _list(p, 'moves').add({'sessionId': x['id'], 'kind': kind, 'amount': amount, 'reason': b['reason'], 'staffName': actor['name'], 'at': _now()});
          _audit(p, actor, 'CASH_$kind', 'session', x['id'] as String, {'amount': amount, 'reason': b['reason'], 'approvedBy': approver?['name']});
          return _report(p, x);
        case 'close':
          if (x['status'] != 'OPEN') throw _Err(409, 'session_closed', 'This session is already closed');
          final counted = b['countedCash'] as int;
          final expected = _expected(p, x);
          final diff = counted - expected;
          if (diff != 0 && (b['note'] as String? ?? '').trim().isEmpty) {
            throw _Err(400, 'note_required', 'The count is off by EGP ${(diff / 100).toStringAsFixed(2)}. Add a note');
          }
          x.addAll({'status': 'CLOSED', 'expectedCash': expected, 'countedCash': counted, 'closeNote': b['note'], 'closedAt': _now()});
          _audit(p, actor, 'SESSION_CLOSED', 'session', x['id'] as String, {'expected': expected, 'counted': counted, 'difference': diff});
          return _report(p, x);
      }
    }
    if (match(r'/v1/pos/kitchen/([^/]+)') case final mm?) {
      final t = _list(p, 'tickets').firstWhere((e) => e['id'] == mm.group(1), orElse: () => throw _Err(404, 'not_found', 'Ticket not found'));
      t['status'] = b['status'];
      t['updatedAt'] = _now();
      final o = (p['orders'] as Map)[t['orderId']] as Map<String, dynamic>;
      final mine = _list(p, 'tickets').where((e) => e['orderId'] == o['id'] && e['status'] != 'VOID').map((e) => e['status']).toSet();
      o['kitchenStatus'] = mine.contains('NEW') ? 'NEW' : mine.contains('PREPARING') ? 'PREPARING' : mine.contains('READY') ? 'READY' : 'DONE';
      _notice(s, m['id'] as String, 'kitchen', {'orderId': o['id'], 'status': b['status']});
      return _kitchen(p, null).where((e) => e['id'] == t['id']).firstOrNull;
    }
    final om = match(r'/v1/pos/orders/([^/]+)(?:/([a-z]+))?');
    if (om != null) return _orderAction(method, om.group(1)!, om.group(2), b, s, m, p, actor);
    return _notFound;
  }

  // ------------------------------------------------------------------ menu and floors

  Map<String, dynamic> _menu(Map<String, dynamic> p, {bool archived = false, bool onlineOnly = false}) => {
        'categories': [for (final c in _list(p, 'categories')) if (!onlineOnly || c['active'] == true) c],
        'products': [
          for (final pr in _list(p, 'products'))
            if ((archived || pr['archived'] != true) && (!onlineOnly || (pr['online'] == true && pr['needsPrescription'] != true))) pr,
        ],
      };

  Map<String, dynamic> _saveProduct(Map<String, dynamic> s, Map<String, dynamic> p, Map<String, dynamic> actor, String? id, Map<String, dynamic> b) {
    final name = (b['name'] as String? ?? '').trim();
    if (name.isEmpty) throw _Err(400, 'invalid_name', 'Enter a product name');
    if ((b['price'] as int? ?? -1) < 0) throw _Err(400, 'invalid_price', 'Enter a price');
    if (b['kind'] == 'SERVICE' && ((b['durationMinutes'] as int?) ?? 0) < 5) {
      throw _Err(400, 'invalid_duration', 'Enter how long the service takes, 5 to 600 minutes');
    }
    final codes = [
      if ((b['barcode'] as String?)?.trim().isNotEmpty == true) (b['barcode'] as String).trim(),
      for (final v in (b['variants'] as List? ?? []).cast<Map>()) if ((v['barcode'] as String?)?.trim().isNotEmpty == true) (v['barcode'] as String).trim(),
    ];
    if (codes.toSet().length != codes.length) throw _Err(400, 'duplicate_barcode', 'Each barcode can be used once');
    final groups = (b['options'] as List? ?? []).cast<Map>();
    for (final g in groups) {
      final min = g['min'] as int? ?? 0, max = g['max'] as int? ?? 1, n = (g['options'] as List? ?? []).length;
      if ((g['name'] as String? ?? '').isEmpty || n == 0 || min > max || min > n) {
        throw _Err(400, 'invalid_options', 'Check the option group ${g['name'] ?? ''}');
      }
    }
    final existing = id == null ? null : _list(p, 'products').where((x) => x['id'] == id).firstOrNull;
    if (id != null && existing == null) throw _Err(404, 'not_found', 'Product not found');
    final pr = existing ?? {'id': _id(s, 'p')};
    pr.addAll({
      'categoryId': b['categoryId'], 'name': name, 'description': b['description'], 'price': b['price'], 'sku': b['sku'],
      'barcode': b['barcode'], 'imageUrl': b['imageUrl'], 'options': b['options'] ?? [], 'station': b['station'] ?? 'KITCHEN',
      'available': b['available'] ?? true, 'online': b['online'] ?? true, 'trackStock': b['trackStock'] ?? false,
      'stockQty': b['trackBatches'] == true ? (existing?['stockQty'] ?? 0) : b['stockQty'], 'sort': b['sort'] ?? 0, 'archived': b['archived'] ?? false,
      'kind': b['kind'] ?? 'GOOD', 'unit': b['unit'] ?? 'EACH', 'variants': b['variants'] ?? [], 'trackBatches': b['trackBatches'] ?? false,
      'needsPrescription': b['needsPrescription'] ?? false, 'reorderLevel': b['reorderLevel'], 'durationMinutes': b['durationMinutes'],
    });
    if ((pr['variants'] as List).isNotEmpty) {
      pr['stockQty'] = (pr['variants'] as List).fold<int>(0, (a, v) => a + ((v as Map)['stock'] as int? ?? 0));
    }
    if (existing == null) _list(p, 'products').add(pr);
    _audit(p, actor, existing == null ? 'PRODUCT_ADDED' : 'PRODUCT_CHANGED', 'product', pr['id'] as String, {'name': name, 'price': b['price']});
    return pr;
  }

  List<Map<String, dynamic>> _floors(Map<String, dynamic> p) {
    final orders = (p['orders'] as Map).values.cast<Map<String, dynamic>>()
        .where((o) => o['tableId'] != null && ['DRAFT', 'OPEN', 'SUBMITTED'].contains(o['status']));
    return [
      for (final f in _list(p, 'floors'))
        if (f['active'] == true)
          {
            ...f,
            'tables': [
              for (final t in _list(p, 'tables'))
                if (t['floorId'] == f['id'] && t['active'] == true)
                  () {
                    final o = orders.where((o) => o['tableId'] == t['id']).firstOrNull;
                    return {
                      ...t, 'openOrderId': o?['id'], 'openTotal': o?['total'], 'guests': o?['guests'], 'kitchenStatus': o?['kitchenStatus'],
                      'since': o?['createdAt'],
                    };
                  }(),
            ],
          },
    ];
  }

  /// The same sample catalogs as the backend (assets/samples/`type`.json).
  Future<void> _sample(Map<String, dynamic> s, Map<String, dynamic> p, Map<String, dynamic> actor) async {
    final settings = p['settings'] as Map<String, dynamic>;
    final type = (settings['businessType'] as String).toLowerCase();
    final data = jsonDecode(await rootBundle.loadString('packages/swntq_core/assets/samples/$type.json')) as Map<String, dynamic>;
    final cats = (data['categories'] as List).cast<Map<String, dynamic>>();
    for (var ci = 0; ci < cats.length; ci++) {
      final cat = {'id': _id(s, 'c'), 'name': cats[ci]['name'], 'color': cats[ci]['color'], 'sort': ci, 'active': true};
      _list(p, 'categories').add(cat);
      final products = (cats[ci]['products'] as List).cast<Map<String, dynamic>>();
      for (var pi = 0; pi < products.length; pi++) {
        final x = products[pi];
        final pr = _saveProduct(s, p, actor, null, {
          'station': 'KITCHEN', 'available': true, 'online': true, ...x, 'categoryId': cat['id'], 'sort': pi,
        }..remove('batches'));
        for (final bt in (x['batches'] as List? ?? []).cast<Map<String, dynamic>>()) {
          final exp = DateTime.now().add(Duration(days: bt['expiresInDays'] as int)).toIso8601String().substring(0, 10);
          _list(p, 'batches').add({'id': _id(s, 'b'), 'productId': pr['id'], 'batchNo': bt['batchNo'], 'expiresOn': exp, 'qty': bt['qty'], 'receivedAt': _now()});
        }
        if (pr['trackBatches'] == true) _syncBatches(p, pr);
      }
    }
    if (_list(p, 'floors').isEmpty) {
      final floors = (data['floors'] as List? ?? []).cast<Map<String, dynamic>>();
      for (var fi = 0; fi < floors.length; fi++) {
        final f = {'id': _id(s, 'f'), 'name': floors[fi]['name'], 'sort': fi, 'active': true};
        _list(p, 'floors').add(f);
        for (final t in (floors[fi]['tables'] as List).cast<Map<String, dynamic>>()) {
          _list(p, 'tables').add({...t, 'id': _id(s, 't'), 'floorId': f['id'], 'qr': 'swntq://table/${_id(s, 'Q').toUpperCase()}', 'active': true});
        }
      }
    }
    final staff = (data['staff'] as List? ?? []).cast<Map<String, dynamic>>();
    for (final st in staff) {
      if (_list(p, 'staff').any((x) => x['name'] == st['name'])) continue;
      _list(p, 'staff').add({'id': _id(s, 'st'), 'merchantId': actor['merchantId'], 'name': st['name'], 'role': st['role'], 'pin': '',
        'active': true, 'wrong': 0, 'bookable': st['bookable'] == true});
    }
    _audit(p, actor, 'SAMPLE_MENU_LOADED', 'menu', null, {'type': settings['businessType']});
  }

  // ------------------------------------------------------------------ stock

  String _today() => DateTime.now().toUtc().add(const Duration(hours: 2)).toIso8601String().substring(0, 10);

  /// Units on hand that can be sold: for batches, those not expired. Null when not tracked.
  int? _available(Map<String, dynamic> p, Map<String, dynamic> pr, String key) {
    if (pr['trackStock'] != true) return null;
    if ((pr['variants'] as List? ?? []).isNotEmpty) {
      return ((pr['variants'] as List).cast<Map>().where((v) => v['key'] == key).firstOrNull?['stock'] as int?) ?? 0;
    }
    if (pr['trackBatches'] == true) {
      final today = _today();
      return _list(p, 'batches').where((b) => b['productId'] == pr['id'] && (b['expiresOn'] as String).compareTo(today) >= 0)
          .fold<int>(0, (a, b) => a + (b['qty'] as int));
    }
    return pr['stockQty'] as int? ?? 0;
  }

  void _syncBatches(Map<String, dynamic> p, Map<String, dynamic> pr) {
    final today = _today();
    pr['stockQty'] = _list(p, 'batches').where((b) => b['productId'] == pr['id'] && (b['expiresOn'] as String).compareTo(today) >= 0)
        .fold<int>(0, (a, b) => a + (b['qty'] as int));
  }

  void _setVariant(Map<String, dynamic> pr, String key, int Function(int) f) {
    for (final v in (pr['variants'] as List).cast<Map>()) {
      if (v['key'] == key) v['stock'] = f(v['stock'] as int? ?? 0);
    }
    pr['stockQty'] = (pr['variants'] as List).fold<int>(0, (a, v) => a + ((v as Map)['stock'] as int? ?? 0));
  }

  void _move(Map<String, dynamic> p, Map<String, dynamic> pr, String key, String? batchId, int qty, String reason,
      {String? lineId, int? cost, String? note, Map<String, dynamic>? actor}) {
    final batch = batchId == null ? null : _list(p, 'batches').where((b) => b['id'] == batchId).firstOrNull;
    _list(p, 'stockMoves').add({
      'id': 'mv${_list(p, 'stockMoves').length + 1}', 'productId': pr['id'], 'productName': pr['name'], 'unit': pr['unit'] ?? 'EACH', 'key': key, 'batchId': batchId,
      'batchNo': batch?['batchNo'], 'qty': qty, 'reason': reason, 'lineId': lineId, 'cost': cost, 'note': note, 'staffName': actor?['name'], 'at': _now(),
    });
  }

  void _consume(Map<String, dynamic> p, Map<String, dynamic> o, Map<String, dynamic>? actor) {
    for (final l in (o['lines'] as List).cast<Map<String, dynamic>>().where((l) => l['voided'] != true)) {
      final pr = _list(p, 'products').where((x) => x['id'] == l['productId']).firstOrNull;
      if (pr == null || pr['trackStock'] != true) continue;
      final units = (l['qty'] as int) * (l['stockUnits'] as int? ?? 1);
      final key = l['stockKey'] as String? ?? '';
      if ((pr['variants'] as List? ?? []).isNotEmpty) {
        _setVariant(pr, key, (q) => max(0, q - units));
        _move(p, pr, key, null, -units, 'SALE', lineId: l['id'] as String, actor: actor);
      } else if (pr['trackBatches'] == true) {
        var left = units;
        final today = _today();
        final batches = _list(p, 'batches').where((b) => b['productId'] == pr['id'] && (b['qty'] as int) > 0 && (b['expiresOn'] as String).compareTo(today) >= 0).toList()
          ..sort((a, b) => (a['expiresOn'] as String).compareTo(b['expiresOn'] as String));
        for (final b in batches) {
          if (left == 0) break;
          final take = min(left, b['qty'] as int);
          b['qty'] = (b['qty'] as int) - take;
          _move(p, pr, '', b['id'] as String, -take, 'SALE', lineId: l['id'] as String, actor: actor);
          left -= take;
        }
        _syncBatches(p, pr);
      } else {
        pr['stockQty'] = max(0, (pr['stockQty'] as int? ?? 0) - units);
        _move(p, pr, '', null, -units, 'SALE', lineId: l['id'] as String, actor: actor);
      }
    }
  }

  void _restore(Map<String, dynamic> p, Map<String, dynamic> l, int qty, Map<String, dynamic> actor) {
    final pr = _list(p, 'products').where((x) => x['id'] == l['productId']).firstOrNull;
    if (pr == null || pr['trackStock'] != true) return;
    final units = qty * (l['stockUnits'] as int? ?? 1);
    final key = l['stockKey'] as String? ?? '';
    if ((pr['variants'] as List? ?? []).isNotEmpty) {
      _setVariant(pr, key, (q) => q + units);
    } else if (pr['trackBatches'] == true) {
      var left = units;
      final taken = <String, int>{};
      for (final mv in _list(p, 'stockMoves').where((mv) => mv['lineId'] == l['id'] && mv['batchId'] != null)) {
        taken[mv['batchId'] as String] = (taken[mv['batchId']] ?? 0) - (mv['qty'] as int);
      }
      for (final e in taken.entries.where((e) => e.value > 0).toList().reversed) {
        if (left == 0) break;
        final back = min(left, e.value);
        final b = _list(p, 'batches').firstWhere((b) => b['id'] == e.key);
        b['qty'] = (b['qty'] as int) + back;
        _move(p, pr, '', e.key, back, 'REFUND', lineId: l['id'] as String, actor: actor);
        left -= back;
      }
      _syncBatches(p, pr);
      return;
    } else {
      pr['stockQty'] = (pr['stockQty'] as int? ?? 0) + units;
    }
    _move(p, pr, key, null, units, 'REFUND', lineId: l['id'] as String, actor: actor);
  }

  String _variantName(Map<String, dynamic> pr, String key) {
    final product = PosProduct(pr);
    return [
      for (final part in key.split(','))
        if (product.options.where((g) => g.id == part.split(':')[0]).firstOrNull?.options.where((o) => o.id == part.split(':').last).firstOrNull
            case final o?)
          o.name,
    ].join(' · ');
  }

  List<Map<String, dynamic>> _stockItems(Map<String, dynamic> p, {String? only}) {
    final warn = (p['settings'] as Map)['expiryWarnDays'] as int? ?? 60;
    final today = _today();
    final soon = DateTime.parse(today).add(Duration(days: warn)).toIso8601String().substring(0, 10);
    final cats = {for (final c in _list(p, 'categories')) c['id']: c['name']};
    final out = <Map<String, dynamic>>[];
    for (final pr in _list(p, 'products')) {
      if (pr['trackStock'] != true || pr['archived'] == true || (only != null && pr['id'] != only)) continue;
      final reorder = pr['reorderLevel'] as int?;
      Map<String, dynamic> item(String key, String? variantName, String? barcode, int qty, List<Map<String, dynamic>> batches) => {
            'productId': pr['id'], 'name': pr['name'], 'category': cats[pr['categoryId']], 'unit': pr['unit'] ?? 'EACH', 'key': key,
            'variantName': variantName, 'barcode': barcode, 'qty': qty, 'reorderLevel': reorder, 'low': reorder != null && qty <= reorder,
            'batches': batches,
          };
      if ((pr['variants'] as List? ?? []).isNotEmpty) {
        for (final v in (pr['variants'] as List).cast<Map>()) {
          out.add(item(v['key'] as String, _variantName(pr, v['key'] as String), v['barcode'] as String?, v['stock'] as int? ?? 0, []));
        }
      } else {
        final batches = [
          for (final b in _list(p, 'batches').where((b) => b['productId'] == pr['id'] && (b['qty'] as int) > 0).toList()
            ..sort((a, b) => (a['expiresOn'] as String).compareTo(b['expiresOn'] as String)))
            {
              'id': b['id'], 'batchNo': b['batchNo'], 'expiresOn': b['expiresOn'], 'qty': b['qty'],
              'expired': (b['expiresOn'] as String).compareTo(today) < 0,
              'expiringSoon': (b['expiresOn'] as String).compareTo(today) >= 0 && (b['expiresOn'] as String).compareTo(soon) <= 0,
            },
        ];
        final qty = pr['trackBatches'] == true ? batches.where((b) => b['expired'] != true).fold<int>(0, (a, b) => a + (b['qty'] as int)) : pr['stockQty'] as int? ?? 0;
        out.add(item('', null, pr['barcode'] as String?, qty, batches));
      }
    }
    return out;
  }

  Map<String, dynamic> _receive(Map<String, dynamic> s, Map<String, dynamic> p, Map<String, dynamic> actor, Map<String, dynamic> b) {
    _require(actor, 'MANAGER');
    final pr = _list(p, 'products').where((x) => x['id'] == b['productId']).firstOrNull ?? (throw _Err(404, 'not_found', 'Product not found'));
    if (pr['trackStock'] != true) throw _Err(400, 'stock_not_tracked', 'Turn on stock tracking for ${pr['name']} first');
    final qty = b['qty'] as int? ?? 0;
    if (qty < 1) throw _Err(400, 'invalid_qty', 'Enter the quantity received');
    final byVariant = (pr['variants'] as List? ?? []).isNotEmpty;
    final key = byVariant ? b['key'] as String? ?? '' : '';
    String? batchId;
    if (byVariant) {
      if ((pr['variants'] as List).cast<Map>().every((v) => v['key'] != key)) throw _Err(400, 'invalid_variant', 'Choose the size or colour received');
      _setVariant(pr, key, (q) => q + qty);
    } else if (pr['trackBatches'] == true) {
      final no = (b['batchNo'] as String? ?? '').trim();
      if (no.isEmpty) throw _Err(400, 'batch_required', 'Enter the batch number');
      final exp = b['expiresOn'] as String? ?? (throw _Err(400, 'expiry_required', 'Enter the expiry date'));
      if (exp.compareTo(_today()) <= 0) throw _Err(400, 'expired', 'This batch has already expired');
      final same = _list(p, 'batches').where((x) => x['productId'] == pr['id'] && x['batchNo'] == no && x['expiresOn'] == exp).firstOrNull;
      if (same != null) {
        same['qty'] = (same['qty'] as int) + qty;
        batchId = same['id'] as String;
      } else {
        batchId = _id(s, 'b');
        _list(p, 'batches').add({'id': batchId, 'productId': pr['id'], 'batchNo': no, 'expiresOn': exp, 'qty': qty, 'receivedAt': _now()});
      }
      _syncBatches(p, pr);
    } else {
      pr['stockQty'] = (pr['stockQty'] as int? ?? 0) + qty;
    }
    _move(p, pr, key, batchId, qty, 'RECEIVE', cost: b['cost'] as int?, note: b['note'] as String?, actor: actor);
    _audit(p, actor, 'STOCK_RECEIVED', 'product', pr['id'] as String, {'name': pr['name'], 'qty': qty, 'batch': b['batchNo']});
    return _stockItems(p, only: pr['id'] as String).firstWhere((i) => i['key'] == key);
  }

  Map<String, dynamic> _adjust(Map<String, dynamic> p, Map<String, dynamic> actor, Map<String, dynamic> b) {
    _require(actor, 'MANAGER');
    final reason = b['reason'] as String? ?? 'COUNT';
    final qty = b['qty'] as int? ?? -1;
    if (qty < 0) throw _Err(400, 'invalid_qty', 'Enter a quantity');
    final pr = _list(p, 'products').where((x) => x['id'] == b['productId']).firstOrNull ?? (throw _Err(404, 'not_found', 'Product not found'));
    final byVariant = (pr['variants'] as List? ?? []).isNotEmpty;
    final key = byVariant ? b['key'] as String? ?? '' : '';
    final batch = pr['trackBatches'] == true ? (_list(p, 'batches').where((x) => x['id'] == b['batchId']).firstOrNull ?? (throw _Err(400, 'batch_required', 'Choose the batch'))) : null;
    final now = byVariant
        ? ((pr['variants'] as List).cast<Map>().where((v) => v['key'] == key).firstOrNull?['stock'] as int? ?? 0)
        : batch != null ? batch['qty'] as int : pr['stockQty'] as int? ?? 0;
    final target = reason == 'COUNT' ? qty : now - qty;
    if (target < 0) throw _Err(400, 'invalid_qty', 'Only $now on record');
    if (target != now) {
      if (byVariant) {
        _setVariant(pr, key, (_) => target);
      } else if (batch != null) {
        batch['qty'] = target;
        _syncBatches(p, pr);
      } else {
        pr['stockQty'] = target;
      }
      _move(p, pr, key, batch?['id'] as String?, target - now, reason, note: b['note'] as String?, actor: actor);
      _audit(p, actor, 'STOCK_ADJUSTED', 'product', pr['id'] as String, {'name': pr['name'], 'from': now, 'to': target, 'reason': reason});
    }
    return _stockItems(p, only: pr['id'] as String).firstWhere((i) => i['key'] == key);
  }

  // ------------------------------------------------------------------ appointments

  DateTime _cairo(String iso) => DateTime.parse(iso).toUtc().add(const Duration(hours: 2));

  Map<String, dynamic> _apptView(Map<String, dynamic> s, Map<String, dynamic> p, Map<String, dynamic> a) {
    final st = _list(p, 'staff').where((x) => x['id'] == a['staffId']).firstOrNull;
    final pr = _list(p, 'products').where((x) => x['id'] == a['productId']).firstOrNull;
    final m = (s['merchants'] as Map)[a['merchantId']] as Map?;
    return {...a, 'staffName': st?['name'], 'serviceName': pr?['name'], 'price': pr?['price'], 'shopName': m?['name'], 'shopCode': m?['staticQrCode']};
  }

  Map<String, dynamic> _book(Map<String, dynamic> s, Map<String, dynamic> p, String id, String staffId, String productId, String startsAt,
      String? customerId, String? name, String? phone, String channel, String? note) {
    final pr = _list(p, 'products').where((x) => x['id'] == productId && x['archived'] != true).firstOrNull ?? (throw _Err(404, 'not_found', 'Service not found'));
    if (pr['kind'] != 'SERVICE') throw _Err(400, 'not_a_service', '${pr['name']} is not a service that can be booked');
    final st = _list(p, 'staff').where((x) => x['id'] == staffId && x['active'] == true).firstOrNull ?? (throw _Err(404, 'not_found', 'Staff member not found'));
    if (st['bookable'] != true) throw _Err(400, 'not_bookable', 'This staff member does not take appointments');
    final start = DateTime.parse(startsAt).toUtc();
    final end = start.add(Duration(minutes: pr['durationMinutes'] as int));
    final clash = _list(p, 'appointments').any((a) => a['staffId'] == staffId && ['BOOKED', 'ARRIVED'].contains(a['status']) &&
        DateTime.parse(a['startsAt'] as String).isBefore(end) && DateTime.parse(a['endsAt'] as String).isAfter(start));
    if (clash) throw _Err(409, 'slot_taken', 'That time overlaps another appointment');
    final a = {
      'id': id, 'merchantId': st['merchantId'], 'staffId': staffId, 'productId': productId, 'customerId': customerId, 'customerName': name,
      'customerPhone': phone, 'startsAt': start.toIso8601String(), 'endsAt': end.toIso8601String(), 'status': 'BOOKED', 'channel': channel,
      'note': note, 'orderId': null, 'createdAt': _now(),
    };
    _list(p, 'appointments').add(a);
    return a;
  }

  /// Free start times for a service on a Cairo date, every slot length within opening hours.
  List<Map<String, dynamic>> _slots(Map<String, dynamic> p, String productId, String date, String? staffId) {
    final st = (p['settings'] as Map).cast<String, dynamic>();
    final pr = _list(p, 'products').where((x) => x['id'] == productId).firstOrNull ?? (throw _Err(404, 'not_found', 'Service not found'));
    final day = DateTime.parse(date);
    final hours = ((st['openingHours'] as Map? ?? {})['${day.weekday}'] as List?)?.cast<String>();
    if (hours == null || hours.length != 2) return [];
    int mins(String hhmm) => int.parse(hhmm.substring(0, 2)) * 60 + int.parse(hhmm.substring(3, 5));
    final open = mins(hours[0]);
    var close = mins(hours[1]);
    if (close <= open) close = 24 * 60;
    final staff = _list(p, 'staff').where((x) => x['active'] == true && x['bookable'] == true && (staffId == null || x['id'] == staffId)).toList();
    final length = pr['durationMinutes'] as int? ?? 30;
    final step = st['slotMinutes'] as int? ?? 30;
    // Cairo is UTC+2 in the demo.
    final midnight = DateTime.utc(day.year, day.month, day.day).subtract(const Duration(hours: 2));
    final soon = DateTime.now().toUtc().add(const Duration(minutes: 15));
    final out = <Map<String, dynamic>>[];
    for (var t = open; t + length <= close; t += step) {
      final start = midnight.add(Duration(minutes: t));
      final end = start.add(Duration(minutes: length));
      if (!start.isAfter(soon)) continue;
      final free = [
        for (final x in staff)
          if (!_list(p, 'appointments').any((a) => a['staffId'] == x['id'] && ['BOOKED', 'ARRIVED'].contains(a['status']) &&
              DateTime.parse(a['startsAt'] as String).isBefore(end) && DateTime.parse(a['endsAt'] as String).isAfter(start)))
            {'id': x['id'], 'name': x['name']},
      ];
      if (free.isNotEmpty) out.add({'startsAt': start.toIso8601String(), 'staff': free});
    }
    return out;
  }

  // ------------------------------------------------------------------ orders

  PosTaxRules _rules(Map<String, dynamic> settings) => PosTaxRules.fromJson(settings);

  ({int unit, List<Map<String, dynamic>> snapshot, String label, String key, int units}) _price(Map<String, dynamic> pr, List<dynamic> chosen) {
    final product = PosProduct(pr);
    final picks = [for (final c in chosen) Chosen((c as Map)['group'] as String, c['option'] as String)];
    for (final g in product.options) {
      final n = picks.where((c) => c.group == g.id).length;
      if (n < g.min || n > g.max) {
        throw _Err(400, 'options_required', g.isVariant ? 'Choose a ${g.name.toLowerCase()} for ${product.name}' : 'Choose ${g.min} to ${g.max} of ${g.name}');
      }
    }
    for (final c in picks) {
      final g = product.options.where((g) => g.id == c.group).firstOrNull;
      if (g == null || g.options.every((o) => o.id != c.option)) throw _Err(400, 'invalid_option', 'Unknown option');
    }
    final r = priceWithOptions(product, picks);
    return (unit: r.unitPrice, snapshot: r.snapshot, label: r.label, key: product.stockByVariant ? variantKey(product.options, picks) : '', units: r.units);
  }

  int _reserved(Map<String, dynamic> p, String productId, String key, String exceptOrder) => (p['orders'] as Map).values
      .cast<Map<String, dynamic>>()
      .where((o) => o['id'] != exceptOrder && ['DRAFT', 'OPEN', 'PLACED', 'SUBMITTED'].contains(o['status']))
      .expand((o) => (o['lines'] as List).cast<Map<String, dynamic>>())
      .where((l) => l['productId'] == productId && l['voided'] != true && (l['stockKey'] ?? '') == key)
      .fold<int>(0, (a, l) => a + (l['qty'] as int) * (l['stockUnits'] as int? ?? 1));

  void _checkStock(Map<String, dynamic> p, Map<String, dynamic> pr, String key, int units, String orderId) {
    final have = _available(p, pr, key);
    if (have == null) return;
    final reserved = _reserved(p, pr['id'] as String, key, orderId);
    if (have < reserved + units) {
      final left = max(0, have - reserved);
      throw _Err(422, 'out_of_stock', left == 0 ? '${pr['name']} is out of stock' : 'Only ${qtyLabel(left, pr['unit'] as String? ?? 'EACH')} of ${pr['name']} left');
    }
  }

  void _checkQty(Map<String, dynamic> pr, int qty, bool online) {
    if (pr['unit'] == 'KG') {
      final maxG = online ? 20000 : 200000;
      if (qty < 1 || qty > maxG) throw _Err(400, 'invalid_qty', 'Weight must be 1 g to ${maxG ~/ 1000} kg');
    } else {
      final maxQ = online ? 99 : 999;
      if (qty < 1 || qty > maxQ) throw _Err(400, 'invalid_qty', 'Quantity must be 1 to $maxQ');
    }
  }

  void _recompute(Map<String, dynamic> p, Map<String, dynamic> o) {
    final lines = (o['lines'] as List).cast<Map<String, dynamic>>().where((l) => l['voided'] != true);
    final t = PosPricing.totals([for (final l in lines) l['total'] as int], o['discountBps'] as int, o['service'] == 'DINE_IN', _rules(p['settings'] as Map<String, dynamic>));
    o.addAll({'subtotal': t.subtotal, 'discount': t.discount, 'serviceCharge': t.serviceCharge, 'tax': t.tax, 'total': t.total});
  }

  Map<String, dynamic> _orderView(Map<String, dynamic> s, Map<String, dynamic> p, Map<String, dynamic> o) {
    final table = o['tableId'] == null ? null : _list(p, 'tables').where((t) => t['id'] == o['tableId']).firstOrNull;
    final m = (s['merchants'] as Map)[o['merchantId']] as Map?;
    return {
      ...o, 'tableName': table?['name'], 'due': max(0, (o['total'] as int) - (o['paid'] as int)), 'merchantName': m?['name'],
      'qr': o['intentId'] == null ? null : 'swntq://pay/i/${o['intentId']}',
    };
  }

  Map<String, dynamic> _newOrder(Map<String, dynamic> s, Map<String, dynamic> p, String id, String merchantId, String channel, String service) => {
        'id': id, 'merchantId': merchantId, 'number': (_next(p, 'ORDER') - 1) % 999 + 1, 'channel': channel, 'service': service, 'status': 'DRAFT',
        'tableId': null, 'guests': null, 'sessionId': null, 'staffName': null, 'customerName': null, 'customerId': null, 'note': null,
        'discountBps': 0, 'subtotal': 0, 'discount': 0, 'serviceCharge': 0, 'tax': 0, 'total': 0, 'paid': 0, 'refunded': 0,
        'receiptNo': null, 'businessDate': null, 'kitchenStatus': null, 'acceptBy': null, 'createdAt': _now(), 'paidAt': null,
        'version': 0, 'lines': <dynamic>[], 'payments': <dynamic>[], 'refunds': <dynamic>[], 'intentId': null,
      };

  void _ticket(Map<String, dynamic> s, Map<String, dynamic> p, Map<String, dynamic> o, List<(Map<String, dynamic>, int)> items) {
    final byStation = <String, List<(Map<String, dynamic>, int)>>{};
    for (final it in items) {
      if (it.$1['station'] == 'NONE' || it.$2 == 0) continue;
      (byStation[it.$1['station'] as String] ??= []).add(it);
    }
    for (final e in byStation.entries) {
      final seq = _list(p, 'tickets').where((t) => t['orderId'] == o['id']).length + 1;
      _list(p, 'tickets').add({
        'id': _id(s, 'k'), 'orderId': o['id'], 'seq': seq, 'station': e.key, 'status': 'NEW', 'createdAt': _now(), 'updatedAt': _now(),
        'lines': [for (final (l, q) in e.value) {'name': l['name'], 'qty': q, 'options': l['options'], 'note': l['note']}],
      });
      for (final (l, q) in e.value) {
        if (q > 0) l['sentQty'] = (l['sentQty'] as int) + q;
      }
    }
    if (byStation.isNotEmpty) {
      o['kitchenStatus'] = 'NEW';
      _notice(s, o['merchantId'] as String, 'kitchen', {'orderId': o['id']});
    }
  }

  List<Map<String, dynamic>> _kitchen(Map<String, dynamic> p, String? station) {
    final cutoff = DateTime.now().subtract(const Duration(minutes: 15));
    return [
      for (final t in _list(p, 'tickets'))
        if ((station == null || t['station'] == station) &&
            (['NEW', 'PREPARING', 'READY'].contains(t['status']) || (t['status'] == 'DONE' && DateTime.parse(t['updatedAt'] as String).isAfter(cutoff))))
          () {
            final o = (p['orders'] as Map)[t['orderId']] as Map<String, dynamic>;
            final table = o['tableId'] == null ? null : _list(p, 'tables').where((x) => x['id'] == o['tableId']).firstOrNull;
            return {
              ...t, 'orderNumber': o['number'], 'tableName': table?['name'], 'service': o['service'], 'channel': o['channel'],
              'customerName': o['customerName'], 'note': o['note'],
            };
          }(),
    ];
  }

  String _businessDate(Map<String, dynamic> settings) =>
      DateTime.now().subtract(Duration(hours: settings['dayStartHour'] as int? ?? 4)).toIso8601String().substring(0, 10);

  Future<Object?> _orderAction(String method, String id, String? action, Map<String, dynamic> b, Map<String, dynamic> s, Map<String, dynamic> m,
      Map<String, dynamic> p, Map<String, dynamic> actor) async {
    final orders = p['orders'] as Map<String, dynamic>;
    var o = orders[id] as Map<String, dynamic>?;
    final settings = p['settings'] as Map<String, dynamic>;
    Map<String, dynamic> view() => _orderView(s, p, orders[id] as Map<String, dynamic>);
    void needOpen() {
      if (o == null) throw _Err(404, 'not_found', 'Order not found');
      if (!['DRAFT', 'OPEN'].contains(o['status'])) throw _Err(409, 'order_closed', 'This order is ${(o['status'] as String).toLowerCase()}');
    }

    if (action == null && method == 'GET') {
      if (o == null) throw _Err(404, 'not_found', 'Order not found');
      return view();
    }
    if (action == null && method == 'PUT') {
      if (o != null) needOpen();
      final service = b['service'] as String? ?? 'DINE_IN';
      final tableId = service == 'TAKEAWAY' ? null : (b['tableId'] ?? o?['tableId']) as String?;
      if (service == 'DINE_IN' && tableId == null) throw _Err(400, 'table_required', 'Choose a table');
      final lines = (b['lines'] as List? ?? []).cast<Map<String, dynamic>>();
      final maxDiscount = [b['discountBps'] as int? ?? 0, for (final l in lines) l['discountBps'] as int? ?? 0].reduce(max);
      final oldMax = o == null ? 0 : [o['discountBps'] as int, for (final l in (o['lines'] as List)) (l as Map)['discountBps'] as int].reduce(max);
      final approval = (b['approval'] as Map?)?.cast<String, dynamic>();
      Map<String, dynamic>? approver;
      if (maxDiscount > (settings['discountApprovalBps'] as int) && maxDiscount > oldMax) {
        approver = _approve(p, actor, 'MANAGER', approval, 'a discount of ${maxDiscount ~/ 100}%');
      }
      if (o == null) {
        o = _newOrder(s, p, id, m['id'] as String, 'POS', service)..['staffName'] = actor['name'];
        orders[id] = o;
        _audit(p, actor, 'ORDER_OPENED', 'order', id, {'number': o['number'], 'service': service});
      }
      final old = {for (final l in (o['lines'] as List).cast<Map<String, dynamic>>()) l['id']: l};
      final incoming = {for (final l in lines) l['id']: l};
      final voids = <(Map<String, dynamic>, int)>[];
      for (final ol in old.values.where((l) => l['voided'] != true)) {
        final n = incoming[ol['id']];
        final newQty = n?['qty'] as int? ?? 0;
        if (newQty < (ol['sentQty'] as int)) {
          approver ??= _approve(p, actor, 'MANAGER', approval, 'removing ${ol['name']} already sent to the kitchen');
          voids.add((ol, newQty - (ol['sentQty'] as int)));
        }
        if (n == null) {
          if ((ol['sentQty'] as int) > 0) {
            ol['voided'] = true;
            ol['voidReason'] = 'Removed';
            ol['sentQty'] = 0;
          } else {
            (o['lines'] as List).remove(ol);
          }
          _audit(p, actor, (ol['voided'] == true) ? 'LINE_VOIDED' : 'LINE_REMOVED', 'order', id, {'product': ol['name'], 'approvedBy': approver?['name']});
        }
      }
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        final pr = _list(p, 'products').where((x) => x['id'] == l['productId']).firstOrNull ?? (throw _Err(404, 'not_found', 'Product not found'));
        final qty = l['qty'] as int;
        _checkQty(pr, qty, false);
        final prev = old[l['id']];
        final added = qty - (prev?['qty'] as int? ?? 0);
        if (added > 0 && (pr['available'] != true || pr['archived'] == true)) throw _Err(422, 'product_unavailable', '${pr['name']} is sold out');
        final price = _price(pr, l['options'] as List? ?? []);
        if (added > 0) _checkStock(p, pr, price.key, qty * price.units, id);
        final rx = (l['rx'] as String?)?.trim().isNotEmpty == true ? (l['rx'] as String).trim() : prev?['rxRef'] as String?;
        if (pr['needsPrescription'] == true && rx == null) {
          throw _Err(422, 'prescription_required', '${pr['name']} needs a prescription: enter the prescription number or doctor');
        }
        final unit = pr['unit'] as String? ?? 'EACH';
        final line = prev ?? <String, dynamic>{'id': l['id'], 'productId': pr['id'], 'sentQty': 0, 'refundedQty': 0, 'voided': false};
        line.addAll({
          'name': price.label, 'qty': qty, 'unitPrice': price.unit, 'options': price.snapshot, 'note': l['note'],
          'discountBps': l['discountBps'] ?? 0, 'total': PosPricing.lineTotal(price.unit, qty, l['discountBps'] as int? ?? 0, unit),
          'station': pr['station'], 'sort': i, 'sentQty': min(line['sentQty'] as int, qty), 'unit': unit, 'stockKey': price.key,
          'stockUnits': price.units, 'rxRef': rx,
        });
        if (pr['needsPrescription'] == true && prev?['rxRef'] != rx) _audit(p, actor, 'PRESCRIPTION_ITEM', 'order', id, {'product': pr['name'], 'rx': rx});
        if (prev == null) (o['lines'] as List).add(line);
      }
      (o['lines'] as List).sort((a, b) => ((a as Map)['sort'] as int? ?? 0).compareTo((b as Map)['sort'] as int? ?? 0));
      if (voids.isNotEmpty) _ticket(s, p, o, voids);
      o.addAll({'service': service, 'tableId': tableId, 'guests': b['guests'] ?? o['guests'], 'note': b['note'], 'discountBps': b['discountBps'] ?? 0,
        'customerName': b['customerName'] ?? o['customerName']});
      o['version'] = (o['version'] as int) + 1;
      _recompute(p, o);
      if ((o['total'] as int) < (o['paid'] as int)) throw _Err(422, 'below_paid', 'The order total cannot go below what was already paid');
      _notice(s, m['id'] as String, 'tables', {'orderId': id});
      return view();
    }
    if (o == null) throw _Err(404, 'not_found', 'Order not found');
    final lines = (o['lines'] as List).cast<Map<String, dynamic>>();
    switch (action) {
      case 'send':
        if (!['DRAFT', 'OPEN', 'PAID'].contains(o['status'])) throw _Err(409, 'order_closed', 'This order is closed');
        final pending = [for (final l in lines) if (l['voided'] != true && (l['qty'] as int) > (l['sentQty'] as int)) (l, (l['qty'] as int) - (l['sentQty'] as int))];
        _ticket(s, p, o, pending);
        for (final l in lines) {
          if (l['voided'] != true) l['sentQty'] = l['qty'];
        }
        if (pending.isNotEmpty) _audit(p, actor, 'SENT_TO_KITCHEN', 'order', id, {'items': pending.fold<int>(0, (a, e) => a + e.$2)});
        if (o['status'] == 'DRAFT') o['status'] = 'OPEN';
        return view();
      case 'transfer':
        needOpen();
        o['tableId'] = b['tableId'];
        o['service'] = 'DINE_IN';
        _audit(p, actor, 'ORDER_MOVED', 'order', id);
        return view();
      case 'split':
        needOpen();
        if ((o['paid'] as int) > 0) throw _Err(409, 'order_partly_paid', 'Split before taking any payment');
        final n = _newOrder(s, p, b['newOrderId'] as String, m['id'] as String, 'POS', o['service'] as String)
          ..addAll({'status': o['status'], 'tableId': o['tableId'], 'staffName': actor['name']});
        for (final mv in (b['lines'] as List).cast<Map>()) {
          final l = lines.firstWhere((x) => x['id'] == mv['lineId'], orElse: () => throw _Err(404, 'not_found', 'Line not found'));
          final qty = mv['qty'] as int;
          if (qty < 1 || qty > (l['qty'] as int)) throw _Err(400, 'invalid_qty', 'Cannot move $qty of ${l['name']}');
          final sentMoved = min(qty, l['sentQty'] as int);
          final moved = {...l, 'id': qty == l['qty'] ? l['id'] : _id(s, 'l'), 'qty': qty, 'sentQty': sentMoved,
            'total': PosPricing.lineTotal(l['unitPrice'] as int, qty, l['discountBps'] as int, l['unit'] as String? ?? 'EACH')};
          (n['lines'] as List).add(moved);
          if (qty == l['qty']) {
            lines.remove(l);
          } else {
            l['qty'] = (l['qty'] as int) - qty;
            l['sentQty'] = (l['sentQty'] as int) - sentMoved;
            l['total'] = PosPricing.lineTotal(l['unitPrice'] as int, l['qty'] as int, l['discountBps'] as int, l['unit'] as String? ?? 'EACH');
          }
        }
        orders[n['id'] as String] = n;
        _recompute(p, o);
        _recompute(p, n);
        _audit(p, actor, 'ORDER_SPLIT', 'order', id, {'newOrder': n['id']});
        return _orderView(s, p, n);
      case 'cancel':
        needOpen();
        if ((o['paid'] as int) > 0) throw _Err(409, 'order_partly_paid', 'Refund the payments before cancelling');
        final sent = [for (final l in lines) if (l['voided'] != true && (l['sentQty'] as int) > 0) (l, -(l['sentQty'] as int))];
        final approver = sent.isNotEmpty ? _approve(p, actor, 'MANAGER', (b['approval'] as Map?)?.cast(), 'cancelling an order the kitchen has') : null;
        _ticket(s, p, o, sent);
        o['status'] = 'CANCELLED';
        _cancelIntents(s, id);
        _audit(p, actor, 'ORDER_CANCELLED', 'order', id, {'reason': b['reason'], 'approvedBy': approver?['name']});
        return view();
      case 'payments':
        if ((o['payments'] as List).any((x) => (x as Map)['id'] == b['id'])) return view();
        needOpen();
        if (lines.every((l) => l['voided'] == true)) throw _Err(400, 'order_empty', 'Add items first');
        final session = _openSession(p, actor) ?? (throw _Err(422, 'session_required', 'Open your cash drawer (session) first'));
        final amount = b['amount'] as int;
        final due = (o['total'] as int) - (o['paid'] as int);
        if (amount <= 0 || amount > due) throw _Err(400, 'invalid_amount', 'Take between EGP 0.01 and the amount due');
        final tendered = b['tendered'] as int? ?? amount;
        if (tendered < amount) throw _Err(400, 'tendered_too_low', 'The cash handed over is less than the amount');
        (o['payments'] as List).add({
          'id': b['id'], 'method': 'CASH', 'amount': amount, 'tendered': tendered, 'change': tendered - amount, 'staffName': actor['name'],
          'at': _now(), 'sessionId': session['id'],
        });
        o['paid'] = (o['paid'] as int) + amount;
        o['sessionId'] ??= session['id'];
        _audit(p, actor, 'PAYMENT_CASH', 'order', id, {'amount': amount, 'tendered': tendered});
        _finalize(s, p, o, actor);
        return view();
      case 'credit':
        if ((o['payments'] as List).any((x) => (x as Map)['id'] == b['id'])) return view();
        needOpen();
        if (lines.every((l) => l['voided'] == true)) throw _Err(400, 'order_empty', 'Add items first');
        final session = _openSession(p, actor) ?? (throw _Err(422, 'session_required', 'Open your cash drawer (session) first'));
        final code = (b['code'] as String? ?? '').trim().toUpperCase();
        final credit = _list(p, 'credits').where((c) => c['code'] == code).firstOrNull ?? (throw _Err(404, 'not_found', 'Store credit not found'));
        if ((credit['balance'] as int) == 0) throw _Err(422, 'credit_used', 'This store credit is used up');
        final due = (o['total'] as int) - (o['paid'] as int);
        final amount = b['amount'] as int? ?? min(due, credit['balance'] as int);
        if (amount <= 0 || amount > due || amount > (credit['balance'] as int)) throw _Err(400, 'invalid_amount', 'Use up to the credit balance and the amount due');
        credit['balance'] = (credit['balance'] as int) - amount;
        (o['payments'] as List).add({'id': b['id'], 'method': 'CREDIT', 'amount': amount, 'tendered': null, 'change': null, 'staffName': actor['name'],
          'at': _now(), 'sessionId': session['id'], 'creditCode': code});
        o['paid'] = (o['paid'] as int) + amount;
        o['sessionId'] ??= session['id'];
        _audit(p, actor, 'PAYMENT_CREDIT', 'order', id, {'amount': amount, 'credit': code});
        _finalize(s, p, o, actor);
        return view();
      case 'qr':
        needOpen();
        if (lines.every((l) => l['voided'] == true)) throw _Err(400, 'order_empty', 'Add items first');
        final session = _openSession(p, actor) ?? (throw _Err(422, 'session_required', 'Open your cash drawer (session) first'));
        final due = (o['total'] as int) - (o['paid'] as int);
        final amount = b['amount'] as int? ?? due;
        if (amount <= 0 || amount > due) throw _Err(400, 'invalid_amount', 'Ask for between EGP 0.01 and the amount due');
        _cancelIntents(s, id);
        final intentId = _id(s, 'i');
        final table = o['tableId'] == null ? null : _list(p, 'tables').where((t) => t['id'] == o!['tableId']).firstOrNull;
        (s['intents'] as Map)[intentId] = {
          'id': intentId, 'merchantId': m['id'], 'amount': amount, 'note': 'Order #${o['number']}${table == null ? '' : ' · Table ${table['name']}'}',
          'status': 'OPEN', 'qr': 'swntq://pay/i/$intentId', 'orderId': id, 'sessionId': session['id'], 'staffName': actor['name'],
          'expiresAt': DateTime.now().toUtc().add(const Duration(minutes: 5)).toIso8601String(),
        };
        return {'intentId': intentId, 'qr': 'swntq://pay/i/$intentId', 'amount': amount, 'orderId': id,
          'expiresAt': ((s['intents'] as Map)[intentId] as Map)['expiresAt']};
      case 'refunds':
        if ((o['refunds'] as List).any((x) => (x as Map)['id'] == b['id'])) return view();
        if (o['status'] != 'PAID') throw _Err(409, 'order_not_paid', 'Only paid orders can be refunded');
        if ((b['reason'] as String? ?? '').trim().isEmpty) throw _Err(400, 'reason_required', 'Enter the reason for the refund');
        final approver = _approve(p, actor, 'MANAGER', (b['approval'] as Map?)?.cast(), 'a refund');
        var amount = 0;
        final rl = (b['lines'] as List? ?? []).cast<Map>();
        for (final r in rl) {
          final l = lines.firstWhere((x) => x['id'] == r['lineId'], orElse: () => throw _Err(404, 'not_found', 'Line not found'));
          final qty = r['qty'] as int;
          if (qty < 1 || qty > (l['qty'] as int) - (l['refundedQty'] as int)) throw _Err(400, 'invalid_qty', 'Cannot refund $qty of ${l['name']}');
          final sub = o['subtotal'] as int;
          amount += sub == 0 ? 0 : ((PosPricing.lineTotal(l['unitPrice'] as int, qty, l['discountBps'] as int, l['unit'] as String? ?? 'EACH') * (o['total'] as int) + sub ~/ 2) / sub).floor();
        }
        if (rl.isEmpty) amount = b['amount'] as int? ?? (throw _Err(400, 'nothing_to_refund', 'Choose items or an amount'));
        amount = min(amount, (o['paid'] as int) - (o['refunded'] as int));
        if (amount <= 0) throw _Err(422, 'refund_too_large', 'Nothing left to refund on this order');
        final method = b['method'] as String? ?? 'CASH';
        String? sessionId;
        String? creditCode;
        if (!['CASH', 'SWNTQ', 'CREDIT'].contains(method)) throw _Err(400, 'invalid_method', 'Refund by CASH, SWNTQ or CREDIT');
        if (method == 'CREDIT') {
          const alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
          final r = Random();
          creditCode = 'CR-${List.generate(8, (_) => alphabet[r.nextInt(alphabet.length)]).join()}';
          _list(p, 'credits').add({'code': creditCode, 'amount': amount, 'balance': amount, 'orderId': id, 'createdAt': _now()});
        } else if (method == 'CASH') {
          final session = _openSession(p, actor) ?? (throw _Err(422, 'session_required', 'Open your cash drawer (session) first'));
          if (_expected(p, session) < amount) throw _Err(422, 'drawer_short', 'There is not enough cash in the drawer');
          sessionId = session['id'] as String;
        } else {
          final swntq = (o['payments'] as List).cast<Map>().where((x) => x['method'] == 'SWNTQ').fold<int>(0, (a, x) => a + (x['amount'] as int));
          final refundedSwntq = (o['refunds'] as List).cast<Map>().where((x) => x['method'] == 'SWNTQ').fold<int>(0, (a, x) => a + (x['amount'] as int));
          if (swntq - refundedSwntq < amount) {
            throw _Err(422, 'refund_method', 'Only EGP ${((swntq - refundedSwntq) / 100).toStringAsFixed(2)} was paid with SWNTQ; refund the rest in cash');
          }
          _walletRefund(s, m, o, amount, 'Refund order #${o['number']}');
        }
        for (final r in rl) {
          final l = lines.firstWhere((x) => x['id'] == r['lineId']);
          l['refundedQty'] = (l['refundedQty'] as int) + (r['qty'] as int);
          _restore(p, l, r['qty'] as int, actor);
        }
        (o['refunds'] as List).add({
          'id': b['id'], 'creditNoteNo': _next(p, 'CREDIT_NOTE'), 'method': method, 'amount': amount, 'reason': b['reason'],
          'staffName': actor['name'], 'at': _now(), 'sessionId': sessionId, 'creditCode': creditCode,
        });
        o['refunded'] = (o['refunded'] as int) + amount;
        if (o['eReceipt'] != null) _etaIssue(s, o, 'RETURN', 'R${(o['refunds'] as List).last['creditNoteNo']}', amount);
        _audit(p, actor, 'REFUND', 'order', id, {'amount': amount, 'method': method, 'reason': b['reason'], 'approvedBy': approver['name']});
        return view();
      case 'accept':
        if (o['status'] != 'SUBMITTED') throw _Err(409, 'order_not_waiting', 'This order is ${(o['status'] as String).toLowerCase()}');
        o['status'] = 'OPEN';
        o['staffName'] = actor['name'];
        o['acceptBy'] = null;
        _audit(p, actor, 'ONLINE_ORDER_ACCEPTED', 'order', id, {'number': o['number']});
        _finalize(s, p, o, actor);
        return view();
      case 'reject':
        if (o['status'] != 'SUBMITTED') throw _Err(409, 'order_not_waiting', 'This order is ${(o['status'] as String).toLowerCase()}');
        _closeWithRefund(s, m, p, o, 'REJECTED', (b['reason'] as String?)?.trim().isNotEmpty == true ? b['reason'] as String : 'Rejected by the shop');
        _audit(p, actor, 'ONLINE_ORDER_REJECTED', 'order', id, {'reason': b['reason']});
        return view();
    }
    return _notFound;
  }

  void _cancelIntents(Map<String, dynamic> s, String orderId) {
    for (final i in (s['intents'] as Map).values.cast<Map<String, dynamic>>()) {
      if (i['orderId'] == orderId && i['status'] == 'OPEN') i['status'] = 'CANCELLED';
    }
  }

  void _finalize(Map<String, dynamic> s, Map<String, dynamic> p, Map<String, dynamic> o, Map<String, dynamic>? actor) {
    if ((o['paid'] as int) < (o['total'] as int) || !['DRAFT', 'OPEN'].contains(o['status'])) return;
    final lines = (o['lines'] as List).cast<Map<String, dynamic>>();
    final pending = [for (final l in lines) if (l['voided'] != true && (l['qty'] as int) > (l['sentQty'] as int)) (l, (l['qty'] as int) - (l['sentQty'] as int))];
    _ticket(s, p, o, pending);
    for (final l in lines) {
      if (l['voided'] != true) l['sentQty'] = l['qty'];
    }
    final session = o['sessionId'] == null ? null : _list(p, 'sessions').where((x) => x['id'] == o['sessionId']).firstOrNull;
    o.addAll({'status': 'PAID', 'receiptNo': _next(p, 'RECEIPT'), 'paidAt': _now(),
      'businessDate': session?['businessDate'] ?? _businessDate(p['settings'] as Map<String, dynamic>)});
    _consume(p, o, actor);
    _etaIssue(s, o, 'SALE', '${o['receiptNo']}', o['total'] as int);
    _audit(p, actor, 'ORDER_PAID', 'order', o['id'] as String, {'receipt': o['receiptNo'], 'total': o['total']});
    _notice(s, o['merchantId'] as String, 'tables', {'orderId': o['id']});
  }

  /// Money back to the customer's SWNTQ balance, taken from the merchant's pending balance (fee returned in proportion).
  void _walletRefund(Map<String, dynamic> s, Map<String, dynamic> m, Map<String, dynamic> o, int amount, String description) {
    final payment = (o['payments'] as List).cast<Map>().where((x) => x['method'] == 'SWNTQ').lastOrNull;
    final payerId = o['customerId'] as String? ?? payment?['payerId'] as String?;
    if (payerId == null) return;
    final u = (s['users'] as Map)[payerId] as Map<String, dynamic>;
    final fee = DemoBackend.merchantFee(amount);
    final merchant = (s['merchants'] as Map)[m['id']] as Map<String, dynamic>;
    merchant['pending'] = (merchant['pending'] as int) - (amount - fee);
    final link = (s['links'] as Map)[payerId] as Map?;
    if (!storedValue && link != null) {
      // No SWNTQ balance: the money goes back to the customer's Egypt Post account.
      final acc = (s['epAccounts'] as Map)[link['accountRef']] as Map;
      acc['balance'] = (acc['balance'] as int) + amount;
      final ep = s['egyptPost'] as Map;
      ep['swntqAccount'] = (ep['swntqAccount'] as int) - amount;
    } else {
      u['balance'] = (u['balance'] as int) + amount;
    }
    final paymentId = payment?['paymentId'];
    if (paymentId != null) ((s['refunds'] ??= <dynamic>[]) as List).add({'paymentId': paymentId, 'amount': amount, 'at': _now()});
    _line(s, payerId, {'type': 'REFUND', 'side': 'CREDIT', 'amount': amount, 'at': _now(), 'description': '${m['name']}: $description'});
  }

  void _closeWithRefund(Map<String, dynamic> s, Map<String, dynamic> m, Map<String, dynamic> p, Map<String, dynamic> o, String status, String reason) {
    o['status'] = status;
    o['acceptBy'] = null;
    final paid = (o['payments'] as List).cast<Map>().where((x) => x['method'] == 'SWNTQ').fold<int>(0, (a, x) => a + (x['amount'] as int));
    if (paid > 0) {
      _walletRefund(s, m, o, paid, reason);
      (o['refunds'] as List).add({'id': _id(s, 'r'), 'creditNoteNo': _next(p, 'CREDIT_NOTE'), 'method': 'SWNTQ', 'amount': paid, 'reason': reason,
        'staffName': null, 'at': _now()});
      o['refunded'] = (o['refunded'] as int) + paid;
    }
    _notice(s, m['id'] as String, 'order_cancelled', {'orderId': o['id'], 'number': o['number']});
  }

  /// Called from the payment flow when a payment request that belongs to an order is paid.
  void _onIntentPaid(Map<String, dynamic> s, Map<String, dynamic> intent, Map<String, dynamic> payer, String paymentId) {
    final orderId = intent['orderId'] as String?;
    if (orderId == null) return;
    final p = _pos(s, intent['merchantId'] as String);
    final o = (p['orders'] as Map)[orderId] as Map<String, dynamic>?;
    if (o == null) return;
    final online = o['channel'] == 'ONLINE';
    if ((online && o['status'] != 'PLACED') || (!online && !['DRAFT', 'OPEN'].contains(o['status']))) {
      throw _Err(409, 'order_closed', 'This order is ${(o['status'] as String).toLowerCase()} and cannot be paid');
    }
    final amount = intent['amount'] as int;
    (o['payments'] as List).add({
      'id': _id(s, 'pp'), 'method': 'SWNTQ', 'amount': amount, 'tendered': null, 'change': null, 'staffName': intent['staffName'],
      'at': _now(), 'sessionId': intent['sessionId'], 'payerId': payer['id'], 'paymentId': paymentId,
    });
    o['paid'] = (o['paid'] as int) + amount;
    o['sessionId'] ??= intent['sessionId'];
    o['customerId'] ??= payer['id'];
    _audit(p, null, 'PAYMENT_SWNTQ', 'order', orderId, {'amount': amount, 'payer': payer['fullName']});
    if (online) {
      final minutes = (p['settings'] as Map)['acceptMinutes'] as int? ?? 5;
      o['status'] = 'SUBMITTED';
      o['acceptBy'] = DateTime.now().toUtc().add(Duration(minutes: minutes)).toIso8601String();
      _notice(s, intent['merchantId'] as String, 'order_submitted', {'orderId': orderId, 'number': o['number'], 'total': o['total']});
    } else {
      _finalize(s, p, o, null);
    }
  }

  // ------------------------------------------------------------------ sessions

  int _expected(Map<String, dynamic> p, Map<String, dynamic> x) {
    final orders = (p['orders'] as Map).values.cast<Map<String, dynamic>>();
    final cash = orders.expand((o) => (o['payments'] as List).cast<Map>()).where((e) => e['sessionId'] == x['id'] && e['method'] == 'CASH')
        .fold<int>(0, (a, e) => a + (e['amount'] as int));
    final refunds = orders.expand((o) => (o['refunds'] as List).cast<Map>()).where((e) => e['sessionId'] == x['id'] && e['method'] == 'CASH')
        .fold<int>(0, (a, e) => a + (e['amount'] as int));
    final moves = _list(p, 'moves').where((e) => e['sessionId'] == x['id'])
        .fold<int>(0, (a, e) => a + (e['kind'] == 'IN' ? e['amount'] as int : -(e['amount'] as int)));
    return (x['openingCash'] as int) + cash - refunds + moves;
  }

  Map<String, dynamic>? _sessionView(Map<String, dynamic> p, Map<String, dynamic>? x) {
    if (x == null) return null;
    final e = x['expectedCash'] as int?, c = x['countedCash'] as int?;
    return {...x, 'difference': e != null && c != null ? c - e : null};
  }

  Map<String, dynamic> _report(Map<String, dynamic> p, Map<String, dynamic> x) {
    final orders = (p['orders'] as Map).values.cast<Map<String, dynamic>>().where((o) => o['sessionId'] == x['id']).toList();
    final paid = orders.where((o) => o['status'] == 'PAID').toList();
    int sumPay(String method) => orders.expand((o) => (o['payments'] as List).cast<Map>())
        .where((e) => e['sessionId'] == x['id'] && e['method'] == method).fold<int>(0, (a, e) => a + (e['amount'] as int));
    int sumRefund(String method) => orders.expand((o) => (o['refunds'] as List).cast<Map>())
        .where((e) => e['method'] == method && (method == 'SWNTQ' || e['sessionId'] == x['id'])).fold<int>(0, (a, e) => a + (e['amount'] as int));
    final moves = _list(p, 'moves').where((e) => e['sessionId'] == x['id']).toList();
    final top = <String, Map<String, dynamic>>{};
    for (final l in paid.expand((o) => (o['lines'] as List).cast<Map<String, dynamic>>()).where((l) => l['voided'] != true)) {
      final t = top[l['name'] as String] ??= {'name': l['name'], 'qty': 0, 'total': 0};
      t['qty'] = (t['qty'] as int) + (l['qty'] as int);
      t['total'] = (t['total'] as int) + (l['total'] as int);
    }
    int sum(String k) => paid.fold<int>(0, (a, o) => a + (o[k] as int));
    return {
      'session': _sessionView(p, x), 'kind': x['status'] == 'OPEN' ? 'X' : 'Z', 'orders': paid.length, 'gross': sum('subtotal'),
      'discounts': sum('discount'), 'serviceCharge': sum('serviceCharge'), 'tax': sum('tax'), 'cashSales': sumPay('CASH'),
      'swntqSales': sumPay('SWNTQ'), 'cashRefunds': sumRefund('CASH'), 'swntqRefunds': sumRefund('SWNTQ'),
      'cashIn': moves.where((e) => e['kind'] == 'IN').fold<int>(0, (a, e) => a + (e['amount'] as int)),
      'cashOut': moves.where((e) => e['kind'] == 'OUT').fold<int>(0, (a, e) => a + (e['amount'] as int)),
      'expectedCash': x['expectedCash'] ?? _expected(p, x), 'moves': moves,
      'topProducts': (top.values.toList()..sort((a, b) => (b['total'] as int).compareTo(a['total'] as int))).take(10).toList(),
      'voids': orders.expand((o) => (o['lines'] as List).cast<Map>()).where((l) => l['voided'] == true).length,
      'creditSales': sumPay('CREDIT'),
      'creditRefunds': orders.expand((o) => (o['refunds'] as List).cast<Map>()).where((e) => e['method'] == 'CREDIT').fold<int>(0, (a, e) => a + (e['amount'] as int)),
    };
  }

  Map<String, dynamic> _sales(Map<String, dynamic> p, String from, String to) {
    final paid = (p['orders'] as Map).values.cast<Map<String, dynamic>>().where((o) =>
        o['status'] == 'PAID' && (o['businessDate'] as String).compareTo(from) >= 0 && (o['businessDate'] as String).compareTo(to) <= 0).toList();
    int sum(String k) => paid.fold<int>(0, (a, o) => a + (o[k] as int));
    Map<String, Map<String, dynamic>> group(Iterable<(String, int, int)> rows, String k) {
      final out = <String, Map<String, dynamic>>{};
      for (final (key, n, total) in rows) {
        final g = out[key] ??= {k: key, 'count': 0, 'total': 0};
        g['count'] = (g['count'] as int) + n;
        g['total'] = (g['total'] as int) + total;
      }
      return out;
    }

    final byDay = group(paid.map((o) => (o['businessDate'] as String, 1, o['total'] as int)), 'date');
    final byMethod = group(paid.expand((o) => (o['payments'] as List).cast<Map>()).map((e) => (e['method'] as String, 1, e['amount'] as int)), 'method');
    final byProduct = group(paid.expand((o) => (o['lines'] as List).cast<Map>()).where((l) => l['voided'] != true)
        .map((l) => (l['name'] as String, l['qty'] as int, l['total'] as int)), 'name');
    final byStaff = group(paid.map((o) => (o['staffName'] as String? ?? 'Online', 1, o['total'] as int)), 'name');
    final byChannel = group(paid.map((o) => ('${o['channel']}·${o['service']}', 1, o['total'] as int)), 'channel');
    List<Map<String, dynamic>> sorted(Map<String, Map<String, dynamic>> m, {bool byKey = false}) =>
        m.values.toList()..sort((a, b) => byKey ? (a.values.first as String).compareTo(b.values.first as String) : (b['total'] as int).compareTo(a['total'] as int));
    return {
      'from': from, 'to': to,
      'totals': {'orders': paid.length, 'subtotal': sum('subtotal'), 'discounts': sum('discount'), 'serviceCharge': sum('serviceCharge'),
        'tax': sum('tax'), 'total': sum('total'), 'refunded': sum('refunded'), 'net': sum('total') - sum('refunded')},
      'byDay': [for (final d in sorted(byDay, byKey: true)) {'date': d['date'], 'orders': d['count'], 'total': d['total']}],
      'byMethod': [for (final d in sorted(byMethod)) {'method': d['method'], 'count': d['count'], 'amount': d['total']}],
      'byProduct': [for (final d in sorted(byProduct).take(50)) {'name': d['name'], 'qty': d['count'], 'total': d['total']}],
      'byStaff': [for (final d in sorted(byStaff)) {'name': d['name'], 'orders': d['count'], 'total': d['total']}],
      'byChannel': [
        for (final d in sorted(byChannel))
          {'channel': (d['channel'] as String).split('·')[0], 'service': (d['channel'] as String).split('·')[1], 'orders': d['count'], 'total': d['total']},
      ],
    };
  }

  // ------------------------------------------------------------------ customer app

  Future<Object?> _shopRoute(String method, String path, Map<String, String> q, Map<String, dynamic>? b, Map<String, dynamic> s, Map<String, dynamic> u) async {
    final merchants = (s['merchants'] as Map).values.cast<Map<String, dynamic>>();
    bool isOpen(Map<String, dynamic> settings) => _isOpen(settings);
    if (method == 'GET' && path == '/v1/shops') {
      return [
        for (final m in merchants)
          if ((_pos(s, m['id'] as String)['settings'] as Map)['onlineOrdering'] == true)
            {'id': m['id'], 'name': m['name'], 'category': (_pos(s, m['id'] as String)['settings'] as Map)['businessType'], 'code': m['staticQrCode'],
              'open': isOpen((_pos(s, m['id'] as String)['settings'] as Map).cast()),
              'booking': (_pos(s, m['id'] as String)['settings'] as Map)['useAppointments'] == true},
      ];
    }
    if (method == 'POST' && path == '/v1/shops/table') {
      final code = (b!['qr'] as String).trim();
      for (final m in merchants) {
        final t = _list(_pos(s, m['id'] as String), 'tables').where((t) => t['qr'] == code && t['active'] == true).firstOrNull;
        if (t != null) return {'shopCode': m['staticQrCode'], 'shopName': m['name'], 'tableName': t['name'], 'tableQr': t['qr']};
      }
      throw _Err(404, 'not_found', 'Table not found');
    }
    final shop = RegExp(r'^/v1/shops/([^/]+)$').firstMatch(path);
    if (method == 'GET' && shop != null) {
      final m = _merchantByCode(s, shop.group(1)!) ?? (throw _Err(404, 'not_found', 'Shop not found'));
      final p = _pos(s, m['id'] as String);
      final st = (p['settings'] as Map).cast<String, dynamic>();
      if (st['onlineOrdering'] != true) throw _Err(404, 'not_found', 'Shop not found');
      return {'id': m['id'], 'name': m['name'], 'category': st['businessType'], 'code': m['staticQrCode'], 'open': isOpen(st),
        'booking': st['useAppointments'] == true, 'slotMinutes': st['slotMinutes'], 'useTables': st['useTables'],
        'openingHours': st['openingHours'], 'pricesIncludeTax': st['pricesIncludeTax'], 'taxBps': st['taxBps'], 'serviceBps': st['serviceBps'],
        'menu': _menu(p, onlineOnly: true)};
    }
    final slots = RegExp(r'^/v1/shops/([^/]+)/slots$').firstMatch(path);
    if (method == 'GET' && slots != null) {
      final m = _merchantByCode(s, slots.group(1)!) ?? (throw _Err(404, 'not_found', 'Shop not found'));
      return _slots(_pos(s, m['id'] as String), q['productId']!, q['date']!, q['staffId']);
    }
    Iterable<(Map<String, dynamic>, Map<String, dynamic>)> myBookings() sync* {
      for (final m in merchants) {
        final p = _pos(s, m['id'] as String);
        for (final a in _list(p, 'appointments')) {
          if (a['customerId'] == u['id']) yield (p, a);
        }
      }
    }
    if (method == 'GET' && path == '/v1/bookings') {
      final all = myBookings().toList()..sort((a, b) => (b.$2['startsAt'] as String).compareTo(a.$2['startsAt'] as String));
      return [for (final (p, a) in all) _apptView(s, p, a)];
    }
    if (method == 'POST' && path == '/v1/bookings') {
      final id = b!['id'] as String;
      for (final (p, a) in myBookings()) {
        if (a['id'] == id) return _apptView(s, p, a);
      }
      final m = _merchantByCode(s, b['merchantCode'] as String? ?? '') ?? (throw _Err(404, 'not_found', 'Shop not found'));
      final p = _pos(s, m['id'] as String);
      final st = (p['settings'] as Map).cast<String, dynamic>();
      if (st['onlineOrdering'] != true || st['useAppointments'] != true) throw _Err(422, 'booking_off', 'This shop does not take bookings in the app');
      final startsAt = DateTime.parse(b['startsAt'] as String).toUtc().toIso8601String();
      final date = _cairo(startsAt).toIso8601String().substring(0, 10);
      final free = _slots(p, b['productId'] as String, date, b['staffId'] as String?)
          .where((x) => DateTime.parse(x['startsAt'] as String).isAtSameMomentAs(DateTime.parse(startsAt))).firstOrNull;
      if (free == null) throw _Err(409, 'slot_taken', 'That time is no longer free. Choose another');
      final staffId = b['staffId'] as String? ?? ((free['staff'] as List).first as Map)['id'] as String;
      final a = _book(s, p, id, staffId, b['productId'] as String, startsAt, u['id'] as String, u['fullName'] as String?, u['phone'] as String?,
          'ONLINE', b['note'] as String?);
      _audit(p, null, 'APPOINTMENT_BOOKED', 'appointment', id, {'channel': 'ONLINE'});
      _notice(s, m['id'] as String, 'appointments', {'appointmentId': id});
      _save(s);
      return _apptView(s, p, a);
    }
    final bk = RegExp(r'^/v1/bookings/([^/]+)/cancel$').firstMatch(path);
    if (method == 'POST' && bk != null) {
      final found = myBookings().where((e) => e.$2['id'] == bk.group(1)).firstOrNull ?? (throw _Err(404, 'not_found', 'Booking not found'));
      final (p, a) = found;
      if (a['status'] != 'BOOKED') throw _Err(409, 'appointment_closed', 'This booking is ${(a['status'] as String).toLowerCase()}');
      a['status'] = 'CANCELLED';
      _audit(p, null, 'APPOINTMENT_CANCELLED', 'appointment', a['id'] as String, {'by': 'customer'});
      _notice(s, a['merchantId'] as String, 'appointments', {'appointmentId': a['id']});
      _save(s);
      return _apptView(s, p, a);
    }
    Iterable<(Map<String, dynamic>, Map<String, dynamic>)> mine() sync* {
      for (final m in merchants) {
        final p = _pos(s, m['id'] as String);
        for (final o in (p['orders'] as Map).values.cast<Map<String, dynamic>>()) {
          if (o['customerId'] == u['id'] && o['channel'] == 'ONLINE') yield (p, o);
        }
      }
    }
    if (method == 'GET' && path == '/v1/orders') {
      final all = mine().toList()..sort((a, b) => (b.$2['createdAt'] as String).compareTo(a.$2['createdAt'] as String));
      return [for (final (p, o) in all) _orderView(s, p, o)];
    }
    if (method == 'POST' && path == '/v1/orders') {
      final id = b!['id'] as String;
      for (final (p, o) in mine()) {
        if (o['id'] == id) return _orderView(s, p, o);
      }
      Map<String, dynamic>? m;
      String? tableId;
      if (b['tableQr'] != null) {
        for (final mm in merchants) {
          final t = _list(_pos(s, mm['id'] as String), 'tables').where((t) => t['qr'] == b['tableQr'] && t['active'] == true).firstOrNull;
          if (t != null) {
            m = mm;
            tableId = t['id'] as String;
          }
        }
        if (m == null) throw _Err(404, 'not_found', 'Table not found');
      } else {
        m = _merchantByCode(s, b['merchantCode'] as String? ?? '') ?? (throw _Err(404, 'not_found', 'Shop not found'));
      }
      final p = _pos(s, m['id'] as String);
      final st = (p['settings'] as Map).cast<String, dynamic>();
      if (st['onlineOrdering'] != true) throw _Err(422, 'ordering_off', 'This shop does not take orders in the app');
      if (!isOpen(st)) throw _Err(422, 'shop_closed', 'This shop is closed now');
      final lines = (b['lines'] as List? ?? []).cast<Map<String, dynamic>>();
      if (lines.isEmpty) throw _Err(400, 'order_empty', 'Add items first');
      final o = _newOrder(s, p, id, m['id'] as String, 'ONLINE', tableId != null ? 'DINE_IN' : 'TAKEAWAY')
        ..addAll({'status': 'PLACED', 'tableId': tableId, 'customerId': u['id'], 'customerName': u['fullName'], 'note': b['note']});
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        final pr = _list(p, 'products').where((x) => x['id'] == l['productId'] && x['online'] == true && x['archived'] != true).firstOrNull ??
            (throw _Err(404, 'not_found', 'Product not found'));
        if (pr['available'] != true) throw _Err(422, 'product_unavailable', '${pr['name']} is sold out');
        if (pr['needsPrescription'] == true) throw _Err(422, 'prescription_required', '${pr['name']} needs a prescription: buy it at the pharmacy');
        if (pr['kind'] == 'SERVICE' && st['useAppointments'] == true) throw _Err(422, 'book_instead', 'Book ${pr['name']} instead');
        final qty = l['qty'] as int;
        _checkQty(pr, qty, true);
        final price = _price(pr, l['options'] as List? ?? []);
        _checkStock(p, pr, price.key, qty * price.units, id);
        final unit = pr['unit'] as String? ?? 'EACH';
        (o['lines'] as List).add({
          'id': _id(s, 'l'), 'productId': pr['id'], 'name': price.label, 'qty': qty, 'unitPrice': price.unit, 'options': price.snapshot,
          'note': l['note'], 'discountBps': 0, 'total': PosPricing.lineTotal(price.unit, qty, 0, unit), 'sentQty': 0, 'refundedQty': 0,
          'station': pr['station'], 'voided': false, 'sort': i, 'unit': unit, 'stockKey': price.key, 'stockUnits': price.units,
        });
      }
      _recompute(p, o);
      final intentId = _id(s, 'i');
      (s['intents'] as Map)[intentId] = {
        'id': intentId, 'merchantId': m['id'], 'amount': o['total'], 'note': 'Order #${o['number']}', 'status': 'OPEN',
        'qr': 'swntq://pay/i/$intentId', 'orderId': id, 'expiresAt': DateTime.now().toUtc().add(const Duration(minutes: 15)).toIso8601String(),
      };
      o['intentId'] = intentId;
      (p['orders'] as Map)[id] = o;
      _audit(p, null, 'ONLINE_ORDER_PLACED', 'order', id, {'number': o['number'], 'total': o['total']});
      _save(s);
      return _orderView(s, p, o);
    }
    final one = RegExp(r'^/v1/orders/([^/]+)(/cancel)?$').firstMatch(path);
    if (one != null) {
      final found = mine().where((e) => e.$2['id'] == one.group(1)).firstOrNull ?? (throw _Err(404, 'not_found', 'Order not found'));
      final (p, o) = found;
      if (one.group(2) != null && method == 'POST') {
        final m = (s['merchants'] as Map)[o['merchantId']] as Map<String, dynamic>;
        switch (o['status']) {
          case 'PLACED':
            o['status'] = 'CANCELLED';
            _cancelIntents(s, o['id'] as String);
          case 'SUBMITTED':
            _closeWithRefund(s, m, p, o, 'CANCELLED', 'Cancelled by the customer');
          default:
            throw _Err(409, 'order_in_progress', 'The shop has already accepted this order');
        }
        _audit(p, null, 'ONLINE_ORDER_CANCELLED', 'order', o['id'] as String, {'by': 'customer'});
        _save(s);
      }
      return _orderView(s, p, o);
    }
    return _notFound;
  }

  bool _isOpen(Map<String, dynamic> st) {
    if (st['onlineOrdering'] != true) return false;
    final cairo = DateTime.now().toUtc().add(const Duration(hours: 2)); // Cairo; close enough for the demo
    final hours = (st['openingHours'] as Map? ?? {}).cast<String, dynamic>();
    int mins(String hhmm) => int.parse(hhmm.substring(0, 2)) * 60 + int.parse(hhmm.substring(3, 5));
    final now = cairo.hour * 60 + cairo.minute;
    bool check(int weekday, bool previous) {
      final h = (hours['$weekday'] as List?)?.cast<String>();
      if (h == null || h.length != 2) return false;
      final open = mins(h[0]), close = mins(h[1]);
      final overnight = close <= open;
      if (previous) return overnight && now < close;
      return overnight ? now >= open : now >= open && now < close;
    }

    return check(cairo.weekday, false) || check(cairo.weekday == 1 ? 7 : cairo.weekday - 1, true);
  }

  /// Online orders the shop did not accept in time are expired and refunded (the backend runs this every 30 s).
  void _expireOnline(Map<String, dynamic> s) {
    var changed = false;
    final now = DateTime.now();
    for (final m in (s['merchants'] as Map).values.cast<Map<String, dynamic>>()) {
      final p = _pos(s, m['id'] as String);
      for (final o in (p['orders'] as Map).values.cast<Map<String, dynamic>>()) {
        if (o['status'] == 'SUBMITTED' && o['acceptBy'] != null && DateTime.parse(o['acceptBy'] as String).isBefore(now)) {
          _closeWithRefund(s, m, p, o, 'EXPIRED', 'The shop did not accept in time');
          _audit(p, null, 'ONLINE_ORDER_EXPIRED', 'order', o['id'] as String);
          changed = true;
        }
      }
    }
    if (changed) _save(s);
  }
}
