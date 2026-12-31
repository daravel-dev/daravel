import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

/// The time since it was made, on a clock that nothing steers.
///
/// A [Stopwatch] reads `CLOCK_MONOTONIC`, which is never set but whose speed
/// a time service changes while it corrects the clock. In one virtual
/// machine it ran 3.2% slow for hours, and a server on one core seemed to
/// use 1.04 of it and to answer that much more. `CLOCK_MONOTONIC_RAW` is
/// the hardware's own count.
final class RawClock {
  RawClock() : _start = _now();

  final int _start;

  int get elapsedMicroseconds => _now() - _start;

  static final Stopwatch _watch = Stopwatch()..start();

  /// A `struct timespec`: seconds and nanoseconds.
  static final Int64List _time = Int64List(2);

  static int _now() {
    if (!Platform.isLinux) {
      return _watch.elapsedMicroseconds;
    }
    _clockGettime(_monotonicRaw, _time.address);
    return _time[0] * 1000000 + _time[1] ~/ 1000;
  }
}

const _monotonicRaw = 4;

@Native<Int32 Function(Int32, Pointer<Int64>)>(
  symbol: 'clock_gettime',
  isLeaf: true,
)
external int _clockGettime(int clock, Pointer<Int64> time);
