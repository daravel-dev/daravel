import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/region_format.dart';
import 'package:test/test.dart';

const String _bool = 'add Cast.boolean for a bool accessor';
const String _date = 'add Cast.dateTime for a DateTime accessor';
const String _json = 'add Cast.json for decoded access';

String _decimal(int places) =>
    'add Cast.decimalString($places) for a String accessor, as '
    "Laravel's decimal:$places (MySQL returns a string, SQLite a number)";

/// One column type as a database reports it, and what `model:sync` makes of
/// it without a cast.
typedef _Row = (String text, String type, String? hint);

/// `information_schema.columns.column_type` of MySQL and MariaDB.
const List<_Row> _mysql = [
  ('int', 'int', null),
  ('int(11)', 'int', null),
  ('int unsigned', 'int', null),
  ('int(10) unsigned', 'int', null),
  ('int(10) unsigned zerofill', 'int', null),
  ('tinyint', 'int', null),
  ('tinyint(1)', 'int', null),
  ('tinyint(3) unsigned', 'int', null),
  ('smallint', 'int', null),
  ('smallint(6)', 'int', null),
  ('mediumint', 'int', null),
  ('mediumint(9)', 'int', null),
  ('bigint', 'int', null),
  ('bigint(20)', 'int', null),
  ('bigint unsigned', 'int', null),
  ('bigint(20) unsigned', 'int', null),
  ('float', 'double', null),
  ('float unsigned', 'double', null),
  ('float(8,2)', 'double', null),
  ('double', 'double', null),
  ('double(8,2)', 'double', null),
  ('double unsigned', 'double', null),
  ('decimal(10,2)', 'Object', 'decimal:2'),
  ('decimal(8,3) unsigned', 'Object', 'decimal:3'),
  ('decimal(10,0)', 'Object', 'decimal:0'),
  ('date', 'String', _date),
  ('datetime', 'String', _date),
  ('datetime(6)', 'String', _date),
  ('datetime /* mariadb-5.3 */', 'String', _date),
  ('timestamp', 'String', _date),
  ('timestamp(3)', 'String', _date),
  ('time', 'String', _date),
  ('time(6)', 'String', _date),
  ('json', 'Object', _json),
  ('varchar(255)', 'String', null),
  ('char(36)', 'String', null),
  ('char(1)', 'String', null),
  ('text', 'String', null),
  ('tinytext', 'String', null),
  ('mediumtext', 'String', null),
  ('longtext', 'String', null),
  ('blob', 'List<int>', null),
  ('tinyblob', 'List<int>', null),
  ('mediumblob', 'List<int>', null),
  ('longblob', 'List<int>', null),
  ('binary(16)', 'List<int>', null),
  ('varbinary(255)', 'List<int>', null),
  ('uuid', 'String', null),
  ('inet4', 'String', null),
  ('inet6', 'String', null),
  ('vector(3)', 'String', null),
  ("enum('open','accepted','rejected')", 'String', null),
  ("set('a','b')", 'String', null),
  ("enum('decimal(8,4)','other')", 'String', null),
  // Aliases the servers accept and report under another name.
  ('boolean', 'Object', _bool),
  ('bool', 'Object', _bool),
  ('integer', 'int', null),
  ('serial', 'int', null),
  ('real', 'double', null),
  ('double precision', 'double', null),
  ('numeric(8,2)', 'Object', 'decimal:2'),
];

/// The types `daravel_mysql` does not hand over as text: `year` and `bit` as
/// a number, the spatial types as bytes. They were typed `String`,
/// and `point` and `multipoint`, which hold the letters of `int`, `int`.
/// From the drivers' source; `model_sync_types_integration_test.dart` beside
/// this file asks a real server.
const List<_Row> _mysqlAsDriver = [
  ('year', 'int', null),
  ('year(4)', 'int', null),
  ('bit(1)', 'int', null),
  ('bit(8)', 'int', null),
  ('geometry', 'List<int>', null),
  ('point', 'List<int>', null),
  ('linestring', 'List<int>', null),
  ('polygon', 'List<int>', null),
  ('multipoint', 'List<int>', null),
  ('multilinestring', 'List<int>', null),
  ('multipolygon', 'List<int>', null),
  ('geometrycollection', 'List<int>', null),
  ('geomcollection', 'List<int>', null),
];

/// The rows a value decided before #351.
const List<_Row> _mysqlFixed = [
  ("enum('question','technical','integrity')", 'String', null),
  ("enum('float','fixed')", 'String', null),
  ("enum('double','single')", 'String', null),
  ("enum('interval','other')", 'String', null),
  ("enum('print','scan')", 'String', null),
  ("enum('point','line')", 'String', null),
  ("enum('maintenance','active')", 'String', null),
  ("enum('boolean_like','other')", 'String', null),
  ("enum('real','fake')", 'String', null),
  ("enum('update','insert')", 'String', null),
  ("enum('datetime','never')", 'String', null),
  ("enum('json_ok','json_bad')", 'String', null),
  ("enum('blob','binary')", 'String', null),
  ("enum('it''s','integer')", 'String', null),
  ("enum('size (int)','double')", 'String', null),
  ("ENUM('INTEGRITY','PRINT')", 'String', null),
  ("set('print','scan')", 'String', null),
  ("set('integrity','boolean','json')", 'String', null),
  ("SET('REAL','TIME')", 'String', null),
];

/// The declared type of a SQLite column (`PRAGMA table_info`): what the
/// schema grammar writes, and names other tools and hand-written SQL use.
const List<_Row> _sqlite = [
  ('INTEGER', 'int', null),
  ('integer', 'int', null),
  ('INT', 'int', null),
  ('TINYINT', 'int', null),
  ('TINYINT(1)', 'int', null),
  ('SMALLINT', 'int', null),
  ('MEDIUMINT', 'int', null),
  ('BIGINT', 'int', null),
  ('UNSIGNED BIG INT', 'int', null),
  ('INT2', 'int', null),
  ('INT8', 'int', null),
  ('serial', 'int', null),
  ('bigserial', 'int', null),
  ('VARCHAR', 'String', null),
  ('VARCHAR(255)', 'String', null),
  ('VARCHAR(36)', 'String', null),
  ('CHARACTER(20)', 'String', null),
  ('VARYING CHARACTER(255)', 'String', null),
  ('NCHAR(55)', 'String', null),
  ('NATIVE CHARACTER(70)', 'String', null),
  ('NVARCHAR(100)', 'String', null),
  ('TEXT', 'String', null),
  ('CLOB', 'String', null),
  ('STRING', 'String', null),
  ('', 'String', null),
  ('REAL', 'double', null),
  ('FLOAT', 'double', null),
  ('DOUBLE', 'double', null),
  ('DOUBLE PRECISION', 'double', null),
  ('NUMERIC', 'Object', 'decimal:2'),
  ('NUMERIC(8, 2)', 'Object', 'decimal:2'),
  ('NUMERIC(10, 4)', 'Object', 'decimal:4'),
  ('DECIMAL(10,5)', 'Object', 'decimal:5'),
  ('BOOLEAN', 'Object', _bool),
  ('BOOL', 'Object', _bool),
  ('DATE', 'String', _date),
  ('DATETIME', 'String', _date),
  ('datetime(6)', 'String', _date),
  ('TIME', 'String', _date),
  ('TIMESTAMP', 'String', _date),
  ('JSON', 'Object', _json),
  ('JSONB', 'Object', _json),
  ('BLOB', 'List<int>', null),
  ('BINARY(16)', 'List<int>', null),
  ('VARBINARY(255)', 'List<int>', null),
  ('BYTEA', 'List<int>', null),
  // SQLite gives a declared type that holds INT integer affinity
  // (sqlite.org/datatype3.html, 3.1), whatever the rest of the name says.
  ('POINT', 'int', null),
];

/// `information_schema.columns.data_type` of PostgreSQL: no length, an
/// enum is `USER-DEFINED` and an array `ARRAY`. The last rows are not
/// texts it reports; they show that only a whole name counts.
const List<_Row> _postgres = [
  ('boolean', 'bool', null),
  ('smallint', 'int', null),
  ('integer', 'int', null),
  ('bigint', 'int', null),
  ('real', 'double', null),
  ('double precision', 'double', null),
  ('numeric', 'String', null),
  ('date', 'DateTime', null),
  ('timestamp without time zone', 'DateTime', null),
  ('timestamp with time zone', 'DateTime', null),
  // Schema.getColumns gives a date column its precision (#839).
  ('timestamp(3) without time zone', 'DateTime', null),
  ('timestamp(0) without time zone', 'DateTime', null),
  ('timestamp(6) with time zone', 'DateTime', null),
  ('time(3) without time zone', 'Object', null),
  ('character varying', 'String', null),
  ('character', 'String', null),
  ('text', 'String', null),
  ('uuid', 'String', null),
  ('inet', 'String', null),
  ('cidr', 'String', null),
  ('macaddr', 'String', null),
  ('macaddr8', 'String', null),
  ('bytea', 'List<int>', null),
  ('time without time zone', 'Object', null),
  ('time with time zone', 'Object', null),
  ('interval', 'Object', null),
  ('json', 'Object', null),
  ('jsonb', 'Object', null),
  ('ARRAY', 'Object', null),
  ('USER-DEFINED', 'Object', null),
  ('point', 'Object', null),
  ('money', 'Object', null),
  ('bit', 'Object', null),
  ('xml', 'Object', null),
  ('tsvector', 'Object', null),
  ('point_kind', 'Object', null),
  ('integrity_level', 'Object', null),
  ('integer[]', 'Object', null),
  ('numeric(10,2)', 'Object', null),
];

/// A model without accessors yet.
const String _ticket = '''
import 'package:daravel/daravel.dart';

final class Ticket extends Model {
  static final ModelDefinition<Ticket> definition = ModelDefinition<Ticket>(
    table: 'tickets',
    factory: Ticket.new,
  );

  @override
  ModelDefinition<Ticket> get modelDefinition => Ticket.definition;

  // <dartisan:accessors>
  // </dartisan:accessors>
}
''';

/// Fails once with every row of [rows] that differs, so a change of the
/// mapping shows all of what it changes.
void _check(List<_Row> rows, SqlDialect dialect) {
  final differing = <String>[];
  for (final (text, type, hint) in rows) {
    final mapped = dartTypeFor(
      ColumnInfo(name: 'c', type: text, nullable: false),
      null,
      dialect: dialect,
    );
    // 'decimal:N' stands for the decimal hint with N places.
    final expected = hint != null && hint.startsWith('decimal:')
        ? _decimal(int.parse(hint.substring(8)))
        : hint;
    if (mapped.type != type || mapped.hint != expected) {
      differing.add(
        '${dialect.name} [$text]: ${mapped.type} (${mapped.hint}), '
        'expected $type ($expected)',
      );
    }
  }
  expect(differing, isEmpty, reason: differing.join('\n'));
}

void main() {
  test('the table holds real type texts of three dialects', () {
    final mysql = [..._mysql, ..._mysqlAsDriver, ..._mysqlFixed];
    final all = [...mysql, ..._sqlite, ..._postgres];
    expect(all.length, greaterThanOrEqualTo(60));
    for (final rows in [mysql, _sqlite, _postgres]) {
      expect({for (final row in rows) row.$1}.length, rows.length);
    }
  });

  group('MySQL and MariaDB column types', () {
    for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
      test('${dialect.name}: a type name gives what it gave', () {
        _check(_mysql, dialect);
      });

      test('${dialect.name}: year, bit and the spatial types as the driver '
          'hands them over', () {
        _check(_mysqlAsDriver, dialect);
      });

      test('${dialect.name}: no value of an enum or a set decides', () {
        _check(_mysqlFixed, dialect);
      });
    }

    test('a name in upper case or with spaces around is the same name', () {
      for (final (text, type, hint) in [
        ..._mysql,
        ..._mysqlAsDriver,
        ..._mysqlFixed,
      ]) {
        _check([(text.toUpperCase(), type, hint)], SqlDialect.mysql);
        _check([('  $text ', type, hint)], SqlDialect.mysql);
      }
    });
  });

  group('SQLite declared types', () {
    test('a declared type gives what it gave', () {
      _check(_sqlite, SqlDialect.sqlite);
      for (final (text, type, hint) in _sqlite) {
        _check([(text.toLowerCase(), type, hint)], SqlDialect.sqlite);
      }
    });

    test('an enum or set text is a String there too', () {
      // The dialect is sqlite unless a caller names another one.
      for (final (text, type, hint) in _mysqlFixed) {
        _check([(text, type, hint)], SqlDialect.sqlite);
        final mapped = dartTypeFor(
          ColumnInfo(name: 'c', type: text, nullable: false),
          null,
        );
        expect((mapped.type, mapped.hint), ('String', null), reason: text);
      }
    });

    test('SQLite refuses a value in a declared type', () async {
      final db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          },
        ),
      );
      addTearDown(db.closeAll);
      await expectLater(
        db.statement("CREATE TABLE t (kind enum('integrity','other'))"),
        throwsA(anything),
      );
      // What the schema grammar writes for an enumeration instead.
      final schema = SchemaBuilder(await db.executor());
      await schema.create('tickets', (Blueprint table) {
        table.enumeration('kind', ['question', 'technical', 'integrity']);
      });
      final column = (await schema.getColumns('tickets')).single;
      expect(column.type, 'VARCHAR(255)');
      expect(dartTypeFor(column, null).type, 'String');
    });
  });

  test('PostgreSQL: only a whole data_type counts', () {
    _check(_postgres, SqlDialect.postgres);
    for (final (text, type, hint) in _postgres) {
      _check([(text.toUpperCase(), type, hint)], SqlDialect.postgres);
    }
  });

  test('a cast still wins over the column type', () {
    for (final dialect in SqlDialect.values) {
      for (final (cast, type) in [
        ('integer', 'int'),
        ('boolean', 'bool'),
        ('dateTime', 'DateTime'),
        ('dateTimeIn', 'DateTime'),
        ('dateIn', 'DateTime'),
        ('encrypted', 'String'),
        ('encryptedJson', 'Object'),
        ('json', 'Object'),
        ('string', 'String'),
      ]) {
        final mapped = dartTypeFor(
          const ColumnInfo(
            name: 'c',
            type: "enum('integrity','json')",
            nullable: false,
          ),
          cast,
          dialect: dialect,
        );
        expect((mapped.type, mapped.hint), (type, null));
      }
    }
  });

  // #725: the casts of a column that holds the wall clock of a zone.
  test('Cast.dateTimeIn and Cast.dateIn give DateTime accessors, and a '
      'sync leaves every cast as the model writes it', () {
    const casts = """    casts: {
      'starts_at': Cast.dateTimeIn('Asia/Makassar'),
      'day': Cast.dateIn('Asia/Makassar', format: 'd/m/Y'),
      'meta': Cast.custom<String>(get: (raw) => '\$raw', set: (v) => v),
      'shown_at': witaClock,
      'created_at': Cast.dateTime,
    },""";
    final source = _ticket.replaceFirst(
      '    factory: Ticket.new,\n',
      '    factory: Ticket.new,\n$casts\n',
    );
    final model = ModelSource.parse(source)!;
    const columns = [
      ColumnInfo(name: 'id', type: 'bigint', nullable: false, primary: true),
      ColumnInfo(name: 'starts_at', type: 'datetime', nullable: true),
      ColumnInfo(name: 'day', type: 'date', nullable: false),
      ColumnInfo(name: 'created_at', type: 'timestamp', nullable: true),
    ];
    for (final dialect in [SqlDialect.mysql, SqlDialect.sqlite]) {
      final plan = planAccessors(model, columns, dialect: dialect);
      expect(
        plan.lines,
        containsAll([
          "  DateTime? get startsAt => getAttr('starts_at');",
          "  DateTime get day => getAttr('day');",
        ]),
      );
      expect(
        plan.warnings.where(
          (w) => w.contains('starts_at') || w.contains('day'),
        ),
        isEmpty,
      );
      final synced = syncModelSource(
        source,
        model,
        columns,
        dialect: dialect,
      ).source!;
      // model:sync writes its regions only: the casts stay as written,
      // the ones it does not know included.
      expect(synced, contains(casts));
    }
  });

  // #1042: a model just created holds the DateTime it wrote, one read from
  // SQLite or MySQL the driver's text; getAttr gives both as a DateTime.
  group('the timestamps a model writes, without a cast,', () {
    ModelSource parse(String options) => ModelSource.parse(
      _ticket.replaceFirst(
        '    factory: Ticket.new,\n',
        '    factory: Ticket.new,\n    $options\n',
      ),
    )!;
    AccessorPlan plan(
      String options, {
      SqlDialect dialect = SqlDialect.sqlite,
      String type = 'TIMESTAMP',
    }) => planAccessors(parse(options), [
      for (final name in ['made_at', 'created_at', 'updated_at', 'deleted_at'])
        ColumnInfo(name: name, type: type, nullable: true),
    ], dialect: dialect);

    List<String> dates(AccessorPlan plan) => [
      for (final line in plan.lines)
        if (RegExp(r"^  DateTime\? get \w+ => getAttr\('(\w+)'\);$")
                .firstMatch(line)
            case final match?)
          match.group(1)!,
    ];

    test('are DateTime accessors and columns, without a hint', () {
      for (final (dialect, type) in [
        (SqlDialect.sqlite, 'TIMESTAMP'),
        (SqlDialect.mysql, 'timestamp'),
      ]) {
        final made = plan('softDeletes: true,', dialect: dialect, type: type);
        expect(dates(made), ['created_at', 'updated_at', 'deleted_at']);
        expect(
          made.lines,
          contains(
            "    createdAt: ModelColumn<Ticket, DateTime?>('created_at'),",
          ),
        );
        // A date the model does not write is the driver's text, as before.
        expect(
          made.lines,
          contains("  String? get madeAt => getAttr('made_at');"),
        );
        expect(made.warnings.where((w) => w.contains(_date)), [
          'Column [made_at]: $_date.',
        ]);
      }
    });

    test('are those its definition names', () {
      expect(dates(plan('')), ['created_at', 'updated_at']);
      expect(dates(plan('timestamps: false,')), isEmpty);
      // Not told from the source, or only named in a comment.
      expect(dates(plan('timestamps: _stamped,')), isEmpty);
      expect(dates(plan('// softDeletes: true, timestamps: false,')), [
        'created_at',
        'updated_at',
      ]);
      expect(dates(plan("createdAt: 'made_at',")), ['made_at', 'updated_at']);
      expect(
        dates(
          plan("softDeletes: true, timestamps: false, deletedAt: 'made_at',"),
        ),
        ['made_at'],
      );
    });

    test('keep the type of a column that holds no date text', () {
      final made = plan("dateFormat: 'U',", type: 'INTEGER');
      expect(
        made.lines,
        contains("  int? get createdAt => getAttr('created_at');"),
      );
    });
  });

  test('the enumeration of #351 gets a String accessor', () {
    const source = _ticket;
    // As MySqlSchemaGrammar.columnInfo reads information_schema.columns
    // for table.enumeration('kind', ['question', 'technical', 'integrity']).
    const columns = [
      ColumnInfo(
        name: 'id',
        type: 'bigint(20) unsigned',
        nullable: false,
        primary: true,
        autoIncrement: true,
      ),
      ColumnInfo(
        name: 'kind',
        type: "enum('question','technical','integrity')",
        nullable: false,
      ),
      ColumnInfo(
        name: 'flags',
        type: "set('print','point','maintenance')",
        nullable: true,
      ),
    ];
    for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
      final model = ModelSource.parse(source)!;
      final plan = planAccessors(model, columns, dialect: dialect);
      expect(
        plan.lines,
        containsAll([
          "    kind: ModelColumn<Ticket, String>('kind'),",
          "    flags: ModelColumn<Ticket, String?>('flags'),",
          "  int get id => getAttr('id');",
          "  String get kind => getAttr('kind');",
          "  set kind(String value) => setAttr('kind', value);",
          "  String? get flags => getAttr('flags');",
          "  set flags(String? value) => setAttr('flags', value);",
        ]),
      );
      // No hint of a cast: these are plain strings.
      expect(plan.warnings.where((w) => w.startsWith('Column [')), isEmpty);
      final synced = syncModelSource(
        source,
        model,
        columns,
        dialect: dialect,
        formatter: RegionFormatter(),
      ).source!;
      expect(synced, contains("String get kind => getAttr('kind');"));
      expect(synced, isNot(contains('int get kind')));
    }
  });

  // dartTypeFor types a column for the default dialect, SQLite, unless its
  // caller hands the dialect on: a `year` is a number and a `point` bytes
  // on MySQL only, and PostgreSQL alone hands over a bool.
  group('each caller types a column for its dialect', () {
    final model = ModelSource.parse(_ticket)!;
    const made = ColumnInfo(name: 'made', type: 'year', nullable: false);
    const shape = ColumnInfo(name: 'shape', type: 'point', nullable: true);
    const active = ColumnInfo(name: 'active', type: 'boolean', nullable: false);

    test('columnType', () {
      for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
        expect(columnType(model, made, dialect: dialect), 'int');
        expect(columnType(model, shape, dialect: dialect), 'List<int>?');
      }
      expect(columnType(model, made), 'String');
      expect(columnType(model, shape), 'int?');
      expect(columnType(model, active, dialect: SqlDialect.postgres), 'bool');
      expect(columnType(model, active), 'Object?');
    });

    test('planAccessors: the accessor, the cols entry and the hint', () {
      final mysql = planAccessors(model, const [
        made,
        shape,
      ], dialect: SqlDialect.mysql);
      expect(
        mysql.lines,
        containsAll([
          "    made: ModelColumn<Ticket, int>('made'),",
          "    shape: ModelColumn<Ticket, List<int>?>('shape'),",
          "  int get made => getAttr('made');",
          "  List<int>? get shape => getAttr('shape');",
        ]),
      );
      final sqlite = planAccessors(model, const [made, shape]);
      expect(
        sqlite.lines,
        containsAll([
          "    made: ModelColumn<Ticket, String>('made'),",
          "    shape: ModelColumn<Ticket, int?>('shape'),",
          "  String get made => getAttr('made');",
          "  int? get shape => getAttr('shape');",
        ]),
      );
      // The hint comes from a call of its own.
      const hint = 'Column [active]: add Cast.boolean for a bool accessor.';
      expect(planAccessors(model, const [active]).warnings, contains(hint));
      expect(
        planAccessors(model, const [
          active,
        ], dialect: SqlDialect.postgres).warnings,
        isNot(contains(hint)),
      );
    });

    test('typedIdRepresentation', () {
      const key = [
        ColumnInfo(name: 'id', type: 'year', nullable: false, primary: true),
      ];
      for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
        expect(
          typedIdRepresentation(model, key, dialect: dialect).representation,
          'int',
        );
      }
      expect(typedIdRepresentation(model, key).representation, 'String');
      const bytes = [
        ColumnInfo(name: 'id', type: 'point', nullable: false, primary: true),
      ];
      expect(
        typedIdRepresentation(model, bytes, dialect: SqlDialect.mysql).warning,
        contains('is a List<int>'),
      );
      expect(typedIdRepresentation(model, bytes).representation, 'int');
    });

    test('syncModelSource', () {
      String synced(SqlDialect? dialect) =>
          (dialect == null
                  ? syncModelSource(_ticket, model, const [
                      made,
                    ], formatter: RegionFormatter())
                  : syncModelSource(
                      _ticket,
                      model,
                      const [made],
                      dialect: dialect,
                      formatter: RegionFormatter(),
                    ))
              .source!;
      expect(synced(SqlDialect.mysql), contains('int get made =>'));
      expect(synced(null), contains('String get made =>'));
    });
  });
}
