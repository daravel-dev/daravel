import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// What arrives is what the source holds, to the last digit.
void main() {
  DatabaseManager open(
    String url, {
    String? searchPath,
    Map<String, Object?> options = const {},
  }) {
    final named = connectionFromSpec(
      url,
      const DatabaseConfig(defaultConnection: 'sqlite', connections: {}),
      basePath: '.',
    );
    final connection = ConnectionConfig(
      driver: named.driver,
      database: named.database,
      host: named.host,
      port: named.port,
      username: named.username,
      password: named.password,
      options: {...named.options, ...options, 'search_path': ?searchPath},
    );
    final manager = DatabaseManager(
      DatabaseConfig(defaultConnection: 'db', connections: {'db': connection}),
      drivers: {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
    addTearDown(manager.closeAll);
    return manager;
  }

  Future<void> copy(DatabaseManager source, DatabaseManager target) =>
      DatabaseTransfer(
        source: source,
        target: target,
        migrations: const [],
        migrate: false,
        tables: const {'xfer_values'},
        chunk: 2,
      ).run();

  Future<void> make(DatabaseManager db, List<String> statements) async {
    addTearDown(() => db.statement('DROP TABLE IF EXISTS xfer_values'));
    await db.statement('DROP TABLE IF EXISTS xfer_values');
    for (final sql in statements) {
      await db.statement(sql);
    }
  }

  final postgres = Platform.environment['DARAVEL_TEST_PG'] ?? '';
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'] ?? '';

  group('of PostgreSQL', () {
    /// A value of [type] in the column `v`, as it arrives in the column of
    /// [into] in [target].
    Future<List<Object?>> sent(
      DatabaseManager target,
      String type,
      List<String> values,
      String into,
    ) async {
      final source = open(postgres);
      await make(source, [
        'CREATE TABLE xfer_values (id INT PRIMARY KEY, v $type)',
        for (final (i, value) in values.indexed)
          'INSERT INTO xfer_values VALUES ($i, $value)',
      ]);
      await make(target, [
        'CREATE TABLE xfer_values (id INT PRIMARY KEY, v $into)',
      ]);
      await copy(source, target);
      return await target.table('xfer_values').orderBy('id').pluck('v')
          as List<Object?>;
    }

    for (final (type, values, texts) in const [
      (
        'timestamp(6)',
        [
          "'2024-01-02 03:04:05.123456'",
          "'1969-12-31 23:59:59.999999'",
          "'2024-01-02 03:04:05'",
        ],
        [
          '2024-01-02 03:04:05.123456',
          '1969-12-31 23:59:59.999999',
          '2024-01-02 03:04:05',
        ],
      ),
      (
        'timestamptz(3)',
        ["'2024-01-02 03:04:05.12+07'"],
        ['2024-01-01 20:04:05.120000'],
      ),
      ('time(3)', ["'01:02:03.45'", "'24:00:00'"], ['01:02:03.45', '24:00:00']),
      ('interval', ["'1 day 2 hours'"], ['1 day 02:00:00']),
      ('bit(3)', ["B'101'"], ['101']),
      ('int4range', ["'[1,5)'"], ['[1,5)']),
      ('daterange', ["'[2024-02-01,2024-03-02)'"], ['[2024-02-01,2024-03-02)']),
      (
        'jsonb',
        ["'\"a text\"'", "'null'", 'NULL', "'true'", "'{\"b\": 1}'"],
        ['"a text"', 'null', null, 'true', '{"b": 1}'],
      ),
      (
        'json',
        ["'{\"n\":12345678901234567890.10,  \"n\":1}'"],
        ['{"n":12345678901234567890.10,  "n":1}'],
      ),
    ]) {
      test('$type to SQLite', () async {
        expect(
          await sent(open('sqlite::memory:'), type, values, 'TEXT'),
          texts,
        );
      });
    }

    /// A second schema of the database of [source], as a target.
    Future<DatabaseManager> beside(DatabaseManager source) async {
      Future<void> clean() async {
        await source.statement('DROP SCHEMA IF EXISTS xfer_target CASCADE');
        await source.statement('DROP TYPE IF EXISTS xfer_kind CASCADE');
      }

      addTearDown(clean);
      await clean();
      await source.statement("CREATE TYPE xfer_kind AS ENUM ('it''s', 'b')");
      await source.statement('CREATE SCHEMA xfer_target');
      return open(postgres, searchPath: 'xfer_target,public');
    }

    test('to PostgreSQL: each type is the same', () async {
      const columns = {
        'at': ('timestamp(6)', "'2024-01-02 03:04:05.123456'"),
        'zoned': ('timestamptz(6)', "'2024-01-02 03:04:05.123456+07'"),
        'day': ('date', "'0044-03-15 BC'"),
        'clock': ('time(6)', "'01:02:03.000001'"),
        'there': ('timetz(3)', "'01:02:03.45+07'"),
        'span': ('interval', "'-1 year 2 mons 3 days 04:05:06.789'"),
        'doc': ('jsonb', "'{\"n\": 12345678901234567890.10}'"),
        'word': ('jsonb', "'\"a text\"'"),
        'nothing': ('jsonb', "'null'"),
        'plain': ('json', "'{\"b\": 1,  \"b\": 2}'"),
        'bits': ('bit varying', "B'1011'"),
        'price': ('money', '1234.5'),
        'numbers': ('int[]', "'{{1,2},{3,NULL}}'"),
        'names': ('text[]', "'{a,\"b, c\",\"\",NULL}'"),
        'days': ('date[]', "'{2024-02-29}'"),
        'within': ('tstzrange', "'[2024-01-01 00:00+00,)'"),
        'sizes': ('numrange', "'(0.10,2]'"),
        'spot': ('point', "'(1.5,-2)'"),
        'words': ('tsvector', "'fat:2 cat:3A'"),
        'from_ip': ('inet', "'10.0.0.1'"),
        'nets': ('cidr', "'10.0.0.0/8'"),
        'exact': ('numeric', "'NaN'"),
        'single': ('real', '16777216'),
        'far': ('timestamp', "'infinity'"),
        'kind': ('xfer_kind', "'it''s'"),
        'raw': ('bytea', r"'\x00ff27'"),
        'padded': ('char(4)', "'a'"),
        'mark': ('"char"', "'x'"),
      };
      final source = open(postgres);
      final target = await beside(source);
      final made =
          'CREATE TABLE xfer_values (id INT PRIMARY KEY, '
          '${[for (final MapEntry(:key, :value) in columns.entries) '$key ${value.$1}'].join(', ')})';
      await make(source, [
        made,
        'INSERT INTO xfer_values VALUES (1, '
            '${[for (final (_, value) in columns.values) value].join(', ')})',
        'INSERT INTO xfer_values (id) VALUES (2)',
      ]);
      await target.statement(made);
      await copy(source, target);
      Future<List<Map<String, Object?>>> shown(DatabaseManager db) => db.select(
        'SELECT ${[for (final name in columns.keys) '$name::text'].join(', ')} '
        'FROM xfer_values ORDER BY id',
      );
      expect(await shown(target), await shown(source));
      expect(await target.table('xfer_values').count(), 2);
    });

    test('a list to a column of PostgreSQL that has none is JSON', () async {
      final source = open(postgres);
      final target = await beside(source);
      const lists = {
        'roles': ('text[]', "'{admin,\"b, c\"}'", ['admin', 'b, c']),
        'ids': ('int[]', "'{1,2}'", [1, 2]),
        'none': ('int[]', "'{}'", <Object>[]),
        'missing': ('text[]', 'NULL', null),
      };
      for (final into in ['jsonb', 'json', 'text']) {
        await make(source, [
          'CREATE TABLE xfer_values (id INT PRIMARY KEY, '
              '${[for (final MapEntry(:key, :value) in lists.entries) '$key ${value.$1}'].join(', ')})',
          'INSERT INTO xfer_values VALUES (1, '
              '${[for (final list in lists.values) list.$2].join(', ')})',
        ]);
        await target.statement(
          'CREATE TABLE xfer_target.xfer_values (id INT PRIMARY KEY, '
          '${[for (final key in lists.keys) '$key $into'].join(', ')})',
        );
        await copy(source, target);
        final shown = [for (final key in lists.keys) '$key::text'];
        final row = (await target.select(
          'SELECT ${shown.join(', ')} FROM xfer_target.xfer_values',
        )).single;
        for (final MapEntry(:key, :value) in lists.entries) {
          final text = row[key] as String?;
          expect(
            text == null ? null : jsonDecode(text),
            value.$3,
            reason: '$key into $into',
          );
        }
        await target.statement('DROP TABLE xfer_target.xfer_values');
      }
    });

    test('the settings of a source do not turn round a day and a month, nor '
        'cut a number', () async {
      const columns = {
        'days': ('daterange', "'[2024-02-01,2024-03-05)'"),
        'dates': ('date[]', "'{2024-02-01}'"),
        'span': ('interval', "'-1 year 2 mons -3 days 04:05:06'"),
        'spot': ('point', "'(0.30000000000000004,1)'"),
        'rates': ('float8[]', "'{0.30000000000000004}'"),
      };
      final source = open(postgres);
      final target = await beside(source);
      final made =
          'xfer_values (id INT PRIMARY KEY, '
          '${[for (final MapEntry(:key, :value) in columns.entries) '$key ${value.$1}'].join(', ')})';
      await make(source, [
        'CREATE TABLE $made',
        'INSERT INTO xfer_values VALUES (1, '
            '${[for (final (_, value) in columns.values) value].join(', ')})',
      ]);
      await target.statement('CREATE TABLE xfer_target.$made');
      Future<List<Map<String, Object?>>> shown(DatabaseManager db) => db.select(
        'SELECT ${[for (final name in columns.keys) '$name::text'].join(', ')} '
        'FROM xfer_values',
      );
      final held = await shown(source);
      // As a role or a database may have them.
      await source.transaction(() async {
        for (final setting in const [
          "DateStyle = 'SQL, DMY'",
          "IntervalStyle = 'sql_standard'",
          'extra_float_digits = 0',
        ]) {
          await source.statement('SET LOCAL $setting');
        }
        // An amount of `money` has the signs of a country.
        Future<Object?>? signs;
        await DatabaseTransfer(
          source: source,
          target: target,
          migrations: const [],
          migrate: false,
          tables: const {'xfer_values'},
          log: (_) => signs = source.select('SHOW lc_monetary'),
        ).run();
        expect(await signs, [
          {'lc_monetary': 'C'},
        ]);
      });
      expect(await shown(target), held);
    });

    test(
      'a transaction of the caller has its settings again, also after a copy '
      'that failed',
      () async {
        final source = open(postgres);
        final target = await beside(source);
        const made =
            'xfer_values (id INT PRIMARY KEY, days daterange, parent INT '
            'REFERENCES xfer_values DEFERRABLE INITIALLY DEFERRED)';
        await make(source, [
          'CREATE TABLE $made',
          "INSERT INTO xfer_values VALUES (1, '[2024-02-01,2024-03-05)', 1)",
        ]);
        await target.statement('CREATE TABLE xfer_target.$made');
        await target.statement('ALTER TABLE xfer_values ADD CHECK (id < 9)');
        Future<Object?> settings(DatabaseManager db) => db.select(
          'SELECT name, setting FROM pg_settings WHERE name IN '
          "('DateStyle', 'IntervalStyle', 'extra_float_digits', 'lc_monetary') "
          'ORDER BY name',
        );
        await source.transaction(
          () => target.transaction(() async {
            for (final db in [source, target]) {
              await db.statement("SET LOCAL DateStyle = 'SQL, DMY'");
              await db.statement("SET LOCAL IntervalStyle = 'sql_standard'");
              await db.statement('SET LOCAL extra_float_digits = 0');
            }
            final before = [await settings(source), await settings(target)];
            await copy(source, target);
            expect([await settings(source), await settings(target)], before);
            // Its parent comes after it, as the key allows.
            await target.statement(
              'INSERT INTO xfer_values (id, parent) VALUES (2, 3)',
            );
            await target.statement('INSERT INTO xfer_values (id) VALUES (3)');
            // The target has rows now: refused before its settings are changed.
            await expectLater(copy(source, target), throwsStateError);
            expect([await settings(source), await settings(target)], before);
            // And a copy that fails with its rows, when they are.
            await target.table('xfer_values').delete();
            await source.statement('INSERT INTO xfer_values (id) VALUES (9)');
            await expectLater(
              copy(source, target),
              throwsA(isA<QueryException>()),
            );
            expect([await settings(source), await settings(target)], before);
            await target.statement(
              'INSERT INTO xfer_values (id, parent) VALUES (2, 3)',
            );
            await target.statement('INSERT INTO xfer_values (id) VALUES (3)');
          }),
        );
        expect(await target.table('xfer_values').count(), 2);
      },
    );

    test('to MySQL: a second keeps the digits that the column has, and none '
        'is rounded up', () async {
      final target = open(mysql);
      const last = "'9999-12-31 23:59:59.999999'";
      for (final (into, text) in const [
        ('DATETIME(6)', '9999-12-31 23:59:59.999999'),
        ('DATETIME(3)', '9999-12-31 23:59:59.999'),
        ('DATETIME', '9999-12-31 23:59:59'),
        ('VARCHAR(30)', '9999-12-31 23:59:59.999999'),
      ]) {
        await sent(target, 'timestamp(6)', const [last], into);
        expect(await target.select('SELECT CONCAT(v) AS v FROM xfer_values'), [
          {'v': text},
        ], reason: into);
      }
      for (final (type, value, into, text) in const [
        ('time(6)', "'23:59:59.5'", 'TIME(3)', '23:59:59.500'),
        ('time(6)', "'23:59:59.999999'", 'TIME(3)', '23:59:59.999'),
        ('time(6)', "'23:59:59.999999'", 'TIME', '23:59:59'),
        ('timestamp(6)', "'2024-01-02 01:02:03.5'", 'TIME', '01:02:03'),
        ('jsonb', "'\"a text\"'", 'JSON', '"a text"'),
        ('jsonb', "'null'", 'JSON', 'null'),
        ('int[]', "'{1}'", 'JSON', '[1]'),
      ]) {
        await sent(target, type, [value], into);
        expect(await target.select('SELECT CONCAT(v) AS v FROM xfer_values'), [
          {'v': text},
        ], reason: '$type $value');
      }
      for (final (type, value, into, hex) in const [
        ('bit(8)', "B'00000101'", 'BIT(8)', '5'),
        ('bit(8)', "B'00000101'", 'BIT(64)', '5'),
        ('bit(8)', "B'00000101'", 'INT', '5'),
        ('bit(1)', "B'1'", 'BOOLEAN', '1'),
        ('bit(8)', "B'00000101'", 'BINARY(1)', '05'),
      ]) {
        await sent(target, type, [value], into);
        expect(await target.select('SELECT HEX(v) AS v FROM xfer_values'), [
          {'v': hex},
        ], reason: '$type to $into');
      }
    }, skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : null);
  }, skip: postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : false);

  group('of MySQL', () {
    const columns = {
      'yes': ('BIT(1)', "b'1'", 'BOOLEAN', 1, 'true'),
      'bits': ('BIT(12)', '2049', 'INT', 2049, '2049'),
      'flags': ('BIT(8)', '5', 'BIT(8)', 5, '00000101'),
      'mask': ('BIT(4)', '2', 'BIT VARYING(8)', 2, '0010'),
      'raw': ('BIT(12)', '258', 'BYTEA', 258, r'\x0102'),
      'state': ('TINYINT(1)', '2', 'INT', 2, '2'),
      'single': ('FLOAT', '16777216', 'REAL', 16777216.0, '1.6777216e+07'),
      'at': (
        'DATETIME(3)',
        "'2024-01-02 03:04:05.12'",
        'TIMESTAMP(3)',
        '2024-01-02 03:04:05.120',
        '2024-01-02 03:04:05.12',
      ),
      'clock': (
        'TIME(6)',
        "'23:59:59.000001'",
        'TIME(6)',
        '23:59:59.000001',
        '23:59:59.000001',
      ),
      'doc': ('JSON', "'\"a text\"'", 'JSONB', '"a text"', '"a text"'),
      'blank': ('JSON', "'null'", 'JSONB', 'null', 'null'),
    };

    Future<DatabaseManager> filled() async {
      final source = open(mysql);
      final types = [
        for (final MapEntry(:key, :value) in columns.entries)
          '$key ${value.$1}',
      ];
      await make(source, [
        'CREATE TABLE xfer_values (id INT PRIMARY KEY, ${types.join(', ')})',
        'INSERT INTO xfer_values VALUES (1, '
            '${[for (final value in columns.values) value.$2].join(', ')})',
      ]);
      return source;
    }

    test('to SQLite', () async {
      final target = open('sqlite::memory:');
      await make(target, [
        'CREATE TABLE xfer_values (id INTEGER, ${columns.keys.join(', ')})',
      ]);
      await copy(await filled(), target);
      expect(await target.table('xfer_values').first(), {
        'id': 1,
        for (final MapEntry(:key, :value) in columns.entries) key: value.$4,
      });
    });

    test('to PostgreSQL', () async {
      final target = open(postgres);
      final types = [
        for (final MapEntry(:key, :value) in columns.entries)
          '$key ${value.$3}',
      ];
      await make(target, [
        'CREATE TABLE xfer_values (id INT PRIMARY KEY, ${types.join(', ')})',
      ]);
      await copy(await filled(), target);
      final shown = [for (final name in columns.keys) '$name::text'];
      expect(
        await target.select('SELECT ${shown.join(', ')} FROM xfer_values'),
        [
          {for (final MapEntry(:key, :value) in columns.entries) key: value.$5},
        ],
      );
    }, skip: postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : null);
  }, skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false);

  group('of SQLite', () {
    test('a column called BIT holds what it holds', () async {
      final target = open('sqlite::memory:');
      final source = open('sqlite::memory:');
      await make(target, ['CREATE TABLE xfer_values (id INTEGER, v BIT)']);
      await make(source, [
        'CREATE TABLE xfer_values (id INTEGER, v BIT)',
        "INSERT INTO xfer_values VALUES (0, 1), (1, 1.5), (2, 'x'), (3, '')",
      ]);
      await copy(source, target);
      expect(await target.table('xfer_values').orderBy('id').pluck('v'), [
        1,
        1.5,
        'x',
        '',
      ]);
    });

    test('a day is read as the target reads one', () async {
      final target = open(postgres);
      final source = open('sqlite::memory:');
      await make(target, [
        'CREATE TABLE xfer_values (id INT PRIMARY KEY, v DATE)',
      ]);
      await make(source, [
        'CREATE TABLE xfer_values (id INTEGER, v TEXT)',
        "INSERT INTO xfer_values VALUES (1, '01/02/2024')",
      ]);
      await target.transaction(() async {
        await target.statement("SET LOCAL DateStyle = 'SQL, DMY'");
        await copy(source, target);
      });
      expect(await target.select('SELECT v::text AS v FROM xfer_values'), [
        {'v': '2024-02-01'},
      ]);
    }, skip: postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : null);

    for (final (name, options) in const [
      ('', <String, Object?>{}),
      (', also where its connection is not strict', {'strict': false}),
    ]) {
      test('MySQL gives a row with the id 0 no other one$name', () async {
        final target = open(mysql, options: options);
        final source = open('sqlite::memory:');
        await make(target, [
          'CREATE TABLE xfer_values (id BIGINT AUTO_INCREMENT PRIMARY KEY, '
              'v INT)',
        ]);
        await make(source, [
          'CREATE TABLE xfer_values (id INTEGER PRIMARY KEY, v INTEGER)',
          'INSERT INTO xfer_values VALUES (0, 10), (7, 17)',
        ]);
        Future<Object?> mode() async =>
            (await target.select('SELECT @@SESSION.sql_mode AS mode'))
                .single['mode'];
        await target.transaction(() async {
          final before = await mode();
          await copy(source, target);
          expect(await mode(), before);
        });
        expect(await target.table('xfer_values').orderBy('id').get(), [
          {'id': 0, 'v': 10},
          {'id': 7, 'v': 17},
        ]);
      }, skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : null);
    }

    test('MySQL refuses what a column cannot hold, also where its connection '
        'is not strict', () async {
      final target = open(mysql, options: {'strict': false});
      for (final (into, value) in const [
        ('VARCHAR(5)', "'abcdef'"),
        ('INT', "'x'"),
        ('INT', '3000000000'),
        ('DATETIME', "'2023-02-29 00:00:00'"),
      ]) {
        final source = open('sqlite::memory:');
        await make(target, [
          'CREATE TABLE xfer_values (id INT PRIMARY KEY, v $into)',
        ]);
        await make(source, [
          'CREATE TABLE xfer_values (id INTEGER PRIMARY KEY, v)',
          'INSERT INTO xfer_values VALUES (1, $value)',
        ]);
        await expectLater(
          copy(source, target),
          throwsA(isA<QueryException>()),
          reason: '$value in $into',
        );
        expect(await target.table('xfer_values').count(), 0);
      }
    }, skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : null);

    test('PostgreSQL rounds no second up to the next one', () async {
      final target = open(postgres);
      const last = '2024-12-31 23:59:59.999999';
      for (final (into, value, text) in const [
        ('TIMESTAMP(0)', last, '2024-12-31 23:59:59'),
        ('TIMESTAMP(3)', last, '2024-12-31 23:59:59.999'),
        ('TIMESTAMP', '${last}9', last),
        ('TIMESTAMP(0) WITH TIME ZONE', last, '2024-12-31 23:59:59+00'),
        ('TIME(0)', '23:59:59.9', '23:59:59'),
        ('TEXT', '${last}9', '${last}9'),
      ]) {
        final source = open('sqlite::memory:');
        await make(target, [
          'CREATE TABLE xfer_values (id INT PRIMARY KEY, v $into)',
        ]);
        await make(source, [
          'CREATE TABLE xfer_values (id INTEGER PRIMARY KEY, v TEXT)',
          "INSERT INTO xfer_values VALUES (1, '$value')",
        ]);
        await copy(source, target);
        expect(await target.select('SELECT v::text AS v FROM xfer_values'), [
          {'v': text},
        ], reason: into);
      }
    }, skip: postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : null);
  });

  group('a text keeps the byte order mark that it begins with,', () {
    Future<void> kept(DatabaseManager db, String type) async {
      final target = open('sqlite::memory:');
      await make(db, [
        'CREATE TABLE xfer_values (id $type PRIMARY KEY, v $type)',
      ]);
      // As a key too: the next page begins behind the one that was read.
      final rows = [
        for (final text in const [
          'a',
          '\ufeff',
          '\ufeffa',
          '\ufeffb',
          '\ufeffc',
        ])
          {'id': text, 'v': '$text;\ufeff'},
      ];
      await db.table('xfer_values').insert(rows);
      await make(target, ['CREATE TABLE xfer_values (id TEXT, v TEXT)']);
      await copy(db, target);
      expect(
        await target.select(
          'SELECT hex(id) AS id, hex(v) AS v FROM xfer_values ORDER BY id',
        ),
        [
          for (final id in const [
            '61',
            'EFBBBF',
            'EFBBBF61',
            'EFBBBF62',
            'EFBBBF63',
          ])
            {'id': id, 'v': '${id}3BEFBBBF'},
        ],
      );
    }

    test('SQLite', () => kept(open('sqlite::memory:'), 'VARCHAR(20)'));
    test(
      'PostgreSQL',
      () => kept(open(postgres), 'VARCHAR(20) COLLATE "C"'),
      skip: postgres.isEmpty ? 'DARAVEL_TEST_PG not set' : null,
    );
    test(
      'MySQL',
      () => kept(open(mysql), 'VARCHAR(20) COLLATE utf8mb4_bin'),
      skip: mysql.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : null,
    );
  });
}
