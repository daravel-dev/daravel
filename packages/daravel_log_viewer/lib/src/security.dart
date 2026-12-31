import 'dart:io';

import 'package:daravel/daravel.dart' show normalizeKeyName, redactUrlInText;
import 'package:path/path.dart' as p;

import 'entry.dart';

/// Thrown for a file name the viewer refuses (a path, a hidden file, not a
/// `.log`): answered with 404, as if the file did not exist.
final class LogFileRefused implements Exception {
  /// The log file [name] may not be read.
  const LogFileRefused(this.name);

  /// The file asked for.
  final String name;
  @override
  String toString() => 'LogFileRefused: $name';
}

/// Lets the viewer open only `.log` files directly inside its folder.
final class PathGuard {
  /// Keeps file access inside [directory].
  PathGuard(this.directory);

  /// The log directory.
  final String directory;

  static final RegExp _name = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,200}\.log$',
  );

  /// Whether [name] may name a log file (no separators, no `..`, no NUL,
  /// not hidden, ends with `.log`).
  static bool validName(String name) =>
      _name.hasMatch(name) && !name.contains('..');

  /// The file [name] in the folder, or [LogFileRefused]. A symbolic link
  /// pointing outside the folder is refused too.
  File resolve(String name) {
    if (!validName(name)) {
      throw LogFileRefused(name);
    }
    final root = Directory(directory);
    if (!root.existsSync()) {
      throw LogFileRefused(name);
    }
    final file = File(p.join(directory, name));
    if (!file.existsSync()) {
      throw LogFileRefused(name);
    }
    final real = p.canonicalize(file.resolveSymbolicLinksSync());
    final realRoot = p.canonicalize(root.resolveSymbolicLinksSync());
    if (p.dirname(real) != realRoot) {
      throw LogFileRefused(name);
    }
    return file;
  }

  /// The log files of the folder, newest first.
  List<File> files() {
    final root = Directory(directory);
    if (!root.existsSync()) {
      return const [];
    }
    final files = [
      for (final entity in root.listSync(followLinks: false))
        if (entity is File && validName(p.basename(entity.path))) entity,
    ];
    if (files.length < 2) {
      return files;
    }
    // Read each timestamp once so sorting does no I/O and a file being
    // appended to keeps the same sort key throughout this listing. One that
    // is gone by now is as old as can be.
    final dated = [for (final file in files) (file, file.statSync().modified)]
      ..sort((a, b) => b.$2.compareTo(a.$2));
    return [for (final entry in dated) entry.$1];
  }
}

/// Hides the values of sensitive keys before an entry reaches the page.
final class Masker {
  /// Masks the values of the keys that contain one of [keys], compared
  /// without case, `-` and `_`, as `LOG_REDACT` does: `api_key` stands for
  /// `X-Api-Key` and `apiKey` too.
  Masker(List<String> keys)
    : this._([
        for (final key in keys)
          if (normalizeKeyName(key.trim()) case final name when name.isNotEmpty)
            name,
      ]);

  Masker._(this._keys)
    : _key = _keys.isEmpty
          ? null
          : RegExp(
              [
                for (final key in _keys)
                  key.split('').map(RegExp.escape).join('[_-]*'),
              ].join('|'),
              caseSensitive: false,
            );

  /// What a masked value shows.
  static const String mask = '********';

  final List<String> _keys;
  final RegExp? _key;

  bool _sensitive(String key) {
    final name = normalizeKeyName(key);
    return _keys.any(name.contains);
  }

  /// [entry] as the viewer shows it: [LogEntry.toJson], masked.
  Map<String, Object?> entry(LogEntry entry) {
    var message = entry.message;
    var trace = entry.trace;
    if (trace != null && !entry.raw.startsWith('{')) {
      // The lines of one text: a value may begin in the first and end in
      // another.
      final lines = text('$message\n$trace');
      final end = lines.indexOf('\n');
      message = end < 0 ? lines : lines.substring(0, end);
      trace = end < 0 ? null : lines.substring(end + 1);
    } else {
      message = text(message);
      trace = trace == null ? null : text(trace);
    }
    return {
      ...entry.toJson(),
      'message': message,
      'context': json(entry.context),
      'error': entry.error == null ? null : text(entry.error!),
      'trace': trace,
    };
  }

  /// [value] with the values of sensitive keys replaced, at any depth.
  Object? json(Object? value) => switch (value) {
    final Map<Object?, Object?> map => {
      for (final MapEntry(:key, value: inner) in map.entries)
        '$key': _sensitive('$key') ? mask : json(inner),
    },
    final List<Object?> list => [for (final item in list) json(item)],
    final String text => this.text(text),
    _ => value,
  };

  /// [text] with the value after each sensitive key (`password=x`,
  /// `"token": "y"`, `Authorization: Bearer z`) replaced, and the passwords
  /// in its URLs ([redactUrlInText]).
  ///
  /// A value ends
  /// - at its closing quote or bracket; one that is never closed, as in a
  ///   text that was cut, runs to the end. The quotes may be escaped
  ///   (`\"token\":\"y\"`), as in JSON inside a string;
  /// - after the credentials of an `Authorization` (`Basic x`, `Digest a="b",
  ///   c=d`) or of a known scheme (`token: Bearer x`), and after the last
  ///   pair of a `Cookie`;
  /// - after its last line for a PEM block;
  /// - otherwise at white space or one of `,;&}]`: a password with a space
  ///   and no quotes around it cannot be told from the text after it.
  ///
  /// Time linear in the text.
  String text(String text) {
    final pattern = _key;
    if (pattern == null) {
      return text;
    }
    final source = text.contains('://')
        ? redactUrlInText(text, names: _keys)
        : text;
    StringBuffer? out;
    var copied = 0;
    var from = 0;
    while (true) {
      final match = pattern.allMatches(source, from).firstOrNull;
      if (match == null) {
        break;
      }
      var end = match.end;
      while (end < source.length && _isKeyCharacter(source.codeUnitAt(end))) {
        end++;
      }
      final value = _valueStart(source, end);
      if (value == null) {
        from = end;
        continue;
      }
      var start = match.start;
      while (start > from && _isKeyCharacter(source.codeUnitAt(start - 1))) {
        start--;
      }
      var (open, valueEnd, close) = _value(
        source,
        value,
        key: source.substring(start, end).toLowerCase(),
        colon: source.substring(end, value).contains(':'),
      );
      if (valueEnd == value) {
        from = value;
        continue;
      }
      final last = _withNextKey(pattern, source, value, valueEnd);
      if (last > valueEnd) {
        (open, valueEnd, close) = ('', last, '');
      }
      (out ??= StringBuffer())
        ..write(source.substring(copied, value))
        ..write(open)
        ..write(mask)
        ..write(close);
      copied = from = valueEnd;
    }
    return out == null ? source : '$out${source.substring(copied)}';
  }

  /// Where the value at [value] ends when it is a sensitive key itself with
  /// a value of its own (`Password:` without one, then a line `Token: x`):
  /// after that one, if it ends later than [valueEnd].
  static int _withNextKey(
    RegExp pattern,
    String text,
    int value,
    int valueEnd,
  ) {
    var start = value;
    var end = valueEnd;
    // Keys without a value in a row, a few at a time: that bounds the time.
    for (var depth = 1; ; depth++) {
      // `[token] => x`, `'token': x` and `$token = x` too.
      while (start < text.length &&
          (text.codeUnitAt(start) == 0x5B ||
              text.codeUnitAt(start) == 0x24 ||
              text.codeUnitAt(start) == 0x5C ||
              _isQuote(text.codeUnitAt(start)))) {
        start++;
      }
      var name = start;
      while (name < text.length && _isKeyCharacter(text.codeUnitAt(name))) {
        name++;
      }
      final next = name == start ? null : _valueStart(text, name);
      if (next == null) {
        return end;
      }
      final key = text.substring(start, name);
      if (!pattern.hasMatch(key)) {
        return end;
      }
      final (_, nextEnd, _) = _value(
        text,
        next,
        key: key.toLowerCase(),
        colon: text.substring(name, next).contains(':'),
      );
      if (nextEnd < end || (nextEnd == end && depth >= 8)) {
        return end;
      }
      if (depth >= 8) {
        // The next key starts a value of its own.
        return start;
      }
      end = nextEnd;
      start = next;
    }
  }

  /// Where the value begins of a key that ends at [end], or null when no `:`
  /// or `=` follows. Between them a quote or a `]` may close the key
  /// (`"token":`, `user[password]=`); `=>` and `==` separate as well.
  static int? _valueStart(String text, int end) {
    var i = _quoteAt(text, end) ?? end;
    while (text.startsWith(']', i)) {
      i++;
    }
    i = _skipSpace(text, i);
    if (!text.startsWith(':', i) && !text.startsWith('=', i)) {
      return null;
    }
    i++;
    while (text.startsWith('=', i) ||
        text.startsWith('>', i) ||
        text.startsWith(':', i)) {
      i++;
    }
    return _skipSpace(text, i);
  }

  /// What opens the value at [start], where it ends, and what closes it.
  static (String, int, String) _value(
    String text,
    int start, {
    required String key,
    required bool colon,
  }) {
    if (_quoteAt(text, start) case final int inside) {
      final open = text.substring(start, inside);
      final end = _quotedEnd(text, start, inside);
      return (open, end ?? text.length, end == null ? '' : open);
    }
    if (_phpType.matchAsPrefix(text, start) case final Match type) {
      // `string(7) "x"`, `Array ( [0] => x )`: the value is what follows.
      final (_, end, _) = _value(text, type.end, key: key, colon: colon);
      return ('', end, '');
    }
    if (start < text.length && _closing(text.codeUnitAt(start)) != null) {
      return ('', _tokenEnd(text, _bracketsEnd(text, start)), '');
    }
    if (text.startsWith(_pemBegin, start)) {
      final last = text.indexOf(_pemEnd, start);
      final end = last < 0 ? -1 : text.indexOf('-----', last + _pemEnd.length);
      return ('', end < 0 ? text.length : end + 5, '');
    }
    if (key.contains('cookie') &&
        (colon || _cookieName.matchAsPrefix(text, start) != null)) {
      // Headers of one name may be joined to one, but `cookies: 3, id=7` are
      // two fields.
      final joined =
          key.endsWith('cookie') &&
          _cookieName.matchAsPrefix(text, start) != null;
      return ('', _cookieEnd(text, start, joined: joined), '');
    }
    final header = key.contains('authorization');
    var end = _credentialsEnd(text, start, header: header);
    while (end > start) {
      // Two headers joined to one: `Basic x, Bearer y`.
      final next = _joined.matchAsPrefix(text, end);
      if (next == null) {
        break;
      }
      end = _credentialsEnd(text, next.end, header: header);
    }
    return ('', end, '');
  }

  /// The type that PHP's `var_dump`, `print_r` and `var_export` write before
  /// a string or a list.
  static final RegExp _phpType = RegExp(
    r'(?:string\(\d+\)|(?:array|object)\([^()\s]*\)(?:#\d+ \(\d+\))?)'
    r'\s*(?=["{])'
    r'|(?:array|[a-z0-9_\\]+ object)\s*(?=\()',
    caseSensitive: false,
  );

  static const String _pemBegin = '-----BEGIN ';
  static const String _pemEnd = '-----END ';

  /// The schemes that are recognised after any key.
  static const String _schemes =
      'aws4-hmac-sha256|basic|bearer|digest|dpop|hawk|negotiate|ntlm|oauth';
  static final RegExp _scheme = RegExp(
    '(?:$_schemes):?(?=\\s)',
    caseSensitive: false,
  );

  /// What reads as a scheme in an `Authorization`.
  static final RegExp _anyScheme = RegExp(r'[A-Za-z][A-Za-z0-9_-]*:?(?=\s)');
  static final RegExp _joined = RegExp(
    '[ \\t]*,[ \\t]*(?=(?:$_schemes)[ \\t])',
    caseSensitive: false,
  );

  /// White space within one header, whose line may be folded.
  static final RegExp _gap = RegExp(r'(?:[ \t]|\r?\n[ \t])+');

  /// `name=` of a parameter (`realm="x"`), which the padding of Base64 is
  /// not, and what stands between two.
  static final RegExp _parameter = RegExp(
    r'[A-Za-z0-9_.*-]+'
    r'''(?:[ \t]*=[ \t]*(?=\\*["'])|=(?![=\s,;]|$))''',
  );
  static final RegExp _betweenParameters = RegExp(
    r'[ \t]*[,;](?:[ \t]|\r?\n[ \t])*|[ \t]+',
  );

  /// Where the credentials at [start] end: one token, or a scheme and what
  /// follows it.
  static int _credentialsEnd(String text, int start, {required bool header}) {
    if (header) {
      final parameters = _parametersEnd(text, start);
      if (parameters != null) {
        return parameters;
      }
    }
    var i = start;
    var scheme = (header ? _anyScheme : _scheme).matchAsPrefix(text, i);
    while (scheme != null) {
      final gap = _gap.matchAsPrefix(text, scheme.end);
      if (gap == null) {
        return scheme.end;
      }
      i = gap.end;
      final parameters = _parametersEnd(text, i);
      if (parameters != null) {
        return parameters;
      }
      scheme = _scheme.matchAsPrefix(text, i);
    }
    final end = _atomEnd(text, i);
    return end > i ? end : _tokenEnd(text, start);
  }

  /// Where the list of `name=value` at [start] ends, or null without one.
  static int? _parametersEnd(String text, int start) {
    int? end;
    var i = start;
    while (true) {
      final name = _parameter.matchAsPrefix(text, i);
      if (name == null) {
        return end;
      }
      // A `;` separates the values of one parameter (`host;x-amz-date`).
      end = _atomEnd(text, name.end, semicolon: false);
      final between = _betweenParameters.matchAsPrefix(text, end);
      if (between == null) {
        return end;
      }
      i = between.end;
    }
  }

  /// Where the pairs of the cookie header at [start] end.
  static int _cookieEnd(String text, int start, {required bool joined}) {
    var end = start;
    var i = start;
    while (true) {
      final part = _cookiePart.matchAsPrefix(text, i);
      if (part == null) {
        return end;
      }
      end = part.end;
      final next =
          _nextCookie.matchAsPrefix(text, end) ??
          (joined ? _joinedCookie.matchAsPrefix(text, end) : null);
      if (next == null) {
        return end;
      }
      i = next.end;
    }
  }

  /// `name=` of a pair.
  static final RegExp _cookieName = RegExp(r'[A-Za-z0-9!#$%*+.^_|~-]+=');

  /// A pair or an attribute, whose date holds a comma and spaces.
  static final RegExp _cookiePart = RegExp(
    r'expires=[a-z]{3,9}, [0-9a-z: -]{10,30}?(?:gmt|utc)'
    r'|[^\s;,="]+="[^"\r\n]*"|[^\s;,]+',
    caseSensitive: false,
  );
  static final RegExp _nextCookie = RegExp(r'[ \t]*;(?:[ \t]|\r?\n[ \t])*');
  static final RegExp _joinedCookie = RegExp(
    r'[ \t]*,[ \t]*(?=[A-Za-z0-9!#$%*+.^_|~-]+=)',
  );

  /// Where the quoted string or the token at [start] ends.
  static int _atomEnd(String text, int start, {bool semicolon = true}) {
    if (_quoteAt(text, start) case final int inside) {
      return _quotedEnd(text, start, inside) ?? text.length;
    }
    return _tokenEnd(text, start, semicolon: semicolon);
  }

  /// Where the token at [start] ends: at white space or one of `,;&}]`.
  static int _tokenEnd(String text, int start, {bool semicolon = true}) {
    var i = start;
    while (i < text.length) {
      final c = text.codeUnitAt(i);
      if (_isSpace(c) ||
          c == 0x2C ||
          (c == 0x3B && semicolon) ||
          c == 0x26 ||
          c == 0x7D ||
          c == 0x5D) {
        break;
      }
      i++;
    }
    return i;
  }

  /// Where the string goes on after the quote at [start], which any number
  /// of backslashes may escape, or null when there is none.
  static int? _quoteAt(String text, int start) {
    var i = start;
    while (i < text.length && text.codeUnitAt(i) == 0x5C) {
      i++;
    }
    return i < text.length && _isQuote(text.codeUnitAt(i)) ? i + 1 : null;
  }

  /// Where the string ends that was opened at [start] and goes on at
  /// [inside], its closing quote included, or null when it is not closed.
  ///
  /// The opening quote has as many backslashes before it as the strings
  /// around it ask for: none, one in JSON inside a string, three one level
  /// deeper. Each quote within it has more, once the pairs that stand for a
  /// backslash are taken away; one with fewer ends a string around it.
  static int? _quotedEnd(String text, int start, int inside) {
    final quote = text.codeUnitAt(inside - 1);
    final escapes = inside - 1 - start;
    final cycle = 2 * (escapes + 1);
    var backslashes = 0;
    for (var i = inside; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c == 0x5C) {
        backslashes++;
        continue;
      }
      if (c == quote) {
        if (backslashes < escapes) {
          return i - backslashes;
        }
        if (backslashes % cycle == escapes) {
          // `'it''s'`: SQL doubles the quote.
          if (quote != 0x27 || escapes > 0 || !text.startsWith("'", i + 1)) {
            return i + 1;
          }
          i++;
        }
      }
      backslashes = 0;
    }
    return null;
  }

  /// The bracket that closes [c], or null when it opens none.
  static int? _closing(int c) => switch (c) {
    0x28 => 0x29,
    0x5B => 0x5D,
    0x7B => 0x7D,
    _ => null,
  };

  /// Where the bracket at [start] is closed; the end of [text] when it is
  /// not. Brackets in a string do not count, nor do those of another kind.
  /// A `'` opens a string unless it stands in a word (`don't`) or is never
  /// closed.
  static int _bracketsEnd(String text, int start) {
    final open = text.codeUnitAt(start);
    final close = _closing(open);
    var depth = 0;
    var escape = start;
    var apostrophes = true;
    for (var i = start; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c == 0x5C) {
        continue;
      }
      if (c == open) {
        depth++;
      } else if (c == close) {
        if (--depth == 0) {
          return i + 1;
        }
      } else if (c == 0x22 ||
          (c == 0x27 &&
              apostrophes &&
              !_isKeyCharacter(text.codeUnitAt(escape - 1)))) {
        final end = _quotedEnd(text, escape, i + 1);
        if (end != null) {
          i = end - 1;
        } else if (c == 0x22) {
          return text.length;
        } else {
          apostrophes = false;
        }
      }
      escape = i + 1;
    }
    return text.length;
  }

  static int _skipSpace(String text, int start) {
    var i = start;
    while (i < text.length && _isSpace(text.codeUnitAt(i))) {
      i++;
    }
    return i;
  }

  static bool _isQuote(int c) => c == 0x22 || c == 0x27;

  static bool _isSpace(int c) =>
      c == 0x20 || (c >= 0x09 && c <= 0x0D) || c == 0xA0;

  /// A letter, a digit, `_`, `.` or `-`.
  static bool _isKeyCharacter(int c) =>
      (c >= 0x30 && c <= 0x39) ||
      ((c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A) ||
      c == 0x5F ||
      c == 0x2E ||
      c == 0x2D;
}
