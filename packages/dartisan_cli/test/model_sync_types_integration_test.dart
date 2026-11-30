import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

final class SyncedType extends Model {
  static final ModelDefinition<SyncedType> definition =
      ModelDefinition<SyncedType>(
        table: 'model_sync_types',
        factory: SyncedType.new,
        timestamps: false,
      );
  @override
  ModelDefinition<SyncedType> get modelDefinition => definition;
}

/// Columns whose accessor type does not hold what the driver returns, as
/// measured on MySQL 8.4.13 and MariaDB 11.8.10: `binary(n)` and
/// `varbinary(n)` arrive as a `String` (the driver decodes them as text),
/// while `model:sync` types them `List<int>`, as it does `blob`, which does
/// arrive as bytes. The accessor type is what the column holds; the driver
/// is what has to change, in a change of its own. This test fails when the
/// set changes, in either direction.
const Set<String> _driverReturnsText = {'a_binary', 'a_varbinary'};

/// One column for each kind of value a MySQL or MariaDB column holds: its
/// name, the type it is declared with and the SQL of the value to store.
const List<(String, String, String)> _columns = [
  ('a_boolean', 'TINYINT(1)', '1'),
  ('an_int', 'INT', '2'),
  ('a_bigint', 'BIGINT UNSIGNED', '3'),
  ('a_float', 'FLOAT', '1.5'),
  ('a_double', 'DOUBLE', '2.5'),
  ('a_decimal', 'DECIMAL(10,2)', '12.50'),
  ('a_date', 'DATE', "'2024-01-02'"),
  ('a_datetime', 'DATETIME', "'2024-01-02 10:20:30'"),
  ('a_timestamp', 'TIMESTAMP', "'2024-01-02 10:20:30'"),
  ('a_time', 'TIME', "'10:20:30'"),
  ('a_year', 'YEAR', '2024'),
  ('a_json', 'JSON', "'{\"a\":1}'"),
  ('an_enum', "ENUM('a','integrity')", "'integrity'"),
  ('a_set', "SET('a','print')", "'a,print'"),
  ('a_char', 'CHAR(36)', "'0b9a2f8e-5c1d-4c47-9a3e-2f0d6c7b8a91'"),
  ('a_varchar', 'VARCHAR(255)', "'v'"),
  ('a_text', 'TEXT', "'t'"),
  ('a_longtext', 'LONGTEXT', "'l'"),
  ('a_bit', 'BIT(1)', "b'1'"),
  ('a_bit8', 'BIT(8)', "b'10100101'"),
  ('a_binary', 'BINARY(16)', "UNHEX('00112233445566778899AABBCCDDEEFF')"),
  ('a_varbinary', 'VARBINARY(255)', "UNHEX('C0FFEE')"),
  ('a_blob', 'BLOB', "UNHEX('00FF10')"),
  ('a_point', 'POINT', "ST_GeomFromText('POINT(1 2)')"),
  ('a_polygon', 'POLYGON', "ST_GeomFromText('POLYGON((0 0,1 0,1 1,0 1,0 0))')"),
  ('a_geometry', 'GEOMETRY', "ST_GeomFromText('LINESTRING(0 0,1 1)')"),
];

/// Whether an accessor of [type], as `model:sync` writes it, can return
/// [value]: `getAttr<R>` ends in a cast to that type.
bool _holds(String type, Object? value) => switch (type) {
  'int' => value is int,
  'double' => value is double,
  'String' => value is String,
  'bool' => value is bool,
  'DateTime' => value is DateTime,
  'List<int>' => value is List<int>,
  // `Object?`: anything.
  'Object' => true,
  _ => false,
};

/// What starts every line this test prints and every line of its failure:
/// `grep 'model_sync_types |'` takes the table out of a CI log.
const String _mark = 'model_sync_types |';

/// The accessor types of `dartisan model:sync` against a real server: for
/// one column of each kind, the type `dartTypeFor` gives the column's
/// `column_type`, as the schema reader of the command reports it, must hold
/// the value a model reads from that column. The whole table is printed,
/// one line for each column with the server's version, so a run shows what
/// MySQL and MariaDB report and return, and every column that does not fit
/// fails the test at once. Runs only with `DARAVEL_TEST_MYSQL`, opened as
/// `doctor_test.dart` opens it.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  group('model:sync types', () {
    late Application app;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
          .withEnv({'APP_ENV': 'testing', 'DB_URL': url!})
          .withLogLevel(LogLevel.critical)
          .create();
      await app.boot();
      await app.run(() async {
        await DB.statement('DROP TABLE IF EXISTS model_sync_types');
        await DB.statement(
          'CREATE TABLE model_sync_types ('
          'id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY, '
          '${[for (final (name, type, _) in _columns) '$name $type NOT NULL'].join(', ')}'
          ')',
        );
        await DB.statement(
          'INSERT INTO model_sync_types '
          '(${[for (final (name, _, _) in _columns) name].join(', ')}) '
          'VALUES (${[for (final (_, _, value) in _columns) value].join(', ')})',
        );
      });
    });

    tearDown(() async {
      await app.run(
        () async => DB.statement('DROP TABLE IF EXISTS model_sync_types'),
      );
      await app.shutdown();
    });

    test('each accessor type holds what the model reads', () async {
      await app.run(() async {
        // As the command: the connection's dialect and its schema reader.
        final dialect = App.make<DatabaseManager>().dialectOf();
        final columns = await Schema.getColumns('model_sync_types');
        expect(columns.map((c) => c.name), [
          'id',
          for (final (name, _, _) in _columns) name,
        ]);
        final server =
            '${(await DB.select('SELECT VERSION() AS v')).single['v']}';
        // A model read without a binding and one read with a binding, which
        // the driver may send another way: an accessor must hold both.
        final plain = (await SyncedType.definition.query().first())!;
        final bound = (await SyncedType.definition
            .query()
            .where('id', plain.getAttr<Object?>('id'))
            .first())!;

        final table = <String>[
          '$_mark server | column | column_type as reported | value read | '
              'value read with a binding | accessor type | accessor',
        ];
        final unfit = <String>[];
        final unfitColumns = <String>{};
        for (final column in columns) {
          final type = dartTypeFor(column, null, dialect: dialect).type;
          final values = [
            plain.getAttr<Object?>(column.name),
            bound.getAttr<Object?>(column.name),
          ];
          final fits = values.every(
            (value) => value != null && _holds(type, value),
          );
          final row =
              '$_mark $server | ${column.name} | ${column.type} | '
              '${values[0].runtimeType} | ${values[1].runtimeType} | '
              '${type == 'Object' ? 'Object?' : type} | '
              '${fits ? 'holds' : 'THROWS'}';
          table.add(row);
          if (!fits) {
            unfit.add(row);
            unfitColumns.add(column.name);
          }
        }
        // Printed on every run: the first one against a server is how the
        // types of that server are known.
        // ignore: avoid_print
        print(table.join('\n'));
        expect(
          unfitColumns,
          _driverReturnsText,
          reason:
              '$_mark ${unfit.length} accessor type(s) do not hold the value '
              'read from $server (${dialect.name}); expected exactly '
              '$_driverReturnsText:\n'
              '${table.first}\n${unfit.join('\n')}',
        );
      });
    });
  }, skip: url == null || url.isEmpty ? 'needs DARAVEL_TEST_MYSQL' : false);
}
