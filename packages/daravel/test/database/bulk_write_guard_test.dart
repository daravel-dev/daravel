import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// The tenant the tests run as.
int currentTenant = 1;

/// Every bulk write the guards saw.
final List<BulkWrite<Post>> seen = [];

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'guarded_posts',
    factory: Post.new,
    guarded: [],
    softDeletes: true,
    globalScopes: [(query) => query.where('tenant_id', currentTenant)],
    bulkWriteGuards: [
      seen.add,
      (write) {
        if (write.writes('tenant_id')) {
          throw StateError('tenant_id cannot be changed in bulk');
        }
      },
    ],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;
}

/// A member whose posts are a relation.
final class Member extends Model {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'guarded_members',
    factory: Member.new,
    guarded: [],
    relations: {
      'posts': () =>
          HasMany<Post>(() => Post.definition, foreignKey: 'member_id'),
    },
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

/// How many rows each bulk write of [Counted] would reach, read by its
/// async guard with a query of its own.
final List<int> counted = [];

/// A guard that queries before it lets the write through, and refuses a
/// write of `title` to `refused`.
final class Counted extends Model {
  static final ModelDefinition<Counted> definition = ModelDefinition<Counted>(
    table: 'guarded_posts',
    factory: Counted.new,
    guarded: [],
    bulkWriteGuards: [
      (write) async {
        counted.add(await write.query.count());
        if (write.values['title'] == 'refused') {
          throw StateError('refused');
        }
      },
    ],
  );

  @override
  ModelDefinition<Counted> get modelDefinition => Counted.definition;
}

/// A guard that refuses every bulk write, after an await.
final class Locked extends Model {
  static final ModelDefinition<Locked> definition = ModelDefinition<Locked>(
    table: 'guarded_posts',
    factory: Locked.new,
    guarded: [],
    bulkWriteGuards: [
      (write) async {
        await Future<void>.delayed(Duration.zero);
        throw StateError('locked: ${write.kind.name}');
      },
      (write) => fail('a guard after one that throws does not run'),
    ],
  );

  @override
  ModelDefinition<Locked> get modelDefinition => Locked.definition;
}

void main() {
  forEachDatabase(bulkWriteGuardTests);
}

/// `ModelDefinition.bulkWriteGuards`: a global scope limits which rows a
/// bulk write touches, not what it writes, and a bulk write fires no
/// model events; a guard sees every bulk write of a model query first and
/// can refuse it (#486).
void bulkWriteGuardTests(DatabaseOpener open) {
  late DatabaseManager db;
  ModelQuery<Post> posts() => Post.definition.query(db: db);

  Future<List<Map<String, Object?>>> rows() =>
      db.table('guarded_posts').orderBy('id').get();

  setUp(() async {
    db = open();
    currentTenant = 1;
    seen.clear();
    counted.clear();
    final schema = await freshSchema(db, ['guarded_posts', 'guarded_members']);
    await schema.create('guarded_members', (t) {
      t.id();
      t.string('name');
      t.timestamps();
    });
    await schema.create('guarded_posts', (t) {
      t.id();
      t.integer('member_id').nullable();
      t.integer('tenant_id');
      t.string('title');
      t.integer('views').defaultTo(0);
      t.timestamps();
      t.softDeletes();
    });
    await db.table('guarded_members').insert({'name': 'ana'});
    await db.table('guarded_posts').insert([
      {'member_id': 1, 'tenant_id': 1, 'title': 'a'},
      {'member_id': 1, 'tenant_id': 1, 'title': 'b'},
      {'member_id': null, 'tenant_id': 2, 'title': 'c'},
    ]);
  });
  tearDown(() => db.closeAll());

  test('inside tenant 1, a bulk update that moves rows to tenant 2 is '
      'refused, and tenant 2 gets no row', () async {
    final before = await rows();
    await expectLater(
      posts().where('id', 1).update({'tenant_id': 2}),
      throwsA(isA<StateError>()),
    );
    // A careless update(request.validated()) with the column among others.
    await expectLater(
      posts().update({'title': 'x', 'guarded_posts.tenant_id': 2}),
      throwsA(isA<StateError>()),
    );
    expect(await rows(), before);
    expect(await db.table('guarded_posts').where('tenant_id', 2).count(), 1);
  });

  test('another spelling of the column is refused too: case, spaces, a '
      'JSON path into it', () async {
    final before = await rows();
    for (final key in ['Tenant_ID', ' tenant_id ', 'GUARDED_POSTS.tenant_id']) {
      await expectLater(
        posts().update({key: 2}),
        throwsA(isA<StateError>()),
        reason: key,
      );
    }
    await expectLater(
      posts().increment(' Tenant_Id '),
      throwsA(isA<StateError>()),
    );
    expect(await rows(), before);
  });

  test('a bulk update through a relation passes through the guards', () async {
    final ana = await Member.definition.query(db: db).findOrFail(1);
    await expectLater(
      ana.relatedQuery<Post>('posts').update({'tenant_id': 2}),
      throwsA(isA<StateError>()),
    );
    expect(await db.table('guarded_posts').where('tenant_id', 2).count(), 1);
    expect(await ana.relatedQuery<Post>('posts').update({'title': 'x'}), 2);
    expect(seen.last.kind, BulkWriteKind.update);
  });

  test('a bulk update of other columns runs; the guard sees what is '
      'written, updated_at included, as it is stored', () async {
    expect(await posts().update({'title': 'x'}), 2);
    final write = seen.single;
    expect(write.kind, BulkWriteKind.update);
    expect(write.values.keys, unorderedEquals(['title', 'updated_at']));
    expect(() => write.values['title'] = 'y', throwsUnsupportedError);
    expect([for (final row in await rows()) row['title']], ['x', 'x', 'c']);
    // The values seen are the ones written: both rows hold them.
    expect(
      await db
          .table('guarded_posts')
          .where('title', write.values['title'])
          .where('updated_at', write.values['updated_at'])
          .count(),
      2,
    );
  });

  test('in a transaction, a guard that throws rolls back what came before; '
      'an async guard that queries runs on the transaction', () async {
    ModelQuery<Counted> query() => Counted.definition.query(db: db);
    await expectLater(
      db.transaction(() async {
        await query().where('id', 1).update({'title': 'first'});
        await query().where('id', 2).update({'title': 'refused'});
      }),
      throwsA(isA<StateError>()),
    );
    expect([for (final row in await rows()) row['title']], ['a', 'b', 'c']);
    expect(counted, [1, 1]);

    await db.transaction(() async {
      await query().where('id', 1).delete();
      // The guard's own query sees the transaction's delete.
      await query().update({'title': 'y'});
    });
    expect(counted.sublist(2), [1, 2]);
    expect([for (final row in await rows()) row['title']], ['y', 'y']);
  });

  test('increment and decrement of the column are refused; of another '
      'column they run', () async {
    await expectLater(
      posts().increment('tenant_id'),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      posts().decrement('tenant_id', 1),
      throwsA(isA<StateError>()),
    );
    expect(await posts().increment('views', 3), 2);
    expect(seen.last.kind, BulkWriteKind.increment);
    expect(seen.last.values, {'views': 3, 'updated_at': isA<String>()});
    expect(await posts().decrement('views'), 2);
    expect(seen.last.kind, BulkWriteKind.decrement);
    expect(
      [
        for (final row in await rows()) [row['tenant_id'], row['views']],
      ],
      [
        [1, 2],
        [1, 2],
        [2, 0],
      ],
    );
  });

  test('withoutGlobalScopes does not turn the guards off', () async {
    await expectLater(
      posts().withoutGlobalScopes().update({'tenant_id': 2}),
      throwsA(isA<StateError>()),
    );
    expect(await db.table('guarded_posts').where('tenant_id', 2).count(), 1);
  });

  test('delete, forceDelete and restore pass through the guards', () async {
    expect(await posts().where('id', 1).delete(), 1);
    expect(seen.last.kind, BulkWriteKind.delete);
    expect(
      seen.last.values.keys,
      unorderedEquals(['deleted_at', 'updated_at']),
    );
    expect(await posts().where('id', 1).restore(), 1);
    expect(seen.last.kind, BulkWriteKind.restore);
    expect(seen.last.values['deleted_at'], isNull);
    expect(await posts().where('id', 2).forceDelete(), 1);
    expect(seen.last.kind, BulkWriteKind.forceDelete);
    expect(seen.last.values, isEmpty);
    expect([for (final row in await rows()) row['id']], [1, 3]);
  });

  test('an async guard that throws stops the write and the guards after '
      'it', () async {
    final locked = Locked.definition.query(db: db);
    final before = await rows();
    for (final write in [
      () => locked.update({'title': 'x'}),
      () => locked.increment('views'),
      locked.delete,
      locked.forceDelete,
    ]) {
      await expectLater(write(), throwsA(isA<StateError>()));
    }
    expect(await rows(), before);
  });

  test('BulkWrite.writes reads the column as the database does: with or '
      'without its table, trimmed, without case, a JSON path naming the '
      'column it is in', () {
    bool writes(String key, String column) => BulkWrite<Post>(
      BulkWriteKind.update,
      {key: 2},
      Post.definition.query(db: db),
    ).writes(column);
    for (final key in [
      'tenant_id',
      'guarded_posts.tenant_id',
      'Tenant_ID',
      ' tenant_id ',
      'tenant_id->x',
      'posts.Tenant_ID',
      ' app . posts . tenant_id ',
    ]) {
      expect(writes(key, 'tenant_id'), isTrue, reason: key);
    }
    expect(writes('meta->a.tenant_id', 'meta'), isTrue);
    expect(writes('meta->a.tenant_id', 'tenant_id'), isFalse);
    expect(writes('settings->tenant', 'settings'), isTrue);
    expect(writes('tenant', 'tenant_id'), isFalse);
    expect(writes('tenant_id', ' Posts.TENANT_ID '), isTrue);
  });
}
