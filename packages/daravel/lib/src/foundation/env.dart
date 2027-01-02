import 'dart:collection';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'exceptions.dart';
import 'url_redaction.dart';

/// Decrypts the contents of an encrypted environment file with [key]
/// (`EnvironmentEncrypter.decrypt` in the application).
typedef EnvDecrypter = Future<String> Function(String contents, String key);

/// Typed access to environment variables loaded from `.env` files, the OS
/// environment and explicit overrides (BLUEPRINT_V2 §7.1.3).
///
/// Precedence (highest first): explicit overrides → OS environment → `.env`.
final class Env {
  Env._(this._values) {
    // An `APP_ENV=` that was left empty is no other environment than the
    // default one: what only production refuses would be allowed.
    if (_values.containsKey('APP_ENV') && filled('APP_ENV') == null) {
      _values.remove('APP_ENV');
    }
  }

  /// Creates an [Env] from an in-memory map (tests, CLI).
  factory Env.fromMap(Map<String, String> values) => Env._(Map.of(values));

  final Map<String, String> _values;

  // The names phpdotenv 5 (Laravel) takes: digits first, dots and letters
  // outside ASCII too.
  static final RegExp _keyPattern = RegExp(
    r'^[\p{Ll}\p{Lu}\p{M}\p{N}_.]+$',
    unicode: true,
  );
  static final RegExp _exportPattern = RegExp(r'^export\s+(?=[^\s=])');
  static final RegExp _linePattern = RegExp(r'\r\n|\n|\r');
  static final RegExp _commentPattern = RegExp(r'[ \t]#');
  static final RegExp _blankCommentPattern = RegExp(r'[ \t]+#');
  // phpdotenv 5 (Laravel) resolves only `${NAME}`; a bare `$` is literal.
  static final RegExp _expansionPattern = RegExp(r'\$\{([a-zA-Z0-9_.]+)\}');

  /// Loads `[basePath]/[fileName]` when it exists, then the environment
  /// specific overlay `[fileName].{APP_ENV}` (e.g. `.env.testing`), then the
  /// OS environment (when [includePlatform]) and finally [overrides].
  ///
  /// `APP_ENV` for the overlay is taken from [overrides], the OS environment
  /// and the base file, in that order of precedence.
  ///
  /// Quotes around a whole value of the OS environment are not part of it, as
  /// in `env()` of Laravel: `docker run --env-file` passes them on.
  ///
  /// Encrypted files (`.env.encrypted`, `.env.{APP_ENV}.encrypted`, written
  /// by `dartisan env:encrypt` or `php artisan env:encrypt`) are decrypted in
  /// memory with [decrypt] when one of [encryptionKeyVariables] is set, and
  /// override the plain file of the same level. Nothing is written to disk.
  static Future<Env> load({
    required String basePath,
    Map<String, String> overrides = const {},
    String fileName = '.env',
    bool includePlatform = true,
    EnvDecrypter? decrypt,
    List<String> encryptionKeyVariables = const [
      'DARAVEL_ENV_ENCRYPTION_KEY',
      'LARAVEL_ENV_ENCRYPTION_KEY',
    ],
  }) async {
    final platform = includePlatform ? _platform() : const <String, String>{};
    String? found;
    for (final name in encryptionKeyVariables) {
      final value = overrides[name] ?? platform[name];
      // An empty one is what a deployment leaves of a secret that is not set.
      if (value != null && value.isNotEmpty) {
        found = value;
        break;
      }
    }
    final key = found;
    final values = <String, String>{};
    Future<void> loadLevel(String name, Map<String, String> context) async {
      final plain = File(p.join(basePath, name));
      if (await plain.exists()) {
        values.addAll(
          _parse(await plain.readAsString(), context: context, os: platform),
        );
      }
      final encrypted = File(p.join(basePath, '$name.encrypted'));
      if (decrypt != null && key != null && await encrypted.exists()) {
        final String contents;
        try {
          contents = await decrypt(await encrypted.readAsString(), key);
        } catch (error) {
          throw EnvException(
            'Could not decrypt $name.encrypted with the configured key: '
            '$error',
          );
        }
        values.addAll(
          _parse(contents, context: {...values, ...context}, os: platform),
        );
      }
    }

    await loadLevel(fileName, platform);
    final appEnv =
        overrides['APP_ENV'] ?? platform['APP_ENV'] ?? values['APP_ENV'];
    if (appEnv != null && !_saysNothing(appEnv)) {
      await loadLevel('$fileName.$appEnv', {...values, ...platform});
    }
    values.addAll(platform);
    values.addAll(overrides);
    return Env._(values);
  }

  /// The environment of the process without the quotes around its values, and
  /// with names in any case where they are the same, as on Windows.
  static Map<String, String> _platform() {
    final values = Platform.isWindows
        ? LinkedHashMap<String, String>(
            equals: (a, b) => a.toUpperCase() == b.toUpperCase(),
            hashCode: (name) => name.toUpperCase().hashCode,
          )
        : <String, String>{};
    Platform.environment.forEach(
      (name, value) => values[name] = _unquoted(value),
    );
    return values;
  }

  static bool _saysNothing(String value) =>
      const {'', 'null', '(null)'}.contains(value.trim().toLowerCase());

  static String _unquoted(String value) =>
      value.length > 1 &&
          (value.startsWith('"') || value.startsWith("'")) &&
          value.endsWith(value[0])
      ? value.substring(1, value.length - 1)
      : value;

  /// Parses dotenv [contents] as Laravel's phpdotenv does: comments, the
  /// `export` prefix, single and double quotes, the escapes `\n`, `\r`, `\t`,
  /// `\f`, `\v`, `\"`, `\\` and `\$` in double quotes, `${VAR}` expansion (a
  /// bare `$VAR` stays literal) in unquoted and double quoted values, and
  /// inline ` # comments` after a value. A name without `=` is not set.
  static Map<String, String> parse(
    String contents, {
    Map<String, String> context = const {},
  }) => _parse(contents, context: context, os: const {});

  /// The keys of dotenv [contents] whose value has a `#` that [parse] keeps
  /// and at which Laravel ends the value: `KEY=ab#cd`, without quotes, is
  /// `ab#cd` here and `ab` there.
  static List<String> keysCutByLaravel(String contents) {
    final cut = <String, bool>{};
    _parse(
      contents,
      context: const {},
      os: const {},
      onValue: (key, raw) => cut[key] =
          !raw.startsWith('"') &&
          !raw.startsWith("'") &&
          raw.split(_commentPattern).first.contains('#'),
    );
    return [
      for (final MapEntry(:key, :value) in cut.entries)
        if (value) key,
    ];
  }

  /// [parse], where a `${VAR}` that [os] has is that of [os]: the process
  /// environment wins over the file there too, as in Laravel.
  static Map<String, String> _parse(
    String contents, {
    required Map<String, String> context,
    required Map<String, String> os,
    void Function(String key, String raw)? onValue,
  }) {
    final values = <String, String>{};
    String? lookup(String name) => os[name] ?? values[name] ?? context[name];
    final lines = contents.split(_linePattern);
    for (var lineNumber = 0; lineNumber < lines.length; lineNumber++) {
      // The blanks at its end belong to a value that goes on in the next line.
      final line = lines[lineNumber].trimLeft();
      if (line.isEmpty || line.startsWith('#')) {
        continue;
      }
      final statement = line.replaceFirst(_exportPattern, '');
      final separator = statement.indexOf('=');
      var key = separator < 0
          ? statement.trimRight()
          : statement.substring(0, separator).trim();
      if (key.length > 2 &&
          (key[0] == '"' || key[0] == "'") &&
          key[key.length - 1] == key[0]) {
        key = key.substring(1, key.length - 1);
      }
      if (!_keyPattern.hasMatch(key)) {
        throw EnvException(
          separator <= 0
              ? 'Invalid .env line ${lineNumber + 1}: expected KEY=VALUE.'
              : 'Invalid .env key "$key" on line ${lineNumber + 1}.',
        );
      }
      if (separator < 0) {
        values.remove(key);
        continue;
      }
      var rawValue = statement.substring(separator + 1);
      // A blank in front of it makes a `#` a comment, not the value.
      rawValue = rawValue.startsWith(_blankCommentPattern)
          ? ''
          : rawValue.trimLeft();
      final startLine = lineNumber + 1;
      // A double-quoted value may span lines, as in phpdotenv (PEM keys).
      if (rawValue.startsWith('"') && !closesQuote(rawValue, 1)) {
        while (lineNumber + 1 < lines.length) {
          lineNumber++;
          final next = lines[lineNumber];
          rawValue = '$rawValue\n$next';
          if (closesQuote(next, 0)) {
            break;
          }
        }
      }
      onValue?.call(key, rawValue);
      values[key] = _parseValue(rawValue.trimRight(), lookup, startLine);
    }
    return values;
  }

  /// Whether [text] has an unescaped `"` at or after [from].
  @internal
  static bool closesQuote(String text, int from) {
    for (var i = from; i < text.length; i++) {
      if (text[i] == r'\') {
        i++;
      } else if (text[i] == '"') {
        return true;
      }
    }
    return false;
  }

  static String _parseValue(
    String raw,
    String? Function(String name) lookup,
    int lineNumber,
  ) {
    if (raw.isEmpty) {
      return '';
    }
    if (raw.startsWith('"')) {
      final buffer = StringBuffer();
      // Where a `$` of the text may begin a reference; an escaped one may not.
      final references = <int>[];
      var index = 1;
      var closed = false;
      while (index < raw.length) {
        final char = raw[index];
        if (char == r'\' && index + 1 < raw.length) {
          final next = raw[index + 1];
          switch (next) {
            case 'n':
              buffer.write('\n');
            case 't':
              buffer.write('\t');
            case 'r':
              buffer.write('\r');
            case 'f':
              buffer.write('\f');
            case 'v':
              buffer.write('\v');
            case '"' || r'\' || r'$':
              buffer.write(next);
            default:
              buffer
                ..write(r'\')
                ..write(next);
          }
          index += 2;
          continue;
        }
        if (char == '"') {
          closed = true;
          break;
        }
        if (char == r'$') {
          references.add(buffer.length);
        }
        buffer.write(char);
        index++;
      }
      if (!closed) {
        throw EnvException(
          'Unterminated double quote on .env line $lineNumber.',
        );
      }
      return _expand(buffer.toString(), references, lookup);
    }
    if (raw.startsWith("'")) {
      final end = raw.indexOf("'", 1);
      if (end == -1) {
        throw EnvException(
          'Unterminated single quote on .env line $lineNumber.',
        );
      }
      return raw.substring(1, end);
    }
    final comment = raw.indexOf(_commentPattern);
    final value = comment < 0 ? raw : raw.substring(0, comment).trimRight();
    return _expand(value, [
      for (var i = 0; i < value.length; i++)
        if (value[i] == r'$') i,
    ], lookup);
  }

  /// Resolves the [references] of [value], the last one first, as phpdotenv:
  /// `${A_${B}}` is the variable that `A_` and the value of `B` name.
  static String _expand(
    String value,
    List<int> references,
    String? Function(String name) lookup,
  ) {
    var text = value;
    for (final start in references.reversed) {
      final match = _expansionPattern.matchAsPrefix(text, start);
      // Unknown references stay as written, as in phpdotenv.
      if (match != null) {
        text = text.replaceRange(
          start,
          match.end,
          lookup(match.group(1)!) ?? match.group(0)!,
        );
      }
    }
    return text;
  }

  // ---------------------------------------------------------------------------
  // Typed accessors
  // ---------------------------------------------------------------------------

  /// This environment with [values] over it (the numbers that
  /// `APP_ISOLATES=auto` and `DB_POOL_SIZE=auto` stand for); itself when
  /// [values] is empty.
  Env overriddenBy(Map<String, String> values) =>
      values.isEmpty ? this : Env._(<String, String>{..._values, ...values});

  /// Whether [key] is defined (possibly with an empty value).
  bool has(String key) => _values.containsKey(key);

  /// The value of [key], or `null` when it says nothing: not set, blank, or
  /// what `env()` of Laravel reads as null. For a setting whose empty line
  /// can only mean its default.
  @internal
  String? filled(String key) {
    final value = _values[key];
    return value == null || _saysNothing(value) ? null : value;
  }

  /// The raw value of [key], or `null`.
  String? maybeString(String key) => _values[key];

  /// The value of [key], or [fallback]; throws [EnvException] if neither
  /// exists.
  String string(String key, [String? fallback]) {
    final value = _values[key] ?? fallback;
    if (value == null) {
      throw EnvException('Environment variable [$key] is not set.');
    }
    return value;
  }

  /// Same as [string] but without a fallback (always required).
  String requireString(String key) => string(key);

  /// Parses [key] as an integer, or returns [fallback]. Throws when the value
  /// is present but not an integer.
  int integer(String key, [int? fallback]) {
    final raw = _values[key];
    if (raw == null || raw.isEmpty) {
      if (fallback == null) {
        throw EnvException('Environment variable [$key] is not set.');
      }
      return fallback;
    }
    final parsed = int.tryParse(raw.trim());
    if (parsed == null) {
      throw EnvException(
        'Environment variable [$key] must be an integer, got "$raw".',
      );
    }
    return parsed;
  }

  /// Parses [key] as a boolean (`true/false/1/0/yes/no/on/off`, and what
  /// `env()` of Laravel knows: `(true)`, `(false)`, `null`, `empty`; case
  /// insensitive), or returns [fallback].
  bool boolean(String key, [bool fallback = false]) {
    final raw = _values[key];
    if (raw == null || raw.isEmpty) {
      return fallback;
    }
    switch (raw.trim().toLowerCase()) {
      case 'true':
      case '(true)':
      case '1':
      case 'yes':
      case 'on':
        return true;
      case 'false':
      case '(false)':
      case '0':
      case 'no':
      case 'off':
      case 'null':
      case '(null)':
      case 'empty':
      case '(empty)':
      case '':
        return false;
      default:
        throw EnvException(
          'Environment variable [$key] must be a boolean, got "$raw".',
        );
    }
  }

  /// Splits [key] on commas (trimming entries), or returns [fallback].
  List<String> list(String key, [List<String> fallback = const []]) {
    final raw = _values[key];
    if (raw == null || raw.trim().isEmpty) {
      return fallback;
    }
    return raw
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  static final RegExp _durationPattern = RegExp(r'^(\d+)\s*(ms|s|m|h|d)?$');

  /// Parses [key] as a duration: `500ms`, `30s`, `5m`, `2h`, `1d`, or a bare
  /// number of seconds. Returns [fallback] when unset.
  Duration duration(String key, [Duration? fallback]) {
    final raw = _values[key];
    if (raw == null || raw.trim().isEmpty) {
      if (fallback == null) {
        throw EnvException('Environment variable [$key] is not set.');
      }
      return fallback;
    }
    final match = _durationPattern.firstMatch(raw.trim());
    if (match == null) {
      throw EnvException(
        'Environment variable [$key] must be a duration like 30s, 5m, 1h '
        'or 500ms, got "$raw".',
      );
    }
    // Microseconds per unit: a Duration holds at most 2^63 - 1 of them.
    final perUnit = switch (match.group(2)) {
      'ms' => Duration.microsecondsPerMillisecond,
      'm' => Duration.microsecondsPerMinute,
      'h' => Duration.microsecondsPerHour,
      'd' => Duration.microsecondsPerDay,
      _ => Duration.microsecondsPerSecond,
    };
    final amount = int.tryParse(match.group(1)!);
    if (amount == null || amount > 0x7fffffffffffffff ~/ perUnit) {
      throw EnvException(
        'Environment variable [$key] is too large for a duration, got '
        '"$raw".',
      );
    }
    return switch (match.group(2)) {
      'ms' => Duration(milliseconds: amount),
      'm' => Duration(minutes: amount),
      'h' => Duration(hours: amount),
      'd' => Duration(days: amount),
      _ => Duration(seconds: amount),
    };
  }

  /// Matches [key] against the `name` of [values] (case-insensitive).
  E enumValue<E extends Enum>(String key, List<E> values, [E? fallback]) {
    final raw = _values[key];
    if (raw == null || raw.trim().isEmpty) {
      if (fallback == null) {
        throw EnvException('Environment variable [$key] is not set.');
      }
      return fallback;
    }
    final wanted = raw.trim().toLowerCase();
    for (final value in values) {
      if (value.name.toLowerCase() == wanted) {
        return value;
      }
    }
    throw EnvException(
      'Environment variable [$key] must be one of '
      '${values.map((v) => v.name).join(', ')}, got "$raw".',
    );
  }

  /// Parses [key] as an absolute URL, or returns [fallback].
  Uri url(String key, [Uri? fallback]) {
    final raw = _values[key];
    if (raw == null || raw.trim().isEmpty) {
      if (fallback == null) {
        throw EnvException('Environment variable [$key] is not set.');
      }
      return fallback;
    }
    final parsed = Uri.tryParse(raw.trim());
    if (parsed == null || !parsed.hasScheme || !parsed.hasAuthority) {
      // The value may carry a password or a token: quoted redacted.
      throw EnvException(
        'Environment variable [$key] must be an absolute URL, got '
        '"${redactUrl(raw)}".',
      );
    }
    return parsed;
  }

  /// An unmodifiable snapshot of all values.
  Map<String, String> toMap() => Map.unmodifiable(_values);
}
