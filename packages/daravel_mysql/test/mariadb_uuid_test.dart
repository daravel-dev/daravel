@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

final class Doc extends Model {
  static final ModelDefinition<Doc> definition = ModelDefinition<Doc>(
    table: 'mu_docs',
    factory: Doc.new,
    keyType: KeyType.uuid,
    timestamps: false,
    guarded: const [],
    relations: {
      'pages': () => HasMany<Page>(() => Page.definition, foreignKey: 'doc_id'),
    },
  );
  @override
  ModelDefinition<Doc> get modelDefinition => definition;
}

final class Page extends Model {
  static final ModelDefinition<Page> definition = ModelDefinition<Page>(
    table: 'mu_pages',
    factory: Page.new,
    timestamps: false,
    guarded: const [],
  );
  @override
  ModelDefinition<Page> get modelDefinition => definition;
}

/// `uuid()` makes a `UUID` column with the `mariadb` driver on MariaDB 10.7
/// or newer, as Laravel's `MariaDbGrammar` does, and models read and write
/// it as text. The `mysql` driver keeps `CHAR(36)`, on MariaDB too. On
/// MariaDB when `DARAVEL_TEST_MYSQL` is set to one, e.g.
/// `DARAVEL_TEST_MYSQL=mysql://daravel:secret@127.0.0.1:3306/daravel_test`.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];

  DatabaseManager open(String driver) {
    final uri = Uri.parse(url!);
    final userInfo = uri.userInfo.split(':');
    final db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(
            driver: driver,
            database: uri.path.replaceFirst('/', ''),
            host: uri.host,
            port: uri.hasPort ? uri.port : 3306,
            username: userInfo.first,
            password: userInfo.length > 1
                ? Uri.decodeComponent(userInfo[1])
                : null,
            options: const {'pool': 2},
          ),
        },
      ),
      drivers: const {
        'mysql': MySqlDriver.fromConfig,
        'mariadb': MySqlDriver.fromConfig,
      },
    );
    addTearDown(db.closeAll);
    return db;
  }

  Future<SchemaBuilder> tables(DatabaseManager db) async {
    final schema = SchemaBuilder(await db.executor());
    Future<void> drop() async {
      await schema.dropIfExists('mu_pages');
      await schema.dropIfExists('mu_docs');
    }

    await drop();
    addTearDown(drop);
    await schema.create('mu_docs', (t) {
      t.uuid('id').primary();
      t.string('name');
    });
    await schema.create('mu_pages', (t) {
      t.id();
      t.foreignUuid('doc_id').constrained('mu_docs').cascadeOnDelete();
    });
    return schema;
  }

  Future<String> typeOf(DatabaseManager db, String table, String column) async {
    final rows = await db.select(
      'SELECT column_type AS type FROM information_schema.columns '
      'WHERE table_schema = DATABASE() AND table_name = ? AND column_name = ?',
      [table, column],
    );
    return '${rows.single['type']}';
  }

  Future<bool> isMariaDb(DatabaseManager db) async =>
      '${(await db.select('SELECT VERSION() AS v')).single['v']}'
          .toLowerCase()
          .contains('mariadb');

  group(
    'uuid() on MariaDB',
    skip: url == null || url.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false,
    () {
      test('is its UUID type with the mariadb driver, read as text', () async {
        final db = open('mariadb');
        if (!await isMariaDb(db)) {
          markTestSkipped('MariaDB only');
          return;
        }
        await tables(db);
        expect(await typeOf(db, 'mu_docs', 'id'), 'uuid');
        expect(await typeOf(db, 'mu_pages', 'doc_id'), 'uuid');

        final doc = await Doc.definition.query(db: db).create({'name': 'a'});
        final id = doc.getAttr<Object?>('id');
        expect(id, isA<String>().having(Str.isUuid, 'a UUID', isTrue));
        await Page.definition.query(db: db).create({'doc_id': id});
        final docs = Doc.definition.query(db: db).with_(['pages']);
        final found = (await docs.find(id!))!;
        expect(found.getAttr<Object?>('id'), id);
        expect(found.toJson()['pages'], [
          {'id': 1, 'doc_id': id},
        ]);
        // Read without bindings the row comes in the text protocol.
        expect(await db.table('mu_docs').pluck('id'), [id]);
        // The path of route model binding for an address that is no UUID.
        for (final other in ['abc', '1', '', '${id}0']) {
          expect(await docs.find(other), isNull, reason: other);
          expect(
            await db.table('mu_docs').where('id', other).delete(),
            0,
            reason: other,
          );
        }
      });

      test('is CHAR(36) with the mysql driver', () async {
        final db = open('mysql');
        await tables(db);
        expect(await typeOf(db, 'mu_docs', 'id'), 'char(36)');
        expect(await typeOf(db, 'mu_pages', 'doc_id'), 'char(36)');
      });
    },
  );
}
