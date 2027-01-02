import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../foundation/config.dart';
import 'context.dart';
import 'std_file.dart';
import '../foundation/container.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/file_mutex.dart';
import '../foundation/safe_directories.dart';
import '../foundation/loggable.dart';
import '../foundation/url_redaction.dart';

/// RFC 5424 levels (ordered by severity).
enum LogLevel {
  /// Detailed debugging information.
  debug,

  /// Interesting events.
  info,

  /// Normal but significant events.
  notice,

  /// Exceptional occurrences that are not errors.
  warning,

  /// Runtime errors that need no immediate action.
  error,

  /// Critical conditions.
  critical,

  /// Action must be taken immediately.
  alert,

  /// The system is unusable.
  emergency;

  /// Parses `LOG_LEVEL` values (`debug`, `warning`, `warn`, …).
  static LogLevel parse(String value) {
    final normalized = value.trim().toLowerCase();
    if (normalized == 'warn') {
      return .warning;
    }
    return LogLevel.values.firstWhere(
      (l) => l.name == normalized,
      orElse: () => throw ConfigException(
        'LOG_LEVEL must be one of ${LogLevel.values.map((l) => l.name).join(', ')}; '
        'got [$value].',
      ),
    );
  }
}

/// One log entry as handed to [LogHandler]s.
final class LogRecord {
  /// One log entry.
  const LogRecord({
    required this.time,
    required this.level,
    required this.message,
    required this.channel,
    this.context = const <String, Object?>{},
    this.error,
    this.stackTrace,
  });

  /// When it was logged.
  final DateTime time;

  /// How severe it is.
  final LogLevel level;

  /// The message.
  final String message;

  /// The channel it was logged on.
  final String channel;

  /// Shared + request + call context, already redacted.
  final Map<String, Object?> context;

  /// The error logged with it, if any.
  final Object? error;

  /// The error's stack trace, if any.
  final StackTrace? stackTrace;

  /// Plain-JSON form used by the JSON and file handlers.
  Map<String, Object?> toJson() => <String, Object?>{
    'time': time.toIso8601String(),
    'level': level.name,
    'channel': channel,
    'message': message,
    if (context.isNotEmpty) 'context': context,
    if (error != null) 'error': _loggableString(error),
    if (stackTrace != null) 'trace': '$stackTrace',
  };
}

/// Destination of log records (console, JSON stdout, daily file, memory…).
abstract interface class LogHandler {
  /// Writes [record].
  void handle(LogRecord record);

  /// Flushes and closes the handler.
  Future<void> close();
}

String _encodeContext(Map<String, Object?> context) => _jsonLine(context);

/// [value]'s `toString()`, or `[UNLOGGABLE: <type>]` when it throws,
/// so handlers can preserve the rest of the record.
String _loggableString(Object? value) {
  try {
    return '$value';
  } on Object {
    return '[UNLOGGABLE: ${value.runtimeType}]';
  }
}

/// [value] as one line of JSON. `jsonEncode` escapes C0 controls but writes
/// DEL, the C1 controls (`\x9b` is a one-byte CSI on 8-bit terminals) and
/// the Unicode line and paragraph separators as they are; line-based log
/// readers split on the latter. They can only occur inside JSON strings, so
/// they become `\uXXXX` escapes there.
String _jsonLine(Object? value) {
  final json = jsonEncode(value, toEncodable: _loggableString);
  if (!_jsonUnsafe.hasMatch(json)) {
    return json;
  }
  return json.replaceAllMapped(
    _jsonUnsafe,
    (m) => '\\u${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
  );
}

/// DEL, C1 and U+2028/U+2029, built from code points so no tool rewrites
/// the separators into the characters themselves.
final RegExp _jsonUnsafe = RegExp(
  '[\\x7f-\\x9f${String.fromCharCode(0x2028)}${String.fromCharCode(0x2029)}]',
);

/// The values left for one [Logger.redact] call.
final class _RedactBudget {
  int _left = 10000;

  /// Whether the budget is used up.
  bool get spent => _left <= 0;

  /// Takes one value; false when none is left.
  bool take() => _left-- > 0;
}

/// A line of a [LogLineQueue], and the target it was added with. Not a
/// record: a queue checks the type of what is added, and with a record that
/// goes to the runtime each time, for thousands of instructions.
final class _Line {
  _Line(this.bytes, this.target);

  final Uint8List bytes;
  final Object? target;
}

/// Log lines waiting for one asynchronous writer, bounded in bytes.
///
/// [add] never blocks and never throws: once [maxPendingBytes] are waiting,
/// a line is dropped and counted ([dropped], [droppedTotal]), so a log
/// storm or a slow disk or pipe costs a bounded amount of memory instead of
/// growing the heap until the writes catch up. One loop writes the lines in
/// order, in batches of consecutive lines for the same target. A write that
/// fails drops its batch, counted the same way, and never surfaces as an
/// uncaught asynchronous error.
final class LogLineQueue {
  /// A queue writing batches with `write`; its second argument is the
  /// `target` the lines were added with (a file path, or null).
  LogLineQueue(
    this._write, {
    this.maxPendingBytes = defaultMaxPendingBytes,
    this.label = 'Log output',
  });

  /// Bytes a queue holds before it drops lines (8 MiB).
  static const int defaultMaxPendingBytes = 8 * 1024 * 1024;

  /// Lines a write takes at most at once.
  static const int _batchBytes = 64 * 1024;

  /// Lines dropped by every queue of this isolate
  /// (`log_lines_dropped_total`).
  static int get droppedTotal => _droppedTotal;
  static int _droppedTotal = 0;

  /// Adds [line] to those that the loggers of this isolate have for stderr:
  /// nobody waits for a pipe that is not drained.
  @internal
  static void addToStderr(String line) => _stdQueue(true).add(line);

  final Future<void> Function(Uint8List bytes, Object? target) _write;

  /// The most bytes waiting before lines are dropped.
  final int maxPendingBytes;

  /// Names the output in the notice written when lines start to drop.
  final String label;

  final ListQueue<_Line> _lines = ListQueue<_Line>();
  int _pendingBytes = 0;
  int _dropped = 0;
  bool _behind = false;
  bool _running = false;
  Completer<void>? _idle;

  /// Bytes added and not written yet.
  int get pendingBytes => _pendingBytes;

  /// Lines this queue dropped (full, or their write failed).
  int get dropped => _dropped;

  /// Whether nothing is being written.
  bool get isIdle => !_running;

  /// Queues [line] (a newline is appended) for [target].
  void add(String line, {Object? target}) {
    final bytes = utf8.encode('$line\n');
    if (_pendingBytes > 0 && _pendingBytes + bytes.length > maxPendingBytes) {
      _countDropped(1);
      if (!_behind) {
        _behind = true;
        _notice(
          '[daravel] $label is behind ($_pendingBytes bytes waiting): '
          'dropping log lines until it catches up.',
        );
      }
      return;
    }
    _lines.add(_Line(bytes, target));
    _pendingBytes += bytes.length;
    if (!_running) {
      _running = true;
      // In the root zone: the loop outlives the request that started it.
      unawaited(Zone.root.run(_drain));
    }
  }

  void _countDropped(int lines) {
    _dropped += lines;
    _droppedTotal += lines;
  }

  Future<void> _drain() async {
    try {
      while (_lines.isNotEmpty) {
        final target = _lines.first.target;
        final batch = BytesBuilder(copy: false);
        var count = 0;
        while (_lines.isNotEmpty &&
            _lines.first.target == target &&
            batch.length < _batchBytes) {
          batch.add(_lines.removeFirst().bytes);
          count++;
        }
        final bytes = batch.takeBytes();
        try {
          await _write(bytes, target);
        } catch (_) {
          // The writer reports its own failures; the lines are lost.
          _countDropped(count);
        } finally {
          _pendingBytes -= bytes.length;
        }
      }
      _behind = false;
    } finally {
      _running = false;
      final idle = _idle;
      _idle = null;
      idle?.complete();
    }
  }

  /// Completes once every line added so far is written (or dropped), or
  /// after [timeout].
  Future<void> flush([Duration? timeout]) async {
    if (!_running) {
      return;
    }
    final idle = (_idle ??= Completer<void>()).future;
    if (timeout == null) {
      await idle;
    } else {
      await idle.timeout(timeout, onTimeout: () {});
    }
  }
}

void _notice(String message) {
  try {
    if (overridesIo ? null : StdFile.err case final file?) {
      file.write(utf8.encode('$message\n'));
      return;
    }
    stderr
      ..writeln(message)
      // It fails too when nobody reads that any more, and later.
      ..done.ignore();
  } catch (_) {
    // Nowhere left to say it.
  }
}

/// The isolate's queues in front of stdout and stderr ([ConsoleHandler],
/// [JsonHandler]): written through `nonBlocking` sinks, so an undrained
/// pipe (a slow log collector) delays log lines instead of blocking the
/// event loop. A file is written by [StdFile] instead.
final Map<int, LogLineQueue> _stdQueues = <int, LogLineQueue>{};

LogLineQueue _stdQueue(bool error) => _stdQueues.putIfAbsent(error ? 2 : 1, () {
  final label = error ? 'stderr' : 'stdout';
  if (error ? StdFile.err : StdFile.out case final file?) {
    return LogLineQueue(
      (bytes, _) async =>
          file.write(bytes, tell: error ? null : LogLineQueue.addToStderr),
      label: label,
    );
  }
  // What is written there without this queue fails `done` too, when nobody
  // reads it any more: the isolate would end with an uncaught error.
  // ignore: close_sinks (the process's stdout or stderr, never closed)
  final std = (error ? stderr : stdout)..done.ignore();
  // ignore: close_sinks (the same)
  final sink = std.nonBlocking;
  // A failed write also fails `done`; the queue already counted it.
  sink.done.ignore();
  var isBroken = false;
  return LogLineQueue((bytes, _) async {
    // Whoever read the pipe is gone (the supervisor of this process was
    // killed), and `dart:io` closed it with the first failure. Its answer to
    // one more write is an error that nobody can catch.
    if (isBroken) {
      throw const FileSystemException('Nobody reads this output any more');
    }
    try {
      sink.add(bytes);
      await sink.flush();
    } on Object {
      isBroken = true;
      if (error) {
        StdFile.discardStderr();
      }
      rethrow;
    }
  }, label: label);
});

/// Where a handler writes lines: the given sink as before, synchronously;
/// otherwise the process's stdout or stderr through [_stdQueue]. Inside
/// `IOOverrides.runZoned` (a test capturing output, `dartisan mcp:serve`
/// moving logs to stderr) the zone's own sink is used as given.
void Function(String line) _lineWriter(
  StringSink? given, {
  required bool error,
}) {
  if (given != null) {
    return given.writeln;
  }
  if (overridesIo) {
    return (error ? stderr : stdout).writeln;
  }
  return _stdQueue(error).add;
}

Future<void> _flushStd() async {
  // In this order: what fails for stdout is told on stderr.
  await _stdQueues[1]?.flush(const Duration(seconds: 5));
  await _stdQueues[2]?.flush(const Duration(seconds: 5));
}

/// Human-readable lines; warnings and above go to [err].
///
/// Without [out] and [err] the lines go to stdout and stderr through a
/// bounded, non-blocking queue ([LogLineQueue]): logging never blocks the
/// event loop on a pipe nobody reads, and past 8 MiB waiting lines are
/// dropped and counted (`log_lines_dropped_total`). [close] waits (up to
/// 5 s) for the lines already queued.
final class ConsoleHandler implements LogHandler {
  /// Writes to stdout, errors to stderr; [showChannel] prefixes the
  /// channel.
  ConsoleHandler({StringSink? out, StringSink? err, this.showChannel = false})
    : _out = _lineWriter(out, error: false),
      _err = _lineWriter(err, error: true),
      _std = out == null || err == null;

  /// Every level to stderr: `stderr` of Laravel, and `errorlog`, which PHP
  /// writes there outside a web server.
  ConsoleHandler._toStderr()
    : _out = _lineWriter(null, error: true),
      _err = _lineWriter(null, error: true),
      _std = true,
      showChannel = false;

  final void Function(String line) _out;
  final void Function(String line) _err;
  final bool _std;

  /// Whether each line starts with the channel.
  final bool showChannel;

  /// The lines above the stack trace of one entry ([Logger.errorWithNotes]).
  static final Expando<List<String> Function()> _notes = Expando();

  @override
  void handle(LogRecord record) {
    final buffer = StringBuffer()
      ..write(record.time.toIso8601String())
      ..write(' [')
      ..write(record.level.name.toUpperCase())
      ..write('] ');
    if (showChannel) {
      buffer.write('${_escapeControls(record.channel)}: ');
    }
    buffer.write(_escapeControls(record.message));
    if (record.context.isNotEmpty) {
      buffer
        ..write(' ')
        ..write(_encodeContext(record.context));
    }
    if (record.error != null) {
      buffer
        ..write('\n  error: ')
        ..write(_escapeControls(_loggableString(record.error)));
    }
    if (record.stackTrace case final trace?) {
      for (final note in _notes[record]?.call() ?? const <String>[]) {
        buffer
          ..write('\n  ')
          ..write(_escapeControls(note));
      }
      buffer
        ..write('\n')
        ..write(trace);
    }
    final write = record.level.index >= LogLevel.warning.index ? _err : _out;
    write(buffer.toString());
  }

  @override
  Future<void> close() => _std ? _flushStd() : Future<void>.value();

  /// [text] with its control characters written as escapes (`\r`, `\n`,
  /// `\x1b`, ...; tab kept): a message or error that carries a line break
  /// (a route parameter, a header, a client's input) cannot forge a log
  /// line, and an ESC cannot drive the terminal. Monolog's `LineFormatter`,
  /// Laravel's default, likewise keeps an entry on one line. The stack
  /// trace stays on lines of its own.
  static String _escapeControls(String text) {
    if (!_controls.hasMatch(text)) {
      return text;
    }
    return text.replaceAllMapped(
      _controls,
      (m) => switch (m[0]!) {
        '\n' => r'\n',
        '\r' => r'\r',
        final c when c.codeUnitAt(0) > 0xff =>
          '\\u${c.codeUnitAt(0).toRadixString(16)}',
        final c => '\\x${c.codeUnitAt(0).toRadixString(16).padLeft(2, '0')}',
      },
    );
  }

  /// C0 (tab kept), DEL, C1 and U+2028/U+2029, built from code points so no
  /// tool rewrites the separators into the characters themselves.
  static final RegExp _controls = RegExp(
    '[\\x00-\\x08\\x0a-\\x1f\\x7f-\\x9f'
    '${String.fromCharCode(0x2028)}${String.fromCharCode(0x2029)}]',
  );
}

/// One JSON object per line (containers, log shippers).
///
/// Without [sink] the lines go to stdout through the same bounded,
/// non-blocking queue as [ConsoleHandler].
final class JsonHandler implements LogHandler {
  /// Writes one JSON object per line, to [sink] or stdout.
  JsonHandler([StringSink? sink])
    : _write = _lineWriter(sink, error: false),
      _std = sink == null;

  final void Function(String line) _write;
  final bool _std;

  @override
  void handle(LogRecord record) => _write(_jsonLine(record.toJson()));

  @override
  Future<void> close() => _std ? _flushStd() : Future<void>.value();
}

/// `daravel-YYYY-MM-DD.log` files rotated daily, keeping [days] files.
///
/// [handle] only queues the line ([LogLineQueue]); one loop opens, writes
/// and rotates the files. When a file cannot be opened or written (a full
/// disk, a permission, a directory in its place) one notice goes to
/// stderr, the lines are dropped and counted, and the file is opened again
/// [retryAfter] later; the failure is never an uncaught error that could
/// take a worker down. At most [maxPendingBytes] wait in memory when the
/// disk is slower than the log rate. [close] waits up to [closeTimeout] for
/// the lines already queued.
///
/// In the log of an application whose directory is gone (a deploy deleted
/// the release a long-lived process was started from), the directory is not
/// made again: the lines go where a link in it led to (a shared `storage/`),
/// or to stderr, unless `console` or `json` in the same stack has them.
final class DailyFileHandler implements LogHandler {
  /// Writes to one file per day in [directory], keeping [days] of them.
  DailyFileHandler(
    this._directory, {
    this.name = 'daravel',
    this.days = 14,
    int maxPendingBytes = LogLineQueue.defaultMaxPendingBytes,
    this.retryAfter = const Duration(seconds: 5),
    this.closeTimeout = const Duration(seconds: 10),
  }) : _dated = true {
    _queue = LogLineQueue(
      _writeTo,
      maxPendingBytes: maxPendingBytes,
      label: 'The log file in $directory',
    );
  }

  /// `single` of Laravel: `daravel.log` in the directory, one file that is
  /// never rotated here (a `logrotate` may).
  DailyFileHandler._single(this._directory)
    : name = 'daravel',
      days = 0,
      retryAfter = const Duration(seconds: 5),
      closeTimeout = const Duration(seconds: 10),
      _dated = false {
    _queue = LogLineQueue(_writeTo, label: 'The log file in $directory');
  }

  /// Whether the files are named by their day.
  final bool _dated;

  /// The directory of the log files.
  String get directory => _directory;
  String _directory;

  /// Writes the lines logged from now on in [directory], a log of the
  /// application in [release].
  @internal
  void moveTo(String directory, {required String release}) {
    _directory = directory;
    if (_root != null) {
      _root = release;
      _linked = null;
      // Looked up again for the next line.
      _placedAt = null;
      _follow();
    }
  }

  /// The file name prefix.
  final String name;

  /// Files kept after rotation (`0` = keep all).
  final int days;

  /// How long after a failed open or write the file is tried again (lines
  /// logged meanwhile are dropped).
  final Duration retryAfter;

  /// How long [close] waits for queued lines.
  final Duration closeTimeout;

  late final LogLineQueue _queue;

  /// The application's directory, when [directory] is in it.
  String? _root;

  /// [directory] without its links, as it was when a file was last opened.
  String? _linked;

  /// Where the files go now ([_place]), and when that was looked up.
  String? _placed;
  DateTime? _placedAt;
  bool _toStderr = false;

  late final void Function(String line) _stderr;

  /// Whether another handler of the same logger writes each line to the
  /// output of the process.
  bool _doubled = false;

  /// Makes this the log of the application in [root].
  void _within(String root, {required bool doubled}) {
    _root = root;
    _doubled = doubled;
    // Now, not when it is needed: the queue's loop runs in the root zone.
    _stderr = _lineWriter(null, error: true);
    // Now as well: the first line may come after the directory is gone.
    _follow();
  }

  void _follow() {
    try {
      _linked = Directory(directory).resolveSymbolicLinksSync();
    } on FileSystemException {
      // Not made yet, or gone since: what was seen last stands.
    }
  }

  RandomAccessFile? _file;
  FileMutex? _turns;
  String? _currentDate;

  /// Runs since the file could last not be written: until [retryAfter] it is
  /// not tried again. Not the system's time, which may be set back meanwhile.
  final Stopwatch _sinceFailure = Stopwatch();
  bool _failing = false;

  /// Bytes logged and not on disk yet.
  int get pendingBytes => _queue.pendingBytes;

  /// Lines dropped: the queue was full, or the file could not be written.
  int get dropped => _queue.dropped;

  /// Completes once the lines logged so far are written (or dropped).
  Future<void> flush() => _queue.flush();

  /// Path of the file written for [date].
  String pathFor(DateTime date) {
    if (!_dated) {
      return p.join(directory, '$name.log');
    }
    final d = date.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return p.join(
      directory,
      '$name-${d.year}-${two(d.month)}-${two(d.day)}.log',
    );
  }

  @override
  void handle(LogRecord record) =>
      _queue.add(_jsonLine(record.toJson()), target: pathFor(record.time));

  /// Runs in the queue's loop only, one call at a time.
  Future<void> _writeTo(Uint8List bytes, Object? target) async {
    var path = target! as String;
    // That of the day before is closed below, wherever it is now.
    if (_file case final open?
        when p.basename(path) == _name(open) && await _isMoved(open)) {
      await _letGo(open.path);
    }
    if (_root != null) {
      final place = await _place(opening: p.basename(path) != _name(_file));
      if (place == null) {
        await _closeFile();
        if (!_doubled) {
          _stderr(utf8.decode(bytes).trimRight());
        }
        return;
      }
      path = p.join(place, p.basename(path));
    }
    var file = _file;
    if (file == null || path != _currentDate) {
      if (_sinceFailure.isRunning && _sinceFailure.elapsed < retryAfter) {
        throw StateError('The log file is unavailable.');
      }
      // The previous day's file is flushed and closed before the next opens.
      await _closeFile();
      try {
        await Directory(p.dirname(path)).create(recursive: true);
        file = await File(path).open(mode: FileMode.append);
        _turns = await _turnsOf(file.path);
        if (_root != null) {
          _follow();
        }
      } catch (error) {
        _fail(path, error);
        rethrow;
      }
      _file = file;
      _currentDate = path;
      _looked
        ..reset()
        ..start();
      _sinceFailure.stop();
      if (_failing) {
        _failing = false;
        _notice('[daravel] Writing log file $path again.');
      }
      _prune(p.dirname(path));
    }
    try {
      await _atTheEnd(file, bytes);
    } catch (error) {
      _fail(path, error);
      await _closeFile();
      rethrow;
    }
  }

  /// Writes [bytes] behind what is in [file] now. [FileMode.append] goes to
  /// the end once, when the file is opened, and the other isolates and
  /// processes of the server write the same file: without a turn for each,
  /// they write over the lines of one another.
  Future<void> _atTheEnd(RandomAccessFile file, Uint8List bytes) async {
    final turns = _turns;
    var mine = false;
    try {
      mine = turns != null && await turns.lock(_turnTimeout);
    } on FileSystemException {
      // No locks to be had here (some network file systems): without one.
    }
    try {
      final end = await file.length();
      if (end != _end) {
        if (await _isTorn(file, end)) {
          bytes = Uint8List.fromList([0x0a, ...bytes]);
        }
        await file.setPosition(end);
      }
      await file.writeFrom(bytes);
      _end = end + bytes.length;
    } finally {
      if (mine) {
        await turns!.unlock();
      }
    }
  }

  /// Since the last look at whether [_file] is still where it was opened.
  final Stopwatch _looked = Stopwatch();

  /// Whether the path of [file], the open one, leads to it no more: somebody
  /// deleted it, or a `logrotate` moved it away. It would take every line until
  /// the next day, and nobody would read them. Looked at once a second at most.
  Future<bool> _isMoved(RandomAccessFile file) async {
    if (_looked.elapsed < const Duration(seconds: 1)) {
      return false;
    }
    _looked.reset();
    // Nothing here tells two files apart but their lengths. This one only
    // grows, by the lines of the other writers too; a wrong guess opens the
    // same file again.
    final int before, after;
    final FileStat there;
    try {
      before = await file.length();
      there = await File(file.path).stat();
      after = await file.length();
    } on FileSystemException {
      return true;
    }
    return there.type == FileSystemEntityType.notFound ||
        // Windows does not keep the length of an open file up to date there.
        !Platform.isWindows && (there.size < before || there.size > after);
  }

  bool _astray = false;

  /// Closes the file that is no longer at [path], once a new one can be opened
  /// there. Until then it takes the lines: it may be there still, in a
  /// directory that belongs to somebody else now.
  Future<void> _letGo(String path) async {
    final root = _root;
    if (root == null || await Directory(root).exists()) {
      try {
        await Directory(p.dirname(path)).create(recursive: true);
        await (await File(path).open(mode: FileMode.append)).close();
      } on FileSystemException catch (error) {
        if (!_astray) {
          _astray = true;
          _notice(
            '[daravel] Cannot open log file $path again: $error. Log lines go '
            'on to the file that was opened there before.',
          );
        }
        return;
      }
    }
    _astray = false;
    await _closeFile();
  }

  static Future<FileMutex?> _turnsOf(String path) async {
    try {
      return await FileMutex.open(File(path), slot: _turnByte);
    } on FileSystemException {
      return null;
    }
  }

  /// The byte of the log file that is locked for a turn: behind any log.
  static const int _turnByte = 1 << 40;

  /// Who waits longer for its turn, since another process was stopped in the
  /// middle of its own, writes without one.
  static const Duration _turnTimeout = Duration(seconds: 2);

  /// Where the last write of this handler ended. When [_file] ends elsewhere
  /// now, somebody else wrote the last line.
  int? _end;

  /// Whether [file] ends at [end] inside a line: a full disk or a kill cut
  /// the last write short. The next line would continue it, and be lost as
  /// well.
  static Future<bool> _isTorn(RandomAccessFile file, int end) async {
    if (end == 0) {
      return false;
    }
    await file.setPosition(end - 1);
    return await file.readByte() != 0x0a;
  }

  static String? _name(RandomAccessFile? file) =>
      file == null ? null : p.basename(file.path);

  /// The directory to write to: [directory] while the application's own is
  /// there, then where its links led, then none. Looked up when a file is to
  /// be opened, and every [retryAfter]: a file that was deleted while it is
  /// open takes lines nobody will read.
  Future<String?> _place({required bool opening}) async {
    final now = DateTime.now();
    final at = _placedAt;
    if (!(opening && !_toStderr) &&
        at != null &&
        now.difference(at).abs() < retryAfter) {
      return _placed;
    }
    _placedAt = now;
    final linked = _linked;
    _placed = await Directory(_root!).exists()
        ? directory
        : linked != null && await Directory(linked).exists()
        ? linked
        : null;
    if (_toStderr != (_placed == null)) {
      _toStderr = _placed == null;
      _stderr(
        _toStderr
            ? '[daravel] The directory $_root of this process is gone: its '
                  'log lines go to ${_doubled ? 'the other channels of '
                            'LOG_STACK only' : 'stderr'} now, not to '
                  '$directory.'
            : '[daravel] Writing log files in $_placed again.',
      );
    }
    return _placed;
  }

  void _fail(String path, Object error) {
    _sinceFailure
      ..reset()
      ..start();
    if (!_failing) {
      _failing = true;
      _notice(
        '[daravel] Cannot write log file $path: $error. Log lines are '
        'dropped; trying again every ${retryAfter.inSeconds}s.',
      );
    }
  }

  Future<void> _closeFile() async {
    final file = _file;
    final turns = _turns;
    _file = null;
    _turns = null;
    _end = null;
    _currentDate = null;
    try {
      await turns?.close();
      await file?.close();
    } catch (_) {
      // Already broken; nothing more to flush.
    }
  }

  void _prune(String directory) {
    if (days <= 0) {
      return;
    }
    final dir = Directory(directory);
    if (!dir.existsSync()) {
      return;
    }
    final pattern = RegExp(
      '^${RegExp.escape(name)}-\\d{4}-\\d{2}-\\d{2}\\.log\$',
    );
    // The newest are kept, as Monolog does, and the current one, which is
    // none of them when a line of an earlier day opened it.
    final current = _currentDate == null ? null : p.basename(_currentDate!);
    final files = dir.listSync().whereType<File>().where((f) {
      return pattern.hasMatch(p.basename(f.path));
    }).toList()..sort((a, b) => b.path.compareTo(a.path));
    for (final stale in files.skip(days)) {
      if (p.basename(stale.path) == current) {
        continue;
      }
      try {
        stale.deleteSync();
      } on FileSystemException {
        // Locked or already gone: retried at the next rotation.
      }
    }
  }

  @override
  Future<void> close() async {
    await _queue.flush(closeTimeout);
    // Past the timeout a write is still running: the loop closes nothing
    // under it, and the file goes with the process.
    if (_queue.isIdle) {
      await _closeFile();
    }
    if (_toStderr) {
      await _flushStd();
    }
  }
}

/// Keeps records in memory; returned by `Log.spy()` for assertions.
final class MemoryHandler implements LogHandler {
  /// The records logged, in order.
  final List<LogRecord> records = <LogRecord>[];

  @override
  void handle(LogRecord record) => records.add(record);

  @override
  Future<void> close() async {}

  /// Records at [level] whose message contains [pattern] (string or RegExp).
  List<LogRecord> matching(LogLevel level, [Pattern? pattern]) => [
    for (final r in records)
      if (r.level == level && (pattern == null || r.message.contains(pattern)))
        r,
  ];

  /// Whether a record of [level] matching [pattern] was logged.
  bool hasLogged(LogLevel level, [Pattern? pattern]) =>
      matching(level, pattern).isNotEmpty;

  /// Fails unless a record of [level] matching [pattern] was logged.
  void assertLogged(LogLevel level, [Pattern? pattern]) {
    if (!hasLogged(level, pattern)) {
      throw StateError(
        'Expected a [${level.name}] log${pattern == null ? '' : ' matching "$pattern"'}; '
        'got ${records.map((r) => '[${r.level.name}] ${r.message}').join(' | ')}.',
      );
    }
  }

  /// Fails if a record of [level] matching [pattern] was logged.
  void assertNotLogged(LogLevel level, [Pattern? pattern]) {
    if (hasLogged(level, pattern)) {
      throw StateError('Unexpected [${level.name}] log matching "$pattern".');
    }
  }

  /// Forgets the records.
  void clear() => records.clear();
}

/// Per-scope (request/job/command) context added to every log line.
final class LogContext {
  /// A context of [values].
  LogContext([Map<String, Object?>? values])
    : _values = <String, Object?>{...?values},
      _make = null;

  /// The entries [make] gives, called once and only when somebody asks for
  /// them, which for most requests is nobody. It has to give what they were
  /// when this was made.
  @internal
  LogContext.lazy(Map<String, Object?> Function() this._make);

  final Map<String, Object?> Function()? _make;
  Map<String, Object?>? _values;

  /// The context entries.
  Map<String, Object?> get values => _values ??= _make!();
}

/// `LOG_*` configuration (`config/logging.php`).
final class LoggingConfig implements ConfigSection {
  /// Logging settings; usually from `.env` (`LOG_*`).
  const LoggingConfig({
    this.channel = 'stack',
    this.stack = const <String>['console'],
    this.level = .debug,
    this.path = 'storage/logs',
    this.days = 14,
    this.redact = defaultRedactedKeys,
  });

  /// The settings in `LOG_*`.
  factory LoggingConfig.fromEnv(Env env) => LoggingConfig(
    channel: env.string('LOG_CHANNEL', 'stack'),
    stack: env.list('LOG_STACK', const <String>['console']),
    level: LogLevel.parse(env.string('LOG_LEVEL', 'debug')),
    path: env.filled('LOG_PATH') ?? 'storage/logs',
    days: env.integer('LOG_DAILY_DAYS', 14),
    redact: env.list('LOG_REDACT', defaultRedactedKeys),
  );

  /// Context keys whose values are replaced by `[REDACTED]` (substring,
  /// whatever the case and `-`/`_`) — BLUEPRINT_V2 §7.6.5.
  static const List<String> defaultRedactedKeys = sensitiveKeyNames;

  /// Default channel (`stack`, `console`, `json`, `daily`, `null`, or another
  /// one of Laravel's `config/logging.php`).
  final String channel;

  /// Channels combined by `stack`.
  final List<String> stack;

  /// The lowest level written (`LOG_LEVEL`).
  final LogLevel level;

  /// The directory of file logs (`LOG_PATH`).
  final String path;

  /// How many daily files are kept (`LOG_DAILY_DAYS`).
  final int days;

  /// Context keys whose values are replaced with `[redacted]`.
  final List<String> redact;

  @override
  String get key => 'logging';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'default': channel,
    'level': level.name,
    'channels': {
      'stack': {'driver': 'stack', 'channels': stack},
      'console': {'driver': 'console'},
      'json': {'driver': 'json'},
      'daily': {'driver': 'daily', 'path': path, 'days': days},
      'single': {'driver': 'single', 'path': path},
      'stderr': {'driver': 'stderr'},
      'null': {'driver': 'null'},
    },
  };
}

/// Structured logger with channels, scope context and redaction
/// (BLUEPRINT_V2 §7.10.3).
final class Logger {
  /// Console logger; pass [handlers] to replace the console output.
  Logger({
    this.minimumLevel = .debug,
    StringSink? out,
    StringSink? err,
    List<LogHandler>? handlers,
    this.channel = 'default',
    List<String> redact = LoggingConfig.defaultRedactedKeys,
  }) : _handlers = handlers == null
           ? <LogHandler>[ConsoleHandler(out: out, err: err)]
           : List<LogHandler>.of(handlers),
       _redact = redact.map(_normalizeKey).toList();

  /// Builds the default channel and every named channel from [config].
  ///
  /// The channels of Laravel's `config/logging.php` that Daravel does not
  /// have (`slack`, `papertrail`, `syslog`) are left out of a stack with one
  /// that writes, and are stderr otherwise. One warning says so, for the
  /// default channel only with [warnOfMissing].
  factory Logger.fromConfig(
    LoggingConfig config, {
    required String basePath,
    LogLevel? minimumLevel,
    bool warnOfMissing = true,
  }) {
    final level = minimumLevel ?? config.level;
    final directory = p.isAbsolute(config.path)
        ? config.path
        : p.join(basePath, config.path);
    // Absolute: `.` still answers in a directory that was deleted.
    final application =
        p.isAbsolute(config.path) || !Directory(basePath).existsSync()
        ? null
        : p.absolute(basePath);
    List<LogHandler> handlersFor(
      String name,
      Set<String> seen,
      List<String> missing,
    ) {
      if (!seen.add(name)) {
        throw ConfigException('Log stack [$name] references itself.');
      }
      LogHandler file(DailyFileHandler handler) => application == null
          ? handler
          : (handler.._within(
              application,
              doubled:
                  seen.contains('stack') &&
                  config.stack.any(
                    const {'console', 'json', 'stderr', 'errorlog'}.contains,
                  ),
            ));
      switch (name) {
        case 'console':
          return <LogHandler>[ConsoleHandler()];
        case 'json':
          return <LogHandler>[JsonHandler()];
        case 'daily':
          return <LogHandler>[
            file(DailyFileHandler(directory, days: config.days)),
          ];
        // Laravel's `emergency` is the file that `single` writes as well.
        case 'single' || 'emergency':
          return <LogHandler>[file(DailyFileHandler._single(directory))];
        case 'stderr' || 'errorlog':
          return <LogHandler>[ConsoleHandler._toStderr()];
        case 'slack' || 'papertrail' || 'syslog':
          missing.add(name);
          return <LogHandler>[];
        case 'null':
          return <LogHandler>[];
        case 'stack':
          return <LogHandler>[
            for (final child in config.stack)
              ...handlersFor(child, seen, missing),
          ];
        default:
          throw ConfigException(
            'Unknown log channel [$name] (${_channelNames.join(', ')}).',
          );
      }
    }

    Logger build(String name, {bool warn = true}) {
      final missing = <String>[];
      final handlers = handlersFor(name, <String>{}, missing);
      final instead = handlers.isEmpty && missing.isNotEmpty;
      final logger = Logger(
        minimumLevel: level,
        handlers: instead ? [ConsoleHandler._toStderr()] : handlers,
        channel: name,
        redact: config.redact,
      );
      if (missing.isNotEmpty && warn) {
        // Whatever LOG_LEVEL leaves out: nothing else tells of it.
        Logger(
          handlers: logger._handlers,
          channel: name,
          redact: config.redact,
        ).warning(
          'Config: Daravel does not have the log channel '
          '[${missing.join(', ')}]: its lines go to '
          '${instead ? 'stderr' : 'the other channels of LOG_STACK only'}.',
        );
      }
      return logger;
    }

    final root = build(config.channel, warn: warnOfMissing);
    for (final name in _channelNames) {
      if (name != config.channel) {
        root._channels[name] = () => build(name).._shared = root._shared;
      }
    }
    return root;
  }

  static const List<String> _channelNames = <String>[
    ...['console', 'json', 'daily', 'stack', 'null'],
    // The others of Laravel's config/logging.php.
    ...['single', 'stderr', 'errorlog', 'emergency'],
    ...['slack', 'papertrail', 'syslog'],
  ];

  /// Messages below this level are dropped.
  final LogLevel minimumLevel;

  /// Channel name stamped on every record.
  final String channel;

  final List<LogHandler> _handlers;
  final List<String> _redact;
  Map<String, Object?> _shared = <String, Object?>{};
  final Map<String, Logger Function()> _channels = {};
  final Map<String, Logger> _resolved = <String, Logger>{};

  /// The handlers records go to.
  List<LogHandler> get handlers => List<LogHandler>.unmodifiable(_handlers);

  /// Adds [handler].
  void addHandler(LogHandler handler) => _handlers.add(handler);

  /// Removes [handler]; returns whether it was there.
  bool removeHandler(LogHandler handler) => _handlers.remove(handler);

  /// Registers (or replaces) a named channel.
  void registerChannel(String name, Logger logger) {
    logger._shared = _shared;
    _resolved[name] = logger;
  }

  /// A named channel (`Log::channel('daily')`); [channel] itself returns
  /// this logger.
  Logger channelNamed(String name) {
    if (name == channel) {
      return this;
    }
    final existing = _resolved[name];
    if (existing != null) {
      return existing;
    }
    final factory = _channels[name];
    if (factory == null) {
      throw ConfigException('Log channel [$name] is not defined.');
    }
    return _resolved[name] = factory();
  }

  /// Context added to every record of every channel (`Log::shareContext`).
  void shareContext(Map<String, Object?> context) => _shared.addAll(context);

  /// The context added to every record of this logger.
  Map<String, Object?> get sharedContext => Map.unmodifiable(_shared);

  /// Adds context to the current request/job scope, or shares it when no
  /// scope is active (`Log::withContext`).
  void withContext(Map<String, Object?> context) {
    final scope = _scope();
    if (scope == null) {
      Scope.ensureNotLeftBySingleton('Log.withContext');
      shareContext(context);
      return;
    }
    (scope.record<LogContext>() ??
            (scope..putRecord<LogContext>(LogContext())).record<LogContext>()!)
        .values
        .addAll(context);
  }

  /// Context of the current scope (empty outside a scope).
  Map<String, Object?> get scopeContext =>
      _scope()?.record<LogContext>()?.values ?? const <String, Object?>{};

  /// Logs [message] at debug level.
  void debug(String message, [Map<String, Object?>? context]) =>
      log(LogLevel.debug, message, context: context);

  /// Logs [message] at info level.
  void info(String message, [Map<String, Object?>? context]) =>
      log(LogLevel.info, message, context: context);

  /// Logs [message] at notice level.
  void notice(String message, [Map<String, Object?>? context]) =>
      log(LogLevel.notice, message, context: context);

  /// Logs [message] at warning level.
  void warning(String message, [Map<String, Object?>? context]) =>
      log(LogLevel.warning, message, context: context);

  /// Logs [message] at error level, with the error and stack trace.
  void error(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? context,
  }) => log(
    LogLevel.error,
    message,
    error: error,
    stackTrace: stackTrace,
    context: context,
  );

  /// As [error], with lines that a console prints above the stack trace. They
  /// are asked for only when it prints this entry, and belong to no other; the
  /// other handlers write the entry without them.
  @internal
  void errorWithNotes(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? context,
    List<String> Function()? notes,
  }) => _write(LogLevel.error, message, error, stackTrace, context, notes);

  /// Logs [message] at critical level, with the error and stack trace.
  void critical(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? context,
  }) => log(
    LogLevel.critical,
    message,
    error: error,
    stackTrace: stackTrace,
    context: context,
  );

  /// Whether a record of [level] goes to a handler now. For a caller whose
  /// message costs something to put together: asked each time, since
  /// handlers come and go while the application runs.
  @internal
  bool writes(LogLevel level) =>
      level.index >= minimumLevel.index && _handlers.isNotEmpty;

  /// Writes one record to every handler.
  void log(
    LogLevel level,
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? context,
  }) => _write(level, message, error, stackTrace, context);

  void _write(
    LogLevel level,
    String message,
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?>? context, [
    List<String> Function()? notes,
  ]) {
    if (!writes(level)) {
      return;
    }
    final merged = <String, Object?>{
      ..._shared,
      ...Context.forLogging,
      ...scopeContext,
      ...?context,
    };
    final record = LogRecord(
      time: DateTime.now().toUtc(),
      level: level,
      message: message,
      channel: channel,
      context: merged.isEmpty ? const <String, Object?>{} : redact(merged),
      error: error,
      stackTrace: stackTrace,
    );
    if (notes != null) {
      ConsoleHandler._notes[record] = notes;
    }
    for (final handler in _handlers) {
      try {
        handler.handle(record);
      } catch (e) {
        stderr.writeln(
          '[daravel] Log handler ${handler.runtimeType} failed: $e',
        );
      }
    }
  }

  /// Replaces values of sensitive keys (recursively) with `[REDACTED]`:
  /// in every map whatever its key type (keys written with `toString`), in
  /// every list, set and other iterable, and in a [Loggable] such as
  /// `Headers`. Keys match whatever their case and `-` or `_`
  /// (`X-Api-Key` matches `api_key`).
  ///
  /// It never throws and always ends, since logging must not fail the code
  /// that logs: nesting past 32 levels is written as `[DEPTH]`; past 10 000
  /// values per call (an endless `sync*` iterable, a structure that holds
  /// itself twice) the rest is `[TRUNCATED]`; and a value whose iteration,
  /// `toLogValue()` or key `toString()` throws is written as
  /// `[UNLOGGABLE: <type>]`.
  Map<String, Object?> redact(Map<String, Object?> context) =>
      _redactMap(context, 0, _RedactBudget());

  Map<String, Object?> _redactMap(
    Map<Object?, Object?> map,
    int depth,
    _RedactBudget budget,
  ) {
    final out = <String, Object?>{};
    for (final MapEntry(:key, :value) in map.entries) {
      if (budget.spent) {
        out['[TRUNCATED]'] = '[TRUNCATED]';
        break;
      }
      final String name;
      try {
        name = '$key';
      } catch (_) {
        out['[UNLOGGABLE: ${key.runtimeType}]'] = '[REDACTED]';
        continue;
      }
      out[name] = _isSensitive(name)
          ? '[REDACTED]'
          : _redactValue(value, depth + 1, budget);
    }
    return out;
  }

  Object? _redactValue(Object? value, int depth, _RedactBudget budget) {
    // Before the depth: an endless iterable may be that deep.
    if (!budget.take()) {
      return '[TRUNCATED]';
    }
    if (depth > _maxDepth) {
      return '[DEPTH]';
    }
    try {
      return switch (value) {
        Loggable() => _redactValue(value.toLogValue(), depth + 1, budget),
        Map<Object?, Object?>() => _redactMap(value, depth, budget),
        // Bytes stay as they are (not a structure that holds keys).
        Uint8List() => value,
        Iterable<Object?>() => _redactIterable(value, depth, budget),
        _ => value,
      };
    } catch (_) {
      return '[UNLOGGABLE: ${value.runtimeType}]';
    }
  }

  List<Object?> _redactIterable(
    Iterable<Object?> values,
    int depth,
    _RedactBudget budget,
  ) {
    final out = <Object?>[];
    for (final v in values) {
      if (budget.spent) {
        out.add('[TRUNCATED]');
        break;
      }
      out.add(_redactValue(v, depth + 1, budget));
    }
    return out;
  }

  static const int _maxDepth = 32;

  bool _isSensitive(String key) {
    final normalized = _normalizeKey(key);
    return _redact.any(normalized.contains);
  }

  /// Lower case without `-` and `_`, so `X-API-KEY`, `api_key` and `apiKey`
  /// are one name.
  static String _normalizeKey(String key) => normalizeKeyName(key);

  /// Flushes and closes every handler of this logger and its channels, also
  /// when one of them throws: the first error is rethrown once all were
  /// tried.
  Future<void> close() async {
    (Object, StackTrace)? failure;
    for (final close in [
      for (final handler in _handlers) handler.close,
      for (final logger in _resolved.values) logger.close,
    ]) {
      try {
        await close();
      } on Object catch (error, stackTrace) {
        failure ??= (error, stackTrace);
      }
    }
    if (failure case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  static Scope? _scope() {
    try {
      return Container.current.currentScope;
    } on StateError {
      return null;
    }
  }
}
