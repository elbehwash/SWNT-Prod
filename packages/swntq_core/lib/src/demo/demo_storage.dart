import 'dart:async';

/// Where the demo backend keeps its state. In the browser this is localStorage, shared by the customer
/// and merchant apps when they run side by side on one page; in tests it is memory.
abstract class DemoStorage {
  String? read();
  void write(String value);

  /// Fires when another app on the same page changed the state.
  Stream<void> get changes;
}

class MemoryDemoStorage implements DemoStorage {
  String? _value;
  final _changes = StreamController<void>.broadcast();
  @override
  String? read() => _value;
  @override
  void write(String value) => _value = value;
  @override
  Stream<void> get changes => _changes.stream;
}
