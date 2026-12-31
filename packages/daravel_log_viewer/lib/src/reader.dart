import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'entry.dart';
import 'security.dart';

/// Which entries a page keeps.
final class LogFilter {
  /// Entries of [levels] (any when empty) containing [search].
  const LogFilter({this.levels = const {}, this.search, this.masker});

  /// Levels to keep (`error`, `warning`, ...); all when empty.
  final Set<String> levels;

  /// Text the entry must contain, ignoring case.
  final String? search;

  /// What the entries are shown with: [search] then looks at the masked
  /// entry; without it, at the text of the file.
  final Masker? masker;

  /// [search] in lower case, and as the compact JSON of the entry has it
  /// when it was copied from indented JSON (`"id": 7`).
  Set<String> get _wanted {
    final lower = (search ?? '').toLowerCase();
    return lower.isEmpty ? const {} : {lower, lower.replaceAll('": ', '":')};
  }

  /// A cheap test on the entry's text before it is parsed: false only
  /// when the entry cannot match (the search text or every wanted level
  /// name is missing from it).
  bool mayMatch(String text) {
    final lower = text.toLowerCase();
    final wanted = _wanted;
    if (wanted.isNotEmpty &&
        !wanted.any(lower.contains) &&
        !(masker != null && _mayShow(lower, wanted.first))) {
      return false;
    }
    // The level of a line that has none is in no text.
    return levels.isEmpty ||
        levels.contains('unknown') ||
        levels.any(lower.contains);
  }

  /// Whether the entry of [text], which does not hold [wanted], may still
  /// show it: in the mask, with a character that the JSON escapes, or with
  /// other white space and punctuation around a value.
  static bool _mayShow(String text, String wanted) {
    if (wanted.contains('*')) {
      return true;
    }
    // The one character first: that search is the fast one.
    if (text.contains(r'\') &&
        (text.contains(r'\u') || wanted.contains(_control))) {
      return true;
    }
    return wanted.contains(_structure) && _containsLoosely(text, wanted);
  }

  static final RegExp _control = RegExp(r'[\x00-\x1f]');
  static final RegExp _structure = RegExp(r'[\s"\\/:=,{}\[\]]');

  /// Whether [text] contains [wanted] when the white space and the
  /// punctuation of both ([_isLoose]) do not count.
  static bool _containsLoosely(String text, String wanted) {
    final units = [
      for (final unit in wanted.codeUnits)
        if (!_isLoose(unit)) unit,
    ].take(64).toList(); // Enough to tell, and a bound for the time.
    if (units.isEmpty) {
      return true;
    }
    final first = String.fromCharCode(units.first);
    var start = text.indexOf(first);
    while (start >= 0) {
      var matched = 1;
      for (var i = start + 1; matched < units.length; i++) {
        if (i == text.length) {
          return false;
        }
        final unit = text.codeUnitAt(i);
        if (unit == units[matched]) {
          matched++;
        } else if (!_isLoose(unit)) {
          break;
        }
      }
      if (matched == units.length) {
        return true;
      }
      start = text.indexOf(first, start + 1);
    }
    return false;
  }

  /// White space, `"`, `/`, `:`, `=` and `\`.
  static bool _isLoose(int unit) =>
      unit <= 0x20 ||
      unit == 0x22 ||
      unit == 0x2F ||
      unit == 0x3A ||
      unit == 0x3D ||
      unit == 0x5C ||
      unit == 0xA0;

  /// Whether [entry] passes the filter.
  bool matches(LogEntry entry) {
    if (levels.isNotEmpty && !levels.contains(entry.level)) {
      return false;
    }
    final wanted = _wanted;
    if (wanted.isEmpty) {
      return true;
    }
    final masker = this.masker;
    final texts = masker == null ? [entry.raw] : _shown(entry, masker);
    return texts
        .map((text) => text.toLowerCase())
        .any((text) => wanted.any(text.contains));
  }

  /// The texts of [entry] as the viewer shows it.
  static Iterable<String> _shown(LogEntry entry, Masker masker) sync* {
    final shown = masker.entry(entry);
    if (!entry.raw.startsWith('{')) {
      final header = entry.time == null
          ? ''
          : '[${entry.time}] ${entry.channel}.${entry.level}: ';
      final trace = shown['trace'];
      yield '$header${shown['message']}${trace == null ? '' : '\n$trace'}';
      return;
    }
    for (final name in const [
      'time',
      'level',
      'channel',
      'message',
      'error',
      'trace',
    ]) {
      if (shown[name] case final String text) {
        yield text;
      }
    }
    try {
      // The context, and the fields of the line that have no place of their
      // own on the page.
      if (masker.json(jsonDecode(entry.raw))
          case final Map<String, Object?> line) {
        for (final name in const ['message', 'error', 'trace']) {
          if (line.containsKey(name)) {
            line[name] = shown[name];
          }
        }
        yield jsonEncode(line);
      }
    } on FormatException {
      // Not JSON after all: its text is the message.
    }
  }
}

/// A page of entries, newest first, and where the next (older) page
/// starts.
final class LogPage {
  /// A page of [entries], [next] to continue, after reading [scannedBytes].
  const LogPage(this.entries, this.next, this.scannedBytes);

  /// The entries, newest first.
  final List<LogEntry> entries;

  /// The byte offset to pass as `before` for older entries; `null` at the
  /// start of the file.
  final int? next;

  /// How much of the file this page read.
  final int scannedBytes;
}

/// Reads a log file from its end, a block at a time, so the newest
/// entries of a file of any size come back in constant memory and time.
final class ReverseLogReader {
  /// Reads the file at [path] from the end, [blockSize] bytes at a time.
  ReverseLogReader(this.path, {this.blockSize = 64 * 1024});

  /// The log file.
  final String path;

  /// The bytes read at a time.
  final int blockSize;

  /// A line longer than this is cut, so one runaway line cannot hold a
  /// file's worth of bytes in memory.
  static const int maxLineBytes = 4 * 1024 * 1024;

  /// Lines that start no entry (a stack trace, plain text) are gathered up
  /// to this size, then shown as an entry of their own.
  static const int maxEntryBytes = 1024 * 1024;

  /// A page whose entries hold this much is full, whatever its limit.
  static const int maxPageBytes = 16 * 1024 * 1024;

  /// Up to [limit] entries matching [filter], newest first, from those
  /// that end before [before] (the file's end when null; in the middle of a
  /// line, that line's end). Stops after reading [maxScanBytes], returning
  /// what it found and where to go on.
  Future<LogPage> page({
    int? before,
    int limit = 50,
    LogFilter filter = const LogFilter(),
    int maxScanBytes = 64 * 1024 * 1024,
  }) async {
    final file = await File(path).open();
    try {
      final length = await file.length();
      final start = (before ?? length).clamp(0, length);
      var position = await _lineEnd(file, start, length);
      final entries = <LogEntry>[];
      // Lines below the one being read that continue an entry above them
      // (a Monolog stack trace), newest last.
      final pending = <(int, Uint8List)>[];
      var pendingBytes = 0;
      var pendingEnd = 0;
      var kept = 0;
      // The start of the line that continues into the block read next.
      final carry = _LineStart(maxLineBytes);
      int? next = start == 0 ? null : start;

      /// Keeps the entry of the gathered lines, the last of which starts it.
      bool emit() {
        final (offset, _) = pending.last;
        final text = [
          for (final (_, line) in pending.reversed)
            utf8.decode(line, allowMalformed: true),
        ].join('\n');
        pending.clear();
        pendingBytes = 0;
        if (filter.mayMatch(text)) {
          final entry = LogEntry.parse(text, offset, pendingEnd - offset);
          if (filter.matches(entry)) {
            entries.add(entry);
            kept += text.length;
          }
        }
        next = offset == 0 ? null : offset;
        return entries.length >= limit ||
            kept >= maxPageBytes ||
            start - offset >= maxScanBytes;
      }

      /// Handles the line from [offset] to [end]; true when the page is
      /// full.
      bool line(int offset, int end, Uint8List bytes) {
        if (bytes.isNotEmpty && bytes.last == 0x0D) {
          bytes = Uint8List.sublistView(bytes, 0, bytes.length - 1);
        }
        if (pending.isEmpty) {
          if (bytes.isEmpty) {
            return false;
          }
          pendingEnd = math.min(end + 1, length);
        }
        pending.add((offset, bytes));
        pendingBytes += _weight(bytes);
        if (pendingBytes >= maxEntryBytes) {
          return emit();
        }
        // A Laravel header has no fixed length: the channel comes before
        // the level. Only a line starting with '[' needs the full probe.
        final probe = utf8.decode(
          bytes.length > 64 && bytes.first != 0x5B
              ? Uint8List.sublistView(bytes, 0, 64)
              : bytes,
          allowMalformed: true,
        );
        return LogEntry.startsEntry(probe) && emit();
      }

      var lineEnd = position;
      while (position > 0) {
        final from = math.max(0, position - blockSize);
        await file.setPosition(from);
        final block = await file.read(position - from);
        position = from;
        // Lines from the last to the first; the first one may begin in the
        // block before, so it waits for it.
        var end = block.length;
        for (var i = end - 1; i >= 0; i--) {
          if (block[i] != 0x0A) {
            continue;
          }
          final bytes = carry.take(Uint8List.sublistView(block, i + 1, end));
          if (line(from + i + 1, lineEnd, bytes)) {
            return LogPage(entries, next, start - (next ?? 0));
          }
          lineEnd = from + i;
          end = i;
        }
        carry.add(Uint8List.sublistView(block, 0, end));
        // Between two entries, or in a line that is cut anyway, the limit
        // holds here too: no entry may start for the rest of the file. A
        // line that is left is read whole by the next page, whose offset is
        // therefore after its first byte.
        if (position > 0 &&
            start - position > math.max(1, maxScanBytes) &&
            (pending.isEmpty || carry.isCut)) {
          if (pending.isNotEmpty) {
            emit();
          }
          final on = carry.length == 0 ? position : position + 1;
          return LogPage(entries, on, start - on);
        }
      }
      // The file's first line, then continuation lines with no entry above
      // them: one text entry.
      if (carry.length > 0 || pending.isNotEmpty) {
        line(0, lineEnd, carry.take(Uint8List(0)));
        if (pending.isNotEmpty) {
          emit();
        }
      }
      return LogPage(entries, null, start);
    } finally {
      await file.close();
    }
  }

  /// What a line counts towards [maxEntryBytes]: its bytes, but not less
  /// than it takes to hold it.
  static int _weight(Uint8List line) => math.max(16, line.length + 1);

  /// Where the line that holds the byte before [offset] ends, so that no
  /// line is read cut; [offset] when it starts a line, or when the end is
  /// further away than a line may be long.
  Future<int> _lineEnd(RandomAccessFile file, int offset, int length) async {
    if (offset == 0 || offset == length) {
      return offset;
    }
    await file.setPosition(offset - 1);
    if (await file.readByte() == 0x0A) {
      return offset;
    }
    final limit = math.min(length, offset + maxLineBytes);
    for (var at = offset; at < limit;) {
      final block = await file.read(math.min(blockSize, limit - at));
      if (block.isEmpty) {
        return at;
      }
      final newline = block.indexOf(0x0A);
      if (newline >= 0) {
        return at + newline;
      }
      at += block.length;
    }
    return limit;
  }

  /// Where the line that holds the byte at [offset] starts, or null when
  /// that is further away than a line may be long.
  Future<int?> _lineStart(RandomAccessFile file, int offset) async {
    final limit = math.max(0, offset - maxLineBytes);
    for (var at = offset; at > limit;) {
      final from = math.max(limit, at - blockSize);
      await file.setPosition(from);
      final newline = (await file.read(at - from)).lastIndexOf(0x0A);
      if (newline >= 0) {
        return from + newline + 1;
      }
      at = from;
    }
    return limit == 0 ? 0 : null;
  }

  /// Entries appended to the file after byte [from] (in the middle of a
  /// line, from that line's start), as they come, checking every
  /// [interval]. A file that shrinks (rotated or cleared) is read again from
  /// its start. Cancel the subscription to stop.
  Stream<LogEntry> tail({
    required int from,
    Duration interval = const Duration(seconds: 1),
  }) {
    var cancelled = false;
    StreamSubscription<LogEntry>? subscription;
    late final StreamController<LogEntry> controller;
    controller = StreamController<LogEntry>(
      onListen: () =>
          subscription = _tail(from, interval, () => cancelled).listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          ),
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () {
        cancelled = true;
        return subscription?.cancel();
      },
    );
    return controller.stream;
  }

  /// How many checks an entry waits for the rest of a line after it.
  static const int _mostIdle = 5;

  /// How many bytes tell one file from another: some entries with their
  /// times.
  static const int _beginning = 512;

  static bool _startsWith(Uint8List bytes, Uint8List beginning) {
    if (bytes.length < beginning.length) {
      return false;
    }
    for (var i = 0; i < beginning.length; i++) {
      if (bytes[i] != beginning[i]) {
        return false;
      }
    }
    return true;
  }

  /// [tail] as a generator, which sees that its reader is gone only when it
  /// has an entry to hand on: in a file that nobody writes to, never. So it
  /// asks [cancelled] with every check.
  Stream<LogEntry> _tail(
    int from,
    Duration interval,
    bool Function() cancelled,
  ) async* {
    // Up to where the file is read; null until the line at [from] is found.
    int? position;
    // The line being read: where it starts, what is kept of it, and whether
    // it is dropped, because the stream began far inside it.
    var lineOffset = 0;
    final line = BytesBuilder();
    var skipping = false;
    int? entryOffset;
    var entryLines = <String>[];
    var entryBytes = 0;
    var entryEnd = 0;
    // The checks in a row that found nothing new.
    var idle = 0;
    // The file went away as it was opened, or is another one.
    var gone = false;
    // How the file that is read begins.
    var beginning = Uint8List(0);

    LogEntry? flush() {
      final offset = entryOffset;
      if (offset == null) {
        return null;
      }
      final entry = LogEntry.parse(
        entryLines.join('\n'),
        offset,
        entryEnd - offset,
      );
      entryOffset = null;
      entryLines = [];
      entryBytes = 0;
      return entry;
    }

    while (!cancelled()) {
      final file = File(path);
      final length = gone ? 0 : await _length(file);
      gone = false;
      if (length < (position ?? from)) {
        final done = flush();
        if (done != null) {
          yield done;
        }
        position = lineOffset = 0;
        beginning = Uint8List(0);
        line.clear();
        skipping = false;
      }
      var block = Uint8List(0);
      if (position == null || length > position) {
        final handle = await _open(file);
        if (handle == null) {
          // Gone since: as if it had been empty at this look. What is there
          // next is another file.
          gone = true;
          position ??= 0;
          continue;
        }
        try {
          // What was opened may have taken the place of the file since, and
          // be longer than that was: it begins otherwise.
          final opened = await handle.length();
          final start = await handle.read(math.min(opened, _beginning));
          if (opened < (position ?? from) || !_startsWith(start, beginning)) {
            gone = true;
            position ??= 0;
            continue;
          }
          beginning = start;
          if (position == null) {
            position = math.max(0, from);
            final lineStart = await _lineStart(handle, position);
            skipping = lineStart == null;
            position = lineOffset = lineStart ?? position;
          }
          await handle.setPosition(position);
          block = await handle.read(
            math.min(opened - position, 8 * 1024 * 1024),
          );
        } finally {
          await handle.close();
        }
      }
      var at = 0;
      while (at < block.length) {
        final newline = block.indexOf(0x0A, at);
        final end = newline < 0 ? block.length : newline;
        if (!skipping) {
          final room = math.max(0, maxLineBytes - line.length);
          line.add(Uint8List.sublistView(block, at, math.min(end, at + room)));
        }
        if (newline < 0) {
          // The rest of the line has not been written yet, or read.
          break;
        }
        at = newline + 1;
        final lineEnd = position + at;
        if (!skipping) {
          var bytes = line.takeBytes();
          if (bytes.isNotEmpty && bytes.last == 0x0D) {
            bytes = Uint8List.sublistView(bytes, 0, bytes.length - 1);
          }
          final text = utf8.decode(bytes, allowMalformed: true);
          if (entryOffset == null ||
              entryBytes >= maxEntryBytes ||
              LogEntry.startsEntry(text)) {
            final done = flush();
            if (done != null) {
              yield done;
            }
            entryOffset = lineOffset;
          }
          entryLines.add(text);
          entryBytes += _weight(bytes);
          entryEnd = lineEnd;
        }
        skipping = false;
        lineOffset = lineEnd;
      }
      position += block.length;
      idle = block.isEmpty ? idle + 1 : 0;
      if (idle > (line.isEmpty ? 0 : _mostIdle)) {
        // Nothing new, and no part of a line that may belong to it (or one
        // that nobody goes on with): the entry being gathered is complete.
        final done = flush();
        if (done != null) {
          yield done;
        }
      }
      await Future<void>.delayed(interval);
    }
  }

  /// How long [file] is; 0 while it is not there (rotated, deleted).
  static Future<int> _length(File file) async {
    try {
      return await file.length();
    } on PathNotFoundException {
      return 0;
    }
  }

  static Future<RandomAccessFile?> _open(File file) async {
    try {
      return await file.open();
    } on PathNotFoundException {
      return null;
    }
  }
}

/// The start of a line whose end was read first, block by block towards the
/// front; at most about [max] bytes of it, those nearest to its start.
final class _LineStart {
  _LineStart(this.max);

  final int max;
  final ListQueue<Uint8List> _blocks = ListQueue();

  /// The bytes held.
  int length = 0;

  /// Whether the end of the line was dropped.
  bool isCut = false;

  void add(Uint8List block) {
    if (block.isEmpty) {
      return;
    }
    _blocks.addFirst(block);
    length += block.length;
    while (length - _blocks.last.length >= max) {
      length -= _blocks.removeLast().length;
      isCut = true;
    }
  }

  /// The line that begins with [first], as far as it is kept.
  Uint8List take(Uint8List first) {
    var line = first;
    if (length > 0) {
      final bytes = BytesBuilder(copy: false)..add(first);
      _blocks.forEach(bytes.add);
      line = bytes.takeBytes();
      _blocks.clear();
      length = 0;
      isCut = false;
    }
    return line.length > max ? Uint8List.sublistView(line, 0, max) : line;
  }
}
