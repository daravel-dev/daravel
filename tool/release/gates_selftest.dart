import 'dart:convert';
import 'dart:io';

import 'gates.dart';
import 'outcomes.dart';
import 'repeat.dart';
import 'test_runs.dart';

/// Tests of the logic of tool/release/gates.dart and repeat.dart:
/// `dart run tool/release/gates_selftest.dart` (a plain program, as the
/// workspace root has no `package:test`). The tools the gates call are not
/// run; a small program stands in for `dart test`.
Future<void> main() async {
  var failures = 0;
  void check(String name, Object? actual, Object? expected) {
    if ('$actual' == '$expected') {
      stdout.writeln('ok   $name');
    } else {
      failures++;
      stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
    }
  }

  String say(Outcome outcome) => '${outcome.status.label}: ${outcome.number}';
  Ended ended(int? code, String output) => (code: code, output: output);

  // -- The output of the tools. A pass needs the exit code and the words.
  for (final (name, outcome, expected) in [
    (
      'format: nothing changes',
      formatOutcome(ended(0, 'Formatted 12 files (0 changed) in 1.0 seconds.')),
      'pass: 0 of 12 files change',
    ),
    (
      'format: a file changes',
      formatOutcome(
        ended(
          1,
          'Changed lib/a.dart\nFormatted 1 file (1 changed) in 1.0 seconds.',
        ),
      ),
      'fail: 1 of 1 files change',
    ),
    (
      'format: a file it cannot read is no pass',
      formatOutcome(
        ended(65, 'Could not format x\nFormatted 9 files (0 changed) in 1 s.'),
      ),
      'not-run: dart format ended with 65: '
          'Formatted 9 files (0 changed) in 1 s.',
    ),
    (
      'format: other words are no pass',
      formatOutcome(ended(0, 'All fine.')),
      'not-run: dart format ended with 0: All fine.',
    ),
    (
      'analyze: nothing found',
      analyzeOutcome(ended(0, 'Analyzing x...\nNo issues found!\n')),
      'pass: 0 findings',
    ),
    (
      'analyze: findings',
      analyzeOutcome(
        ended(1, '   info - a.dart:1:1 - Unused.\n\n1 issue found.\n'),
      ),
      'fail: 1 finding(s)',
    ),
    (
      'analyze: stopped',
      analyzeOutcome(ended(null, 'No issues found!')),
      'not-run: stopped at the time limit',
    ),
    (
      'surface: up to date',
      surfaceOutcome(
        ended(0, 'API surface: 27 packages, 9 lines, all up to date.'),
      ),
      'pass: 0 of 27 files differ',
    ),
    (
      'surface: a file differs',
      surfaceOutcome(
        ended(
          1,
          'api/a.txt differs (1 line(s)):\n  + x\n'
          'The API surface changed (1 file(s)). If',
        ),
      ),
      'fail: 1 file(s) differ',
    ),
    (
      'surface: a package it cannot list',
      surfaceOutcome(ended(2, 'package:a: cannot be listed')),
      'not-run: tool/api/surface.dart ended with 2: '
          'package:a: cannot be listed',
    ),
    (
      'docs: up to date',
      docsOutcome(ended(0, 'docs/guide is up to date.\n')),
      'pass: 0 differences',
    ),
    (
      'docs: stale pages',
      docsOutcome(ended(1, 'Stale documentation (run):\n  a.md\n  b.md\n')),
      'fail: 2 difference(s)',
    ),
    (
      'docs: a crash',
      docsOutcome(ended(255, 'Unhandled exception:\nBad state')),
      'not-run: tool/docs/generate.dart ended with 255: Bad state',
    ),
    (
      'perf: within the threshold',
      perfOutcome(
        ended(0, ''),
        jsonEncode({
          'routes': [
            {'route': 'GET /a', 'change': -0.01},
            {'route': 'GET /b', 'change': 0.0041},
          ],
        }),
        base: 'v1.30.0',
      ),
      'pass: the dearest of 2 routes +0.41% against v1.30.0 (GET /b)',
    ),
    (
      'perf: a dearer route',
      perfOutcome(
        ended(1, ''),
        '{"routes":[{"route":"GET /a","change":0.031}]}',
        base: 'v1.30.0',
      ),
      'fail: the dearest of 1 routes +3.10% against v1.30.0 (GET /a)',
    ),
    (
      'perf: more memory',
      perfOutcome(
        ended(1, ''),
        '{"routes":[{"route":"GET /a","change":0.001}],'
        '"memory":{"regressions":["GET /a"]}}',
        base: 'v1.30.0',
      ),
      'fail: the dearest of 1 routes +0.10% against v1.30.0 (GET /a), '
          '1 over a limit of memory',
    ),
    (
      'perf: it could not measure',
      perfOutcome(ended(2, 'x\nperf gate: no valgrind\n'), null, base: 'v1'),
      'not-run: no valgrind',
    ),
    (
      'perf: no route measured',
      perfOutcome(ended(0, ''), '{"routes":[]}', base: 'v1'),
      'not-run: tool/perf_gate.dart measured no route',
    ),
  ]) {
    check(name, say(outcome), expected);
  }

  for (final (name, run, expected) in [
    ('no warning', ended(0, 'Package has 0 warnings.\n'), 0),
    ('two warnings', ended(65, 'Package has 2 warnings and 1 hint.\n'), 2),
    ('a hint alone', ended(0, 'Package has 0 warnings and 1 hint.\n'), 0),
    (
      'an error without a count',
      ended(65, 'Package validation found the following error:\n* No LICENSE'),
      1,
    ),
    ('no network', ended(69, 'Got socket error'), null),
    ('refused, but counted 0', ended(65, 'Package has 0 warnings.\n'), null),
    ('stopped', ended(null, 'Package has 0 warnings.\n'), null),
  ]) {
    check('pub dry-run: $name', dryRunWarnings(run), expected);
  }

  String steps(Map<String, String> statuses, {bool passed = true}) =>
      'Building...\n${jsonEncode({
        'passed': passed,
        'steps': [
          for (final MapEntry(key: name, value: status) in statuses.entries) {'step': name, 'status': status},
        ],
      })}\n';
  const whole = {
    'model:sync': 'skipped',
    'lint': 'passed',
    'format': 'passed',
    'analyze': 'passed',
    'test': 'passed',
  };
  check(
    'dartisan check passes; a sync step may be skipped',
    say(checkOutcome(ended(0, steps(whole)))),
    'pass: 0 of 5 steps failed, 1 skipped',
  );
  check(
    'dartisan check without the tests is no pass',
    say(checkOutcome(ended(0, steps({...whole, 'test': 'skipped'})))),
    'not-run: dartisan check did not run test',
  );
  check(
    'dartisan check with a failed step',
    say(
      checkOutcome(
        ended(1, steps({...whole, 'lint': 'failed'}, passed: false)),
      ),
    ),
    'fail: 1 of 5 steps failed',
  );
  check(
    'dartisan check without its document',
    say(checkOutcome(ended(0, '{not json\nDone.'))),
    'not-run: dartisan check ended with 0: Done.',
  );

  // -- Is CI's step blocking?
  const command = 'tool/x.dart --check';
  for (final (name, step, expected) in [
    ('blocking', '- run: dart run $command', 'null'),
    (
      'blocking, among other lines',
      '- run: |\n          echo a\n          dart run $command',
      'null',
    ),
    (
      'one that only reports',
      '- run: dart run $command\n        continue-on-error: true',
      'the step of `$command` has continue-on-error',
    ),
    (
      'one that is off',
      '- run: dart run $command\n        if: false',
      'the step of `$command` is switched off',
    ),
    (
      'one that hides the exit code',
      '- run: dart run $command || true',
      'no step runs `dart run $command` on a line of its own',
    ),
    (
      'a comment',
      '- run: |\n          # dart run $command\n          echo a',
      'no step runs `dart run $command` on a line of its own',
    ),
  ]) {
    check(
      "CI's step: $name",
      reportOnly('''
jobs:
  test:
    steps: &steps
      - uses: a
      $step
  again:
    steps: *steps
''', command),
      expected,
    );
  }
  check(
    "this repository's step is blocking",
    reportOnly(
      File('.github/workflows/ci.yml').readAsStringSync(),
      'tool/api/surface.dart --check',
    ),
    null,
  );

  // -- What the performance gate compares with.
  check(
    'the last release, by number',
    lastRelease(['v1.9.0', 'v1.30.0', 'v1.30.0-rc.1', 'other', 'v1.29.2']).tag,
    'v1.30.0',
  );
  check(
    'a newer pre-release without its release',
    lastRelease(['v1.29.2', 'v1.30.0-rc.1']),
    '(problem: v1.30.0-rc.1 is newer than the last release v1.29.2: '
        'name what to compare with, --base=<tag>, tag: null)',
  );
  check('no tag', lastRelease(['']).tag, null);

  // -- Tags.
  for (final (source, expected) in [
    ("@Tags(['storm'])\nlibrary;", true),
    ("@Tags(['integration', 'storm'])", true),
    ("test('x', tags: 'storm', () {});", true),
    ("test('x', tags: const ['slow', \"storm\"], () {});", true),
    ("test('a query storm', () { log('storm'); });", false),
    ("@Tags(['storms'])", false),
  ]) {
    check('hasTag in $source', hasTag(source, 'storm'), expected);
  }

  // -- Processors and shards.
  check('a processor list', parseProcessorList('0-2,8'), [0, 1, 2, 8]);
  check('this machine has one', allowedProcessors().isNotEmpty, true);
  final files = [for (var i = 0; i < 10; i++) 'test/${i}_test.dart'];
  check('a shard', const Shard(2, 4).of(files), [
    'test/1_test.dart',
    'test/5_test.dart',
    'test/9_test.dart',
  ]);
  check(
    'the shards have every file once',
    {for (var i = 1; i <= 4; i++) ...Shard(i, 4).of(files)}.length,
    10,
  );
  for (final wrong in ['0/4', '5/4', '1', 'a/b']) {
    var refused = false;
    try {
      Shard.parse(wrong);
    } on UsageError {
      refused = true;
    }
    check('the shard $wrong is refused', refused, true);
  }

  // -- The report of `dart test`.
  Map<String, Object?> start(int id, String name) => {
    'type': 'testStart',
    'test': {
      'id': id,
      'name': name,
      'suiteID': 0,
      'metadata': {'skip': false, 'skipReason': null},
    },
  };
  Map<String, Object?> done(
    int id, {
    String result = 'success',
    bool skipped = false,
    bool hidden = false,
  }) => {
    'type': 'testDone',
    'testID': id,
    'result': result,
    'skipped': skipped,
    'hidden': hidden,
  };
  TestReport read(List<Map<String, Object?>> events, {String cut = ''}) =>
      TestReport.parse([
        jsonEncode({
          'type': 'suite',
          'suite': {'id': 0, 'path': '/w/pkg/test/a_test.dart'},
        }),
        for (final event in events) jsonEncode(event),
        cut,
      ], directory: '/w/pkg');
  final mixed = read([
    start(1, 'loading'),
    done(1, hidden: true),
    start(2, 'good'),
    done(2),
    start(3, 'bad'),
    {'type': 'error', 'testID': 3, 'error': 'first'},
    {'type': 'error', 'testID': 3, 'error': 'second'},
    done(3, result: 'failure'),
    start(4, 'late'),
    done(4),
    {'type': 'error', 'testID': 4, 'error': 'after its end'},
    start(5, 'left out'),
    done(5, skipped: true),
    {'type': 'done', 'success': false},
  ]);
  check('a report: passed, skipped', (mixed.passed, mixed.skipped), (2, 1));
  check('a report: what failed, also after its end', mixed.failures, {
    'test/a_test.dart: bad': 'first',
    'test/a_test.dart: late': 'after its end',
  });
  final cut = read([start(1, 'good'), done(1)], cut: '{"type":"do');
  check(
    'a report cut in the middle is not clean',
    (cut.passed, cut.clean),
    (1, false),
  );
  final nothing = read([
    {'type': 'done', 'success': true},
  ]);
  check(
    'a run without a test is not a pass',
    say(testOutcome(nothing)),
    'not-run: no test ran',
  );
  const skipping = TestReport(
    passed: 3,
    skipped: 1,
    failures: {},
    finished: true,
    skipReason: 'set DARAVEL_TEST_REDIS',
  );
  check(
    'a skipped test of a named gate is not a pass',
    say(testOutcome(skipping)),
    'not-run: 1 of 4 tests are skipped (set DARAVEL_TEST_REDIS)',
  );
  check(
    'a suite has skips',
    say(testOutcome(skipping, skips: true)),
    'pass: 0 of 3 tests failed, 1 skipped',
  );

  // -- Judging a gate by its rounds.
  Future<Outcome> never(GateContext context) async =>
      const Outcome.notRun('unused');
  final five = Gate('five', '', never, minutes: 1, rounds: 5, sharded: true);
  final one = Gate('one', '', never, minutes: 1);
  final mac = Gate('mac', '', never, minutes: 1, os: 'macos');
  var clock = DateTime.utc(2026);
  Evidence round(
    String gate, {
    Outcome? outcome = const Outcome.pass('0 failed'),
    String shard = '1/1',
    String? key,
    String os = 'linux',
    String id = '',
    bool began = false,
  }) => Evidence(
    gate: gate,
    commit: 'c',
    os: os,
    at: clock = clock.add(const Duration(seconds: 1)),
    outcome: outcome,
    shard: Shard.parse(shard),
    key: key,
    round: id,
    began: began,
  );
  const bad = Outcome.fail('1 failed', {'x: y': 'boom'});
  String verdict(Judged judged) =>
      '${judged.status.label}: ${judged.number}'
      '${judged.details.isEmpty ? '' : ' ${judged.details}'}';
  check(
    'no evidence',
    verdict(judge(one, [round('five')])),
    'not-run: no result yet',
  );
  check('one round', verdict(judge(one, [round('one')])), 'pass: 0 failed');
  check(
    'four of five rounds are not enough',
    verdict(judge(five, [for (var i = 0; i < 4; i++) round('five')])),
    'not-run: not all rounds yet [4 of 5 rounds passed]',
  );
  check(
    'five of five',
    verdict(judge(five, [for (var i = 0; i < 5; i++) round('five')])),
    'pass: 5 of 5 rounds passed; 0 failed',
  );
  check(
    'a failure stays, whatever passes after it',
    verdict(
      judge(five, [
        round('five', outcome: bad),
        for (var i = 0; i < 5; i++) round('five'),
      ]),
    ),
    'fail: 1 of 6 rounds failed [1x x: y,   boom]',
  );
  check(
    '--fresh sets it aside, and says so',
    verdict(
      judge(five, [
        round('five', outcome: bad),
        round('five', outcome: null),
        for (var i = 0; i < 5; i++) round('five'),
      ]),
    ),
    'pass: 5 of 5 rounds passed; 0 failed [1 failure(s) set aside by --fresh]',
  );
  check(
    'a round without a result is told beside the passes',
    verdict(
      judge(five, [
        round('five', outcome: const Outcome.lost('stopped')),
        for (var i = 0; i < 5; i++) round('five'),
      ]),
    ),
    'pass: 5 of 5 rounds passed; 0 failed '
        '[1 round(s) without a result: stopped]',
  );
  const beginning = Outcome.lost('began and never ended');
  check(
    'a round that ended is not told as one that began',
    verdict(
      judge(one, [
        round('one', outcome: beginning, id: 'a', began: true),
        round('one', id: 'a'),
      ]),
    ),
    'pass: 0 failed',
  );
  check(
    'an interrupted one is, after the next has passed',
    verdict(
      judge(one, [
        round('one', outcome: beginning, id: 'a', began: true),
        round('one', outcome: beginning, id: 'b', began: true),
        round('one', id: 'b'),
      ]),
    ),
    'pass: 0 failed [1 round(s) without a result: began and never ended]',
  );
  check(
    'one that could not begin is forgotten',
    verdict(
      judge(one, [
        round('one', outcome: beginning, id: 'a', began: true),
        round('one', outcome: const Outcome.notRun('no valgrind'), id: 'a'),
      ]),
    ),
    'not-run: no result yet',
  );
  check(
    '--fresh tells the rounds without a result it hides',
    verdict(
      judge(one, [
        round('one', outcome: const Outcome.lost('stopped')),
        round('one', outcome: null),
        round('one'),
      ]),
    ),
    'pass: 0 failed [1 round(s) without a result set aside by --fresh]',
  );
  check(
    'one shard five times is not the suite',
    verdict(
      judge(five, [for (var i = 0; i < 5; i++) round('five', shard: '1/2')]),
    ),
    'not-run: not all rounds yet '
        '[0 of 5 rounds passed; the next one lacks shard 2 of 2]',
  );
  check('ranges', ranges([1, 2, 3, 5, 7, 8]), '1-3, 5, 7-8');
  check(
    'every shard five times is',
    verdict(
      judge(five, [
        for (var i = 0; i < 5; i++)
          for (final shard in ['1/2', '2/2'])
            round(
              'five',
              shard: shard,
              outcome: const Outcome.pass('', tests: 7, skipped: 1),
            ),
      ]),
    ),
    'pass: 5 of 5 rounds passed; 0 of 14 tests failed, 2 skipped in 2 shards',
  );
  check(
    'shards of different numbers do not add up',
    judge(five, [
      for (var i = 0; i < 5; i++) ...[
        round('five', shard: '1/2'),
        round('five', shard: '2/3'),
      ],
    ]).status.label,
    'not-run',
  );
  check(
    'another system is no evidence',
    judge(mac, [round('mac')]).status.label,
    'not-run',
  );
  check(
    'evidence of that system is',
    judge(mac, [round('mac', os: 'macos')]).status.label,
    'pass',
  );
  check(
    'evidence against another base is none',
    judge(one, [round('one', key: 'v1')], key: 'v2').status.label,
    'not-run',
  );
  for (final outcome in [
    bad,
    null,
    const Outcome.lost('stopped'),
    const Outcome.notRun('no valgrind'),
    const Outcome.pass('0', tests: 3, skipped: 1),
  ]) {
    final stored = round('five', outcome: outcome, shard: '2/3', key: 'v1');
    check(
      'a line of evidence is read as it was written: '
      '${outcome?.status.label ?? 'fresh'}',
      jsonEncode(Evidence.parse(jsonEncode(stored.toJson())).toJson()),
      jsonEncode(stored.toJson()),
    );
  }

  await withTemporaryDirectory((temporary) async {
    // -- The command.
    var runs = 0;
    var tree = (commit: 'abc', dirty: false);
    var answers = <Outcome>[];
    final fake = [
      Gate('good', 'always passes', (_) async {
        runs++;
        return const Outcome.pass('0');
      }, minutes: 1),
      Gate(
        'told',
        'as told',
        (_) async {
          runs++;
          return answers.removeAt(0);
        },
        minutes: 1,
        rounds: 3,
      ),
      Gate('crash', 'throws', (_) async {
        throw StateError('broken');
      }, minutes: 1),
      Gate(
        'mac',
        'macOS',
        (_) async {
          throw StateError('must not run');
        },
        minutes: 1,
        os: 'macos',
      ),
    ];
    Future<(int, String)> command(List<String> args) async {
      final out = StringBuffer();
      final code = await gatesCommand(
        args,
        root: temporary.path,
        out: out,
        err: out,
        available: fake,
        revision: () async => tree,
        os: 'linux',
      );
      return (code, '$out');
    }

    check('an unknown option ends with 64', (await command(['--x'])).$1, 64);
    check(
      'an unknown gate ends with 64',
      (await command(['--only=goud'])).$1,
      64,
    );
    check('--list ends with 0', (await command(['--list'])).$1, 0);
    check('--list runs nothing', runs, 0);
    check('--report has nothing yet', (await command(['--report'])).$1, 2);
    check('--report runs nothing', runs, 0);

    final (code, text) = await command(['--only=good']);
    check('a chosen gate that passes ends with 0', (code, runs), (0, 1));
    check(
      'it says that this is not the release',
      text.contains('3 other gates not looked at. This is not enough'),
      true,
    );
    await command(['--only=good']);
    check('a gate with evidence is not run again', runs, 1);
    await command(['--only=good', '--fresh']);
    check('--fresh runs it again', runs, 2);

    answers = [
      const Outcome.pass('0'),
      const Outcome.notRun('no server'),
      const Outcome.pass('0'),
      const Outcome.pass('0'),
    ];
    final (stopped, why) = await command(['--only=told']);
    check('a round that did not run ends with 2', stopped, 2);
    check('it says why', why.contains('not-run  told           no serv'), true);
    check(
      '--rounds stops early',
      (await command(['--only=told', '--rounds=1'])).$1,
      2,
    );
    check('the next call goes on', (await command(['--only=told'])).$1, 0);
    check('with no round too many', answers.length, 0);

    check(
      'a gate that throws has not run',
      (await command(['--only=crash'])).$1,
      2,
    );
    final (all, document) = await command(['--json', '--report']);
    final json =
        jsonDecode(document.trim().split('\n').last) as Map<String, Object?>;
    check(
      'the whole is not ready while one did not run',
      (all, json['ready'], json['pass'], json['not_run']),
      (2, false, 2, 2),
    );

    // The same with changes in the tree: nothing read, nothing stored.
    tree = (commit: 'abc', dirty: true);
    check(
      'changes: old evidence is none',
      (await command(['--only=good', '--report'])).$1,
      2,
    );
    check('changes: it runs', (await command(['--only=good'])).$1, 0);
    check(
      'changes: nothing was stored',
      (await command(['--only=good', '--report'])).$1,
      2,
    );

    check(
      'changes: a whole that passes is not a release, so no 0',
      await gatesCommand(
        const [],
        root: temporary.path,
        out: StringBuffer(),
        available: [fake.first],
        revision: () async => tree,
      ),
      2,
    );

    tree = (commit: 'lost', dirty: false);
    answers = [
      const Outcome.lost('stopped at the time limit'),
      for (var i = 0; i < 3; i++) const Outcome.pass('0'),
    ];
    check('a lost round ends with 2', (await command(['--only=told'])).$1, 2);
    final (kept, told) = await command(['--only=told']);
    check(
      'three rounds later it is still told',
      (
        kept,
        told.contains('1 round(s) without a result: stopped at the time limit'),
      ),
      (0, true),
    );

    tree = (commit: 'def', dirty: false);
    answers = [bad];
    check('a failure ends with 1', (await command(['--only=told'])).$1, 1);
    check('and is not run again', (await command(['--only=told'])).$1, 1);

    tree = (commit: 'ghi', dirty: false);
    final moving = [
      Gate('moves', 'commits meanwhile', (_) async {
        tree = (commit: 'jkl', dirty: false);
        return const Outcome.pass('0');
      }, minutes: 1),
    ];
    check(
      'a tree that changes meanwhile has no result',
      await gatesCommand(
        const [],
        root: temporary.path,
        out: StringBuffer(),
        available: moving,
        revision: () async => tree,
      ),
      2,
    );

    tree = (commit: 'ghi', dirty: false);
    final report = StringBuffer();
    await gatesCommand(
      const ['--report'],
      root: temporary.path,
      out: report,
      available: moving,
      revision: () async => tree,
    );
    check(
      'and is told',
      '$report'.contains('1 round(s) without a result: the tree changed'),
      true,
    );

    // What a Ctrl-C leaves: the line is there while the round runs.
    tree = (commit: 'mno', dirty: false);
    var meanwhile = '';
    await gatesCommand(
      const [],
      root: temporary.path,
      out: StringBuffer(),
      available: [
        Gate('looks', 'reads its own evidence', (_) async {
          meanwhile = File('${temporary.path}/build/gates/mno.jsonl')
              .readAsStringSync();
          return const Outcome.pass('0');
        }, minutes: 1),
      ],
      revision: () async => tree,
    );
    check(
      'a round is stored when it begins',
      meanwhile.contains('"status":"began"'),
      true,
    );

    final other = File('${temporary.path}/build/gates/other.jsonl')
      ..writeAsStringSync('{"commit":"old","format":"of then"}\n');
    check(
      'a line of another commit is no error, whatever it holds',
      (await command(['--report'])).$1,
      2,
    );
    other.writeAsStringSync('{"gate":"good"\n');
    final (broken, says) = await command(['--report']);
    check('evidence that cannot be read is an error', broken, 64);
    check('it names the line', says.contains('other.jsonl:1'), true);
  });

  await withTemporaryDirectory((temporary) async {
    // -- Repeating: a program in place of `dart test` that fails one test
    // in the rounds of its first argument, and hangs in the one of its
    // second.
    final package = Directory('${temporary.path}/pkg')..createSync();
    File('${package.path}/pubspec.yaml').writeAsStringSync('name: pkg\n');
    final script = File('${temporary.path}/fake_test.dart')
      ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  final counter = File('counter');
  final round = counter.existsSync()
      ? int.parse(counter.readAsStringSync()) + 1
      : 1;
  counter.writeAsStringSync('$round');
  final bad = args[0].split(',').contains('$round');
  final report = args.firstWhere((a) => a.startsWith('--file-reporter=json:'));
  final out = File(report.substring(21)).openWrite();
  void event(Map<String, Object?> e) => out.writeln(jsonEncode(e));
  event({'type': 'suite', 'suite': {'id': 0, 'path': 'test/a_test.dart'}});
  for (final (id, name) in [(1, 'good'), (2, 'shaky')]) {
    event({'type': 'testStart', 'test': {'id': id, 'name': name, 'suiteID': 0}});
    final fails = bad && id == 2;
    if (fails) event({'type': 'error', 'testID': id, 'error': 'boom'});
    event({
      'type': 'testDone',
      'testID': id,
      'result': fails ? 'failure' : 'success',
      'skipped': false,
      'hidden': false,
    });
  }
  await out.flush();
  if (args[1] == 'crash') {
    await out.close();
    exit(134);
  }
  if (args[1] == '$round') {
    // Told nothing when this program is asked to end.
    if (!Platform.isWindows) {
      final child = await Process.start('sleep', ['300']);
      File('child').writeAsStringSync('${child.pid}');
    }
    await Future<void>.delayed(const Duration(minutes: 5));
  }
  event({'type': 'done', 'success': !bad});
  await out.close();
  exit(bad ? 1 : 0);
}
''');
    List<String> dartTest(String failing, String hanging) {
      final counter = File('${package.path}/counter');
      if (counter.existsSync()) {
        counter.deleteSync();
      }
      return [Platform.resolvedExecutable, script.path, failing, hanging];
    }

    final out = StringBuffer();
    final code = await repeatCommand(
      ['--times=4', '--json', package.path],
      out: out,
      err: StringBuffer(),
      test: dartTest('2,4', '0'),
    );
    final json = jsonDecode('$out') as Map<String, Object?>;
    check('repeat: a failing round ends with 1', code, 1);
    check('repeat: the rounds that passed', json['clean'], 2);
    check('repeat: which test failed, how often and when', json['failures'], [
      {
        'test': 'test/a_test.dart: shaky',
        'failed': 2,
        'rounds': [2, 4],
        'error': 'boom',
      },
    ]);
    check(
      'repeat: no failure ends with 0',
      await repeatCommand(
        ['--times=2', package.path],
        out: StringBuffer(),
        test: dartTest('0', '0'),
      ),
      0,
    );
    check(
      'repeat: no package ends with 64',
      await repeatCommand(const [], err: StringBuffer()),
      64,
    );
    check(
      'repeat: --shard with a file ends with 64',
      await repeatCommand([
        '--shard=1/2',
        package.path,
        'test/a_test.dart',
      ], err: StringBuffer()),
      64,
    );

    check(
      'a run that crashes has failed, though no test did',
      say(
        testOutcome(
          await runTests(
            package.path,
            limit: const Duration(minutes: 1),
            test: dartTest('0', 'crash'),
          ),
        ),
      ),
      'fail: 1 of 3 tests failed',
    );

    // The time limit: what runs too long is stopped, and is no pass.
    final report = await runTests(
      package.path,
      jobs: 1,
      limit: const Duration(seconds: 6),
      test: dartTest('0', '1'),
    );
    check(
      'a run over its limit',
      say(testOutcome(report)),
      'not-run: stopped at the time limit',
    );
    if (!Platform.isWindows) {
      final child = File('${package.path}/child').readAsStringSync();
      check(
        'and the process it started is gone',
        Process.runSync('sh', ['-c', 'kill -0 $child']).exitCode == 0,
        false,
      );
      final watch = Stopwatch()..start();
      check(
        'a run that was silent for long has failed',
        say(
          testOutcome(
            await runTests(
              package.path,
              limit: const Duration(minutes: 5),
              hangsAfter: const Duration(seconds: 6),
              test: dartTest('0', '1'),
            ),
          ),
        ),
        'fail: 1 of 3 tests failed',
      );
      check(
        'and was stopped long before its limit',
        watch.elapsed < const Duration(minutes: 1),
        true,
      );
      check(
        'the load runs beside the body and ends with it',
        (await withLoad(2, () async {
          final list = await Process.run('ps', ['-axo', 'ppid=,args=']);
          return RegExp(
            '^\\s*$pid\\s+sh -c while',
            multiLine: true,
          ).allMatches('${list.stdout}').length;
        })).result,
        2,
      );
      final (result: _, :lost) = await withLoad(1, () async {
        final list = await Process.run('ps', ['-axo', 'pid=,ppid=,args=']);
        final burner = RegExp(
          '^\\s*(\\d+)\\s+$pid\\s+sh -c while',
          multiLine: true,
        ).firstMatch('${list.stdout}')!;
        Process.killPid(int.parse(burner[1]!), ProcessSignal.sigkill);
        await Future<void>.delayed(const Duration(milliseconds: 500));
      });
      check('a load that went away is told', lost, 1);
    }
    check(
      'a program that is not there gives no result',
      (await runTests(
        package.path,
        jobs: 1,
        limit: const Duration(minutes: 1),
        test: ['${temporary.path}/nowhere'],
      )).clean,
      false,
    );
  });

  // -- The gates themselves.
  check(
    'the names are different',
    {for (final gate in gates) gate.name}.length,
    gates.length,
  );
  check(
    'the packages of the workspace have tests',
    testedPackages('.').contains('packages/daravel'),
    true,
  );

  if (failures > 0) {
    stderr.writeln('$failures check(s) failed.');
    exitCode = 1;
  } else {
    stdout.writeln('All checks passed.');
  }
}
