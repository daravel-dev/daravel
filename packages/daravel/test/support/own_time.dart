import 'dart:ffi';
import 'dart:io';

/// Measures how long the work of this isolate takes, without the time in
/// which a busy machine lets something else run: the processor time of the
/// thread it runs on, where the system tells it (Linux and macOS).
///
/// Elsewhere, and for work that went on in another thread than it began
/// in, it is the time on the clock.
final class OwnTime {
  /// Starts to measure.
  OwnTime() : _thread = _clock?.thread(), _began = _clock?.micros() ?? 0 {
    _watch.start();
  }

  /// Whether this system tells the processor time of a thread.
  static bool get isProcessorTime => _clock != null;

  static final _ThreadClock? _clock = _ThreadClock.open();

  final Stopwatch _watch = Stopwatch();
  final int? _thread;
  final int _began;

  /// The microseconds since the start.
  int get elapsedMicroseconds {
    final clock = _clock;
    return clock != null && clock.thread() == _thread
        ? clock.micros() - _began
        : _watch.elapsedMicroseconds;
  }
}

/// `struct timespec` of a 64-bit system.
final class _Timespec extends Struct {
  @Int64()
  external int seconds;

  @Int64()
  external int nanoseconds;
}

/// `clock_gettime(CLOCK_THREAD_CPUTIME_ID)` of the C library.
final class _ThreadClock {
  _ThreadClock._(this._id, this._time, this._gettime, this.thread);

  /// Null where there is none.
  static _ThreadClock? open() {
    final id = Platform.isLinux
        ? 3
        : Platform.isMacOS
        ? 16
        : null;
    if (id == null || sizeOf<IntPtr>() != 8) {
      return null;
    }
    try {
      final library = DynamicLibrary.process();
      final allocate = library
          .lookupFunction<
            Pointer<_Timespec> Function(Size),
            Pointer<_Timespec> Function(int)
          >('malloc');
      final gettime = library
          .lookupFunction<
            Int32 Function(Int32, Pointer<_Timespec>),
            int Function(int, Pointer<_Timespec>)
          >('clock_gettime', isLeaf: true);
      final self = library.lookupFunction<IntPtr Function(), int Function()>(
        'pthread_self',
        isLeaf: true,
      );
      // Kept for the life of the isolate.
      final time = allocate(sizeOf<_Timespec>());
      return gettime(id, time) == 0
          ? _ThreadClock._(id, time, gettime, self)
          : null;
    } on ArgumentError {
      return null; // No such symbol.
    }
  }

  final int _id;
  final Pointer<_Timespec> _time;
  final int Function(int, Pointer<_Timespec>) _gettime;

  /// Which thread this is.
  final int Function() thread;

  int micros() {
    _gettime(_id, _time);
    return _time.ref.seconds * 1000000 + _time.ref.nanoseconds ~/ 1000;
  }
}
