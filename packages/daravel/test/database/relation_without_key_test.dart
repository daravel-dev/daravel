import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

// A parent without a key (not saved yet, or its local key is NULL) has no
// related rows. Until 1.32 its relation query asked for the rows whose
// foreign key IS NULL: a delete through it took the orphans of others.

final class RkUser extends Model {
  static final ModelDefinition<RkUser> definition = ModelDefinition<RkUser>(
    table: 'rk_users',
    factory: RkUser.new,
    guarded: [],
    timestamps: false,
    relations: {
      'posts': () =>
          HasMany<RkPost>(() => RkPost.definition, foreignKey: 'user_id'),
      'post': () =>
          HasOne<RkPost>(() => RkPost.definition, foreignKey: 'user_id'),
      'latest': () => HasOne<RkPost>(
        () => RkPost.definition,
        foreignKey: 'user_id',
      ).latestOfMany(),
      'byCode': () => HasMany<RkPost>(
        () => RkPost.definition,
        foreignKey: 'user_code',
        localKey: 'code',
      ),
      'notes': () =>
          MorphMany<RkPost>(() => RkPost.definition, morphName: 'owner'),
      'note': () =>
          MorphOne<RkPost>(() => RkPost.definition, morphName: 'owner'),
      'tags': () => BelongsToMany<RkTag>(
        () => RkTag.definition,
        pivotTable: 'rk_links',
        foreignPivotKey: 'user_id',
        relatedPivotKey: 'tag_id',
      ),
      'labels': () => MorphToMany<RkTag>(
        () => RkTag.definition,
        morphName: 'owner',
        pivotTable: 'rk_links',
        relatedPivotKey: 'tag_id',
      ),
      'through': () => HasManyThrough<RkTag>(
        () => RkTag.definition,
        through: () => RkPost.definition,
        firstKey: 'user_id',
        secondKey: 'post_id',
      ),
      'oneThrough': () => HasOneThrough<RkTag>(
        () => RkTag.definition,
        through: () => RkPost.definition,
        firstKey: 'user_id',
        secondKey: 'post_id',
      ),
    },
  );
  @override
  ModelDefinition<RkUser> get modelDefinition => RkUser.definition;
}

final class RkPost extends Model {
  static final ModelDefinition<RkPost> definition = ModelDefinition<RkPost>(
    table: 'rk_posts',
    factory: RkPost.new,
    guarded: [],
    timestamps: false,
    relations: {
      // The owner by a column that may be NULL there too.
      'author': () => BelongsTo<RkUser>(
        () => RkUser.definition,
        foreignKey: 'user_code',
        ownerKey: 'code',
      ),
      'owner': () =>
          MorphTo(ownerKey: 'code', types: [() => RkUser.definition]),
    },
  );
  @override
  ModelDefinition<RkPost> get modelDefinition => RkPost.definition;
}

final class RkTag extends Model {
  static final ModelDefinition<RkTag> definition = ModelDefinition<RkTag>(
    table: 'rk_tags',
    factory: RkTag.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<RkTag> get modelDefinition => RkTag.definition;
}

const _tables = ['rk_users', 'rk_posts', 'rk_tags', 'rk_links'];

/// The suite, also run on MySQL and MariaDB
/// (`daravel_mysql/test/orm_matrix_test.dart`).
void relationWithoutKeyTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, _tables);
    addTearDown(() async {
      for (final table in _tables.reversed) {
        await schema.dropIfExists(table);
      }
    });
    await schema.create('rk_users', (t) {
      t.id();
      t.string('name');
      t.string('code').nullable();
    });
    await schema.create('rk_posts', (t) {
      t.id();
      t.string('title');
      t.integer('user_id').nullable();
      t.string('user_code').nullable();
      t.string('owner_type').nullable();
      t.integer('owner_id').nullable();
    });
    await schema.create('rk_tags', (t) {
      t.id();
      t.string('name');
      t.integer('post_id').nullable();
    });
    await schema.create('rk_links', (t) {
      t.integer('user_id').nullable();
      t.string('owner_type').nullable();
      t.integer('owner_id').nullable();
      t.integer('tag_id');
      t.string('note').nullable();
    });
    // Every row is an orphan: its key to the user is NULL.
    final type = Relation.morphClassOf(RkUser.definition);
    await db.table('rk_users').insert({'id': 1, 'name': 'ana', 'code': null});
    await db.table('rk_posts').insert({
      'id': 1,
      'title': 'orphan',
      'owner_type': type,
    });
    await db.table('rk_tags').insert({'id': 1, 'name': 'orphan', 'post_id': 1});
    await db.table('rk_links').insert({'owner_type': type, 'tag_id': 1});
  });

  RkUser unsaved() => RkUser.definition.newInstance({'name': 'new'}, db);

  /// Every row still there and as it was.
  Future<void> untouched() async {
    expect(await db.table('rk_posts').pluck('title'), ['orphan']);
    expect(await db.table('rk_tags').pluck('name'), ['orphan']);
    expect(await db.table('rk_links').where('tag_id', 1).pluck('note'), [null]);
    expect(await db.table('rk_users').pluck('name'), ['ana']);
  }

  Future<void> holdsNothing(
    ModelQuery<Model> Function() query,
    String column,
  ) async {
    expect(await query().get(), isEmpty);
    expect(await query().first(), isNull);
    expect(await query().count(), 0);
    expect(await query().exists(), isFalse);
    // An orWhere does not get out of it.
    expect(await query().orWhere(column, 'orphan').get(), isEmpty);
    expect(await query().update({column: 'taken'}), 0);
    expect(await query().orWhere(column, 'orphan').delete(), 0);
    expect(await query().delete(), 0);
    expect(await query().forceDelete(), 0);
    expect(await query().builder.count(), 0);
    expect(await query().builder.delete(), 0);
    await untouched();
  }

  group('a parent that is not saved', () {
    const relations = {
      'posts': 'title',
      'post': 'title',
      'latest': 'title',
      'notes': 'title',
      'note': 'title',
      'tags': 'name',
      'labels': 'name',
      'through': 'name',
      'oneThrough': 'name',
    };
    for (final MapEntry(key: name, value: column) in relations.entries) {
      test('$name holds nothing', () async {
        await holdsNothing(
          () => unsaved().relatedQuery<Model>(name),
          column == 'name' ? 'rk_tags.name' : column,
        );
      });

      test('$name eager loads nothing', () async {
        final user = unsaved();
        await user.load(name);
        expect(
          user.relations[name],
          anyOf(isNull, isA<List<Model>>().having((l) => l, 'rows', isEmpty)),
        );
      });
    }

    for (final name in ['tags', 'labels']) {
      test('$name: no pivot write reaches an orphan row', () async {
        expect(await unsaved().detach(name), 0);
        expect(await unsaved().detach(name, [1]), 0);
        expect(await unsaved().updateExistingPivot(name, 1, {'note': 'x'}), 0);
        final synced = await unsaved().sync(name, <Object?>[]);
        expect(synced['detached'], isEmpty);
        await untouched();
        // It attaches the tag instead of detaching the orphan.
        expect((await unsaved().toggle(name, [1]))['detached'], isEmpty);
        expect(await db.table('rk_links').count(), 2);
      });
    }
  });

  test('a saved parent whose local key is NULL', () async {
    final ana = (await ModelQuery(RkUser.definition, db: db).find(1))!;
    await holdsNothing(() => ana.relatedQuery<Model>('byCode'), 'title');
    await ana.load('byCode');
    expect(ana.relations['byCode'], isEmpty);
    expect(await ana.relatedQuery<Model>('posts').count(), 0);
  });

  test('belongsTo and morphTo with a NULL foreign key', () async {
    // Ana's code is NULL, as the post's is.
    final post = (await ModelQuery(RkPost.definition, db: db).find(1))!;
    await holdsNothing(() => post.relatedQuery<Model>('author'), 'name');
    await holdsNothing(() => post.relatedQuery<Model>('owner'), 'name');
  });
}

void main() => forEachDatabase(relationWithoutKeyTests);
