import 'dart:convert';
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
  /// [FileSystemException], which for [out] is told on stderr. At once: that is
  /// a copy to the memory of the system, as a rule.
  void write(List<int> bytes) {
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
          _fail();
        }
        at += written;
        _isInLine = buffer[at - 1] != _newline;
      }
      _hasFailed = false;
    } finally {
      malloc.free(buffer);
    }
  }

  Never _fail() {
    final isNews =
        !_sinceFailure.isRunning ||
        _sinceFailure.elapsed > const Duration(minutes: 1);
    _hasFailed = true;
    _sinceFailure
      ..reset()
      ..start();
    if (isNews && _descriptor == 1) {
      const message =
          '[daravel] Cannot write to the file of stdout: is its disk full? '
          'Log lines are dropped until it can be written.';
      try {
        if (err case final file?) {
          file.write(utf8.encode('$message\n'));
        } else {
          stderr
            ..writeln(message)
            ..done.ignore();
        }
      } on Object {
        // Nowhere left to say it.
      }
    }
    throw const FileSystemException('The output cannot be written');
  }

  static const int _newline = 0x0a;

  static final _write = DynamicLibrary.process()
      .lookupFunction<
        IntPtr Function(Int, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int)
      >('write');
}
