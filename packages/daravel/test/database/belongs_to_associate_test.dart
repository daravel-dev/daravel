import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// associate() and dissociate() of a belongsTo set the relation with the key,
// as Laravel's BelongsTo does (and as those of a MorphTo do here): a post
// whose author was loaded went on showing the author it had before.

final class _User extends Model {
  static final ModelDefinition<_User> definition = ModelDefinition<_User>(
    table: 'users',
    factory: _User.new,
    timestamps: false,
  );

  @override
  ModelDefinition<_User> get modelDefinition => definition;
}

final class _Post extends Model {
  static final ModelDefinition<_Post> definition = ModelDefinition<_Post>(
    table: 'posts',
    factory: _Post.new,
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<_User>(() => _User.definition, foreignKey: 'user_id'),
    },
  );

  @override
  ModelDefinition<_Post> get modelDefinition => definition;
}

void main() {
  late DatabaseManager db;
  late _User budi;
  late _Post post;
  late BelongsTo<_User> author;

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
      'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)',
      'CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER)',
      "INSERT INTO users VALUES (1, 'Ana'), (2, 'Budi')",
      'INSERT INTO posts VALUES (1, 1)',
    ]) {
      await db.statement(sql);
    }
    budi = (await _User.definition.query(db: db).find(2))!;
    post = await _Post.definition.query(db: db).with_('author').firstOrFail();
    author = _Post.definition.requireRelation('author') as BelongsTo<_User>;
  });
  tearDown(() => db.closeAll());

  test('associate() replaces the owner that was loaded', () async {
    author.associate(post, budi);
    expect(post.related<_User?>('author'), same(budi));
    expect((post.toJson()['author']! as Map)['name'], 'Budi');
    await post.save();
    expect((await db.table('posts').first())!['user_id'], 2);
  });

  test('dissociate() leaves none', () async {
    author.dissociate(post);
    expect(post.related<_User?>('author'), isNull);
    await post.save();
    expect((await db.table('posts').first())!['user_id'], isNull);
  });

  test('a relation without a name sets the key alone', () {
    final own = BelongsTo<_User>(() => _User.definition, foreignKey: 'user_id');
    own.associate(post, budi);
    expect(post.attributes['user_id'], 2);
    expect(post.relations.keys, ['author']);
    own.dissociate(post);
    expect(post.attributes['user_id'], isNull);
    expect(post.relations.keys, ['author']);
  });
}
