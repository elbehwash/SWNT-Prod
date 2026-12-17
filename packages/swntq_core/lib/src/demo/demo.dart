import '../device_keys.dart';
import 'demo_backend.dart';
import 'demo_storage_io.dart' if (dart.library.js_interop) 'demo_storage_web.dart' as platform;

export 'demo_backend.dart';
export 'demo_storage.dart';

/// The in-app backend and storage used when the apps are built with --dart-define=DEMO=true.
class Demo {
  static DemoBackend? _backend;
  static DemoBackend get backend => _backend ??= DemoBackend(platform.platformDemoStorage('swntq.demo.state'));

  static SecretStore secrets(String app) => _Secrets(platform.BrowserSecretStore('swntq.demo.$app'));
}

class _Secrets implements SecretStore {
  _Secrets(this._s);
  final platform.BrowserSecretStore _s;
  @override
  Future<String?> read(String key) => _s.read(key);
  @override
  Future<void> write(String key, String value) => _s.write(key, value);
  @override
  Future<void> delete(String key) => _s.delete(key);
}
