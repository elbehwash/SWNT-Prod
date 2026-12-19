import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'demo_storage.dart';

/// On a phone the demo keeps its state in a file in the app's own folder, so it survives closing the app.
/// Elsewhere (tests) it is memory.
bool get _onPhone => Platform.isAndroid || Platform.isIOS;

File _file(String name) => File('${Directory.systemTemp.path}/$name.json');

DemoStorage platformDemoStorage(String key) => _onPhone ? _FileDemoStorage(_file(key)) : MemoryDemoStorage();

class _FileDemoStorage implements DemoStorage {
  _FileDemoStorage(this.file);
  final File file;
  final _changes = StreamController<void>.broadcast();
  @override
  String? read() {
    try {
      return file.existsSync() ? file.readAsStringSync() : null;
    } catch (_) {
      return null;
    }
  }

  @override
  void write(String value) {
    try {
      final tmp = File('${file.path}.tmp')..writeAsStringSync(value, flush: true);
      tmp.renameSync(file.path);
    } catch (_) {}
  }

  @override
  Stream<void> get changes => _changes.stream;
}

class BrowserSecretStore {
  BrowserSecretStore(this.prefix);
  final String prefix;
  late final Map<String, String> _m = _load();
  File get _f => _file(prefix);

  Map<String, String> _load() {
    if (!_onPhone) return {};
    try {
      return _f.existsSync() ? (jsonDecode(_f.readAsStringSync()) as Map).cast<String, String>() : {};
    } catch (_) {
      return {};
    }
  }

  void _save() {
    if (_onPhone) _f.writeAsStringSync(jsonEncode(_m), flush: true);
  }

  Future<String?> read(String key) async => _m['$prefix.$key'];
  Future<void> write(String key, String value) async {
    _m['$prefix.$key'] = value;
    _save();
  }

  Future<void> delete(String key) async {
    _m.remove('$prefix.$key');
    _save();
  }
}
