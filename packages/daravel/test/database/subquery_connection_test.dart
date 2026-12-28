import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A model of the reports, which another server has.
final class Report extends Model {
  static final ModelDefinition<Report> definition = ModelDefinition<Report>(
    table: 'reports',
    factory: Report.new,
    connection: 'reporting',
    timestamps: false,
  );

  @override
  ModelDefinition<Report> get modelDefinition => definition;
}

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    timestamps: false,
    relations: {
      'reports': () =>
          HasMany<Report>(() => Report.definition, foreignKey: 'author_id'),
    },
  );

  @override
  ModelDefinition<Author> get modelDefinition => definition;
}

/// All of a query runs on its own connection, the subqueries too: one that was
/// made for another database would read tables of the same name there, or find
/// none.
void main() {
  /// The queries of `shop`, the default connection, and of the others.
  DatabaseManager managerOf(
    Map<String, ConnectionConfig> others, {
    String driver = 'mysql',
  }) => DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'shop',
      connections: {
        'shop': ConnectionConfig(
          driver: driver,
          host: '127.0.0.1',
          port: 3306,
          database: 'shop',
        ),
        ...others,
      },
    ),
  );

  const reporting = ConnectionConfig(
    driver: 'mysql',
    host: '127.0.0.1',
    port: 3306,
    database: 'reporting',
  );

  final Matcher isRefused = throwsA(
    isA<ArgumentError>().having(
      (e) => '$e',
      'message',
      allOf(contains('[reporting]'), contains('[shop]'), contains('reports')),
    ),
  );

  group('a subquery of another database is refused', () {
    late DatabaseManager db;
    setUp(() => db = managerOf({'reporting': reporting}));

    QueryBuilder orders() => db.table('orders');

    for (final (where, build)
        in <(String, void Function(QueryBuilder, Subquery))>[
          ('whereIn', (q, sub) => q.whereIn('id', sub)),
          ('whereNotIn', (q, sub) => q.whereNotIn('id', sub)),
          ('the value of a where', (q, sub) => q.where('id', '>', sub)),
          ('whereExists', (q, sub) => q.whereExists(sub)),
          ('whereNotExists', (q, sub) => q.whereNotExists(sub)),
          ('selectSub', (q, sub) => q.selectSub(sub, 'x')),
          ('fromSub', (q, sub) => q.fromSub(sub, 'x')),
          (
            'joinSub',
            (q, sub) => q.joinSub(sub, 'x', 'x.id', '=', 'orders.id'),
          ),
          ('union', (q, sub) => q.union(sub)),
          ('unionAll', (q, sub) => q.unionAll(sub)),
          (
            'a group within a group',
            (q, sub) => q.where(
              (QueryBuilder q) =>
                  q.orWhere((QueryBuilder q) => q.whereIn('id', sub)),
            ),
          ),
        ]) {
      test('in $where', () {
        for (final sub in <Subquery>[
          db.table('reports', connection: 'reporting').select(['id']),
          ModelQuery<Report>(Report.definition, db: db).select(['id']),
        ]) {
          final query = orders().where('paid', true).orderBy('id').limit(3);
          final before = query.toSql();
          expect(() => build(query, sub), isRefused, reason: '$sub');
          expect(query.toSql(), before, reason: 'it is left as it was');
        }
      });
    }

    test('in a query of a model, also one that asks for a relation', () {
      ModelQuery<Author> authors() =>
          ModelQuery<Author>(Author.definition, db: db);
      final reports = ModelQuery<Report>(Report.definition, db: db);
      expect(() => authors().whereIn('id', reports), isRefused);
      expect(() => authors().whereHas('reports'), isRefused);
      expect(() => authors().withCount(['reports']).toSql(), isRefused);
    });

    test('whichever of the two is the default one', () {
      expect(
        () => db
            .table('orders', connection: 'reporting')
            .whereIn('id', db.table('reports')),
        isRefused,
      );
    });

    test('and one of another manager', () {
      final other = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'reporting',
          connections: {'reporting': reporting},
        ),
      );
      expect(() => orders().whereIn('id', other.table('reports')), isRefused);

      // Whatever that manager calls it.
      final shop = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'shop',
          connections: {'shop': reporting},
        ),
      );
      expect(
        () => orders().whereIn('id', shop.table('reports')),
        throwsArgumentError,
      );
    });

    test('and the message says what to write instead', () {
      final reports = db.table('reports as r', connection: 'reporting');
      expect(
        () => orders().whereIn('id', reports),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            'A subquery on [reports] of connection [reporting] cannot be part '
                'of a query on connection [shop]: all of a query runs on one '
                'connection, and there [shop] would answer with tables of its '
                'own. Read the values first (final ids = await '
                "subquery.pluck('id')) and give those. Or name each table "
                'with its database (reporting.reports): both are on one '
                'server.',
          ),
        ),
      );
    });

    test('and which table still needs its database', () {
      // The table of a pivot may be in either: that is not for us to say.
      final tags = db
          .table('reporting.tags', connection: 'reporting')
          .join('reports', 'reports.id', '=', 'tags.id')
          .join('lines as l', 'l.id', '=', 'tags.id');
      expect(
        () => orders().whereIn('id', tags),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            endsWith(
              ' and give those. Or name [reports], [lines] with the database '
              'too: both connections are on one server.',
            ),
          ),
        ),
      );
    });

    test('and so is one whose connection has no settings', () {
      final reports = db.table('reports', connection: 'reprting');
      expect(
        () => orders().whereIn('id', reports),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            'Database connection [reprting] is not configured.',
          ),
        ),
      );
    });
  });

  group('a subquery is taken', () {
    void takes(
      DatabaseManager db,
      String? connection, {
      String table = 'reports',
    }) {
      final sub = db.table(table, connection: connection).select(['id']);
      expect(
        db.table('orders').whereIn('id', sub).toSql(),
        contains('SELECT'),
        reason: '$connection',
      );
    }

    test('of the default connection by its name', () {
      takes(managerOf(const {}), 'shop');
      final db = managerOf(const {});
      expect(
        db
            .table('orders', connection: 'shop')
            .whereIn('id', db.table('a'))
            .toSql(),
        contains('SELECT'),
      );
    });

    test('of a second connection to the same database', () {
      for (final host in ['127.0.0.1', 'localhost', null]) {
        takes(
          managerOf({
            'again': ConnectionConfig(
              driver: 'mariadb',
              host: host,
              database: 'shop',
              username: 'reader',
            ),
          }),
          'again',
        );
      }
    });

    test('whose table is named with its database, on the same server', () {
      final db = managerOf({'reporting': reporting});
      takes(db, 'reporting', table: 'reporting.reports');
      takes(db, 'reporting', table: 'reporting.reports as r');
      // So is every table within it.
      final reports = db.table('reporting.reports', connection: 'reporting');
      final lines = db.table('reporting.lines', connection: 'reporting');
      expect(
        db
            .table('orders')
            .whereIn(
              'id',
              reports
                  .join('reporting.authors as a', 'a.id', '=', 'reports.id')
                  .joinSub(lines, 'l', 'l.id', '=', 'reports.id')
                  .whereExists(lines),
            )
            .toSql(),
        contains('reporting'),
      );
    });

    test('of a second connection to the same SQLite file', () {
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'shop',
          connections: {
            'shop': const ConnectionConfig(
              driver: 'sqlite',
              database: 'database/app.sqlite',
            ),
            'again': ConnectionConfig(
              driver: 'sqlite',
              database: p.absolute('database', '.', 'app.sqlite'),
            ),
          },
        ),
      );
      takes(db, 'again');
    });

    test('of a schema of the same PostgreSQL database', () {
      ConnectionConfig of(String? path) => ConnectionConfig(
        driver: 'pgsql',
        host: 'localhost',
        port: 5432,
        database: 'shop',
        options: {'search_path': ?path},
      );
      DatabaseManager manager(String? path, String? otherPath) =>
          DatabaseManager(
            DatabaseConfig(
              defaultConnection: 'shop',
              connections: {'shop': of(path), 'reporting': of(otherPath)},
            ),
          );
      takes(manager('one', 'one'), 'reporting');
      // None is `"$user", public`, and few users have a schema of their own.
      const public = [null, '', 'public', r'"$user", public', r'$user,public'];
      for (final path in public) {
        for (final other in public) {
          takes(manager(path, other), 'reporting');
        }
      }
      // The schema of another tenant has tables of the same names.
      for (final (path, other) in [
        ('one', 'two'),
        (null, 'two'),
        ('public', 'two'),
        ('one,two', 'two'),
      ]) {
        final db = manager(path, other);
        takes(db, 'reporting', table: 'two.reports');
        expect(
          () => db
              .table('orders')
              .whereIn('id', db.table('reports', connection: 'reporting')),
          isRefused,
        );
      }
    });
  });

  group('a table without its database anywhere in it is refused', () {
    late DatabaseManager db;
    setUp(() => db = managerOf({'reporting': reporting}));

    QueryBuilder of(String table) => db.table(table, connection: 'reporting');

    for (final (where, build) in <(String, QueryBuilder Function())>[
      (
        'a join',
        () => of('reporting.a').join('reports', 'reports.id', '=', 'a.id'),
      ),
      (
        'a joined subquery',
        () =>
            of('reporting.a')
                .joinSub(of('reports'), 'reports', 'reports.id', '=', 'a.id'),
      ),
      (
        'the table itself',
        () => of('reporting.a').fromSub(of('reports'), 'reports'),
      ),
      (
        'a selected subquery',
        () => of('reporting.a').selectSub(of('reports'), 'reports'),
      ),
      (
        'a condition within a group',
        () => of('reporting.a').where(
          (QueryBuilder q) =>
              q.where('x', 1).orWhereIn('id', of('reports').select(['id'])),
        ),
      ),
      (
        'a condition with EXISTS',
        () => of('reporting.a').whereNotExists(of('reports')),
      ),
      (
        'the value of a condition',
        () => of('reporting.a').where('id', '>', of('reports').select(['id'])),
      ),
      ('a union', () => of('reporting.a').union(of('reports'))),
    ]) {
      test('in $where', () {
        expect(
          () => db.table('orders').whereIn('id', build()),
          isRefused,
          reason: where,
        );
      });
    }
  });

  group('and it is another database', () {
    void refuses(
      ConnectionConfig other, {
      String driver = 'mysql',
      String table = 'reports',
    }) {
      final db = managerOf({'reporting': other}, driver: driver);
      expect(
        () => db
            .table('orders')
            .whereIn('id', db.table(table, connection: 'reporting')),
        isRefused,
      );
    }

    test('on another server or port, whatever its name', () {
      for (final table in ['reports', 'shop.reports']) {
        refuses(
          const ConnectionConfig(
            driver: 'mysql',
            host: 'db2',
            database: 'shop',
          ),
          table: table,
        );
        refuses(
          const ConnectionConfig(driver: 'mysql', port: 3307, database: 'shop'),
          table: table,
        );
        refuses(
          const ConnectionConfig(
            driver: 'mysql',
            database: 'shop',
            options: {'unix_socket': '/run/other.sock'},
          ),
          table: table,
        );
        refuses(
          const ConnectionConfig(driver: 'pgsql', port: 3306, database: 'shop'),
          table: table,
        );
      }
    });

    test('in another SQLite file', () {
      final db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'shop',
          connections: {
            'shop': ConnectionConfig(driver: 'sqlite', database: 'a.sqlite'),
            'reporting': ConnectionConfig(
              driver: 'sqlite',
              database: 'b.sqlite',
            ),
          },
        ),
      );
      for (final table in ['reports', 'main.reports']) {
        expect(
          () => db
              .table('orders')
              .whereIn('id', db.table(table, connection: 'reporting')),
          isRefused,
        );
      }
    });

    test('in PostgreSQL, where the name before the table is a schema', () {
      refuses(
        const ConnectionConfig(
          driver: 'pgsql',
          host: '127.0.0.1',
          port: 3306,
          database: 'reporting',
        ),
        driver: 'pgsql',
        table: 'public.reports',
      );
    });

    test('and each :memory: is one of its own', () {
      final db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'shop',
          connections: {
            'shop': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
            'reporting': ConnectionConfig(
              driver: 'sqlite',
              database: ':memory:',
            ),
          },
        ),
      );
      expect(
        () => db
            .table('orders')
            .whereIn('id', db.table('reports', connection: 'reporting')),
        isRefused,
      );
    });
  });
}
