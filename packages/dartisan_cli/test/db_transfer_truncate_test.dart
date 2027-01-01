import 'dart:io';

import 'package:args/command_runner.dart' show UsageException;
import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/db_transfer.dart' show isOneDatabase;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// What `--truncate` takes with it, and which two connections are one
/// database.
final class CreateUsersAndPosts extends Migration {
  const CreateUsersAndPosts();
  @override
  String get name => '2026_12_30_000000_create_trunc_tables';
  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('trunc_users', (t) {
      t.id();
      t.string('name');
    });
    await schema.create('trunc_posts', (t) {
      t.id();
      t.foreignId('user_id').constrained('trunc_users').cascadeOnDelete();
      t.string('title');
    });
    await schema.create('trunc_notes', (t) {
      t.id();
      final author = t.foreignId('author_id');
      author.nullable();
      author.constrained('trunc_users').nullOnDelete();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in ['trunc_notes', 'trunc_posts', 'trunc_users']) {
      await schema.dropIfExists(table);
    }
  }
}

const List<Migration> migrations = [CreateUsersAndPosts()];

DatabaseManager manager(ConnectionConfig connection) => DatabaseManager(
  DatabaseConfig(defaultConnection: 'main', connections: {'main': connection}),
);

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_trunc_'));
  tearDown(() => dir.deleteSync(recursive: true));

  ConnectionConfig file(String name) =>
      ConnectionConfig(driver: 'sqlite', database: p.join(dir.path, name));

  Future<DatabaseManager> filled(ConnectionConfig config, String name) async {
    final db = manager(config);
    addTearDown(db.closeAll);
    await Migrator(db, migrations).run();
    await db.table('trunc_users').insert({'id': 1, 'name': name});
    return db;
  }

  Future<void> onlyUsers(ConnectionConfig config) async {
    final source = await filled(file('source.sqlite'), 'new');
    final target = await filled(config, 'old');
    await target.table('trunc_posts').insert({
      'id': 7,
      'user_id': 1,
      'title': 'written in the target',
    });
    DatabaseTransfer transfer(Set<String>? tables) => DatabaseTransfer(
      source: source,
      target: target,
      migrations: migrations,
      truncate: true,
      tables: tables,
    );
    await expectLater(
      transfer({'trunc_users'}).run(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('trunc_posts'), isNot(contains('trunc_notes'))),
        ),
      ),
    );
    expect(await target.table('trunc_posts').count(), 1);
    expect(await target.table('trunc_users').value<Object?>('name'), 'old');

    // A reference that a delete would empty is lost as well.
    await target.table('trunc_posts').delete();
    await target.table('trunc_notes').insert({'id': 1, 'author_id': 1});
    await expectLater(
      transfer({'trunc_users'}).run(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('trunc_notes'),
        ),
      ),
    );
    expect(await target.table('trunc_notes').value<Object?>('author_id'), 1);

    // Rows that refer to nothing lose nothing.
    await target.table('trunc_notes').update({'author_id': null});
    await transfer({'trunc_users'}).run();
    expect(await target.table('trunc_users').value<Object?>('name'), 'new');

    // Copied themselves, they are replaced, as --truncate says.
    await target.table('trunc_posts').insert({
      'id': 7,
      'user_id': 1,
      'title': 'written in the target',
    });
    await transfer(null).run();
    expect(await target.table('trunc_posts').count(), 0);
  }

  /// Somebody writes a post into [config] after all that the transfer asks
  /// beforehand, when its transaction begins.
  Future<void> writtenMeanwhile(ConnectionConfig config) async {
    final source = await filled(file('source.sqlite'), 'new');
    final target = await filled(config, 'old');
    final other = manager(config);
    addTearDown(other.closeAll);
    final transfer = DatabaseTransfer(
      source: source,
      target: target,
      migrations: migrations,
      migrate: false,
      truncate: true,
      tables: {'trunc_users'},
    );
    var asked = 0;
    final count = target.obstruct((_, {required holdsConnection}) async {
      asked += holdsConnection ? 0 : 1;
    });
    await transfer.run();
    count();
    final beginning = asked;
    asked = 0;
    target.obstruct((_, {required holdsConnection}) async {
      if (!holdsConnection && ++asked == beginning) {
        await other.table('trunc_posts').insert({
          'id': 7,
          'user_id': 1,
          'title': 'written meanwhile',
        });
      }
    });
    await expectLater(
      transfer.run(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('trunc_posts'),
        ),
      ),
    );
    expect(await other.table('trunc_posts').count(), 1);
  }

  group('--truncate with some tables refuses to empty the others', () {
    test('SQLite, a row written at the last moment', () async {
      await writtenMeanwhile(file('target.sqlite'));
    });

    test('SQLite', () => onlyUsers(file('target.sqlite')));

    final pg = Platform.environment['DARAVEL_TEST_PG'];
    final skip = pg == null ? 'Set DARAVEL_TEST_PG to run.' : null;
    for (final (what, body) in [
      ('PostgreSQL', onlyUsers),
      ('PostgreSQL, a row written at the last moment', writtenMeanwhile),
    ]) {
      test(what, () async {
        final config = ConnectionConfig.fromUrl(pg!);
        final db = manager(config);
        addTearDown(() async {
          // Its own batch only: other suites have rows in this database.
          await Migrator(db, migrations).rollback();
          await db.closeAll();
        });
        await body(config);
      }, skip: skip);
    }

    test('PostgreSQL, a key on one partition of the table', () async {
      final target = manager(ConnectionConfig.fromUrl(pg!));
      Future<void> drop() async {
        await target.statement('DROP TABLE IF EXISTS trunc_shipments');
        await target.statement('DROP TABLE IF EXISTS trunc_orders');
      }

      addTearDown(() async {
        await drop();
        await target.closeAll();
      });
      await drop();
      for (final sql in [
        'CREATE TABLE trunc_orders (id integer PRIMARY KEY) '
            'PARTITION BY RANGE (id)',
        'CREATE TABLE trunc_orders_low PARTITION OF trunc_orders '
            'FOR VALUES FROM (0) TO (100)',
        'CREATE TABLE trunc_shipments (id integer PRIMARY KEY, order_id '
            'integer REFERENCES trunc_orders_low (id) ON DELETE CASCADE)',
        'INSERT INTO trunc_orders VALUES (1)',
        'INSERT INTO trunc_shipments VALUES (1, 1)',
      ]) {
        await target.statement(sql);
      }
      final source = manager(file('orders.sqlite'));
      addTearDown(source.closeAll);
      await source.statement(
        'CREATE TABLE trunc_orders (id INTEGER PRIMARY KEY)',
      );
      await expectLater(
        DatabaseTransfer(
          source: source,
          target: target,
          migrations: const [],
          migrate: false,
          truncate: true,
        ).run(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('trunc_shipments'),
          ),
        ),
      );
      expect(await target.table('trunc_shipments').count(), 1);
    }, skip: skip);
  });

  group('the command', () {
    late File app;
    setUp(() async {
      app = File(p.join(dir.path, 'app.sqlite'));
      final db = manager(file('app.sqlite'));
      await Migrator(db, migrations).run();
      await db.table('trunc_users').insert({'id': 1, 'name': 'Teo'});
      await db.table('trunc_posts').insert({
        'id': 1,
        'user_id': 1,
        'title': 'kept',
      });
      await db.closeAll();
    });

    Future<int?> transfer(String to, [List<String> more = const []]) =>
        DartisanRunner(
          () => Application.configure(basePath: dir.path)
              .withEnv({
                'APP_ENV': 'local',
                'DB_CONNECTION': 'sqlite',
                'DB_DATABASE': app.path,
              })
              .withMigrations(migrations)
              .create(),
        ).run(['db:transfer', '--from=sqlite', '--to=$to', ...more]);

    Future<int> posts() async {
      final db = manager(file('app.sqlite'));
      try {
        return await db.table('trunc_posts').count();
      } finally {
        await db.closeAll();
      }
    }

    test('knows its own database by another path', () async {
      Directory(p.join(dir.path, 'sub')).createSync();
      final code = await transfer('sqlite:${dir.path}/sub/../app.sqlite', [
        '--truncate',
        '--tables=trunc_users',
      ]);
      expect(code, 64);
      expect(await posts(), 1);
    });

    test('a source file that is not there is no empty source', () async {
      final typo = File(p.join(dir.path, 'typo.sqlite'));
      for (final more in const [
        <String>[],
        ['--dry-run'],
      ]) {
        final code =
            await DartisanRunner(
              () => Application.configure(basePath: dir.path)
                  .withEnv({
                    'APP_ENV': 'local',
                    'DB_CONNECTION': 'sqlite',
                    'DB_DATABASE': app.path,
                  })
                  .withMigrations(migrations)
                  .create(),
            ).run([
              'db:transfer',
              '--from=sqlite:${typo.path}',
              '--to=sqlite',
              ...more,
            ]);
        expect(code, 1);
        expect(typo.existsSync(), isFalse);
      }
    });

    test('and through a link', () async {
      final link = Link(p.join(dir.path, 'link.sqlite'));
      try {
        link.createSync(app.path);
      } on FileSystemException {
        markTestSkipped('This account may not create links.');
        return;
      }
      expect(await transfer('sqlite:${link.path}', ['--truncate']), 64);
    });

    for (final chunk in ['0', '-5', 'many']) {
      test('--chunk=$chunk is refused before anything is touched', () async {
        final target = File(p.join(dir.path, 'new.sqlite'));
        await expectLater(
          transfer('sqlite:${target.path}', ['--chunk=$chunk']),
          throwsA(isA<UsageException>()),
        );
        expect(target.existsSync(), isFalse);
      });
    }
  });

  test('one server by two names is one database', () {
    ConnectionConfig of(
      String driver, {
      String? host = 'localhost',
      int? port,
      String database = 'app',
      Map<String, Object?> options = const {},
    }) => ConnectionConfig(
      driver: driver,
      host: host,
      port: port,
      database: database,
      options: options,
    );
    final pg = of('pgsql');
    expect(
      isOneDatabase(pg, of('pgsql', host: '127.0.0.1', port: 5432)),
      isTrue,
    );
    expect(isOneDatabase(pg, of('pgsql', port: 5433)), isFalse);
    expect(isOneDatabase(pg, of('pgsql', database: 'other')), isFalse);
    expect(isOneDatabase(pg, of('pgsql', host: 'db.internal')), isFalse);
    expect(isOneDatabase(of('mysql'), of('mariadb', port: 3306)), isTrue);
    expect(isOneDatabase(of('mysql'), pg), isFalse);
    ConnectionConfig socket(String path) =>
        of('mysql', options: {'unix_socket': path});
    expect(isOneDatabase(socket('/a'), socket('/a')), isTrue);
    expect(isOneDatabase(socket('/a'), socket('/b')), isFalse);
  });
}
