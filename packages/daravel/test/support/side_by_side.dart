import 'dart:async';
import 'dart:io';

import 'package:test/test.dart' as t;

import 'in_time.dart';

/// Tests called [description] that run beside each other, [atOnce] at a time,
/// as one test of the file; [declare] declares them as a `main` does, with
/// the `test`, `group`, `setUp` and `tearDown` of the [Cases] it gets:
///
/// ```dart
/// void main() => sideBySide('a server', servers);
///
/// void servers(Cases cases) {
///   final Cases(:test, :setUp) = cases;
///   late int port;
///   setUp(() async => port = await freePort());
///   test('starts', () async { … });
/// }
/// ```
///
/// For tests that wait (for a process, a timer, a limit) more than they
/// compute. Each has the variables of [declare] for itself, since [declare]
/// is called again for it; what lies outside, statics too, they share. What
/// they say is their own as well: import `package:test` without its
/// `addTearDown` and `printOnFailure`, which are here. One that holds a time
/// is a [Cases.timed], one that can have no neighbour at all a [Cases.alone],
/// one that takes much longer than most a [Cases.long].
///
/// Every case runs to its end, whatever the others do; the test fails with
/// each that failed, by name. One that has not ended after its `timeout`
/// fails so. One without a `timeout` has the [limit] of a test, as in a file
/// of its own: if it took longer beside the others, it is run again after them,
/// by itself, and must end in it there. Beside them it fails after [hangs].
void sideBySide(
  String description,
  void Function(Cases cases) declare, {
  int atOnce = 8,
  Duration limit = const Duration(seconds: 30),
  Duration hangs = const Duration(minutes: 4),
}) {
  final cases = Cases.of(declare);
  final beside = [
    for (final long in [true, false])
      for (final each in cases)
        if (!each.alone && each.long == long) each,
  ];
  if (beside.isNotEmpty) {
    t.test(
      '$description (${beside.length} cases side by side)',
      () async {
        final failed = await runCases(
          beside,
          atOnce: atOnce,
          limit: limit,
          hangs: hangs,
        );
        if (failed.isNotEmpty) {
          t.fail(
            '${failed.length} of ${beside.length} cases failed:\n'
            '${failed.join('\n')}',
          );
        }
      },
      // Every lane could hang in turn; a case says so by itself.
      timeout: t.Timeout(hangs * (beside.length ~/ atOnce + 2)),
    );
  }
  for (final each in cases) {
    if (each.alone) {
      t.test(
        each.name,
        () async {
          final failed = await _inTime(each, limit);
          if (failed.isNotEmpty) {
            t.fail(failed.single);
          }
        },
        skip: each.skip,
        timeout: t.Timeout(hangs * 2),
      );
    }
  }
}

/// Runs [each] by itself, held to its time by [expectInTime], and returns what
/// it says if it failed.
Future<List<String>> _inTime(Case each, Duration limit) async {
  try {
    await expectInTime(() async {
      final run = _Run(each.timeout?.duration ?? limit);
      await run.of(each);
      return run.failures.isEmpty
          ? run.miss
          : throw t.TestFailure(run.report(each.name));
    });
    return [];
  } on t.TestFailure catch (failure) {
    final said = failure.message!;
    return [said.startsWith('--- ') ? said : '--- ${each.name}\n$said'];
  }
}

/// Runs [cases], [atOnce] at a time, begun in their order, and those again by
/// themselves that did nothing but miss their time, or [limit]. Returns what each that
/// failed says ([sideBySide]).
Future<List<String>> runCases(
  List<Case> cases, {
  required int atOnce,
  required Duration limit,
  required Duration hangs,
}) async {
  final watch = Stopwatch()..start();
  final failed = <Case, String>{};
  final late = <Case>{};
  final waiting = cases.iterator;
  Future<void> lane() async {
    while (waiting.moveNext()) {
      final each = waiting.current;
      if (each._isSkipped) {
        print('skipped: ${each.name} (${each.skip})');
        continue;
      }
      final began = watch.elapsed;
      final run = _Run(each.timeout?.duration ?? hangs);
      await run.of(each);
      if (run.failures.isNotEmpty) {
        failed[each] = run.report(each.name);
      } else if (run.miss case final miss?) {
        late.add(each);
        print('to be timed by itself: ${each.name}: ${miss.what}');
      } else if (each.timeout == null && watch.elapsed - began > limit) {
        late.add(each);
        print('to be run by itself: ${each.name}: it took more than $limit');
      }
      print(
        '${_seconds(began)} to ${_seconds(watch.elapsed)}'
        '${run.failures.isEmpty ? '' : ' FAILED'}: ${each.name}',
      );
    }
  }

  await Future.wait([for (var i = 0; i < atOnce; i++) lane()]);
  return [
    for (final each in cases)
      if (failed[each] case final failure?)
        failure
      else if (late.contains(each))
        ...await _inTime(each, limit),
  ];
}

/// What the declaring function of [sideBySide] declares its tests with.
final class Cases {
  Cases._();

  /// The cases that [declare] declares.
  static List<Case> of(void Function(Cases cases) declare) {
    List<_Declared> declared() {
      final cases = Cases._();
      declare(cases);
      return cases._all;
    }

    return [
      for (final (index, each) in declared().indexed)
        Case._(each, () => declared()[index]),
    ];
  }

  final List<_Declared> _all = [];
  _Group _group = _Group(null, '', skip: null);

  void test(
    String name,
    FutureOr<void> Function() body, {
    Object? skip,
    String? testOn,
    t.Timeout? timeout,
  }) => _add(name, body, skip, testOn, timeout);

  /// A [test] that begins before the others, so that they do not wait for it
  /// in the end.
  void long(
    String name,
    FutureOr<void> Function() body, {
    Object? skip,
    String? testOn,
    t.Timeout? timeout,
  }) => _add(name, body, skip, testOn, timeout, long: true);

  /// A [test] that holds a time, and returns by how much it missed it. Late
  /// beside the others it counts for nothing yet: it is run again after them,
  /// by itself, and [expectInTime] judges it there. What else it expects fails
  /// it as anywhere.
  void timed(
    String name,
    Future<Miss?> Function() body, {
    Object? skip,
    String? testOn,
    t.Timeout? timeout,
    bool alone = false,
  }) => _add(name, body, skip, testOn, timeout, alone: alone);

  /// A [test] with nothing beside it: a test of the file, like any other.
  void alone(
    String name,
    FutureOr<void> Function() body, {
    Object? skip,
    String? testOn,
    t.Timeout? timeout,
  }) => _add(name, body, skip, testOn, timeout, alone: true);

  void _add(
    String name,
    FutureOr<Object?> Function() body,
    Object? skip,
    String? testOn,
    t.Timeout? timeout, {
    bool long = false,
    bool alone = false,
  }) {
    final full = '${_group.name}$name';
    // `package:test` refuses that too.
    if (_all.any((each) => each.name == full)) {
      throw ArgumentError.value(full, 'name', 'two cases have it');
    }
    _all.add((
      name: full,
      alone: alone,
      long: long,
      skip: _isHere(testOn) ? skip ?? _group.skip : 'only on $testOn',
      timeout: timeout,
      body: body,
      group: _group,
    ));
  }

  /// One system, or `!` and one: all that these tests say.
  static bool _isHere(String? testOn) => switch (testOn) {
    null => true,
    'windows' => Platform.isWindows,
    '!windows' => !Platform.isWindows,
    'linux' => Platform.isLinux,
    _ => throw ArgumentError.value(testOn, 'testOn'),
  };

  void group(String description, void Function() body, {Object? skip}) {
    final outer = _group;
    _group = _Group(
      outer,
      '${outer.name}$description ',
      skip: skip ?? outer.skip,
    );
    body();
    _group = outer;
  }

  void setUp(FutureOr<void> Function() callback) => _group.setUps.add(callback);

  void tearDown(FutureOr<void> Function() callback) =>
      _group.tearDowns.add(callback);
}

/// A test that [Cases.test] declared.
final class Case {
  Case._(this._first, this._fresh);

  /// It, as it was declared to be listed.
  final _Declared _first;

  /// It, declared anew: with variables that no other run has seen.
  final _Declared Function() _fresh;

  String get name => _first.name;
  bool get alone => _first.alone;
  bool get long => _first.long;
  Object? get skip => _first.skip;
  t.Timeout? get timeout => _first.timeout;

  bool get _isSkipped => skip != null && skip != false;
}

typedef _Declared = ({
  String name,
  bool alone,
  bool long,
  Object? skip,
  t.Timeout? timeout,
  FutureOr<Object?> Function() body,
  _Group group,
});

final class _Group {
  _Group(this.outer, this.name, {required this.skip});

  final _Group? outer;
  final String name;
  final Object? skip;
  final List<FutureOr<void> Function()> setUps = [];
  final List<FutureOr<void> Function()> tearDowns = [];
}

/// `addTearDown` of the case this runs in, of the test outside of one.
void addTearDown(FutureOr<void> Function() callback) {
  switch (Zone.current[_Run]) {
    case final _Run here:
      here.tearDowns.add(callback);
    default:
      t.addTearDown(callback);
  }
}

/// `printOnFailure` of the case this runs in, of the test outside of one.
void printOnFailure(String message) {
  switch (Zone.current[_Run]) {
    case final _Run here:
      here.said.add(message);
    default:
      t.printOnFailure(message);
  }
}

/// One run of a case.
final class _Run {
  _Run(this.hangs);

  final Duration hangs;
  final List<FutureOr<void> Function()> tearDowns = [];
  final List<String> said = [];
  final List<String> failures = [];

  /// By how much it missed its time ([Cases.timed]).
  Miss? miss;
  bool _ended = false;

  /// Runs [each] as `package:test` does: what is to be torn down runs the last
  /// first, whatever failed. What nothing in it caught is its failure too, or,
  /// once it ended, the test's.
  Future<void> of(Case each) => runZoned(
    () async {
      await _part(() async {
        final fresh = each._fresh();
        final groups = [
          for (_Group? at = fresh.group; at != null; at = at.outer) at,
        ].reversed;
        for (final at in groups) {
          tearDowns.addAll(at.tearDowns);
        }
        for (final at in groups) {
          for (final setUp in at.setUps) {
            await setUp();
          }
        }
        if (await fresh.body() case final Miss missed) {
          miss = missed;
        }
      });
      while (tearDowns.isNotEmpty) {
        await _part(() async => tearDowns.removeLast()());
      }
      _ended = true;
    },
    zoneValues: {_Run: this},
    zoneSpecification: ZoneSpecification(
      handleUncaughtError: (_, parent, zone, error, stackTrace) => _ended
          ? parent.handleUncaughtError(zone, error, stackTrace)
          : failures.add('$error\n$stackTrace'),
    ),
  );

  Future<void> _part(Future<void> Function() part) async {
    try {
      await part().timeout(
        hangs,
        onTimeout: () => t.fail('It has not ended after $hangs.'),
      );
    } on Object catch (error, stackTrace) {
      failures.add('$error\n$stackTrace');
    }
  }

  String report(String name) => [
    '--- $name',
    ...failures,
    if (said.isNotEmpty) ...['It said:', ...said],
  ].join('\n');
}

String _seconds(Duration at) =>
    '${(at.inMilliseconds / 1000).toStringAsFixed(1)} s';
