import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

void main() => forEachDatabase(rawSelectNameTests);

/// A raw select may give its column a name that no reading of the text finds.
/// `daravel_mysql/test/orm_matrix_test.dart` runs these on MySQL and MariaDB.
void rawSelectNameTests(DatabaseOpener open) {
  late DatabaseManager db;
  late Future<void> Function() release;

  setUp(() async {
    db = open();
    release = await holdTables(db, ['shown_posts', 'shown_users']);
    await _drop(db);
    await db.statement(
      'create table shown_users '
      '(id integer primary key, name varchar(20), nick varchar(20))',
    );
    await db.statement(
      'create table shown_posts '
      '(id integer primary key, user_id int, name varchar(20))',
    );
    await db.table('shown_users').insert({
      'id': 1,
      'name': 'Ana',
      'nick': 'Annie',
    });
    await db.table('shown_posts').insert({
      'id': 9,
      'user_id': 1,
      'name': 'Post',
    });
  });
  tearDown(() async {
    await _drop(db);
    await release();
    await db.closeAll();
  });

  QueryBuilder users() => db
      .table('shown_users')
      .join('shown_posts', 'shown_posts.user_id', '=', 'shown_users.id');

  test('a name that is not known for certain hides the column', () async {
    final raw = [
      'nick AS name',
      'nick "name"',
      'shown_posts.name',
      '(1) as a, shown_posts.name as b, shown_posts.name',
      ...switch (db.dialectOf()) {
        SqlDialect.sqlite => const [
          "nick AS 'name'",
          "nick 'name'",
          'nick AS[name]',
          'nick AS"name"',
          'shown_posts.NAME',
          'shown_posts . name',
          'main.shown_posts.name',
          "[it's] AS a, nick AS name, 'x' AS b",
        ],
        SqlDialect.postgres => const [
          '(shown_posts.name)',
          'shown_posts.name::text',
          'shown_posts.name::character varying',
          'shown_posts.name collate "C"',
          'cast(shown_posts.name as text)',
          "'x'::name",
          '(select p.name from shown_posts p)',
          '(shown_posts).*',
          r"E'\'' as a, nick as name, 1 as b",
          r"$$'$$ as a, nick as name, 'x' as b",
        ],
        _ => const [
          "nick AS 'name'",
          "nick 'name'",
          "'name'",
          '"name"',
          '1--1 as a, nick as name, 2 as b',
          '/*! nick as name, */ 1 as b',
        ],
      },
    ];
    for (var sql in raw) {
      if (sql.contains('[it')) {
        // A name in brackets may hold a quote.
        await db.statement('alter table shown_posts add column "it\'s" int');
      }
      final query = users().select(['shown_users.*']).selectRaw(sql);
      final row = (await query.get()).single;
      expect(row['name'], isNot('Ana'), reason: '$sql gives the name too');
      expect(query.showsColumn('shown_users.name'), isFalse, reason: sql);
      expect(await query.value<String>('shown_users.name'), 'Ana', reason: sql);
      expect(await query.pluck('shown_users.name'), ['Ana'], reason: sql);
    }
  });

  test('so does the number of a row of SQLite, which has the name of the '
      'key', () async {
    if (db.dialectOf() != SqlDialect.sqlite) {
      return;
    }
    for (final name in ['rowid', 'oid', '_ROWID_']) {
      for (final column in [
        'shown_posts.$name',
        RawExpression('shown_posts.$name'),
      ]) {
        final query = users().select(['shown_users.*', column]);
        expect((await query.get()).single['id'], 9, reason: '$column');
        expect(await query.value<int>('shown_users.id'), 1, reason: '$column');
      }
    }
  });

  test('a name that is known leaves the column as it is', () async {
    final asked = <String>[];
    db.listen((event) => asked.add(event.sql));
    for (final sql in [
      'nick',
      'nick AS other',
      'count(*) over () as n, shown_posts.id as post /* name */',
      "'a, name' as text",
    ]) {
      final query = users()
          .select(['shown_users.*', 'shown_posts.name as title'])
          .selectRaw(sql);
      expect(query.showsColumn('shown_users.name'), isTrue, reason: sql);
      expect(await query.value<String>('shown_users.name'), 'Ana', reason: sql);
      expect(asked.removeLast(), contains('.*'), reason: sql);
    }
    expect(asked, isEmpty);
  });

  test('an alias that a later selection has too is no name of one '
      'column', () async {
    for (final later in <Object>[
      'shown_users.nick as login',
      const RawExpression('nick as login'),
      const RawExpression('upper(nick) "login"'),
    ]) {
      final query = users().select(['shown_users.name as login', later]);
      expect(await query.pluck('shown_users.name as login'), ['Ana']);
      expect(await query.value<String>('shown_users.name as login'), 'Ana');
      expect(await query.pluck('shown_users.id', 'shown_users.name as login'), {
        'Ana': 1,
      });
    }
    final query = db
        .table('shown_users')
        .select([
          'shown_users.nick as login',
          'shown_users.name as login',
          const RawExpression('count(*) as n'),
        ])
        .groupBy(['shown_users.nick', 'shown_users.name']);
    expect(await query.pluck('n', 'shown_users.name as login'), {'Ana': 1});
  });
}

Future<void> _drop(DatabaseManager db) async {
  for (final table in ['shown_posts', 'shown_users']) {
    await db.statement('drop table if exists $table');
  }
}
