import 'dart:math' as math;

import 'package:daravel/daravel.dart' show SqlDialect;

/// One function on the stack of a CPU sample, or on the way to a query.
final class ProfileFrame {
  /// The function [name] of [library], declared at [line] of [file].
  const ProfileFrame(
    this.name, {
    this.library = '',
    this.file = '',
    this.line,
    this.application = false,
  });

  /// The function, with its class: `ChirpController.index`. A closure has
  /// the name of the function it is written in.
  final String name;

  /// The URI of its library, `package:` or `dart:` where it has one.
  final String library;

  /// Where it is written: below the project's root for the application.
  final String file;

  /// The line in [file].
  final int? line;

  /// Whether the file is the project's own.
  final bool application;

  /// `lib/app/chirps.dart:12`.
  String get location => line == null ? file : '$file:$line';
}

/// A stack the CPU was seen in, innermost frame first.
final class ProfileStack {
  /// [frames], seen [samples] times.
  const ProfileStack(this.frames, this.samples, {this.elsewhere = false});

  /// The functions, innermost first.
  final List<ProfileFrame> frames;

  /// How often the CPU was there.
  final int samples;

  /// Whether another isolate than the one that answers was seen there.
  final bool elsewhere;
}

/// A statement, with what it costs one request.
final class ProfiledQuery {
  /// The statement [sql], run [count] times a request for [timeMs] in all.
  const ProfiledQuery(
    this.sql, {
    required this.count,
    required this.timeMs,
    this.poolWaitMs = 0,
    this.origin = const [],
    this.relation,
  });

  /// The statement without a value in it ([statementText]).
  final String sql;

  /// How often one request runs it, on average.
  final double count;

  /// What that takes, all its runs together.
  final double timeMs;

  /// How long they waited for a free connection.
  final double poolWaitMs;

  /// The functions of the application that led to it, innermost first.
  final List<ProfileFrame> origin;

  /// The relation it loads, if the code that asks says so ([relationIn]).
  final String? relation;

  /// Where the application asks: the first of [origin] that is not one of
  /// the `load…()` helpers a model has for its relations.
  ProfileFrame? get asked {
    for (final frame in origin) {
      if (!_loader.hasMatch(frame.name)) {
        return frame;
      }
    }
    return origin.firstOrNull;
  }

  static final RegExp _loader = RegExp(r'(^|\.)load[A-Z]\w*$');
}

/// What `dartisan profile` measured.
final class ProfileData {
  /// The answers of [method] [path], and what the process did meanwhile.
  const ProfileData({
    required this.method,
    required this.path,
    required this.latenciesUs,
    required this.statuses,
    required this.cpuUs,
    this.waitUs = 0,
    this.bodyBytes = 0,
    this.queries = const [],
    this.stacks = const [],
  });

  /// The HTTP method.
  final String method;

  /// The path, without a secret of its query.
  final String path;

  /// How long each answer took, in microseconds.
  final List<int> latenciesUs;

  /// Status → count.
  final Map<int, int> statuses;

  /// The CPU time of the process over all the answers, in microseconds.
  final int cpuUs;

  /// How long the answers waited, no code of theirs running, in
  /// microseconds.
  final int waitUs;

  /// The size of one answer's body.
  final int bodyBytes;

  /// The statements of one request.
  final List<ProfiledQuery> queries;

  /// Where the CPU was.
  final List<ProfileStack> stacks;
}

/// Whose code the CPU ran.
enum ProfileOwner {
  /// The project.
  application('your code'),

  /// Daravel, without the two below.
  framework('Daravel'),

  /// The driver or the client of the database.
  database('database client'),

  /// Reading and writing JSON.
  json('JSON'),

  /// Every other package.
  packages('other packages'),

  /// The SDK by itself: sockets, timers, the event loop.
  dart('Dart (sockets, timers, event loop)');

  const ProfileOwner(this.label);

  /// How the report calls it.
  final String label;
}

/// Something that stands out.
final class ProfileFinding {
  /// A finding that costs an answer [ms].
  const ProfileFinding(this.ms, this.clause, this.sentence);

  /// What it costs one answer.
  final double ms;

  /// What it is, after "8.1 ms of it is".
  final String clause;

  /// What it is and what to do.
  final String sentence;
}

/// Where the time of one route goes, from what was measured to the screen.
final class ProfileReport {
  /// The report of [data].
  ProfileReport(this.data);

  /// What was measured.
  final ProfileData data;

  /// A statement that one request runs more often than this is one to ask
  /// once instead.
  static const int fewTimes = 3;

  /// Below this many samples the shares are guesses.
  static const int enoughSamples = 200;

  /// How many statements and functions the screen shows.
  static const int shown = 8;

  late final List<int> _sorted = [...data.latenciesUs]..sort();

  /// The median answer.
  double get medianMs {
    final n = _sorted.length;
    return n == 0 ? 0 : (_sorted[(n - 1) ~/ 2] + _sorted[n ~/ 2]) / 2000;
  }

  /// The slowest answer.
  double get slowestMs => _sorted.isEmpty ? 0 : _sorted.last / 1000;

  /// [us] of all the answers, as a part of [medianMs].
  double _part(num us) {
    final total = _sorted.fold(0, (sum, us) => sum + us);
    return total == 0 ? 0 : medianMs * (us / total).clamp(0, 1);
  }

  /// How much of [medianMs] the answer waited for something else than this
  /// process: what another isolate computes for it (a password's hash) is
  /// CPU.
  late final double waitingMs = () {
    final elsewhere = data.stacks
        .where((stack) => stack.elsewhere)
        .fold(0, (sum, stack) => sum + stack.samples);
    final computed = samples == 0
        ? 0.0
        : _part(data.cpuUs) * elsewhere / samples;
    return math.max(0.0, _part(data.waitUs) - computed);
  }();

  /// How much of [medianMs] was CPU of the process: not more than waiting
  /// leaves, since the compiler and the garbage collector of the VM work
  /// meanwhile.
  late final double cpuMs = math.min(_part(data.cpuUs), medianMs - waitingMs);

  /// The rest: the way to the application and back, and a machine that is
  /// busy with something else.
  double get outsideMs => medianMs - waitingMs - cpuMs;

  /// The statements, the most expensive first, their times as a part of
  /// [medianMs] too: they are measured over all the answers.
  late final List<ProfiledQuery> queries = () {
    final total = _sorted.fold(0, (sum, us) => sum + us);
    final scale = total == 0 ? 1.0 : medianMs * 1000 * _sorted.length / total;
    return [
      for (final query in data.queries)
        ProfiledQuery(
          query.sql,
          count: query.count,
          timeMs: query.timeMs * scale,
          poolWaitMs: query.poolWaitMs * scale,
          origin: query.origin,
          relation: query.relation,
        ),
    ]..sort((a, b) => b.timeMs.compareTo(a.timeMs));
  }();

  /// How many statements one request runs.
  double get queryCount => queries.fold(0, (sum, q) => sum + q.count);

  /// What they take.
  double get queryMs => queries.fold(0, (sum, q) => sum + q.timeMs);

  /// The samples of the CPU.
  late final int samples = data.stacks.fold(0, (sum, s) => sum + s.samples);

  /// The share of the CPU of each owner that has one.
  late final Map<ProfileOwner, double> shares = () {
    final counts = <ProfileOwner, int>{};
    for (final stack in data.stacks) {
      final owner = _ownerOf(stack.frames);
      counts[owner] = (counts[owner] ?? 0) + stack.samples;
    }
    return {
      for (final owner in ProfileOwner.values)
        if (counts[owner] case final count?) owner: count / samples,
    };
  }();

  /// The functions of the application by the share of the CPU that they and
  /// what they called of others had, the largest first; `own` is the share
  /// without what Daravel and the database did for them.
  late final List<({ProfileFrame frame, double share, double own})> functions =
      () {
        final counts = <String, (ProfileFrame, int, int)>{};
        for (final stack in data.stacks) {
          var own = const {
            ProfileOwner.application,
            ProfileOwner.packages,
          }.contains(_ownerOf(stack.frames));
          for (final frame in stack.frames) {
            // What Daravel called is its work, also in another package.
            own = own && !frame.library.startsWith(_ours);
            if (frame.application) {
              final key = '${frame.name} ${frame.location}';
              final (_, all, its) = counts[key] ?? (frame, 0, 0);
              counts[key] = (
                frame,
                all + stack.samples,
                own ? its + stack.samples : its,
              );
              break;
            }
          }
        }
        return [
          for (final (frame, all, own) in counts.values)
            (frame: frame, share: all / samples, own: own / samples),
        ]..sort((a, b) => b.share.compareTo(a.share));
      }();

  /// What stands out, the most expensive first.
  late final List<ProfileFinding> findings = [
    ..._queryFindings(),
    ..._cpuFindings(),
    ..._waitFindings(),
    ..._errorFindings(),
  ]..sort((a, b) => b.ms.compareTo(a.ms));

  Iterable<ProfileFinding> _queryFindings() sync* {
    for (final query in queries) {
      final time = _ms(query.timeMs);
      final at = query.asked?.location;
      if (query.count > fewTimes) {
        final times = _count(query.count);
        final again = switch (query.relation) {
          final relation? =>
            ': eager load `$relation`${at == null ? '' : ' ($at)'}.',
          null => '${at == null ? '' : ', from $at'}: ${_once(query.sql)}.',
        };
        yield ProfileFinding(
          query.timeMs,
          'the same query $times times',
          'The same query $times times ($time)$again',
        );
      } else if (_each(query) >= 5 && _each(query) >= medianMs / 4) {
        final times = query.count > 1.05
            ? ', ${_count(query.count)} times'
            : '';
        yield ProfileFinding(
          query.timeMs,
          'one query$times',
          'One query takes ${_ms(_each(query))}$times: `${_cut(query.sql, 80)}`'
              '${at == null ? '' : ' ($at)'}. Ask the database for its plan '
              '(EXPLAIN): an index may be missing.',
        );
      }
    }
    final waited = queries.fold(0.0, (sum, q) => sum + q.poolWaitMs);
    if (waited >= 1 && waited >= medianMs / 10) {
      yield ProfileFinding(
        waited,
        'waiting for a database connection',
        'The queries wait ${_ms(waited)} for a free connection: the request '
            'holds them all itself (DB_POOL_SIZE).',
      );
    }
  }

  /// What one run of [query] takes.
  static double _each(ProfiledQuery query) =>
      query.timeMs / (query.count < 1 ? 1 : query.count);

  static String _once(String sql) {
    final verb = sql.trimLeft().split(RegExp(r'\s')).first.toLowerCase();
    return switch (verb) {
      'select' || 'with' =>
        'ask once for all of them (`whereIn`), or eager load the relation',
      'insert' => 'insert all the rows with one statement',
      _ => 'one statement may do for all of them',
    };
  }

  Iterable<ProfileFinding> _cpuFindings() sync* {
    for (final (:frame, share: _, own: share) in functions) {
      final ms = share * cpuMs;
      if (share >= .25 && ms >= medianMs / 10) {
        yield ProfileFinding(
          ms,
          'CPU in ${frame.name} (${frame.location})',
          '`${frame.name}` (${frame.location}) computes ${_ms(ms)} of each '
              'answer itself, ${_percent(share)} of the CPU.',
        );
      }
    }
    final hashing =
        data.stacks
            .where((s) => s.frames.any((f) => _hashing.hasMatch(f.library)))
            .fold(0, (sum, s) => sum + s.samples) /
        (samples == 0 ? 1 : samples);
    if (hashing >= .25 && hashing * cpuMs >= medianMs / 10) {
      yield ProfileFinding(
        hashing * cpuMs,
        'hashing a password',
        'Hashing a password takes ${_ms(hashing * cpuMs)}, slow on purpose '
            '(BCRYPT_ROUNDS).',
      );
    }
    final json = shares[ProfileOwner.json] ?? 0;
    if (json >= .3 && json * cpuMs >= medianMs / 10) {
      yield ProfileFinding(
        json * cpuMs,
        'JSON',
        'JSON has ${_percent(json)} of the CPU, for ${_size(data.bodyBytes)} '
            'an answer: send fewer rows (paginate) or fewer fields.',
      );
    }
  }

  Iterable<ProfileFinding> _waitFindings() sync* {
    final other = waitingMs - queryMs;
    if (other >= 2 && other >= medianMs * .3) {
      yield ProfileFinding(
        other,
        'waiting, and not for the database',
        'The answer waits ${_ms(other)} for something that is not the '
            'database: an HTTP call, a timer, a lock or a file (or, on a busy '
            'machine, its own work in another isolate).',
      );
    }
  }

  Iterable<ProfileFinding> _errorFindings() sync* {
    final errors = data.statuses.entries
        .where((e) => e.key < 200 || e.key >= 400)
        .fold(0, (sum, e) => sum + e.value);
    if (errors > 0) {
      yield ProfileFinding(
        0,
        'errors',
        '$errors of ${_sorted.length} answers '
            '${errors == 1 ? 'was an error, and is' : 'were errors, and are'} '
            'in these numbers: `dartisan serve` shows '
            '${errors == 1 ? 'it' : 'them'}.',
      );
    }
  }

  /// The one sentence that answers "where does it go?".
  String get headline {
    final takes = '${data.method} ${data.path} takes ${_ms(medianMs)}';
    if (findings.firstOrNull case final first? when first.ms >= medianMs * .2) {
      // The database can be asked for several things at once.
      final ms = first.ms > medianMs ? medianMs : first.ms;
      return '$takes: ${_ms(ms)} of it is ${first.clause}.';
    }
    final most = shares.entries.fold<MapEntry<ProfileOwner, double>?>(
      null,
      (most, share) => most == null || share.value > most.value ? share : most,
    );
    final where = most != null && most.value > .5
        ? ', most of it in ${most.key.label}'
        : '';
    final parts = [
      '${_ms(cpuMs)} CPU$where',
      if (waitingMs >= medianMs / 20) '${_ms(waitingMs)} waiting',
      if (outsideMs >= medianMs / 20)
        '${_ms(outsideMs)} outside the application',
    ];
    return parts.length == 1
        ? '$takes, all of it CPU$where.'
        : '$takes: ${parts.join('; ')}.';
  }

  /// The screen, [width] columns wide.
  String render({int width = 100}) {
    final out = StringBuffer()
      ..writeln(headline)
      ..writeln()
      ..writeln(
        '  median of ${_sorted.length}, slowest ${_ms(slowestMs)}; '
        'answered ${_statuses()}, ${_size(data.bodyBytes)}',
      )
      ..writeln(
        '  CPU ${_ms(cpuMs)}, waiting ${_ms(waitingMs)}'
        '${outsideMs < medianMs / 20 ? '' : ', outside the application '
                  '${_ms(outsideMs)}'}',
      )
      ..writeln()
      ..writeln('What stands out');
    if (findings.isEmpty) {
      out.writeln('  Nothing stands out.');
    }
    for (final finding in findings) {
      out.writeln('  - ${finding.sentence}');
    }

    out.writeln();
    if (queries.isEmpty) {
      out.writeln('Queries: none');
    } else {
      out.writeln(
        'Queries: ${_count(queryCount)} in one request, ${_ms(queryMs)}',
      );
      for (final query in queries.take(shown)) {
        final head =
            '  ${_ms(query.timeMs).padLeft(8)}'
            '  ${_count(query.count).padLeft(4)} x  ';
        out.writeln('$head${_cut(query.sql, width - head.length)}');
        if (query.asked case final frame?) {
          out.writeln('${' ' * head.length}${frame.location}');
        }
      }
      _more(out, queries.length);
    }

    out
      ..writeln()
      ..writeln('CPU by function of your code, with what it calls');
    // One in a hundred is next to nothing, and may be chance.
    final seen = [
      for (final function in functions)
        if (function.share >= .01) function,
    ];
    if (seen.isEmpty) {
      out.writeln('  next to nothing');
    }
    final names = seen
        .take(shown)
        .fold(0, (w, f) => f.frame.name.length > w ? f.frame.name.length : w);
    for (final (:frame, :share, own: _) in seen.take(shown)) {
      out.writeln(
        '${_shareOf(share)}  ${frame.name.padRight(names)}  ${frame.location}',
      );
    }
    _more(out, seen.length);

    out
      ..writeln()
      ..writeln('CPU by owner');
    final owners = shares.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    for (final MapEntry(:key, :value) in owners) {
      out.writeln('${_shareOf(value)}  ${key.label}');
    }
    if (samples < enoughSamples) {
      out.writeln(
        '  Only $samples samples of the CPU: the shares are rough. Ask more '
        'often (--times).',
      );
    }
    return '$out';
  }

  void _more(StringBuffer out, int length) {
    if (length > shown) {
      out.writeln('  and ${length - shown} more (--json has them all)');
    }
  }

  String _shareOf(double share) =>
      '  ${_ms(share * cpuMs).padLeft(8)}  ${_percent(share).padLeft(4)}';

  String _statuses() => data.statuses.length == 1
      ? '${data.statuses.keys.single}'
      : [
          for (final MapEntry(:key, :value) in data.statuses.entries)
            '${key == 0 ? 'nothing' : key} x $value',
        ].join(', ');

  /// The report for a program.
  Map<String, Object?> toJson() => {
    'method': data.method,
    'path': data.path,
    'headline': headline,
    'times': _sorted.length,
    'statuses': {
      for (final MapEntry(:key, :value) in data.statuses.entries) '$key': value,
    },
    'body_bytes': data.bodyBytes,
    'median_ms': _round(medianMs),
    'slowest_ms': _round(slowestMs),
    'cpu_ms': _round(cpuMs),
    'waiting_ms': _round(waitingMs),
    'outside_ms': _round(outsideMs),
    'query_count': _round(queryCount),
    'query_ms': _round(queryMs),
    'findings': [for (final finding in findings) finding.sentence],
    'queries': [
      for (final query in queries)
        {
          'sql': query.sql,
          'count': _round(query.count),
          'time_ms': _round(query.timeMs),
          if (query.poolWaitMs > 0) 'pool_wait_ms': _round(query.poolWaitMs),
          'relation': ?query.relation,
          'from': ?query.asked?.location,
        },
    ],
    'functions': [
      for (final (:frame, :share, own: _) in functions)
        {
          'name': frame.name,
          'file': frame.file,
          'line': ?frame.line,
          'share': _round(share),
        },
    ],
    'cpu_shares': {
      for (final MapEntry(:key, :value) in shares.entries)
        key.name: _round(value),
    },
    'cpu_samples': samples,
  };

  static ProfileOwner _ownerOf(List<ProfileFrame> frames) {
    for (final frame in frames) {
      if (frame.application) {
        return ProfileOwner.application;
      }
      if (_isJson(frame)) {
        return ProfileOwner.json;
      }
      if (!frame.library.startsWith('package:')) {
        continue; // The SDK, native code or a stub: on behalf of its caller.
      }
      if (_databaseClient.hasMatch(frame.library)) {
        return ProfileOwner.database;
      }
      return frame.library.startsWith(_ours)
          ? ProfileOwner.framework
          : ProfileOwner.packages;
    }
    return ProfileOwner.dart;
  }

  static bool _isJson(ProfileFrame frame) =>
      frame.library == 'dart:convert' && _jsonName.hasMatch(frame.name) ||
      _jsonLibrary.hasMatch(frame.library);

  static final RegExp _ours = RegExp('package:daravel(_[a-z0-9_]+)?/');
  static final RegExp _hashing = RegExp(
    r'^package:(bcrypt/|daravel/src/auth/(bcrypt|hashing)\.dart$)',
  );
  static final RegExp _jsonName = RegExp('json', caseSensitive: false);
  static final RegExp _jsonLibrary = RegExp(
    r'^package:daravel/src/(http|foundation)/(\w+_)?json_\w+\.dart$',
  );
  static final RegExp _databaseClient = RegExp(
    '^package:(sqlite3|postgres|daravel_mysql)/|'
    r'^package:daravel/src/database/(postgres/|(sqlite_driver|'
    r'postgres_\w+|statement_cache|row_buffer|result_buffer|column_\w+)'
    r'\.dart$)',
  );

  static double _round(double value) => (value * 1000).roundToDouble() / 1000;

  static String _count(double count) {
    final rounded = count.round();
    return (count - rounded).abs() < .05
        ? '$rounded'
        : count.toStringAsFixed(1);
  }

  static String _percent(double share) => '${(share * 100).round()}%';

  static String _ms(double ms) => switch (ms) {
    >= 100 => '${ms.round()} ms',
    >= 1 || 0 => '${ms.toStringAsFixed(1)} ms',
    _ => '${ms.toStringAsFixed(2)} ms',
  };

  static String _size(int bytes) => bytes < 1024
      ? '$bytes bytes'
      : '${(bytes / 1024).toStringAsFixed(bytes < 10240 ? 1 : 0)} KB';

  static String _cut(String text, int width) =>
      text.length <= width || width < 2
      ? text
      : '${text.substring(0, width - 1)}…';
}

/// [sql] without a value in it, on one line: each text and number becomes a
/// `?`, and a list of them one, so that a statement written with its values
/// in it is the same statement each time and shows none. Comments go, names
/// stay. [dialect] says what is a text and what a name.
String statementText(String sql, {SqlDialect dialect = .sqlite}) {
  final token = dialect.isMySqlFamily
      ? _mysqlToken
      : dialect == .postgres
      ? _postgresToken
      : _sqliteToken;
  final out = StringBuffer();
  for (var at = 0; at < sql.length;) {
    if (sql.startsWith('/*', at)) {
      out.write(' ');
      at = _commentEnd(sql, at, nested: dialect == .postgres);
    } else if (token.matchAsPrefix(sql, at) case final RegExpMatch match) {
      out.write(
        match.namedGroup('name') ??
            (match.namedGroup('comment') == null ? '?' : ' '),
      );
      at = match.end;
    } else {
      out.write(sql[at++]);
    }
  }
  return '$out'
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAllMapped(
        RegExp(r'\(\s*(\?|\$\d+)(?:\s*,\s*(?:\?|\$\d+))+\s*\)'),
        (list) => '(${list[1]}, …)',
      )
      .trim();
}

/// Where the comment that begins at [at] ends; one within it counts in
/// PostgreSQL only.
int _commentEnd(String sql, int at, {required bool nested}) {
  var depth = 0;
  for (final mark in RegExp(r'/\*|\*/').allMatches(sql, at)) {
    if (mark[0] == '*/') {
      depth--;
    } else if (nested || depth == 0) {
      depth++;
    }
    if (depth == 0) {
      return mark.end;
    }
  }
  return sql.length;
}

/// One token, the first that fits: a `name` (also a placeholder), a
/// `comment` to the end of its line, or a value. What never ends goes on to
/// the end of the statement.
RegExp _token({
  required String names,
  required String texts,
  String comment = '--[^\n]*',
}) => RegExp(
  '(?<comment>$comment)|$texts|'
  '(?<name>$names|[:@]?$_word|\\?\\d*)|$_number',
);

const String _word = r'[A-Za-z_\u0080-\uffff][\w$\u0080-\uffff]*';

/// `12`, `1_000`, `.5`, `5.`, `1.5e-4`, `0xff`, `0b11` and `0o17`, with
/// whatever is written against it.
const String _number =
    r'(?:0[xX]\w+|(?:\d[\d_]*(?:\.[\d_]*)?|\.\d[\d_]*)(?:[eE][+-]?\d+)?\w*)';

/// `'text'` with `''` inside, and the same with backslashes.
const String _plain = "'[^']*(?:''[^']*)*'?";
const String _escaped = r"'[^'\\]*(?:(?:\\[\s\S]|'')[^'\\]*)*'?";
const String _quoted = '"[^"]*(?:""[^"]*)*"?';
const String _ticked = '`[^`]*(?:``[^`]*)*`?';

final RegExp _sqliteToken = _token(
  texts: '[xX]?$_plain',
  names:
      '$_quoted|$_ticked|'
      r'\[[^\]]*\]?|\$\w+',
);

/// Also `E'text'`, `U&'text'`, `B'01'` and `$tag$text$tag$`.
final RegExp _postgresToken = _token(
  texts:
      '[eE]$_escaped|(?:[xXbBnN]|[uU]&)?$_plain|'
      r'\$(?<tag>(?:[A-Za-z_\u0080-\uffff][\w\u0080-\uffff]*)?)\$[\s\S]*?(?:\$\k<tag>\$|$)',
  names:
      '$_quoted|'
      r'\$\d+',
);

/// A double quote is a text, `#` begins a comment, and `--` only before a
/// space: `5--3` is 8.
final RegExp _mysqlToken = _token(
  comment: r'#[^\n]*|--(?=\s|$)[^\n]*',
  texts:
      '[xXbBnN]?$_escaped|'
      r'"[^"\\]*(?:(?:\\[\s\S]|"")[^"\\]*)*"?',
  names: _ticked,
);

/// The relation that [line], a line of source, loads: `loadAuthor()`,
/// `load(['author'])` or `relatedQuery<User>('author')`.
String? relationIn(String line) {
  for (final pattern in _relationCalls) {
    if (pattern.firstMatch(line) case final match?) {
      final name = match[1]!;
      return '${name[0].toLowerCase()}${name.substring(1)}';
    }
  }
  return null;
}

final List<RegExp> _relationCalls = [
  RegExp(r'\bload(?:Missing)?\(\s*\[\s*(?:\w+\.)?rels\.(\w+)'),
  RegExp(r'''\.?load(?:Missing)?\(\s*\[\s*['"]([\w.]+)['"]'''),
  RegExp(r'''\brelatedQuery(?:<[^(]*>)?\(\s*['"](\w+)['"]'''),
  RegExp(r'\.load(?!Missing\b)([A-Z]\w*)\(\s*\)'),
];
