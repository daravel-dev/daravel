import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// The stdout or stderr of this process where it is a file
/// (`server >> server.log`).
///
/// The first write that fails ends the sinks of `dart:io`; the non-blocking
/// ones close the output as well, for every isolate. Here what that write had
/// is lost, and the next one is written once the disk has room for it.
final class StdFile {
  StdFile._(this._descriptor);

  /// The stdout; null where it is something else, such as a pipe or a terminal,
  /// and on Windows.
  static final StdFile? out = _of(stdout, 1);

  /// The stderr, as [out].
  static final StdFile? err = _of(stderr, 2);

  static StdFile? _of(Stdout std, int descriptor) {
    try {
      return !Platform.isWindows && stdioType(std) == StdioType.file
          ? StdFile._(descriptor)
          : null;
    } on Object {
      return null; // Closed by who started this process.
    }
  }

  final int _descriptor;

  /// Whether what was written last ends inside a line.
  bool _isInLine = false;

  /// Runs since the last write that failed.
  final Stopwatch _sinceFailure = Stopwatch();
  bool _hasFailed = false;

  /// Writes [bytes] where the output is now, as `print` does, or throws a
  /// [FileSystemException]. At once: that is a copy to the memory of the system,
  /// as a rule. [tell] gets a line for the operator, once a minute at most.
  void write(List<int> bytes, {void Function(String line)? tell}) {
    final end = bytes.length + 1;
    final buffer = malloc<Uint8>(end);
    try {
      buffer.asTypedList(end)
        ..[0] = _newline
        ..setAll(1, bytes);
      // A line that was cut off would take the next one with it.
      var at = _hasFailed && _isInLine ? 0 : 1;
      while (at < end) {
        final written = _write(_descriptor, buffer + at, end - at);
        if (written <= 0) {
          _fail(tell);
        }
        at += written;
        _isInLine = buffer[at - 1] != _newline;
      }
      _hasFailed = false;
    } finally {
      malloc.free(buffer);
    }
  }

  Never _fail(void Function(String line)? tell) {
    final isNews =
        !_sinceFailure.isRunning ||
        _sinceFailure.elapsed > const Duration(minutes: 1);
    _hasFailed = true;
    _sinceFailure
      ..reset()
      ..start();
    if (isNews) {
      tell?.call(
        '[daravel] Cannot write to the file of stdout: is its disk full? '
        'Log lines are dropped until it can be written.',
      );
    }
    throw const FileSystemException('The output cannot be written');
  }

  /// Once nobody reads stderr any more, what is written there is gone: its
  /// number is that of `/dev/null` then.
  ///
  /// To be called in the turn in which a write of `stderr.nonBlocking` failed.
  /// `dart:io` closes stderr then, on another thread and maybe a moment later, so
  /// this waits for it. A number that is not free is never taken from who has it.
  static void discardStderr() {
    if (Platform.isWindows) {
      return;
    }
    final path = '/dev/null'.toNativeUtf8();
    final int nowhere;
    try {
      nowhere = _open(path, _readWrite, 0);
    } finally {
      malloc.free(path);
    }
    if (nowhere < 0 || nowhere == 2) {
      return;
    }
    final waited = Stopwatch()..start();
    while (true) {
      final number = _fcntl(nowhere, _duplicate, 2); // The first free from 2.
      if (number == 2) {
        break;
      }
      if (number >= 0) {
        _close(number);
      }
      if (waited.elapsedMilliseconds > 100) {
        break; // It was not closed, or another has it.
      }
      if (waited.elapsedMilliseconds > 2) {
        sleep(const Duration(milliseconds: 1));
      }
    }
    _close(nowhere);
  }

  // The same on Linux and macOS: O_RDWR and F_DUPFD.
  static const int _readWrite = 2;
  static const int _duplicate = 0;

  static final _open = DynamicLibrary.process()
      .lookupFunction<
        Int Function(Pointer<Utf8>, Int, VarArgs<(Int,)>),
        int Function(Pointer<Utf8>, int, int)
      >('open');

  static final _fcntl = DynamicLibrary.process()
      .lookupFunction<
        Int Function(Int, Int, VarArgs<(Int,)>),
        int Function(int, int, int)
      >('fcntl');

  static final _close = DynamicLibrary.process()
      .lookupFunction<Int Function(Int), int Function(int)>('close');

  static const int _newline = 0x0a;

  static final _write = DynamicLibrary.process()
      .lookupFunction<
        IntPtr Function(Int, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int)
      >('write');
}
