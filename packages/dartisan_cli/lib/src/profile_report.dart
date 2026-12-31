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
    this.otherPlaces = 0,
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

  /// The functions of the application that led to it, innermost first, where
  /// it is asked most.
  final List<ProfileFrame> origin;

  /// How many other places ask it too, less often.
  final int otherPlaces;

  /// The relation it loads, if the code that asks says so ([relationIn]).
  final String? relation;

  /// Where the application asks: the first of [origin] that is not one of
  /// the `load…()` helpers a model has for its relations.
  ProfileFrame? get asked => askedOf(origin);

  /// The same for the stack [origin].
  static ProfileFrame? askedOf(List<ProfileFrame> origin) {
    for (final frame in origin) {
      if (!_loader.hasMatch(frame.name)) {
        return frame;
      }
    }
    return origin.firstOrNull;
  }

  static final RegExp _loader = RegExp(r'(^|\.)load[A-Z]\w*$');
}

/// One answer, with what was seen of it.
final class ProfiledAnswer {
  /// An answer that took [latencyUs].
  const ProfiledAnswer({
    required this.latencyUs,
    this.apartUs = 0,
    this.waitUs = 0,
    this.databaseUs = 0,
    this.cpuUs = 0,
    this.queries = const [],
    this.stacks = const [],
  });

  /// How long it took, in microseconds, without [apartUs].
  final int latencyUs;

  /// What the command added to it: the look-up of the user of `--as`, the
  /// transaction that is rolled back.
  final int apartUs;

  /// How long no code of it ran.
  final int waitUs;

  /// How long a server ran a query for it or had no connection free, two at
  /// once counted once ([lengthOf]). SQLite runs in the application: an
  /// answer does not wait for it.
  final int databaseUs;

  /// The CPU time of the process meanwhile, all its threads.
  final int cpuUs;

  /// Its statements.
  final List<ProfiledQuery> queries;

  /// Where the CPU was meanwhile.
  final List<ProfileStack> stacks;
}

/// What `dartisan profile` measured.
final class ProfileData {
  /// The [answers] of [method] [path].
  const ProfileData({
    required this.method,
    required this.path,
    required this.answers,
    required this.statuses,
    this.first = 200,
    this.others = const {},
    this.asked = 0,
    this.bodyBytes = 0,
    this.tickUs = 1000,
    this.rolledBack,
  });

  /// The HTTP method.
  final String method;

  /// The path, without a secret of its query.
  final String path;

  /// Each answer that was measured.
  final List<ProfiledAnswer> answers;

  /// Their statuses → count.
  final Map<int, int> statuses;

  /// The status of the very first answer.
  final int first;

  /// The statuses of another kind than [first] → count, 0 for no answer:
  /// they are not among [answers].
  final Map<int, int> others;

  /// How many requests there were, with those before the measured ones.
  final int asked;

  /// The size of one answer's body.
  final int bodyBytes;

  /// How long one sample of the CPU stands for, in microseconds.
  final int tickUs;

  /// Whether what a route that writes wrote was rolled back; null for one
  /// that reads.
  final bool? rolledBack;
}

/// How long the [spans] are together, where some lie over others.
int lengthOf(Iterable<({int from, int to})> spans) {
  var length = 0;
  int? end;
  for (final (:from, :to) in [
    ...spans,
  ]..sort((a, b) => a.from.compareTo(b.from))) {
    final start = end == null ? from : math.max(from, end);
    if (to > start) {
      length += to - start;
      end = to;
    }
  }
  return length;
}

/// The samples of the CPU, on the clock of what was recorded.
final class ProfileSamples {
  final List<({int at, ProfileStack stack})> _all = [];
  final List<List<int>> _times = [];
  bool _sorted = true;

  /// Adds those of one isolate.
  void add(List<({int at, ProfileStack stack})> samples) {
    _times.add([for (final sample in samples) sample.at]..sort());
    _all.addAll(samples);
    _sorted = false;
  }

  /// How long one sample stands for in the time of the [answers]: what lies
  /// between two of them, on average, since a timer is late. Longer than the
  /// coarsest timer is a CPU that was idle in between.
  int tickUs(Iterable<({int from, int to})> answers) {
    var sum = 0;
    var count = 0;
    for (final (:from, :to) in answers) {
      for (final times in _times) {
        for (
          var i = _firstFrom(times, from) + 1;
          i < times.length && times[i] < to;
          i++
        ) {
          final gap = times[i] - times[i - 1];
          if (gap <= 16000) {
            sum += gap;
            count++;
          }
        }
      }
    }
    return count == 0 ? 1000 : sum ~/ count;
  }

  static int _firstFrom(List<int> times, int from) {
    var low = 0;
    var high = times.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      times[middle] < from ? low = middle + 1 : high = middle;
    }
    return low;
  }

  /// Those from [from] to [to].
  List<ProfileStack> between(int from, int to) {
    if (!_sorted) {
      _all.sort((a, b) => a.at.compareTo(b.at));
      _ats = [for (final sample in _all) sample.at];
      _sorted = true;
    }
    return [
      for (
        var i = _firstFrom(_ats, from);
        i < _all.length && _all[i].at < to;
        i++
      )
        _all[i].stack,
    ];
  }

  List<int> _ats = const [];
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
  const ProfileFinding(
    this.ms,
    this.clause,
    this.sentence, {
    this.explained = true,
  });

  /// What it costs one answer.
  final double ms;

  /// What it is, after "8.1 ms of it is".
  final String clause;

  /// What it is and what to do.
  final String sentence;

  /// Whether it says what takes the time, and not only what does not.
  final bool explained;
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

  late final List<ProfiledAnswer> _sorted = [...data.answers]
    ..sort((a, b) => a.latencyUs.compareTo(b.latencyUs));

  /// The median answer.
  double get medianMs {
    final n = _sorted.length;
    return n == 0
        ? 0
        : (_sorted[(n - 1) ~/ 2].latencyUs + _sorted[n ~/ 2].latencyUs) / 2000;
  }

  /// The slowest answer.
  double get slowestMs => _sorted.isEmpty ? 0 : _sorted.last.latencyUs / 1000;

  /// The answers around the median, the middle half: what is said of the
  /// median is measured on these, and not on one that was exceptional.
  late final List<ProfiledAnswer> _middle = () {
    final n = _sorted.length;
    final aside = n < 3 ? 0 : (n + 3) ~/ 4;
    return _sorted.sublist(aside, n - aside);
  }();

  /// [us] of an answer around the median, in milliseconds: as a part of
  /// [medianMs], which those are a little beside.
  double _mean(num Function(ProfiledAnswer answer) us) {
    final total = _middle.fold(0, (sum, answer) => sum + answer.latencyUs);
    return total == 0
        ? 0
        : medianMs * _middle.fold<num>(0, (sum, a) => sum + us(a)) / total;
  }

  /// What the command itself added to an answer, which is in no other
  /// number.
  late final double apartMs = _middle.isEmpty
      ? 0
      : _middle.fold(0, (sum, a) => sum + a.apartUs) / _middle.length / 1000;

  late final double _processMs = _mean((answer) => answer.cpuUs);
  late final double _idleMs = math.min(
    medianMs,
    _mean((answer) => answer.waitUs),
  );

  /// How much of the time that no code of the answer ran another isolate
  /// hashed a password for it, by the samples: an estimate. Not more than
  /// the CPU that the process used beside the answer's own time.
  late final double hashedMs = math.min(
    _mean(
      (answer) =>
          data.tickUs *
          answer.stacks
              .where((stack) => stack.elsewhere && _hashes(stack))
              .fold(0, (sum, stack) => sum + stack.samples),
    ),
    math.min(_idleMs, math.max(0, _processMs - (medianMs - _idleMs))),
  );

  /// How much of [medianMs] the answer waited for something else than its
  /// own code or the hash of a password.
  double get waitingMs => _idleMs - hashedMs;

  /// How much of [waitingMs] was not for the database.
  double get _otherMs =>
      math.max(0, waitingMs - _mean((answer) => answer.databaseUs));

  /// How much of [medianMs] was CPU: not more than waiting leaves.
  double get cpuMs => math.min(_processMs, medianMs - waitingMs);

  /// The CPU of the process while the answer waited: of the VM's compiler
  /// and garbage collector, or of another isolate, for it or for something
  /// else. Nothing that was measured says which.
  double get unattributedMs => _processMs - cpuMs;

  /// The rest: the way to the application and back, and a machine that is
  /// busy with something else.
  double get outsideMs => medianMs - waitingMs - cpuMs;

  /// The statements of an answer around the median, the most expensive
  /// first.
  late final List<ProfiledQuery> queries = () {
    final runs = <String, List<ProfiledQuery>>{};
    for (final answer in _middle) {
      for (final query in answer.queries) {
        (runs[query.sql] ??= []).add(query);
      }
    }
    double sum(
      List<ProfiledQuery> queries,
      double Function(ProfiledQuery query) of,
    ) => queries.fold(0, (sum, query) => sum + of(query));
    final perAnswer = _mean((_) => 1000);
    return [
      for (final MapEntry(key: sql, value: all) in runs.entries)
        ProfiledQuery(
          sql,
          count: sum(all, (query) => query.count) / _middle.length,
          timeMs:
              sum(all, (query) => query.timeMs) * perAnswer / _middle.length,
          poolWaitMs:
              sum(all, (query) => query.poolWaitMs) *
              perAnswer /
              _middle.length,
          origin: all.first.origin,
          otherPlaces: all.first.otherPlaces,
          relation: all.first.relation,
        ),
    ]..sort((a, b) => b.timeMs.compareTo(a.timeMs));
  }();

  /// How many statements one request runs.
  double get queryCount => queries.fold(0, (sum, q) => sum + q.count);

  /// What they take.
  double get queryMs => queries.fold(0, (sum, q) => sum + q.timeMs);

  /// The samples of the answers around the median: their own, and those of
  /// a password hashed for them. What else another isolate does belongs to
  /// [unattributedMs].
  late final List<ProfileStack> _stacks = [
    for (final answer in _middle)
      for (final stack in answer.stacks)
        if (!stack.elsewhere || _hashes(stack)) stack,
  ];

  /// How many samples of the CPU there are.
  late final int samples = _stacks.fold(0, (sum, s) => sum + s.samples);

  /// The share of the CPU of each owner that has one.
  late final Map<ProfileOwner, double> shares = () {
    final counts = <ProfileOwner, int>{};
    for (final stack in _stacks) {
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
        for (final stack in _stacks) {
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
  ]..sort((a, b) => b.ms.compareTo(a.ms));

  Iterable<ProfileFinding> _queryFindings() sync* {
    // Of several at once each has its time, but the answer only once.
    double part(double ms) => math.min(ms, medianMs - _otherMs);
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
        final others = switch (query.otherPlaces) {
          0 => '',
          1 => ' Another place asks it too, less often.',
          final more => ' $more other places ask it too, less often.',
        };
        yield ProfileFinding(
          part(query.timeMs),
          'the same query $times times',
          'The same query $times times ($time)$again$others',
        );
      } else if (_each(query) >= 5 && _each(query) >= medianMs / 4) {
        final times = query.count > 1.05
            ? ', ${_count(query.count)} times'
            : '';
        yield ProfileFinding(
          part(query.timeMs),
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
        part(waited),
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
        _stacks.where(_hashes).fold(0, (sum, s) => sum + s.samples) /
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
    final other = _otherMs;
    if (other >= 2 && other >= medianMs * .3) {
      yield ProfileFinding(
        other,
        'waiting, and not for the database',
        'The answer waits ${_ms(other)} for something that is not the '
            'database: an HTTP call, a timer, a lock, a file or work in '
            'another isolate.',
        explained: false,
      );
    }
  }

  static bool _hashes(ProfileStack stack) =>
      stack.frames.any((frame) => _hashing.hasMatch(frame.library));

  /// The one sentence that answers "where does it go?": the biggest part of
  /// the time. When that is one that nothing explains, what is known to be
  /// slow comes second.
  String get headline {
    final takes = '${data.method} ${data.path} takes ${_ms(medianMs)}';
    var second = '';
    if (findings.firstOrNull case final first? when first.ms >= medianMs * .2) {
      final outside = outsideMs > first.ms;
      if (first.explained && !outside) {
        return '$takes: ${_ms(first.ms)} of it is ${first.clause}.';
      }
      second = _second;
      final ms = outside ? outsideMs : first.ms;
      if (ms >= cpuMs) {
        final clause = outside ? 'outside the application' : first.clause;
        return '$takes: ${_ms(ms)} of it is $clause$second.';
      }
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
        : '$takes: ${parts.join('; ')}$second.';
  }

  /// The slowest query, or else what stands out.
  String get _second {
    if (queries.firstOrNull case final query?
        when query.timeMs >= medianMs / 10) {
      final runs = query.count > 1.05 ? ' in ${_count(query.count)} runs' : '';
      return '; the slowest query takes ${_ms(query.timeMs)}$runs';
    }
    final known = findings.where((finding) => finding.explained).firstOrNull;
    return known == null ? '' : '; ${_ms(known.ms)} is ${known.clause}';
  }

  /// The screen, [width] columns wide.
  String render({int width = 100}) {
    final out = StringBuffer();
    if (_unlikeTheFirst case final sentence?) {
      out
        ..writeln(sentence)
        ..writeln();
    }
    out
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
      );
    for (final note in _notes()) {
      out.writeln('  $note');
    }
    out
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
      ..writeln(
        'CPU by function of your code, with what it calls (estimated from '
        'samples)',
      );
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
      ..writeln('CPU by owner (estimated from samples)');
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

  /// The answers of another kind than the first, in one line.
  String? get _unlikeTheFirst {
    final count = data.others.values.fold(0, (sum, count) => sum + count);
    return count == 0
        ? null
        : '$count of ${data.asked} requests were not answered like the first '
              '(${data.first}): ${_counted(data.others)}. They are not in the '
              'numbers below; `dartisan serve` shows an error.';
  }

  /// What stays, what is not in the numbers, and which are not exact.
  Iterable<String> _notes() sync* {
    if (data.rolledBack == false) {
      yield 'Nothing was rolled back, as no database was found: what the route '
          'wrote stays.';
    }
    if (apartMs * 9 > medianMs) {
      yield 'Not counted: ${_ms(apartMs)} an answer that this command adds (the '
          'user of --as, the transaction it rolls back).';
    }
    if (hashedMs > 0) {
      yield 'The CPU has ${_ms(hashedMs)} of a password hashed in another '
          'isolate, estimated from the samples.';
    }
    if (unattributedMs >= medianMs / 10) {
      yield '${_ms(unattributedMs)} more CPU cannot be attributed: another '
          'isolate, or the compiler or garbage collector of the VM, while the '
          'answer waited.';
    }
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
      : _counted(data.statuses);

  static String _counted(Map<int, int> statuses) => [
    for (final MapEntry(:key, :value) in statuses.entries)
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
    if (data.others.isNotEmpty)
      'other_statuses': {
        for (final MapEntry(:key, :value) in data.others.entries) '$key': value,
      },
    'rolled_back': ?data.rolledBack,
    'body_bytes': data.bodyBytes,
    'median_ms': _round(medianMs),
    'slowest_ms': _round(slowestMs),
    'cpu_ms': _round(cpuMs),
    'waiting_ms': _round(waitingMs),
    'outside_ms': _round(outsideMs),
    'apart_ms': _round(apartMs),
    'hashed_ms': _round(hashedMs),
    'unattributed_ms': _round(unattributedMs),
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
          if (query.otherPlaces > 0) 'other_places': query.otherPlaces,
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
/// stay. [dialect] says what is a text and what a name; from a text on that a
/// setting of the server makes end elsewhere, nothing is shown.
String statementText(String sql, {SqlDialect dialect = .sqlite}) {
  final token = dialect.isMySqlFamily
      ? _mysqlToken
      : dialect == .postgres
      ? _postgresToken
      : _sqliteToken;
  final out = StringBuffer();
  for (var at = 0; at < sql.length;) {
    if (dialect.isMySqlFamily && _executed.matchAsPrefix(sql, at) != null) {
      out.write(' …');
      break;
    }
    if (sql.startsWith('/*', at)) {
      out.write(' ');
      at = _commentEnd(sql, at, nested: dialect == .postgres);
    } else if (token.matchAsPrefix(sql, at) case final RegExpMatch match) {
      out.write(
        match.namedGroup('name') ??
            (match.namedGroup('comment') == null ? '?' : ' '),
      );
      if (dialect != .sqlite && _endsElsewhere(match)) {
        out.write(' …');
        break;
      }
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

/// A comment that MySQL runs: `/*!40001 … */`, and `/*M! … */` of MariaDB.
final RegExp _executed = RegExp(r'/\*M?!');

/// Whether [token] is a text with a backslash before a quote, which ends it
/// or not: `NO_BACKSLASH_ESCAPES` of MySQL and `standard_conforming_strings`
/// of PostgreSQL say so, and nothing here knows them.
bool _endsElsewhere(RegExpMatch token) =>
    _eitherWay.hasMatch(token[0]!) && token.namedGroup('name') == null;

/// Not `E'text'`, where it is always an escape, nor `$$text$$`.
final RegExp _eitherWay = RegExp(r'''^(?:[xXbBnN]|[uU]&)?['"][\s\S]*\\['"]''');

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
