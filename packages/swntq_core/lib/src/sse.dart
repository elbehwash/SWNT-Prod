import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'api.dart';

class ServerEvent {
  ServerEvent(this.name, this.data);
  final String name;
  final String data;
  Map<String, dynamic> get json => jsonDecode(data) as Map<String, dynamic>;
}

/// Listens to a Server-Sent Events stream (the merchant's live payments) and reconnects on drops.
class EventStream {
  EventStream(this.api, this.path);
  final ApiClient api;
  final String path;
  final _controller = StreamController<ServerEvent>.broadcast();
  bool _closed = false;
  http.Client? _client;

  Stream<ServerEvent> get events => _controller.stream;

  void start() {
    final demo = api.demoBackend;
    if (demo != null) {
      api.get('/v1/me').then((_) {
        demo.merchantEvents(api.accessToken ?? '').listen((e) {
          if (!_closed) _controller.add(ServerEvent(e['event'] as String, jsonEncode(e)));
        });
      });
      return;
    }
    _loop();
  }

  Future<void> _loop() async {
    var backoff = 1;
    while (!_closed) {
      try {
        // Refresh the access token first if needed: a cheap authenticated call.
        await api.get('/v1/me');
        _client = http.Client();
        final req = http.Request('GET', api.uri(path))
          ..headers.addAll({...api.authHeaders(), 'Accept': 'text/event-stream'});
        final res = await _client!.send(req);
        if (res.statusCode != 200) throw Exception('stream ${res.statusCode}');
        backoff = 1;
        var name = 'message';
        final data = StringBuffer();
        await for (final line in res.stream.transform(utf8.decoder).transform(const LineSplitter())) {
          if (line.isEmpty) {
            if (data.isNotEmpty) _controller.add(ServerEvent(name, data.toString()));
            name = 'message';
            data.clear();
          } else if (line.startsWith('event:')) {
            name = line.substring(6).trim();
          } else if (line.startsWith('data:')) {
            if (data.isNotEmpty) data.write('\n');
            data.write(line.substring(5).trim());
          }
        }
      } catch (_) {
        // fall through to reconnect
      } finally {
        _client?.close();
      }
      if (_closed) break;
      await Future<void>.delayed(Duration(seconds: backoff));
      backoff = (backoff * 2).clamp(1, 30);
    }
  }

  void close() {
    _closed = true;
    _client?.close();
    _controller.close();
  }
}
