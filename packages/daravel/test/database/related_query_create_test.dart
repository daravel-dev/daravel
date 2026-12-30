import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// What the query of a relation makes belongs to the parent, as in Laravel:
// HasOneOrMany::create(), make(), firstOrNew(), firstOrCreate(),
// createOrFirst() and updateOrCreate() set the foreign key, those of a
// morphMany the type too (setForeignAttributesForCreate).

final class _User extends Model {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
    timestamps: false,
    relations: {
      'posts': () =>
          HasMany<_Post>(() => _Post.definition, foreignKey: 'user_id'),
      'profile': () =>
          HasOne<_Post>(() => _Post.definition, foreignKey: 'user_id'),
      'notes': () =>
          MorphMany<_Note>(() => _Note.definition, morphName: 'notable'),
    },
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _Post extends Model {
  static final ModelDefinition<_Post> definition = ModelDefinition<_Post>(
    table: 'posts',
    factory: _Post.new,
    timestamps: false,
    fillable: ['title', 'body', 'user_id'],
  );

  @override
  ModelDefinition<_Post> get modelDefinition => definition;
}

final class _Note extends Model {
  static final ModelDefinition<_Note> definition = ModelDefinition<_Note>(
    table: 'notes',
    factory: _Note.new,
    timestamps: false,
    guarded: [],
  );

  @override
  ModelDefinition<_Note> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  late _User user;

  setUp(() async {
    db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'sqlite',
        connections: {
          'sqlite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    for (final sql in const [
      'CREATE TABLE users (id INTEGER PRIMARY KEY)',
      'CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER, '
          'title TEXT, body TEXT, UNIQUE (user_id, title))',
      'CREATE TABLE notes (id INTEGER PRIMARY KEY, notable_type TEXT, '
          'notable_id INTEGER, text TEXT)',
      'INSERT INTO users VALUES (1), (2)',
    ]) {
      await db.statement(sql);
    }
    user = (await _User.definition.query(db: db).find(2))!;
  });
  tearDown(() => db.closeAll());

  ModelQuery<_Post> posts() => user.relatedQuery<_Post>('posts');
  Future<List<Object?>> owners() async =>
      await db.table('posts').orderBy('id').pluck('user_id') as List<Object?>;

  test('create() and make(), also with conditions', () async {
    await posts().create({'title': 'a'});
    await posts().where('title', 'b').create({'title': 'b'});
    await user.relatedQuery<_Post>('profile').create({'title': 'c'});
    expect(posts().make({'title': 'd'}).getAttr<Object>('user_id'), 2);
    expect(await owners(), [2, 2, 2]);
  });

  test(
    'firstOrCreate() finds the second time what it made the first',
    () async {
      final first = await posts().firstOrCreate({'title': 'a'}, {'body': 'x'});
      final second = await posts().firstOrCreate({'title': 'a'}, {'body': 'y'});
      expect(second.key, first.key);
      expect(second.getAttr<String>('body'), 'x');
      expect(await owners(), [2]);
    },
  );

  test('createOrFirst(), updateOrCreate() and firstOrNew()', () async {
    final made = await posts().createOrFirst({'title': 'a'});
    expect((await posts().createOrFirst({'title': 'a'})).key, made.key);
    await posts().updateOrCreate({'title': 'a'}, {'body': 'x'});
    await posts().updateOrCreate({'title': 'b'}, {'body': 'y'});
    expect(await owners(), [2, 2]);
    final fresh = await posts().firstOrNew({'title': 'c'});
    expect(fresh.exists, isFalse);
    await fresh.save();
    expect(await owners(), [2, 2, 2]);
  });

  test('a morphMany sets the type too', () async {
    final notes = user.relatedQuery<_Note>('notes');
    await notes.create({'text': 'a', 'notable_id': 1});
    expect(await notes.count(), 1);
    final row = (await db.table('notes').first())!;
    expect(row['notable_id'], 2);
    expect(row['notable_type'], Relation.morphClassOf(_User.definition));
  });

  test('the key of another parent is not looked for either', () async {
    final notes = user.relatedQuery<_Note>('notes');
    final asked = {'text': 'a', 'notable_id': 1};
    final made = await notes.firstOrCreate(asked);
    expect((await notes.firstOrCreate(asked)).key, made.key);
    expect((await notes.updateOrCreate(asked, {'text': 'b'})).key, made.key);
    expect((await notes.firstOrNew({...asked, 'text': 'b'})).key, made.key);
    expect(await db.table('notes').count(), 1);

    final post = await posts().create({'title': 'a'});
    final taken = await posts().createOrFirst({'title': 'a', 'user_id': 1});
    expect(taken.key, post.key);
  });

  test('updateOrCreate() does not give the row it found to the parent that '
      'the attributes name', () async {
    final made = await posts().create({'title': 'a'});
    final asked = {'title': 'a', 'user_id': 1};
    final found = await posts().updateOrCreate(asked, {...asked, 'body': 'x'});
    expect(found.key, made.key);
    expect(found.getAttr<String>('body'), 'x');
    expect(await owners(), [2]);
    // Named among the values alone it is moved, as in Laravel.
    await posts().updateOrCreate({'title': 'a'}, {'user_id': 1});
    expect(await owners(), [1]);
  });

  test('a query of the model alone gives nothing', () async {
    await _Post.definition.query(db: db).where('user_id', 2).create({
      'title': 'a',
    });
    expect(await owners(), [null]);
  });
}
