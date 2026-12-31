import 'dart:io';

/// The stderr of a process that has closed it: to write there throws, as it
/// does with that of `dart:io` after `close()`, and during its `flush()`.
final class WithoutStderr extends IOOverrides {
  @override
  Stdout get stderr => _Closed();
}

final class _Closed implements Stdout {
  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw StateError('StreamSink is closed');
}
