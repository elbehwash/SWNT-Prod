import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'demo_storage.dart';

/// localStorage, shared by every app opened from the same demo page.
class BrowserDemoStorage implements DemoStorage {
  BrowserDemoStorage(this.key) {
    web.window.addEventListener(
      'storage',
      ((web.StorageEvent e) {
        if (e.key == key || e.key == null) _changes.add(null);
      }).toJS,
    );
  }

  final String key;
  final _changes = StreamController<void>.broadcast();

  @override
  String? read() => web.window.localStorage.getItem(key);
  @override
  void write(String value) => web.window.localStorage.setItem(key, value);
  @override
  Stream<void> get changes => _changes.stream;
}

DemoStorage platformDemoStorage(String key) => BrowserDemoStorage(key);

/// Session and device key for the demo, kept per app so the two apps on one page do not share a sign-in.
class BrowserSecretStore {
  BrowserSecretStore(this.prefix);
  final String prefix;
  Future<String?> read(String key) async => web.window.localStorage.getItem('$prefix.$key');
  Future<void> write(String key, String value) async => web.window.localStorage.setItem('$prefix.$key', value);
  Future<void> delete(String key) async => web.window.localStorage.removeItem('$prefix.$key');
}
