@Tags(['security'])
library;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Global scopes, named global scopes, the soft delete constraint, local
/// scopes and the constraints of `whereHas` / `withCount` are each added as
/// Laravel's `Builder::callScope` adds them: the conditions that were there
/// before and the ones the scope added are each wrapped in parentheses when
/// they hold an `OR`, so a scope constrains every branch of the query. The
/// expected SQL follows Laravel 12/13's `applyScopes`, `callScope` and
/// `groupWhereSliceForScope`; the expected rows are the ones that SQL
/// returns.
void main() {
  late DatabaseManager db;
  ModelQuery<Note> notes() => Note.definition.query(db: db);
  ModelQuery<Author> authors() => Author.definition.query(db: db);

  setUp(() async => db = await _database());
  tearDown(() => db.closeAll());

  group('reads', () {
    test(
      'where + orWhere stays inside the global scope and soft deletes',
      () async {
        final q = notes()
            .where('title', 'like', 'made%')
            .orWhere('title', 'like', 'other%');
        expect(
          q.toSql(),
          'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "title" LIKE ?) '
          'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
        );
        expect(_titles(await q.get()), ['made-t1', 'other-t1']);
      },
    );

    test('orWhereIn', () async {
      final q = notes().where('title', 'like', 'made%');
      q.builder.orWhereIn('id', [5, 6]);
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "id" IN (?, ?)) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'other-t1']);
    });

    test('orWhereNull', () async {
      final q = notes().where('title', 'like', 'made%');
      q.builder.orWhereNull('kind');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "kind" IS NULL) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'other-t1']);
    });

    test('orWhereNull on the model query (#542)', () async {
      final q = notes().where('title', 'like', 'made%').orWhereNull('kind');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "kind" IS NULL) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'other-t1']);
    });

    test('orWhereNotNull on the model query (#542)', () async {
      final q = notes().where('title', 'like', 'other%').orWhereNotNull('kind');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "kind" IS NOT NULL) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'other-t1', 'pub-t1']);
    });

    test('a nested group followed by orWhere', () async {
      final q = notes()
          .where((QueryBuilder g) {
            g
              ..where('title', 'like', 'made%')
              ..orWhere('title', 'like', 'pub%');
          })
          .orWhere('id', 6);
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE (("title" LIKE ? OR "title" LIKE ?) '
        'OR "id" = ?) AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'pub-t1']);
    });

    test('a nested group alone gets no second pair of parentheses', () async {
      final q = notes().where((QueryBuilder g) {
        g
          ..where('title', 'like', 'made%')
          ..orWhere('title', 'like', 'pub%');
      });
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "title" LIKE ?) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'pub-t1']);
    });

    test('a named global scope', () async {
      final q = NamedNote.definition
          .query(db: db)
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "title" LIKE ?) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'other-t1']);
    });

    test('soft deletes without a global scope', () async {
      final q = SoftNote.definition
          .query(db: db)
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'zzz%');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "title" LIKE ?) '
        'AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'made-t2']);
    });

    test('count', () async {
      final n = await notes()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%')
          .count();
      expect(n, 2);
    });

    test('paginate', () async {
      final page = await notes()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%')
          .paginate(perPage: 10, page: 1);
      expect(page.total, 2);
      expect(_titles(page.items), ['made-t1', 'other-t1']);
    });

    test('first', () async {
      final m = await notes()
          .where('title', 'made-t2')
          .orWhere('title', 'zzz')
          .orderBy('id')
          .first();
      expect(m, isNull);
    });

    test('whereHas groups its constraint after the correlation', () async {
      final q = authors().whereHas('notes', (q) {
        q.where('title', 'made-t2').orWhere('title', 'other-t1');
      });
      expect(
        q.toSql(),
        'SELECT * FROM "authors" WHERE EXISTS (SELECT * FROM "notes" WHERE '
        '"notes"."author_id" = "authors"."id" AND ("title" = ? OR "title" = ?) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL)',
      );
      expect(_titles(await q.get()), ['author2']);
    });

    test('whereHas without an OR keeps a flat condition list', () async {
      final q = authors().whereHas('notes', (q) {
        q.where('title', 'made-t2');
      });
      expect(
        q.toSql(),
        'SELECT * FROM "authors" WHERE EXISTS (SELECT * FROM "notes" WHERE '
        '"notes"."author_id" = "authors"."id" AND "title" = ? '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL)',
      );
      expect(_titles(await q.get()), isEmpty);
    });

    test('whereHas keeps the correlation for every OR branch', () async {
      final q = authors().whereKey(3).whereHas('notes', (q) {
        q.where('title', 'zzz').orWhere('title', 'pub-t1');
      });
      expect(_titles(await q.get()), isEmpty);
    });

    test('whereHas keeps the correlation on a model without scopes', () async {
      final q = authors().whereKey(3).whereHas('plainNotes', (q) {
        q.where('title', 'zzz').orWhere('title', 'pub-t1');
      });
      expect(
        q.toSql(),
        'SELECT * FROM "authors" WHERE "authors"."id" = ? AND EXISTS (SELECT * '
        'FROM "notes" WHERE "notes"."author_id" = "authors"."id" AND '
        '("title" = ? OR "title" = ?))',
      );
      expect(_titles(await q.get()), isEmpty);
    });

    test('an eager load constraint with an OR stays inside the scopes', () async {
      final log = <String>[];
      final stop = db.listen((e) => log.add(e.sql));
      addTearDown(stop);
      final loaded = await authors().whereKey(1).with_({
        'notes': (ModelQuery<Model> q) {
          q.where('title', 'like', 'made%').orWhere('title', 'zzz');
        },
      }).get();
      expect(_titles(loaded.single.related<ModelCollection<Note>>('notes')), [
        'made-t1',
      ]);
      expect(
        log.last,
        'SELECT * FROM "notes" WHERE "author_id" IN (?) AND ("title" LIKE ? '
        'OR "title" = ?) AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
    });

    test('an eager load without a constraint', () async {
      final loaded = await authors().whereKey(1).with_('notes').get();
      expect(_titles(loaded.single.related<ModelCollection<Note>>('notes')), [
        'made-t1',
      ]);
    });

    test('withCount groups its constraint', () async {
      final q = authors()
          .withCount({
            'notes': (ModelQuery<Model> q) {
              q.where('title', 'like', 'made%').orWhere('title', 'zzz');
            },
          })
          .orderBy('id');
      expect(
        q.toSql(),
        'SELECT "authors".*, (SELECT COUNT(*) FROM "notes" WHERE '
        '"notes"."author_id" = "authors"."id" AND ("title" LIKE ? OR '
        '"title" = ?) AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL) '
        'AS "notes_count" FROM "authors" ORDER BY "id" ASC',
      );
      final rows = await q.get();
      expect(
        [
          for (final a in rows)
            '${a.attributes['name']}=${a.attributes['notes_count']}',
        ],
        ['author1=1', 'author2=0', 'author3=0'],
      );
    });

    test('relatedQuery + orWhere stays inside the scopes', () async {
      final author = await authors().whereKey(1).first();
      final q = author!
          .relatedQuery<Note>('notes')
          .where('title', 'made-t2')
          .orWhere('title', 'zzz');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("author_id" = ? AND "title" = ? OR '
        '"title" = ?) AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), isEmpty);
    });

    test('a global scope holding its own OR is grouped', () async {
      final q = VisibleNote.definition.query(db: db).where('author_id', 1);
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "author_id" = ? AND ("tenant_id" = ? OR '
        '"kind" = ?) AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1']);
    });

    test('a local scope holding an OR is grouped', () async {
      final q = notes().where('author_id', 1).scope('search', ['made%']);
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "author_id" = ? AND ("title" LIKE ? OR '
        '"kind" = ?) AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1']);
    });

    test(
      'a query run once and extended gives the SQL of a fresh one',
      () async {
        final q = notes().where('title', 'like', 'made%');
        expect(await q.count(), 1);
        q.orWhere('title', 'like', 'other%');
        final fresh = notes()
            .where('title', 'like', 'made%')
            .orWhere('title', 'like', 'other%');
        expect(q.toSql(), fresh.toSql());
        expect(_titles(await q.get()), ['made-t1', 'other-t1']);
      },
    );

    test('withTrashed', () async {
      final q = notes()
          .withTrashed()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "title" LIKE ?) '
        'AND "tenant_id" = ?',
      );
      expect(_titles(await q.get()), ['made-t1', 'made-t1-del', 'other-t1']);
    });

    test('onlyTrashed', () async {
      final q = notes()
          .onlyTrashed()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "title" LIKE ?) '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NOT NULL',
      );
      expect(_titles(await q.get()), ['made-t1-del']);
    });

    test('chunkById, lazy and cursorPaginate on a scoped model', () async {
      ModelQuery<Note> q() =>
          notes().where('title', 'like', 'made%').orWhere('kind', 'public');
      final chunked = <String>[];
      var chunks = 0;
      await q().chunkById(1, (models) {
        chunked.addAll(_titles(models));
        return ++chunks < 20;
      });
      expect(chunked..sort(), ['made-t1', 'pub-t1']);
      expect(_titles(await q().lazy(1).toList()), ['made-t1', 'pub-t1']);
      final walked = <String>[];
      Cursor? cursor;
      for (var page = 0; page < 20; page++) {
        final result = await q()
            .orderBy('id')
            .cursorPaginate(perPage: 1, cursor: cursor, path: '/');
        walked.addAll(_titles(result.items));
        cursor = result.nextCursor;
        if (cursor == null) {
          break;
        }
      }
      expect(walked..sort(), ['made-t1', 'pub-t1']);
    });
  });

  group('writes', () {
    ModelQuery<Note> matching() =>
        notes().where('title', 'like', 'made%').orWhere('title', 'other-t1');

    test('mass update', () async {
      final changed = await _changedIds(
        db,
        () => matching().update({'kind': 'UPD'}),
      );
      expect(changed, [1, 5]);
    });

    test('mass soft delete', () async {
      final changed = await _changedIds(db, () => matching().delete());
      expect(changed, [1, 5]);
    });

    test('forceDelete keeps the global scope', () async {
      final log = <String>[];
      final stop = db.listen((e) => log.add(e.sql));
      final changed = await _changedIds(db, () => matching().forceDelete());
      stop();
      expect(changed, [1, 3, 5]);
      expect(
        log.where((sql) => sql.startsWith('DELETE')).single,
        'DELETE FROM "notes" WHERE ("title" LIKE ? OR "title" = ?) '
        'AND "tenant_id" = ?',
      );
    });

    test('restore', () async {
      final changed = await _changedIds(db, () => matching().restore());
      expect(changed, [3]);
    });

    test('increment', () async {
      final changed = await _changedIds(
        db,
        () => matching().increment('author_id', 10),
      );
      expect(changed, [1, 5]);
    });

    test('decrement', () async {
      final changed = await _changedIds(
        db,
        () => matching().decrement('author_id', 10),
      );
      expect(changed, [1, 5]);
    });

    test('forceDelete and restore leave the query as it was', () async {
      final q = matching();
      final before = q.toSql();
      await q.restore();
      expect(q.toSql(), before);
      await q.forceDelete();
      expect(q.toSql(), before);
    });
  });

  group('grouping rules', () {
    test(
      'the group of a slice starting with whereNot is not negated',
      () async {
        final q = notes()
            .tap(
              (q) =>
                  q.builder.whereNot((QueryBuilder n) => n.where('kind', 'k')),
            )
            .orWhere('title', 'pub-t2');
        expect(
          q.toSql(),
          'SELECT * FROM "notes" WHERE (NOT ("kind" = ?) OR "title" = ?) '
          'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
        );
        expect(_titles(await q.get()), ['pub-t1']);
      },
    );

    test('a slice without an OR is not wrapped', () {
      final q = notes().where('author_id', 1).where('kind', 'k');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "author_id" = ? AND "kind" = ? '
        'AND "tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
    });

    test('running a query does not change it', () async {
      final q = notes()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%');
      final wheres = q.builder.ast.wheres.length;
      final sql = q.toSql();
      await q.get();
      await q.count();
      await q.paginate(perPage: 5, page: 1);
      expect(q.builder.ast.wheres.length, wheres);
      expect(q.toSql(), sql);
    });

    test('onlyTrashed gives the same SQL whatever the call order', () async {
      final early = notes()
          .onlyTrashed()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%');
      final late = notes()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%')
          .onlyTrashed();
      expect(early.toSql(), late.toSql());
      expect(_titles(await early.get()), ['made-t1-del']);
      expect(_titles(await late.get()), ['made-t1-del']);
    });

    test('withoutGlobalScopes leaves the conditions as written', () {
      final q = notes()
          .withoutGlobalScopes()
          .where('title', 'like', 'made%')
          .orWhere('title', 'like', 'other%');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "title" LIKE ? OR "title" LIKE ?',
      );
    });

    test(
      'withoutGlobalScope drops one named scope, soft deletes stay',
      () async {
        final q = NamedNote.definition
            .query(db: db)
            .withoutGlobalScope('tenant')
            .where('title', 'like', 'made%')
            .orWhere('title', 'like', 'other%');
        expect(
          q.toSql(),
          'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "title" LIKE ?) '
          'AND "notes"."deleted_at" IS NULL',
        );
        expect(_titles(await q.get()), [
          'made-t1',
          'made-t2',
          'other-t1',
          'other-t2',
        ]);
      },
    );
  });

  group('relations', () {
    test('nested whereHas groups the constraint of the last level', () async {
      final q = authors().whereHas('notes.author', (q) {
        q.where('name', 'zzz').orWhere('name', 'author2');
      });
      expect(_titles(await q.get()), ['author2']);
    });

    test('orWhereHas and whereDoesntHave group their constraints', () async {
      final has = authors().whereKey(3).orWhereHas('notes', (q) {
        q.where('title', 'zzz').orWhere('title', 'pub-t1');
      });
      expect(_titles(await has.get()), ['author2', 'author3']);
      final doesnt = authors().whereDoesntHave('notes', (q) {
        q.where('title', 'zzz').orWhere('title', 'pub-t1');
      });
      expect(_titles(await doesnt.get()), ['author1', 'author3']);
    });

    test('whereHasMorph groups its constraint', () async {
      final q = Comment.definition.query(db: db).whereHasMorph('commentable', [
        Note.definition,
      ], (q, _) => q.where('title', 'made-t2').orWhere('title', 'other-t1'));
      expect(
        q.toSql(),
        'SELECT * FROM "comments" WHERE (("comments"."commentable_type" = ? '
        'AND EXISTS (SELECT * FROM "notes" WHERE "notes"."id" = '
        '"comments"."commentable_id" AND ("title" = ? OR "title" = ?) AND '
        '"tenant_id" = ? AND "notes"."deleted_at" IS NULL)))',
      );
      final rows = await q.get();
      expect([for (final c in rows) c.attributes['id']], [2]);
    });

    test('withExists groups its constraint', () async {
      final rows = await authors()
          .withExists({
            'notes': (ModelQuery<Model> q) {
              q.where('title', 'zzz').orWhere('title', 'pub-t1');
            },
          })
          .orderBy('id')
          .get();
      expect(
        [for (final a in rows) a.attributes['notes_exists']],
        [false, true, false],
      );
    });

    test('withSum groups its constraint', () async {
      final rows = await authors()
          .withSum({
            'notes': (ModelQuery<Model> q) {
              q.where('title', 'zzz').orWhere('title', 'pub-t1');
            },
          }, 'id')
          .orderBy('id')
          .get();
      expect(
        [for (final a in rows) a.attributes['notes_sum_id']],
        [null, 8, null],
      );
    });
  });

  group('other grammars', () {
    test('MySQL and PostgreSQL get the same grouping', () {
      final q = notes()
          .where('author_id', 1)
          .scope('search', ['made%'])
          .orWhere('id', 9)
          .prepared();
      expect(
        QueryGrammar.forDialect(SqlDialect.mysql).compileSelect(q.ast).sql,
        'SELECT * FROM `notes` WHERE (`author_id` = ? AND (`title` LIKE ? OR '
        '`kind` = ?) OR `id` = ?) AND `tenant_id` = ? AND '
        '`notes`.`deleted_at` IS NULL',
      );
      expect(
        QueryGrammar.forDialect(SqlDialect.postgres).compileSelect(q.ast).sql,
        r'SELECT * FROM "notes" WHERE ("author_id" = $1 AND ("title"::text '
        r'LIKE $2 OR "kind" = $3) OR "id" = $4) AND "tenant_id" = $5 AND '
        '"notes"."deleted_at" IS NULL',
      );
    });
  });

  group('paging by key without scopes', () {
    test('chunkById puts conditions holding an OR in parentheses before the '
        'key bound', () async {
      final log = <String>[];
      final stop = db.listen((e) => log.add(e.sql));
      addTearDown(stop);
      final seen = <Object?>[];
      var chunks = 0;
      await RawNote.definition
          .query(db: db)
          .where('tenant_id', 1)
          .orWhere('kind', 'public')
          .chunkById(2, (models) {
            seen.addAll([for (final m in models) m.attributes['id']]);
            return ++chunks < 20;
          });
      expect(seen, [1, 3, 5, 8, 9]);
      expect(
        log[1],
        'SELECT * FROM "notes" WHERE ("tenant_id" = ? OR "kind" = ?) AND '
        '"notes"."id" > ? ORDER BY "notes"."id" ASC LIMIT ?',
      );
    });

    test('chunkById leaves conditions without an OR as they are', () async {
      final log = <String>[];
      final stop = db.listen((e) => log.add(e.sql));
      addTearDown(stop);
      await db
          .table('notes')
          .where('tenant_id', 1)
          .chunkById(2, (rows) => null);
      expect(
        log[1],
        'SELECT * FROM "notes" WHERE "tenant_id" = ? AND "id" > ? '
        'ORDER BY "id" ASC LIMIT ?',
      );
    });

    test(
      'cursorPaginate visits each row once when the conditions hold an OR',
      () async {
        final seen = <Object?>[];
        Cursor? cursor;
        for (var page = 0; page < 20; page++) {
          final result = await db
              .table('notes')
              .where('tenant_id', 1)
              .orWhere('kind', 'public')
              .orderBy('id')
              .cursorPaginate(perPage: 2, cursor: cursor, path: '/');
          seen.addAll([for (final row in result.items) row['id']]);
          cursor = result.nextCursor;
          if (cursor == null) {
            break;
          }
        }
        expect(seen, [1, 3, 5, 8, 9]);
      },
    );
  });

  group('trash flags', () {
    test(
      'onlyTrashed().forceDelete() deletes only soft deleted rows',
      () async {
        expect(
          await _changedIds(db, () => notes().onlyTrashed().forceDelete()),
          [3],
        );
      },
    );

    test('onlyTrashed().forceDelete() without a global scope', () async {
      expect(
        await _changedIds(
          db,
          () => SoftNote.definition.query(db: db).onlyTrashed().forceDelete(),
        ),
        [3, 4, 7],
      );
    });

    test('where(...).onlyTrashed().forceDelete()', () async {
      expect(
        await _changedIds(
          db,
          () => SoftNote.definition
              .query(db: db)
              .where('title', 'like', 'made%')
              .orWhere('title', 'like', 'other%')
              .onlyTrashed()
              .forceDelete(),
        ),
        [3, 4, 7],
      );
      expect(
        await _changedIds(
          db,
          () => notes()
              .where('title', 'like', 'other%')
              .onlyTrashed()
              .forceDelete(),
        ),
        isEmpty,
      );
    });

    test('restore writes soft deleted rows only, whatever the flags', () async {
      expect(await _changedIds(db, () => notes().withTrashed().restore()), [3]);
      expect(
        await _changedIds(
          db,
          () =>
              SoftNote.definition.query(db: db).withoutGlobalScopes().restore(),
        ),
        [4, 7],
      );
    });

    test('withoutGlobalScopes keeps onlyTrashed', () async {
      for (final q in [
        notes().withoutGlobalScopes().onlyTrashed(),
        notes().onlyTrashed().withoutGlobalScopes(),
        SoftNote.definition.query(db: db).withoutGlobalScopes().onlyTrashed(),
      ]) {
        expect(
          q.toSql(),
          'SELECT * FROM "notes" WHERE "notes"."deleted_at" IS NOT NULL',
        );
        expect(_titles(await q.get()), [
          'made-t1-del',
          'made-t2-del',
          'other-t2-del',
        ]);
      }
      expect(await notes().withoutGlobalScopes().count(), 9);
      expect(await notes().withoutGlobalScopes().withTrashed().count(), 9);
    });

    test('forceDelete() leaves the query as it was', () async {
      final q = notes().where('title', 'like', 'made%');
      final before = q.toSql();
      await q.forceDelete();
      expect(q.toSql(), before);
    });

    test('restore() leaves the query as it was', () async {
      final q = notes().where('title', 'like', 'made%');
      final before = q.toSql();
      await q.restore();
      expect(q.toSql(), before);
    });
  });

  group('scopes inside scopes', () {
    test(
      'a global scope ending in a local scope is grouped as a whole',
      () async {
        final q = NestedScopeNote.definition
            .query(db: db)
            .where('title', 'like', 'pub%')
            .orWhere('kind', 'zzz');
        expect(
          q.toSql(),
          'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "kind" = ?) AND '
          '"tenant_id" = ? AND ("title" LIKE ? OR "kind" = ?) AND '
          '"notes"."deleted_at" IS NULL',
        );
        expect(_titles(await q.get()), ['pub-t1']);
      },
    );

    test('a whereHas constraint ending in a local scope keeps the '
        'correlation', () async {
      final q = authors().whereHas('notes', (q) {
        q.where('title', 'zzz').orWhere('title', 'pub-t1').scope('search', [
          'made%',
        ]);
      });
      expect(
        q.toSql(),
        'SELECT * FROM "authors" WHERE EXISTS (SELECT * FROM "notes" WHERE '
        '"notes"."author_id" = "authors"."id" AND ("title" = ? OR "title" = ?) '
        'AND ("title" LIKE ? OR "kind" = ?) AND "tenant_id" = ? AND '
        '"notes"."deleted_at" IS NULL)',
      );
      expect(_titles(await q.get()), ['author2']);
    });

    test('a scope sees no condition written before it', () async {
      final q = ReplacingNote.definition
          .query(db: db)
          .where('title', 'like', 'made%')
          .orWhere('kind', 'public');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("title" LIKE ? OR "kind" = ?) AND '
        '"tenant_id" = ?',
      );
      expect(_titles(await q.get()), ['made-t1', 'made-t1-del', 'pub-t1']);
    });

    test('a global scope starting with orWhere is joined with AND', () async {
      final q = OrFirstNote.definition.query(db: db).where('author_id', 1);
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "author_id" = ? AND ("tenant_id" = ?)',
      );
      expect(_titles(await q.get()), ['made-t1', 'made-t1-del']);
    });

    test('a local scope starting with orWhere is joined with OR, as in '
        'Laravel', () async {
      final q = notes().where('author_id', 1).scope('orPublic');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("author_id" = ? OR ("kind" = ?)) AND '
        '"tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'pub-t1']);
    });

    test('a slice with a whereNot and no OR is not wrapped', () {
      final q = notes().tap(
        (q) => q.builder.whereNot((QueryBuilder n) => n.where('kind', 'k')),
      );
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE NOT ("kind" = ?) AND "tenant_id" = ? AND '
        '"notes"."deleted_at" IS NULL',
      );
    });
  });

  group('constraints starting with orWhere keep the correlation', () {
    test('whereHas', () async {
      final q = authors().whereHas(
        'notes',
        (q) => q.orWhere('title', 'pub-t1'),
      );
      expect(
        q.toSql(),
        'SELECT * FROM "authors" WHERE EXISTS (SELECT * FROM "notes" WHERE '
        '"notes"."author_id" = "authors"."id" AND ("title" = ?) AND '
        '"tenant_id" = ? AND "notes"."deleted_at" IS NULL)',
      );
      expect(_titles(await q.get()), ['author2']);
    });

    test('withCount, withExists and withSum', () async {
      void constraint(ModelQuery<Model> q) => q.orWhere('title', 'pub-t1');
      final rows = await authors()
          .withCount({'notes': constraint})
          .withExists({'notes': constraint})
          .withSum({'notes': constraint}, 'id')
          .orderBy('id')
          .get();
      expect(
        [
          for (final a in rows)
            [
              a.attributes['notes_count'],
              a.attributes['notes_exists'],
              a.attributes['notes_sum_id'],
            ],
        ],
        [
          [0, false, null],
          [1, true, 8],
          [0, false, null],
        ],
      );
    });

    test('whereHasMorph', () async {
      final q = Comment.definition.query(db: db).whereHasMorph('commentable', [
        Note.definition,
      ], (q, _) => q.orWhere('title', 'other-t1'));
      final rows = await q.get();
      expect([for (final c in rows) c.attributes['id']], [2]);
    });
  });

  group('the copy a run works on', () {
    test('eager loads a global scope adds reach every read', () async {
      ModelQuery<EagerNote> q() => EagerNote.definition.query(db: db);
      void loaded(Iterable<Model> models) {
        expect(models, isNotEmpty);
        for (final m in models) {
          expect(m.relationLoaded('author'), isTrue);
        }
      }

      loaded(await q().get());
      loaded([(await q().first())!]);
      loaded((await q().paginate(perPage: 5, page: 1)).items);
      loaded((await q().simplePaginate(perPage: 5, page: 1)).items);
      loaded(
        (await q().orderBy('id').cursorPaginate(perPage: 5, path: '/')).items,
      );
      final chunked = <Model>[];
      await q().chunk(2, (models, _) {
        chunked.addAll(models);
        return null;
      });
      loaded(chunked);
      final byId = <Model>[];
      await q().chunkById(2, (models) {
        byId.addAll(models);
        return null;
      });
      loaded(byId);
      loaded(await q().lazy(2).toList());
      loaded([await q().whereKey(1).sole()]);
    });

    test('a self relation with soft deletes keeps its alias', () async {
      final q = Category.definition.query(db: db).whereHas('children');
      expect([for (final c in await q.get()) c.attributes['id']], [3]);
      final counted = await Category.definition
          .query(db: db)
          .withCount('children')
          .orderBy('id')
          .get();
      expect(
        [for (final c in counted) c.attributes['children_count']],
        [0, 1, 0],
      );
    });

    test('an aliased table keeps its alias', () async {
      final q = notes().aliasTable('n').where('n.author_id', 1);
      expect(
        q.toSql(),
        'SELECT * FROM "notes" AS "n" WHERE "n"."author_id" = ? AND '
        '"tenant_id" = ? AND "n"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1']);
    });

    test('withRelationshipAutoloading survives the run', () async {
      final models = await notes()
          .withRelationshipAutoloading()
          .orderBy('id')
          .get();
      expect(models.length, greaterThan(1));
      await models.first.load('author');
      expect(models[1].relationLoaded('author'), isTrue);
    });
  });

  group('trash flags are facts that stay', () {
    test('onlyTrashed().withTrashed() keeps deleted_at IS NOT NULL', () async {
      final q = notes().onlyTrashed().withTrashed();
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "tenant_id" = ? AND '
        '"notes"."deleted_at" IS NOT NULL',
      );
      expect(_titles(await q.get()), ['made-t1-del']);
      expect(
        await _changedIds(
          db,
          () => SoftNote.definition
              .query(db: db)
              .onlyTrashed()
              .withTrashed()
              .forceDelete(),
        ),
        [3, 4, 7],
      );
    });

    test('withoutTrashed holds after withoutGlobalScopes and withTrashed, in '
        'either order', () async {
      for (final q in [
        notes().withoutGlobalScopes().withoutTrashed(),
        notes().withoutTrashed().withoutGlobalScopes(),
        notes().withoutTrashed().withTrashed().withoutGlobalScopes(),
      ]) {
        expect(
          q.toSql(),
          'SELECT * FROM "notes" WHERE "notes"."deleted_at" IS NULL',
        );
        expect(await q.count(), 6);
      }
      expect(
        await _changedIds(
          db,
          () => notes().withoutGlobalScopes().withoutTrashed().update({
            'kind': 'w',
          }),
        ),
        [1, 2, 5, 6, 8, 9],
      );
      expect(
        await _changedIds(
          db,
          () => notes().withoutTrashed().withoutGlobalScopes().delete(),
        ),
        [1, 2, 5, 6, 8, 9],
      );
    });

    test('onlyTrashed().withoutTrashed() matches no row', () async {
      final q = notes().onlyTrashed().withoutTrashed();
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "tenant_id" = ? AND '
        '"notes"."deleted_at" IS NOT NULL AND "notes"."deleted_at" IS NULL',
      );
      expect(await q.get(), isEmpty);
    });

    // Every sequence of up to two of the four calls, on a model with a
    // global scope and on one without, for reads and the six writes.
    const calls = [
      'withTrashed',
      'onlyTrashed',
      'withoutTrashed',
      'withoutGlobalScopes',
    ];
    final sequences = <List<String>>[
      [],
      for (final a in calls) [a],
      for (final a in calls)
        for (final b in calls) [a, b],
    ];
    for (final scoped in [true, false]) {
      for (final sequence in sequences) {
        test('${scoped ? 'scoped' : 'unscoped'} $sequence', () async {
          ModelQuery<Model> query() {
            final ModelQuery<Model> q = scoped
                ? notes()
                : SoftNote.definition.query(db: db);
            for (final call in sequence) {
              switch (call) {
                case 'withTrashed':
                  q.withTrashed();
                case 'onlyTrashed':
                  q.onlyTrashed();
                case 'withoutTrashed':
                  q.withoutTrashed();
                default:
                  q.withoutGlobalScopes();
              }
            }
            return q;
          }

          // The rows Laravel's query reads or writes: onlyTrashed and
          // withoutTrashed add a condition that stays; withTrashed,
          // onlyTrashed, withoutTrashed and withoutGlobalScopes drop the
          // default deleted_at IS NULL.
          List<int> expected(String write) {
            var only = sequence.contains('onlyTrashed');
            final without = sequence.contains('withoutTrashed');
            var dropsDefault =
                only || without || sequence.contains('withTrashed');
            final noScopes = sequence.contains('withoutGlobalScopes');
            if (write == 'forceDelete') {
              dropsDefault = true;
            } else if (write == 'restore') {
              // Laravel's restore is withTrashed + update; only the soft
              // deleted rows among them change.
              only = true;
              dropsDefault = true;
            }
            return [
              for (final (id, tenant, _, _, _, deleted) in _rows)
                if ((!scoped || noScopes || tenant == 1) &&
                    (!only || deleted) &&
                    (!without || !deleted) &&
                    (dropsDefault || noScopes || !deleted))
                  id,
            ];
          }

          final read = [for (final m in await query().get()) m.key! as int]
            ..sort();
          expect(read, expected('read'), reason: 'get');
          expect(await query().count(), expected('read').length);
          final writes = <String, Future<int> Function()>{
            'update': () => query().update({'kind': 'w'}),
            'delete': () => query().delete(),
            'forceDelete': () => query().forceDelete(),
            'restore': () => query().restore(),
            'increment': () => query().increment('author_id', 10),
            'decrement': () => query().decrement('author_id', 10),
          };
          for (final MapEntry(key: write, value: run) in writes.entries) {
            await _resetNotes(db);
            expect(await _changedIds(db, run), expected(write), reason: write);
          }
        });
      }
    }

    // firstOrNew, firstOrCreate, createOrFirst and updateOrCreate look the
    // row up on a copy of the query, which keeps what withoutTrashed asked.
    for (final (label, query, tenant, trashedId)
        in <(String, ModelQuery<Note> Function(), int, int)>[
          ('withoutTrashed()', () => notes().withoutTrashed(), 1, 3),
          (
            'withoutGlobalScopes().withoutTrashed()',
            () => notes().withoutGlobalScopes().withoutTrashed(),
            2,
            4,
          ),
        ]) {
      final attributes = {'tenant_id': tenant, 'title': 'made-t$tenant-del'};
      const values = {'author_id': 9, 'kind': 'new'};

      test('$label.firstOrNew does not find a trashed row', () async {
        // The same query without the flag's condition does find it.
        final trashed = await notes().withoutGlobalScopes().firstOrNew(
          attributes,
        );
        expect(trashed.key, trashedId);
        final model = await query().firstOrNew(attributes, values);
        expect(model.exists, isFalse);
        expect(model.key, isNull);
      });

      for (final (name, run) in [
        ('firstOrCreate', () => query().firstOrCreate(attributes, values)),
        ('updateOrCreate', () => query().updateOrCreate(attributes, values)),
      ]) {
        test('$label.$name creates a row, the trashed one stays', () async {
          late Note model;
          final changed = await _changedIds(db, () async {
            model = await run();
            return 1;
          });
          expect(changed, isEmpty);
          expect(model.wasRecentlyCreated, isTrue);
          expect(model.key, 10);
          expect(await db.table('notes').count(), 10);
        });
      }

      test('$label.createOrFirst does not return a trashed row', () async {
        await db.statement(
          'CREATE UNIQUE INDEX notes_title ON notes (tenant_id, title)',
        );
        await expectLater(
          query().createOrFirst(attributes, values),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
      });
    }

    // The copy keeps withTrashed and onlyTrashed as well: the trashed row is
    // found, so nothing is created, and onlyTrashed never reaches a live row.
    for (final (label, query) in <(String, ModelQuery<Note> Function())>[
      ('withTrashed()', () => notes().withTrashed()),
      ('onlyTrashed()', () => notes().onlyTrashed()),
    ]) {
      const attributes = {'tenant_id': 1, 'title': 'made-t1-del'};

      test('$label.firstOrNew finds the trashed row', () async {
        final model = await query().firstOrNew(attributes);
        expect(model.exists, isTrue);
        expect(model.key, 3);
      });

      for (final (name, run) in [
        ('firstOrCreate', () => query().firstOrCreate(attributes)),
        (
          'updateOrCreate',
          () => query().updateOrCreate(attributes, {'kind': 'w'}),
        ),
      ]) {
        test('$label.$name takes the trashed row, creates none', () async {
          final model = await run();
          expect(model.key, 3);
          expect(model.wasRecentlyCreated, isFalse);
          expect(await db.table('notes').count(), 9);
        });
      }
    }

    test('onlyTrashed().updateOrCreate leaves a live row alone', () async {
      const live = {'tenant_id': 1, 'title': 'made-t1'};
      expect((await notes().onlyTrashed().firstOrNew(live)).exists, isFalse);
      late Note model;
      final changed = await _changedIds(db, () async {
        model = await notes().onlyTrashed().updateOrCreate(live, {
          'author_id': 9,
          'kind': 'w',
        });
        return 1;
      });
      expect(changed, isEmpty);
      expect(model.wasRecentlyCreated, isTrue);
      expect(model.key, 10);
    });

    test('the copy keeps the named scopes left out', () async {
      const public = {'title': 'pub-t1'};
      ModelQuery<GuardedNote> guarded() => GuardedNote.definition.query(db: db);
      expect((await guarded().firstOrNew(public)).exists, isFalse);
      final model = await guarded()
          .withoutGlobalScope('notPublic')
          .firstOrNew(public);
      expect(model.key, 8);
    });

    test('the copy keeps the conditions and the table alias', () async {
      // A lookup without the query's own conditions would find row 1, and
      // updateOrCreate would write it.
      const live = {'tenant_id': 1, 'title': 'made-t1'};
      ModelQuery<Note> public() => notes().where('kind', 'public');
      expect((await public().firstOrNew(live)).exists, isFalse);
      late Note model;
      final changed = await _changedIds(db, () async {
        model = await public().updateOrCreate(live, {'author_id': 9});
        return 1;
      });
      expect(changed, isEmpty);
      expect(model.wasRecentlyCreated, isTrue);
      expect(model.key, 10);
      await _resetNotes(db);
      final aliased = await notes()
          .aliasTable('n')
          .where('n.author_id', 1)
          .firstOrNew(live);
      expect(aliased.key, 1);
    });

    test('restore() leaves live rows alone, also after withTrashed', () async {
      expect(
        await _changedIds(
          db,
          () => TimedSoftNote.definition
              .query(db: db)
              .withTrashed()
              .where('author_id', 1)
              .restore(),
        ),
        [3, 4],
      );
    });
  });

  group('scopes that add nothing or throw', () {
    test('a local scope that adds nothing keeps the conditions before it', () {
      final q = notes().where('author_id', 1).orWhere('kind', 'public').scope(
        'maybe',
        [false],
      );
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("author_id" = ? OR "kind" = ?) AND '
        '"tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
    });

    test('a global scope that adds no condition keeps the query\'s', () async {
      final q = OrderedNote.definition
          .query(db: db)
          .where('author_id', 1)
          .orWhere('kind', 'public');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE "author_id" = ? OR "kind" = ? '
        'ORDER BY "id" ASC',
      );
      expect([for (final m in await q.get()) m.key], [1, 2, 3, 4, 8, 9]);
    });

    test('a local scope that throws leaves exactly the conditions before '
        'it', () async {
      final q = notes().where('author_id', 1);
      final before = q.toSql();
      expect(() => q.scope('fails'), throwsStateError);
      expect(q.toSql(), before);
      expect(q.builder.ast.wheres, hasLength(1));
      expect(_titles(await q.get()), ['made-t1']);
    });

    // The scope changes a setting, then throws; the caller catches the error
    // and runs the query.
    for (final name in GuardedNote.changes.keys) {
      for (final (label, prepare)
          in <
            (String, ModelQuery<GuardedNote> Function(ModelQuery<GuardedNote>))
          >[
            ('plain', (q) => q),
            ('withTrashed', (q) => q.withTrashed()),
            ('withoutTrashed', (q) => q.withoutTrashed()),
            ('onlyTrashed', (q) => q.onlyTrashed()),
            ('withoutGlobalScopes', (q) => q.withoutGlobalScopes()),
            ('named scope left out', (q) => q.withoutGlobalScope('notPublic')),
            (
              'eager load and count',
              (q) => q.with_(['author']).withCount(['author']),
            ),
          ]) {
        test('$name then throw, $label: SQL and rows as before', () async {
          ModelQuery<GuardedNote> fresh() =>
              prepare(GuardedNote.definition.query(db: db))
                  .where('author_id', '>', 0);
          Future<List<String>> rows(ModelQuery<GuardedNote> q) async => [
            for (final m in await q.get())
              '${m.attributes} ${m.relationLoaded('author')} '
                  '${m.relationLoaded('owner')}',
          ];
          final q = fresh();
          final before = fresh().toSql();
          expect(() => q.scope('${name}Fails'), throwsStateError);
          expect(q.toSql(), before);
          expect(await rows(q), await rows(fresh()));
          expect(await q.count(), await fresh().count());
          for (final title in ['made-t1-del', 'made-t2', 'pub-t1']) {
            expect(
              (await q.firstOrNew({'title': title})).exists,
              (await fresh().firstOrNew({'title': title})).exists,
              reason: title,
            );
          }
        });
      }
    }

    test('a scope that throws inside a scope is undone alone', () async {
      final q = GuardedNote.definition.query(db: db).scope('triesAll');
      expect([for (final m in await q.get()) m.key], [1, 3]);
    });

    test('settings a scope changed without throwing stay', () async {
      ModelQuery<GuardedNote> guarded() => GuardedNote.definition.query(db: db);
      Future<List<int>> ids(ModelQuery<GuardedNote> q) async => [
        for (final m in await q.get()) m.key! as int,
      ];
      expect(await ids(guarded()), [1]);
      expect(await ids(guarded().scope('all')), [1, 2, 3, 4, 5, 6, 7, 8, 9]);
      expect(await ids(guarded().scope('named')), [1, 5, 8]);
      expect(await ids(guarded().scope('trashed')), [1, 3]);
      expect(await ids(guarded().scope('onlyTrashed')), [3]);
      expect(
        await ids(guarded().withoutGlobalScopes().scope('withoutTrashed')),
        [1, 2, 5, 6, 8, 9],
      );
      final eager = await guarded().scope('eager').get();
      expect(eager.single.relationLoaded('owner'), isTrue);
      final counted = await guarded().scope('count').get();
      expect(counted.single.attributes['owner_count'], 1);
    });

    test('a whereHas constraint that throws leaves the query as it was', () {
      final q = authors().where('id', 1);
      final before = q.toSql();
      expect(
        () => q.whereHas('notes', (n) {
          n.where('kind', 'k');
          throw StateError('constraint failed');
        }),
        throwsStateError,
      );
      expect(q.toSql(), before);
    });

    test('a global scope that throws leaves the query as it was', () async {
      final q = FailingNote.definition.query(db: db).where('author_id', 1);
      await expectLater(q.get(), throwsStateError);
      expect(q.builder.ast.wheres, hasLength(1));
    });

    test('an OR stored in lower case is seen', () async {
      final q = notes().where('author_id', 1);
      q.builder.where('kind', '=', 'public', 'or');
      expect(
        q.toSql(),
        'SELECT * FROM "notes" WHERE ("author_id" = ? OR "kind" = ?) AND '
        '"tenant_id" = ? AND "notes"."deleted_at" IS NULL',
      );
      expect(_titles(await q.get()), ['made-t1', 'pub-t1']);
    });
  });
}

/// A global scope that only orders: it adds no condition.
final class OrderedNote extends Model {
  static final ModelDefinition<OrderedNote> definition =
      ModelDefinition<OrderedNote>(
        table: 'notes',
        factory: OrderedNote.new,
        guarded: [],
        timestamps: false,
        globalScopes: [(q) => q.orderBy('id')],
      );
  @override
  ModelDefinition<OrderedNote> get modelDefinition => OrderedNote.definition;
}

/// A global scope that adds a condition, then throws.
final class FailingNote extends Model {
  static final ModelDefinition<FailingNote> definition =
      ModelDefinition<FailingNote>(
        table: 'notes',
        factory: FailingNote.new,
        guarded: [],
        timestamps: false,
        globalScopes: [
          (q) {
            q.where('tenant_id', 1);
            throw StateError('global scope failed');
          },
        ],
      );
  @override
  ModelDefinition<FailingNote> get modelDefinition => FailingNote.definition;
}

/// A tenant scope, a named scope and soft deletes, with local scopes that
/// change the query's settings and, named `...Fails`, then throw.
final class GuardedNote extends Model {
  static final ModelDefinition<GuardedNote>
  definition = ModelDefinition<GuardedNote>(
    table: 'notes',
    factory: GuardedNote.new,
    guarded: [],
    softDeletes: true,
    timestamps: false,
    globalScopes: [(q) => q.where('tenant_id', 1)],
    namedGlobalScopes: {'notPublic': (q) => q.where('kind', '<>', 'public')},
    scopes: {
      for (final MapEntry(:key, value: change) in changes.entries) ...{
        key: (q, args) => change(q),
        '${key}Fails': (q, args) {
          change(q.where('kind', 'k'));
          throw StateError('not allowed');
        },
      },
      'triesAll': (q, args) {
        q.withTrashed();
        try {
          q.scope('allFails');
        } on StateError {
          // Goes on with the query as it was before allFails.
        }
      },
    },
    relations: {
      for (final name in ['author', 'owner'])
        name: () =>
            BelongsTo<Author>(() => Author.definition, foreignKey: 'author_id'),
    },
  );

  static final Map<String, void Function(ModelQuery<GuardedNote>)> changes = {
    'all': (q) => q.withoutGlobalScopes(),
    'named': (q) => q.withoutGlobalScope('notPublic'),
    'trashed': (q) => q.withTrashed(),
    'onlyTrashed': (q) => q.onlyTrashed(),
    'withoutTrashed': (q) => q.withoutTrashed(),
    'eager': (q) => q.with_(['author', 'owner']),
    'count': (q) => q.withCount(['author', 'owner']),
  };
  @override
  ModelDefinition<GuardedNote> get modelDefinition => GuardedNote.definition;
}

/// Soft deletes with timestamps: every row a write reaches changes.
final class TimedSoftNote extends Model {
  static final ModelDefinition<TimedSoftNote> definition =
      ModelDefinition<TimedSoftNote>(
        table: 'notes',
        factory: TimedSoftNote.new,
        guarded: [],
        softDeletes: true,
      );
  @override
  ModelDefinition<TimedSoftNote> get modelDefinition =>
      TimedSoftNote.definition;
}

Future<void> _resetNotes(DatabaseManager db) async {
  await db.table('notes').delete();
  for (final (id, tenant, author, title, kind, deleted) in _rows) {
    await db.table('notes').insert({
      'id': id,
      'tenant_id': tenant,
      'author_id': author,
      'title': title,
      'kind': kind,
      'deleted_at': deleted ? '2026-01-01 00:00:00' : null,
    });
  }
}

/// A global scope that adds its tenant condition, then a local scope.
final class NestedScopeNote extends Model {
  static final ModelDefinition<NestedScopeNote> definition =
      ModelDefinition<NestedScopeNote>(
        table: 'notes',
        factory: NestedScopeNote.new,
        guarded: [],
        softDeletes: true,
        timestamps: false,
        globalScopes: [
          (q) => q.where('tenant_id', 1).scope('search', ['made%']),
        ],
        scopes: {
          'search': (q, args) =>
              q.where('title', 'like', args[0]).orWhere('kind', 'public'),
        },
      );
  @override
  ModelDefinition<NestedScopeNote> get modelDefinition =>
      NestedScopeNote.definition;
}

/// A global scope that removes the last condition it sees, then adds its own.
final class ReplacingNote extends Model {
  static final ModelDefinition<ReplacingNote> definition =
      ModelDefinition<ReplacingNote>(
        table: 'notes',
        factory: ReplacingNote.new,
        guarded: [],
        timestamps: false,
        globalScopes: [
          (q) {
            final wheres = q.builder.ast.wheres;
            if (wheres.isNotEmpty) {
              wheres.removeLast();
            }
            q.where('tenant_id', 1);
          },
        ],
      );
  @override
  ModelDefinition<ReplacingNote> get modelDefinition =>
      ReplacingNote.definition;
}

/// A global scope starting with orWhere.
final class OrFirstNote extends Model {
  static final ModelDefinition<OrFirstNote> definition =
      ModelDefinition<OrFirstNote>(
        table: 'notes',
        factory: OrFirstNote.new,
        guarded: [],
        timestamps: false,
        globalScopes: [(q) => q.orWhere('tenant_id', 1)],
      );
  @override
  ModelDefinition<OrFirstNote> get modelDefinition => OrFirstNote.definition;
}

/// A global scope that adds an eager load.
final class EagerNote extends Model {
  static final ModelDefinition<EagerNote> definition =
      ModelDefinition<EagerNote>(
        table: 'notes',
        factory: EagerNote.new,
        guarded: [],
        softDeletes: true,
        timestamps: false,
        globalScopes: [(q) => q.where('tenant_id', 1).with_('author')],
        relations: {
          'author': () => BelongsTo<Author>(
            () => Author.definition,
            foreignKey: 'author_id',
          ),
        },
      );
  @override
  ModelDefinition<EagerNote> get modelDefinition => EagerNote.definition;
}

/// Categories with children of their own table, soft deleted.
final class Category extends Model {
  static final ModelDefinition<Category> definition = ModelDefinition<Category>(
    table: 'categories',
    factory: Category.new,
    guarded: [],
    softDeletes: true,
    timestamps: false,
    relations: {
      'children': () =>
          HasMany<Category>(() => Category.definition, foreignKey: 'parent_id'),
    },
  );
  @override
  ModelDefinition<Category> get modelDefinition => Category.definition;
}

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    guarded: [],
    timestamps: false,
    relations: {
      'notes': () =>
          HasMany<Note>(() => Note.definition, foreignKey: 'author_id'),
      'plainNotes': () =>
          HasMany<RawNote>(() => RawNote.definition, foreignKey: 'author_id'),
    },
  );
  @override
  ModelDefinition<Author> get modelDefinition => Author.definition;
}

/// A global scope on `tenant_id`, soft deletes and a local scope with an OR.
final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    guarded: [],
    softDeletes: true,
    timestamps: false,
    globalScopes: [(q) => q.where('tenant_id', 1)],
    scopes: {
      'search': (q, args) =>
          q.where('title', 'like', args[0]).orWhere('kind', 'public'),
      'orPublic': (q, args) => q.orWhere('kind', 'public'),
      'maybe': (q, args) {
        if (args[0] == true) {
          q.where('kind', 'k');
        }
      },
      'fails': (q, args) {
        q.where('kind', 'k').orWhere('kind', 'public');
        throw StateError('scope failed');
      },
    },
    relations: {
      'author': () =>
          BelongsTo<Author>(() => Author.definition, foreignKey: 'author_id'),
    },
  );
  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;
}

/// A named global scope on `tenant_id` and soft deletes.
final class NamedNote extends Model {
  static final ModelDefinition<NamedNote> definition =
      ModelDefinition<NamedNote>(
        table: 'notes',
        factory: NamedNote.new,
        guarded: [],
        softDeletes: true,
        timestamps: false,
        namedGlobalScopes: {'tenant': (q) => q.where('tenant_id', 1)},
      );
  @override
  ModelDefinition<NamedNote> get modelDefinition => NamedNote.definition;
}

/// Soft deletes only.
final class SoftNote extends Model {
  static final ModelDefinition<SoftNote> definition = ModelDefinition<SoftNote>(
    table: 'notes',
    factory: SoftNote.new,
    guarded: [],
    softDeletes: true,
    timestamps: false,
  );
  @override
  ModelDefinition<SoftNote> get modelDefinition => SoftNote.definition;
}

/// A global scope that holds an OR itself.
final class VisibleNote extends Model {
  static final ModelDefinition<VisibleNote> definition =
      ModelDefinition<VisibleNote>(
        table: 'notes',
        factory: VisibleNote.new,
        guarded: [],
        softDeletes: true,
        timestamps: false,
        globalScopes: [
          (q) => q.where('tenant_id', 1).orWhere('kind', 'public'),
        ],
      );
  @override
  ModelDefinition<VisibleNote> get modelDefinition => VisibleNote.definition;
}

/// The notes table without any scope.
final class RawNote extends Model {
  static final ModelDefinition<RawNote> definition = ModelDefinition<RawNote>(
    table: 'notes',
    factory: RawNote.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<RawNote> get modelDefinition => RawNote.definition;
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition = ModelDefinition<Comment>(
    table: 'comments',
    factory: Comment.new,
    guarded: [],
    timestamps: false,
    relations: {
      'commentable': () => MorphTo(types: [() => Note.definition]),
    },
  );
  @override
  ModelDefinition<Comment> get modelDefinition => Comment.definition;
}

// id, tenant, author, title, kind, deleted
const _rows = <(int, int, int, String, String?, bool)>[
  (1, 1, 1, 'made-t1', 'k', false),
  (2, 2, 1, 'made-t2', 'k', false),
  (3, 1, 1, 'made-t1-del', 'k', true),
  (4, 2, 1, 'made-t2-del', 'k', true),
  (5, 1, 2, 'other-t1', null, false),
  (6, 2, 2, 'other-t2', null, false),
  (7, 2, 2, 'other-t2-del', null, true),
  (8, 1, 2, 'pub-t1', 'public', false),
  (9, 2, 2, 'pub-t2', 'public', false),
];

Future<DatabaseManager> _database() async {
  final db = DatabaseManager(
    const DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
      },
    ),
  );
  final schema = SchemaBuilder(await db.executor());
  await schema.create('authors', (t) {
    t.id();
    t.string('name');
  });
  await schema.create('notes', (t) {
    t.id();
    t.integer('tenant_id');
    t.integer('author_id');
    t.string('title');
    t.string('kind').nullable();
    t.timestamp('deleted_at').nullable();
    t.timestamp('updated_at').nullable();
  });
  await schema.create('comments', (t) {
    t.id();
    t.string('commentable_type');
    t.integer('commentable_id');
  });
  await schema.create('categories', (t) {
    t.id();
    t.integer('parent_id').nullable();
    t.timestamp('deleted_at').nullable();
  });
  // 1 has only a deleted child (2); 3 has a live child (4).
  for (final (id, parent, deleted) in [
    (1, null, false),
    (2, 1, true),
    (3, null, false),
    (4, 3, false),
  ]) {
    await db.table('categories').insert({
      'id': id,
      'parent_id': parent,
      'deleted_at': deleted ? '2026-01-01 00:00:00' : null,
    });
  }
  for (final (id, name) in [(1, 'author1'), (2, 'author2'), (3, 'author3')]) {
    await db.table('authors').insert({'id': id, 'name': name});
  }
  for (final (id, tenant, author, title, kind, deleted) in _rows) {
    await db.table('notes').insert({
      'id': id,
      'tenant_id': tenant,
      'author_id': author,
      'title': title,
      'kind': kind,
      'deleted_at': deleted ? '2026-01-01 00:00:00' : null,
    });
  }
  for (final (id, note) in [(1, 1), (2, 5), (3, 2), (4, 9)]) {
    await db.table('comments').insert({
      'id': id,
      'commentable_type': Note.definition.morphClass,
      'commentable_id': note,
    });
  }
  return db;
}

List<String> _titles(Iterable<Model> models) =>
    [for (final m in models) '${m.attributes['title'] ?? m.attributes['name']}']
      ..sort();

/// The ids of the notes rows that [write] changed (or removed).
Future<List<int>> _changedIds(
  DatabaseManager db,
  Future<int> Function() write,
) async {
  Future<Map<int, String>> state() async => {
    for (final row in await db.table('notes').orderBy('id').get())
      row['id']! as int: '$row',
  };
  final before = await state();
  await write();
  final after = await state();
  return [
    for (final MapEntry(:key, :value) in before.entries)
      if (after[key] != value) key,
  ];
}
