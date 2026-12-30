import 'dart:convert';

import 'package:daravel/daravel.dart' show SqlDialect;
import 'package:dartisan_cli/src/profile_report.dart';
import 'package:test/test.dart';

// Recorded from `dartisan profile` on the small application of
// profile_command_test.dart, cut to the frames that matter.
const _burn = ProfileFrame(
  'burn',
  library: 'package:shop/reports.dart',
  file: 'lib/reports.dart',
  line: 12,
  application: true,
);
const _index = ProfileFrame(
  'OrderController.index',
  library: 'package:shop/orders.dart',
  file: 'lib/orders.dart',
  line: 30,
  application: true,
);
const _call = ProfileFrame(
  'OrderController.index',
  library: 'package:shop/orders.dart',
  file: 'lib/orders.dart',
  line: 34,
  application: true,
);
const _loadAuthor = ProfileFrame(
  'Order.loadAuthor',
  library: 'package:shop/order.dart',
  file: 'lib/order.dart',
  line: 80,
  application: true,
);
const _kernel = ProfileFrame(
  'HttpKernel.respond',
  library: 'package:daravel/src/http/kernel.dart',
);
const _writer = ProfileFrame(
  'JsonUtf8Writer.write',
  library: 'package:daravel/src/http/json_utf8_writer.dart',
);
const _sqlite = ProfileFrame(
  'PreparedStatementImplementation.select',
  library: 'package:sqlite3/src/implementation/statement.dart',
);
const _driver = ProfileFrame(
  'SqliteDriver.select',
  library: 'package:daravel/src/database/sqlite_driver.dart',
);
const _bcrypt = ProfileFrame(
  'Bcrypt._encipher',
  library: 'package:daravel/src/auth/bcrypt.dart',
);
const _yaml = ProfileFrame('Scanner.scan', library: 'package:yaml/src/s.dart');
const _map = ProfileFrame('_HashMap.[]', library: 'dart:collection');
const _stringify = ProfileFrame(
  '_JsonStringifier.writeObject',
  library: 'dart:convert',
);
const _utf8 = ProfileFrame('Utf8Encoder.convert', library: 'dart:convert');
const _loop = ProfileFrame(
  '_RawReceivePort._handleMessage',
  library: 'dart:isolate',
);

ProfileData _data({
  List<int>? latencies,
  int cpuUs = 40000,
  int waitUs = 0,
  List<ProfiledQuery> queries = const [],
  List<ProfileStack> stacks = const [],
  int bodyBytes = 2048,
  int tickUs = 1000,
}) {
  final took = latencies ?? [10000, 10000, 10000, 10000];
  return _of(
    [
      for (final latency in took)
        ProfiledAnswer(
          latencyUs: latency,
          cpuUs: cpuUs ~/ took.length,
          waitUs: waitUs ~/ took.length,
          queries: queries,
          stacks: stacks,
        ),
    ],
    bodyBytes: bodyBytes,
    tickUs: tickUs,
  );
}

ProfileData _of(
  List<ProfiledAnswer> answers, {
  Map<int, int> others = const {},
  int bodyBytes = 2048,
  int tickUs = 1000,
}) => ProfileData(
  method: 'GET',
  path: '/orders',
  answers: answers,
  statuses: {200: answers.length},
  others: others,
  asked: 40,
  bodyBytes: bodyBytes,
  tickUs: tickUs,
);

String _first(ProfileReport report) => report.render().split('\n').first;

void main() {
  group('the time of an answer', () {
    test('is the median, with the slowest beside it, and split into CPU and '
        'waiting; the rest is outside the application', () {
      const answer = ProfiledAnswer(
        latencyUs: 10000,
        cpuUs: 2500,
        waitUs: 5000,
      );
      final report = ProfileReport(
        _of(const [
          answer,
          ProfiledAnswer(latencyUs: 30000, cpuUs: 9000, waitUs: 1000),
          answer,
          answer,
        ]),
      );
      expect(report.medianMs, 10);
      expect(report.slowestMs, 30);
      expect(report.cpuMs, 2.5);
      expect(report.waitingMs, 5);
      expect(report.outsideMs, 2.5);
      final text = report.render();
      expect(text, contains('median of 4'));
      expect(text, contains('slowest 30.0 ms'));
      expect(
        text,
        contains('CPU 2.5 ms, waiting 5.0 ms, outside the application 2.5 ms'),
      );
    });

    test('never waits less than nothing: other threads of the process can '
        'use more CPU than the answer took, and it says how much', () {
      final report = ProfileReport(_data(cpuUs: 90000));
      expect(report.cpuMs, 10);
      expect(report.waitingMs, 0);
      expect(report.outsideMs, 0);
      expect(report.unattributedMs, 12.5);
      expect(
        report.render(),
        contains('  12.5 ms more CPU cannot be attributed: another isolate, '),
      );
    });

    test('a password hashed in another isolate is CPU, not waiting, and said '
        'to be an estimate', () {
      final report = ProfileReport(
        _data(
          cpuUs: 39000,
          waitUs: 38000,
          stacks: const [
            ProfileStack([_bcrypt], 9, elsewhere: true),
            ProfileStack([_kernel], 1),
          ],
        ),
      );
      // 9 samples of a millisecond each in 9.5 ms of waiting.
      expect(report.hashedMs, 9);
      expect(report.waitingMs, .5);
      expect(report.cpuMs, 9.5);
      expect(_first(report), endsWith('of it is hashing a password.'));
      expect(
        report.findings.single.sentence,
        contains('slow on purpose (BCRYPT_ROUNDS)'),
      );
      expect(
        report.render(),
        contains(
          'The CPU has 9.0 ms of a password hashed in another isolate, '
          'estimated from the samples.',
        ),
      );
    });

    test('a hash takes no more of the waiting than its samples say: the '
        'rest is the database, whatever CPU the VM uses meanwhile', () {
      final report = ProfileReport(
        _data(
          latencies: const [95000],
          cpuUs: 75000,
          waitUs: 90000,
          stacks: const [
            ProfileStack([_bcrypt], 10, elsewhere: true),
            ProfileStack([_kernel], 5),
          ],
        ),
      );
      expect(report.waitingMs, 80);
      expect(report.cpuMs, 15);
      expect(report.unattributedMs, 60);
    });

    test('what any other isolate computes is not known to be for the '
        'answer, or gone with it: the report says how much', () {
      // Isolate.run: it ended, and its samples with it.
      final gone = ProfileReport(_data(cpuUs: 40000, waitUs: 36000));
      expect(gone.waitingMs, 9);
      expect(gone.cpuMs, 1);
      expect(gone.render(), contains('9.0 ms more CPU cannot be attributed'));
      // One of its own, beside an answer that waits for its database.
      final other = ProfileReport(
        _data(
          cpuUs: 40000,
          waitUs: 32000,
          stacks: const [
            ProfileStack([_burn], 80, elsewhere: true),
            ProfileStack([_kernel], 20),
          ],
        ),
      );
      expect(other.waitingMs, 8);
      expect(other.cpuMs, 2);
      expect(other.unattributedMs, 8);
      expect(other.functions, isEmpty);
      expect(other.shares, {ProfileOwner.framework: 1});
    });

    test('what the command adds is no part of it, and is shown when it is '
        'more than a tenth of the whole', () {
      ProfileReport report(int apart) => ProfileReport(
        _of([ProfiledAnswer(latencyUs: 9000, apartUs: apart, cpuUs: 9000)]),
      );
      expect(report(3000).medianMs, 9);
      expect(
        report(3000).render(),
        contains('  Not counted: 3.0 ms an answer that this command adds'),
      );
      expect(report(900).render(), isNot(contains('Not counted')));
    });

    test('a machine that is busy with something else is not a route that '
        'waits', () {
      final report = ProfileReport(_data(cpuUs: 20000, waitUs: 400));
      expect(report.findings, isEmpty);
      expect(
        _first(report),
        'GET /orders takes 10.0 ms: 5.0 ms CPU; 4.9 ms outside the '
        'application.',
      );
      expect(report.render(), contains('outside the application 4.9 ms'));
    });

    test('answers of another kind than the first are on top, and not in the '
        'numbers', () {
      const answer = ProfiledAnswer(latencyUs: 10000, cpuUs: 10000);
      final report = ProfileReport(
        _of(const [answer, answer], others: {500: 3, 0: 1}),
      );
      expect(
        _first(report),
        '4 of 40 requests were not answered like the first (200): 500 x 3, '
        'nothing x 1. They are not in the numbers below; `dartisan serve` '
        'shows an error.',
      );
      expect(report.render(), contains('answered 200, 2.0 KB'));
      expect(report.toJson()['other_statuses'], {'500': 3, '0': 1});
    });
  });

  group('the shares of the CPU', () {
    test('go to the owner of the first frame that is not of the SDK', () {
      final report = ProfileReport(
        _data(
          stacks: const [
            ProfileStack([_map, _burn, _index, _kernel], 4),
            ProfileStack([_map, _kernel], 2),
            ProfileStack([_sqlite, _driver, _kernel], 1),
            ProfileStack([_driver, _kernel], 1),
            ProfileStack([_map, _yaml, _burn], 1),
            ProfileStack([_loop], 1),
          ],
        ),
      );
      expect(report.shares, {
        ProfileOwner.application: 0.4,
        ProfileOwner.framework: 0.2,
        ProfileOwner.database: 0.2,
        ProfileOwner.packages: 0.1,
        ProfileOwner.dart: 0.1,
      });
    });

    test('JSON is what the encoder of the SDK or of Daravel was doing, '
        'whoever called it; UTF-8 alone is not JSON', () {
      final report = ProfileReport(
        _data(
          stacks: const [
            ProfileStack([_map, _stringify, _index], 1),
            ProfileStack([_map, _writer, _kernel], 1),
            ProfileStack([_utf8, _index], 2),
          ],
        ),
      );
      expect(report.shares[ProfileOwner.json], 0.5);
      expect(report.shares[ProfileOwner.application], 0.5);
    });
  });

  group('the functions of the application', () {
    test('a sample counts for the innermost one, whatever it called', () {
      final report = ProfileReport(
        _data(
          stacks: const [
            ProfileStack([_map, _burn, _burn, _index, _kernel], 6),
            ProfileStack([_writer, _index, _kernel], 2),
            ProfileStack([_kernel], 2),
          ],
        ),
      );
      expect(
        [for (final f in report.functions) (f.frame.name, f.share)],
        [('burn', 0.6), ('OrderController.index', 0.2)],
      );
      final text = report.render();
      expect(
        text,
        matches(RegExp(r'6\.0 ms +60% +burn +lib/reports\.dart:12')),
      );
    });

    test('one that takes most of the CPU is on the first line', () {
      final report = ProfileReport(
        _data(
          stacks: const [
            ProfileStack([_burn, _index], 9),
            ProfileStack([_kernel], 1),
          ],
        ),
      );
      expect(
        _first(report),
        'GET /orders takes 10.0 ms: 9.0 ms of it is CPU in burn '
        '(lib/reports.dart:12).',
      );
    });
  });

  group('the queries', () {
    ProfiledQuery author({String? relation, int count = 25}) => ProfiledQuery(
      'select * from "users" where "id" = ?',
      count: count.toDouble(),
      timeMs: 6,
      origin: const [_loadAuthor, _call],
      relation: relation,
    );

    test('the same one many times is named, with the relation to load', () {
      final report = ProfileReport(
        _data(queries: [author(relation: 'author')]),
      );
      expect(
        report.findings.single.sentence,
        'The same query 25 times (6.0 ms): eager load `author` '
        '(lib/orders.dart:34).',
      );
      expect(
        _first(report),
        'GET /orders takes 10.0 ms: 6.0 ms of it is the same query 25 times.',
      );
    });

    test('come before the function that asks them: what Daravel does for '
        'it is no work of its own', () {
      final report = ProfileReport(
        _data(
          queries: [author(relation: 'author')],
          stacks: const [
            ProfileStack([_sqlite, _driver, _index], 5),
            ProfileStack([_kernel, _index], 4),
            ProfileStack([_index], 1),
          ],
        ),
      );
      expect(_first(report), endsWith('is the same query 25 times.'));
      expect(report.findings, hasLength(1));
      expect(report.functions.single.share, 1);
      // A package it calls itself is its own choice.
      final own = ProfileReport(
        _data(
          stacks: const [
            ProfileStack([_yaml, _index], 1),
          ],
        ),
      );
      expect(_first(own), contains('CPU in OrderController.index'));
      // One that Daravel called for it is not.
      final called = ProfileReport(
        _data(
          queries: [author(relation: 'author')],
          stacks: const [
            ProfileStack([_yaml, _kernel, _index], 9),
            ProfileStack([_kernel], 1),
          ],
        ),
      );
      expect(_first(called), endsWith('is the same query 25 times.'));
      expect(called.findings, hasLength(1));
    });

    test('one answer that was slow does not explain the median', () {
      const answer = ProfiledAnswer(latencyUs: 10000, cpuUs: 10000);
      final report = ProfileReport(
        _of(const [
          answer,
          ProfiledAnswer(
            latencyUs: 970000,
            cpuUs: 10000,
            waitUs: 960000,
            queries: [ProfiledQuery('select 1', count: 1, timeMs: 960)],
            stacks: [
              ProfileStack([_burn], 900),
            ],
          ),
          answer,
          answer,
        ]),
      );
      expect(_first(report), 'GET /orders takes 10.0 ms, all of it CPU.');
      expect(report.queries, isEmpty);
      expect(report.functions, isEmpty);
      expect(report.slowestMs, 970);
    });

    test('a query that some of them run counts as often as they do', () {
      const query = ProfiledQuery('select 1', count: 1, timeMs: 2);
      final report = ProfileReport(
        _of(const [
          ProfiledAnswer(latencyUs: 10000, queries: [query]),
          ProfiledAnswer(latencyUs: 10000),
        ]),
      );
      expect(report.queries.single.count, .5);
      expect(report.queries.single.timeMs, 1);
    });

    test('without a relation, the remedy is one query for all', () {
      final report = ProfileReport(_data(queries: [author()]));
      expect(
        report.findings.single.sentence,
        'The same query 25 times (6.0 ms), from lib/orders.dart:34: ask '
        'once for all of them (`whereIn`), or eager load the relation.',
      );
    });

    test('of several places are those of the one that asks most, which says '
        'that there are others', () {
      ProfileReport report(int others) => ProfileReport(
        _data(
          queries: [
            ProfiledQuery(
              'select * from "users" where "id" = ?',
              count: 26,
              timeMs: 6,
              origin: const [_call],
              relation: 'editor',
              otherPlaces: others,
            ),
          ],
        ),
      );
      expect(
        report(1).findings.single.sentence,
        'The same query 26 times (6.0 ms): eager load `editor` '
        '(lib/orders.dart:34). Another place asks it too, less often.',
      );
      expect(
        report(2).findings.single.sentence,
        endsWith('. 2 other places ask it too, less often.'),
      );
    });

    test('three times is not many, and is no finding', () {
      expect(
        ProfileReport(_data(queries: [author(count: 3)])).findings,
        isEmpty,
      );
    });

    test('are listed with count and time, the most expensive first', () {
      final text = ProfileReport(
        _data(
          queries: [
            const ProfiledQuery('select 1', count: 1, timeMs: .5),
            author(),
          ],
        ),
      ).render();
      expect(text, contains('26 in one request, 6.5 ms'));
      expect(text.indexOf('25 x'), lessThan(text.indexOf('select 1')));
    });

    test('a slow one is a finding by itself', () {
      final report = ProfileReport(
        _data(
          cpuUs: 36000,
          queries: const [
            ProfiledQuery('select * from "orders"', count: 1, timeMs: 8),
          ],
        ),
      );
      expect(
        report.findings.single.sentence,
        startsWith('One query takes 8.0 ms: `select * from "orders"`'),
      );
      expect(
        _first(report),
        'GET /orders takes 10.0 ms: 8.0 ms of it is one query.',
      );
    });
  });

  test('an answer that waits, and not for the database, says so first', () {
    final report = ProfileReport(
      _data(latencies: [50000, 50000], cpuUs: 2000, waitUs: 98000),
    );
    expect(
      _first(report),
      'GET /orders takes 50.0 ms: 49.0 ms of it is waiting, and not for the '
      'database.',
    );
    expect(
      report.findings.single.sentence,
      contains(
        'an HTTP call, a timer, a lock, a file or work in another isolate',
      ),
    );
  });

  test('the time of queries that run at once is counted once', () {
    expect(lengthOf(const []), 0);
    expect(
      lengthOf(const [
        (from: 50, to: 60),
        (from: 0, to: 40),
        (from: 10, to: 20),
        (from: 30, to: 45),
        (from: 45, to: 47),
      ]),
      57,
    );
    const query = ProfiledQuery('select 1', count: 2, timeMs: 80);
    final report = ProfileReport(
      _of(const [
        ProfiledAnswer(
          latencyUs: 100000,
          waitUs: 100000,
          databaseUs: 40000,
          queries: [query],
        ),
      ]),
    );
    expect(
      report.findings.first.sentence,
      startsWith('The answer waits 60.0 ms for something that is not the'),
    );
  });

  group('the biggest part of the time is on the first line', () {
    const query = ProfiledQuery('select 1', count: 1, timeMs: 40);
    ProfileReport report({
      required int cpu,
      required int wait,
      List<ProfiledQuery> queries = const [query],
      List<ProfileStack> stacks = const [],
    }) => ProfileReport(
      _data(
        latencies: const [100000],
        cpuUs: cpu,
        waitUs: wait,
        queries: queries,
        stacks: stacks,
      ),
    );

    test('a wait that is not for the database, and the slowest query second: '
        'one of SQLite is no waiting', () {
      expect(
        _first(report(cpu: 40000, wait: 60000)),
        'GET /orders takes 100 ms: 60.0 ms of it is waiting, and not for the '
        'database; the slowest query takes 40.0 ms.',
      );
      const many = ProfiledQuery('select 1', count: 25, timeMs: 30);
      expect(
        _first(report(cpu: 40000, wait: 60000, queries: const [many])),
        endsWith('; the slowest query takes 30.0 ms in 25 runs.'),
      );
    });

    test('a wait that is longer than two queries at once, whose time '
        'together is more', () {
      const twice = ProfiledQuery('select 1', count: 2, timeMs: 80);
      ProfileReport report(int database) => ProfileReport(
        _of([
          ProfiledAnswer(
            latencyUs: 100000,
            waitUs: 100000,
            databaseUs: database,
            queries: const [twice],
          ),
        ]),
      );
      expect(
        _first(report(40000)),
        'GET /orders takes 100 ms: 60.0 ms of it is waiting, and not for the '
        'database; the slowest query takes 80.0 ms in 2 runs.',
      );
      expect(
        _first(report(60000)),
        'GET /orders takes 100 ms: 60.0 ms of it is one query, 2 times.',
      );
    });

    test('what is outside the application, and then what stands out', () {
      expect(
        _first(report(cpu: 40000, wait: 0)),
        'GET /orders takes 100 ms: 60.0 ms of it is outside the application; '
        'the slowest query takes 40.0 ms.',
      );
      expect(
        _first(
          report(
            cpu: 40000,
            wait: 0,
            queries: const [],
            stacks: const [
              ProfileStack([_burn], 9),
            ],
          ),
        ),
        endsWith(
          'outside the application; 40.0 ms is CPU in burn '
          '(lib/reports.dart:12).',
        ),
      );
    });

    test('the CPU, when it is more than what nothing explains', () {
      expect(
        _first(report(cpu: 55000, wait: 45000)),
        'GET /orders takes 100 ms: 55.0 ms CPU; 45.0 ms waiting; the slowest '
        'query takes 40.0 ms.',
      );
      expect(
        _first(report(cpu: 65000, wait: 35000, queries: const [])),
        'GET /orders takes 100 ms: 65.0 ms CPU; 35.0 ms waiting.',
      );
    });

    test('the query itself, when it is the biggest', () {
      expect(
        _first(report(cpu: 70000, wait: 30000)),
        'GET /orders takes 100 ms: 40.0 ms of it is one query.',
      );
    });
  });

  test('without anything that stands out, the first line is the split', () {
    final report = ProfileReport(
      _data(
        cpuUs: 30000,
        waitUs: 10000,
        stacks: const [
          ProfileStack([_kernel], 9),
          ProfileStack([_loop], 1),
        ],
      ),
    );
    expect(
      _first(report),
      'GET /orders takes 10.0 ms: 7.5 ms CPU, most of it in Daravel; '
      '2.5 ms waiting.',
    );
    expect(report.render(), contains('Nothing stands out.'));
    expect(
      _first(ProfileReport(_data())),
      'GET /orders takes 10.0 ms, all of it CPU.',
    );
  });

  test('a route that writes says when nothing was rolled back', () {
    ProfileReport report(bool? rolledBack) => ProfileReport(
      ProfileData(
        method: 'POST',
        path: '/orders',
        answers: const [ProfiledAnswer(latencyUs: 1000)],
        statuses: const {200: 1},
        rolledBack: rolledBack,
      ),
    );
    expect(report(false).render(), contains('  Nothing was rolled back, as'));
    expect(report(false).toJson(), containsPair('rolled_back', false));
    expect(report(true).render(), isNot(contains('rolled back')));
    expect(report(true).toJson(), containsPair('rolled_back', true));
    expect(report(null).render(), isNot(contains('rolled back')));
    expect(report(null).toJson(), isNot(contains('rolled_back')));
  });

  test('few samples are said to be few', () {
    const some = [
      ProfileStack([_kernel], 40),
    ];
    expect(ProfileReport(_data(stacks: some)).render(), contains('--times'));
    const many = [
      ProfileStack([_kernel], 400),
    ];
    expect(
      ProfileReport(_data(stacks: many)).render(),
      isNot(contains('--times')),
    );
  });

  test('the JSON holds the same numbers', () {
    final json = jsonDecode(
      jsonEncode(
        ProfileReport(
          _data(
            queries: const [ProfiledQuery('select 1', count: 1, timeMs: .5)],
            stacks: const [
              ProfileStack([_burn], 1),
            ],
          ),
        ).toJson(),
      ),
    ) as Map<String, Object?>;
    expect(json['median_ms'], 10);
    expect(json['cpu_ms'], 10);
    expect(json['queries'], [
      {'sql': 'select 1', 'count': 1, 'time_ms': .5},
    ]);
    expect(json['functions'], [
      {'name': 'burn', 'file': 'lib/reports.dart', 'line': 12, 'share': 1},
    ]);
  });

  group('statementText', () {
    test('leaves no value of a statement', () {
      expect(
        statementText(
          "select * from t where token = 's3cret' and pin = 1234 and "
          "n = 'O''Brien' and c1 = \$1",
        ),
        r'select * from t where token = ? and pin = ? and n = ? and c1 = $1',
      );
    });

    for (final number in [
      '0xdeadbeef',
      '0XFF',
      '0b101',
      '1e5',
      '1.5e-4',
      '2E+10',
      '.5',
      '5.',
      '1_000',
    ]) {
      test('knows that $number is a number, and a1 a name', () {
        expect(
          statementText('select a1 from t2 where x=$number and y = 3'),
          'select a1 from t2 where x=? and y = ?',
        );
      });
    }

    test('knows a name in quotes, whatever is in it', () {
      const sql = '''SELECT 1 AS "O'Brien", 's3cret' AS "2fa"''';
      for (final dialect in [SqlDialect.sqlite, SqlDialect.postgres]) {
        expect(
          statementText(sql, dialect: dialect),
          'SELECT ? AS "O\'Brien", ? AS "2fa"',
        );
      }
      expect(
        statementText("select [it's], `it's` from t where a = 's3cret'"),
        "select [it's], `it's` from t where a = ?",
      );
      // Not in PostgreSQL, where it is the element of an array.
      expect(
        statementText(
          "select a[1], '{s3cret}' from t",
          dialect: SqlDialect.postgres,
        ),
        'select a[?], ? from t',
      );
    });

    test('leaves out the comments, and knows where they end', () {
      expect(
        statementText("select 1 -- it's s3cret\n, /* it's */ 's3cret'"),
        'select ? , ?',
      );
      const nested = "select /* a /* b */ s3cret */ 'c'";
      expect(statementText(nested, dialect: SqlDialect.postgres), 'select ?');
      expect(statementText('select 1 /* s3cret'), 'select ?');
      expect(
        statementText("select 5--3 # it's\n, 's3cret'", dialect: .mysql),
        'select ?--? , ?',
      );
    });

    test('knows the texts of PostgreSQL', () {
      expect(
        statementText(
          r"select E'it\'s s3cret', $$it's s3cret$$, $a$ $$ s3cret $a$, "
          r"U&'s3cret', B'01', c::text, a$b from t where d = $1 and e = '",
          dialect: .postgres,
        ),
        r'select ?, ?, ?, ?, ?, c::text, a$b from t where d = $1 and e = ?',
      );
    });

    test('knows how MySQL writes a text', () {
      expect(
        statementText(
          r"select `a1` from t where a = 'it\'s' and b = "
          '"s3cret"',
          dialect: .mysql,
        ),
        'select `a1` from t where a = ? …',
      );
      expect(
        statementText(
          r"""select * from t where a = 'it''s' and b = "s3cret" and c = x'ff'""",
          dialect: .mariadb,
        ),
        'select * from t where a = ? and b = ? and c = ?',
      );
      // Elsewhere a backslash is a character, and "b" a name.
      expect(
        statementText(
          r"""select "b" from t where a = 'c:\' and b = 's3cret'""",
        ),
        'select "b" from t where a = ? and b = ?',
      );
    });

    test('shows nothing more from a text on that can be read in two ways', () {
      // NO_BACKSLASH_ESCAPES, or standard_conforming_strings = off.
      for (final dialect in [
        SqlDialect.mysql,
        SqlDialect.mariadb,
        SqlDialect.postgres,
      ]) {
        expect(
          statementText(r"select a, 'C:\', 'blue' from t", dialect: dialect),
          'select a, ? …',
          reason: '$dialect',
        );
      }
      expect(
        statementText(r'select "C:\", "blue" from t', dialect: .mysql),
        'select ? …',
      );
      // Its end is the same, however it is read.
      expect(
        statementText(r"select 'C:\temp', b from t", dialect: .mysql),
        'select ?, b from t',
      );
      // MySQL runs what is in this one.
      expect(
        statementText(
          "select a /*!40001 , 'b*/ s3cret' */ from t",
          dialect: .mysql,
        ),
        'select a …',
      );
    });

    test('a list of values is one, so that its length does not matter', () {
      expect(
        statementText('select * from t where id in (?, ?,\n ?)'),
        'select * from t where id in (?, …)',
      );
      expect(
        statementText(r'select * from t where id in ($1, $2)'),
        r'select * from t where id in ($1, …)',
      );
    });
  });

  test('a sample stands for the time between two of the same answer', () {
    final samples = ProfileSamples()
      ..add([
        (at: 0, stack: const ProfileStack([_kernel], 1)),
        (at: 1000, stack: const ProfileStack([_kernel], 1)),
        // An answer that is not kept, and what lies between.
        (at: 16000, stack: const ProfileStack([_kernel], 1)),
        (at: 20000, stack: const ProfileStack([_kernel], 1)),
      ])
      ..add([
        (at: 500, stack: const ProfileStack([_bcrypt], 1, elsewhere: true)),
      ]);
    expect(samples.between(0, 2000), hasLength(3));
    expect(samples.tickUs([(from: 0, to: 2000)]), 1000);
    expect(
      samples.tickUs([(from: 0, to: 2000), (from: 15000, to: 21000)]),
      2500,
    );
    expect(samples.tickUs(const []), 1000);
  });

  test('relationIn finds the relation that a line of code loads', () {
    expect(relationIn('final a = await order.loadAuthor();'), 'author');
    expect(relationIn("await order.load(['author']);"), 'author');
    expect(relationIn("await order.loadMissing(['line.item'])"), 'line.item');
    expect(relationIn("order.relatedQuery<User>('author').first()"), 'author');
    expect(relationIn('await load([rels.author]);'), 'author');
    expect(relationIn('await order.load([Order.rels.author]);'), 'author');
    expect(relationIn('final user = await User.find(order.userId);'), isNull);
    expect(relationIn('await report.loadMissing(names);'), isNull);
  });
}
