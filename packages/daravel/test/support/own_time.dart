import 'dart:ffi';
import 'dart:io';

/// Measures how long the work of this isolate takes, without the time in
/// which a busy machine lets something else run: the processor time of the
/// thread it runs on, where the system tells it (Linux and macOS).
///
/// Elsewhere, and for work that ended in another thread than it began in,
/// it is the time on the clock. Not for work that waits: what an isolate
/// does after a wait may run in another thread, which is not counted when
/// the last of it is back in the first.
final class OwnTime {
  /// Starts to measure.
  OwnTime() : _thread = _clock?.thread(), _began = _clock?.micros() ?? 0 {
    _watch.start();
  }

  /// Whether this system tells the processor time of a thread.
  static bool get isProcessorTime => _clock != null;

  /// The processor time this process has used, all its threads together, in
  /// microseconds; null where the system does not tell it as Linux and
  /// macOS do.
  static int? processMicroseconds() => _process?.micros();

  static final _CpuClock? _clock = _CpuClock.open(linux: 3, macOS: 16);
  static final _CpuClock? _process = _CpuClock.open(linux: 2, macOS: 12);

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

/// `clock_gettime` of the C library, for one of its processor clocks:
/// `CLOCK_THREAD_CPUTIME_ID` or `CLOCK_PROCESS_CPUTIME_ID`.
final class _CpuClock {
  _CpuClock._(this._id, this._time, this._gettime, this.thread);

  /// The clock with the number the system gives it; null where there is
  /// none.
  static _CpuClock? open({required int linux, required int macOS}) {
    final id = Platform.isLinux
        ? linux
        : Platform.isMacOS
        ? macOS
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
          ? _CpuClock._(id, time, gettime, self)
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
