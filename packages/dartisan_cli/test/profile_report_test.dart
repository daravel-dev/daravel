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
  Map<int, int> statuses = const {200: 4},
  int cpuUs = 40000,
  int waitUs = 0,
  List<ProfiledQuery> queries = const [],
  List<ProfileStack> stacks = const [],
  int bodyBytes = 2048,
}) => ProfileData(
  method: 'GET',
  path: '/orders',
  latenciesUs: latencies ?? [10000, 10000, 10000, 10000],
  statuses: statuses,
  cpuUs: cpuUs,
  waitUs: waitUs,
  bodyBytes: bodyBytes,
  queries: queries,
  stacks: stacks,
);

String _first(ProfileReport report) => report.render().split('\n').first;

void main() {
  group('the time of an answer', () {
    test('is the median, with the slowest beside it, and split into CPU and '
        'waiting; the rest is outside the application', () {
      final report = ProfileReport(
        _data(
          latencies: [10000, 30000, 10000, 10000],
          cpuUs: 15000,
          waitUs: 30000,
        ),
      );
      expect(report.medianMs, 10);
      expect(report.slowestMs, 30);
      // Of 60 ms of answers 15 ms were CPU and 30 ms waiting.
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
        'use more CPU than the answer took', () {
      final report = ProfileReport(_data(cpuUs: 90000));
      expect(report.cpuMs, 10);
      expect(report.waitingMs, 0);
      expect(report.outsideMs, 0);
    });

    test(
      'what another isolate of the process computes is CPU, not waiting',
      () {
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
        // 9.5 ms of waiting, 8.775 of which the other isolate computed.
        expect(report.waitingMs, closeTo(.725, .001));
        expect(report.cpuMs, closeTo(9.275, .001));
        expect(
          _first(report),
          'GET /orders takes 10.0 ms: 8.3 ms of it is hashing a password.',
        );
        expect(
          report.findings.single.sentence,
          contains('slow on purpose (BCRYPT_ROUNDS)'),
        );
      },
    );

    test('the compiler and the collector of the VM work while an answer '
        'waits for its database, which is waiting all the same', () {
      final report = ProfileReport(
        _data(
          cpuUs: 40000,
          waitUs: 12000,
          stacks: const [
            ProfileStack([_kernel], 1),
          ],
        ),
      );
      expect(report.waitingMs, 3);
      expect(report.cpuMs, 7);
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

    test('says which statuses were answered', () {
      final text = ProfileReport(_data(statuses: {200: 3, 500: 1})).render();
      expect(text, contains('200 x 3, 500 x 1'));
      expect(
        text,
        contains(
          '- 1 of 4 answers was an error, and is in these numbers: '
          '`dartisan serve` shows it.',
        ),
      );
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

    test(
      'one answer that was slow does not make them more than the median',
      () {
        final report = ProfileReport(
          _data(
            latencies: [10000, 10000, 10000, 130000],
            queries: [author(relation: 'author')],
          ),
        );
        // 6 ms of 40 ms on average: 1.5 ms of the median.
        expect(report.queryMs, 1.5);
        expect(report.findings.single.ms, 1.5);
      },
    );

    test('without a relation, the remedy is one query for all', () {
      final report = ProfileReport(_data(queries: [author()]));
      expect(
        report.findings.single.sentence,
        'The same query 25 times (6.0 ms), from lib/orders.dart:34: ask '
        'once for all of them (`whereIn`), or eager load the relation.',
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
          cpuUs: 4000,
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
      contains('an HTTP call, a timer, a lock or a file'),
    );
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
        'select `a1` from t where a = ? and b = ?',
      );
      expect(
        statementText(
          r"""select * from t where a = 'it\'s' and b = "s3cret" and c = x'ff'""",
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
