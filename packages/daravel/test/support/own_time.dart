import 'dart:ffi';
import 'dart:io';
import 'dart:math';

/// Measures how long the work of this isolate takes, without the time in
/// which a busy machine lets something else run: the processor time of the
/// thread it runs on, where the system tells it (Linux, macOS and Windows).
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

  static final _CpuClock? _clock = Platform.isWindows
      ? _CpuClock.windows()
      : _CpuClock.open(linux: 3, macOS: 16);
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

/// A processor clock of the system.
final class _CpuClock {
  _CpuClock._(this.micros, this.thread);

  /// `clock_gettime` of the C library, for one of its processor clocks:
  /// `CLOCK_THREAD_CPUTIME_ID` or `CLOCK_PROCESS_CPUTIME_ID`, with the number
  /// the system gives it; null where there is none.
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
          ? _CpuClock._(() {
              gettime(id, time);
              return time.ref.seconds * 1000000 + time.ref.nanoseconds ~/ 1000;
            }, self)
          : null;
    } on ArgumentError {
      return null; // No such symbol.
    }
  }

  /// `QueryThreadCycleTime` of Windows, for the thread that asks. It counts
  /// the cycles of a clock that goes on at one rate, whatever that of the
  /// processor is.
  static _CpuClock? windows() {
    try {
      final library = DynamicLibrary.open('kernel32.dll');
      final query = library
          .lookupFunction<
            Int32 Function(IntPtr, Pointer<Uint64>),
            int Function(int, Pointer<Uint64>)
          >('QueryThreadCycleTime', isLeaf: true);
      final self = library.lookupFunction<Uint32 Function(), int Function()>(
        'GetCurrentThreadId',
        isLeaf: true,
      );
      final allocate = library
          .lookupFunction<
            Pointer<Uint64> Function(Uint32, Size),
            Pointer<Uint64> Function(int, int)
          >('LocalAlloc');
      // Kept for the life of the isolate.
      final time = allocate(0, sizeOf<Uint64>());
      int cycles() {
        query(-2, time); // What GetCurrentThread() returns.
        return time.value;
      }

      // The cycles in a microsecond: the most in any of some spans in which
      // this thread did nothing else, as a busy machine takes time from the
      // others. The clock runs before and after: it never counts too little.
      final clock = Stopwatch()..start();
      var rate = 0.0;
      for (var i = 0; i < 20; i++) {
        clock.reset();
        final began = cycles();
        while (clock.elapsedMicroseconds < 200) {}
        final used = cycles() - began;
        rate = max(rate, used / clock.elapsedMicroseconds);
      }
      return rate > 0 ? _CpuClock._(() => cycles() ~/ rate, self) : null;
    } on ArgumentError {
      return null; // No such symbol.
    }
  }

  /// What it says, in microseconds.
  final int Function() micros;

  /// Which thread this is.
  final int Function() thread;
}
