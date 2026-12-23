// Code samples of docs/guide/database.md and docs/guide/orm.md that need
// models with relations. Regions marked `#region name` are copied into the
// guides by `dart run tool/docs/generate.dart`, so they compile, and the
// tests below check what the text around them says.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

// -- Models, with the members `make:model` and `model:sync` write that the
// -- examples use: statics, typed columns, relation tokens and paths --------

final class User extends Model {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email'],
    relations: {
      'posts': () =>
          HasMany<Post>(() => Post.definition, foreignKey: 'user_id'),
      'roles': () => BelongsToMany<Role>(
        () => Role.definition,
        pivotTable: 'role_user',
        foreignPivotKey: 'user_id',
        relatedPivotKey: 'role_id',
      ),
      'orders': () =>
          HasMany<Order>(() => Order.definition, foreignKey: 'user_id'),
    },
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static ModelQuery<User> query() => definition.query();
  static Future<User> findOrFail(Object id) => query().findOrFail(id);
  static Future<User> create(Map<String, Object?> attributes) =>
      query().create(attributes);

  static const cols = (
    id: ModelColumn<User, int>('id'),
    name: ModelColumn<User, String>('name'),
    email: ModelColumn<User, String>('email'),
  );

  int get id => getAttr('id');
  String get name => getAttr('name');

  /// The relations of `User`, for typed eager loading: `User.rels.posts`.
  static const rels = (
    posts: RelationToken<User, Post>('posts'),
    roles: RelationToken<User, Role>('roles'),
    orders: RelationToken<User, Order>('orders'),
  );
  ModelCollection<Post> get posts => related('posts');
  Future<ModelCollection<Post>> loadPosts() async {
    await load([rels.posts]);
    return posts;
  }

  ModelCollection<Role> get roles => related('roles');
  Future<ModelCollection<Role>> loadRoles() async {
    await load([rels.roles]);
    return roles;
  }

  ModelCollection<Order> get orders => related('orders');
  Future<ModelCollection<Order>> loadOrders() async {
    await load([rels.orders]);
    return orders;
  }
}

final class Role extends Model {
  static final ModelDefinition<Role> definition = ModelDefinition<Role>(
    table: 'roles',
    factory: Role.new,
    fillable: ['name'],
    timestamps: false,
  );

  @override
  ModelDefinition<Role> get modelDefinition => Role.definition;
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['user_id', 'title', 'published'],
    casts: {'published': Cast.boolean},
    attributes: {'published': false},
    relations: {
      'author': () =>
          BelongsTo<User>(() => User.definition, foreignKey: 'user_id'),
      'comments': () =>
          HasMany<Comment>(() => Comment.definition, foreignKey: 'post_id'),
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static ModelQuery<Post> query() => definition.query();
  static Future<Post> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static Future<ModelCollection<Post>> all() => query().get();

  static const cols = (
    id: ModelColumn<Post, int>('id'),
    userId: ModelColumn<Post, int>('user_id'),
    title: ModelColumn<Post, String>('title'),
    published: ModelColumn<Post, bool>('published'),
  );

  static const rels = (
    author: RelationToken<Post, User>('author'),
    comments: RelationToken<Post, Comment>('comments'),
  );

  int get id => getAttr('id');
  String get title => getAttr('title');
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition = ModelDefinition<Comment>(
    table: 'comments',
    factory: Comment.new,
    fillable: ['post_id', 'user_id', 'body', 'approved'],
    casts: {'approved': Cast.boolean},
    relations: {
      'author': () =>
          BelongsTo<User>(() => User.definition, foreignKey: 'user_id'),
    },
  );

  @override
  ModelDefinition<Comment> get modelDefinition => Comment.definition;

  static ModelQuery<Comment> query() => definition.query();
  static Future<Comment> create(Map<String, Object?> attributes) =>
      query().create(attributes);

  static const cols = (
    id: ModelColumn<Comment, int>('id'),
    body: ModelColumn<Comment, String>('body'),
    approved: ModelColumn<Comment, bool>('approved'),
  );

  static const rels = (author: RelationToken<Comment, User>('author'));
}

final class Order extends Model {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    fillable: ['user_id', 'total', 'paid'],
    casts: {'paid': Cast.boolean},
  );

  @override
  ModelDefinition<Order> get modelDefinition => Order.definition;

  static ModelQuery<Order> query() => definition.query();
  static Future<Order> create(Map<String, Object?> attributes) =>
      query().create(attributes);

  static const cols = (
    id: ModelColumn<Order, int>('id'),
    total: ModelColumn<Order, int>('total'),
    paid: ModelColumn<Order, bool>('paid'),
  );
}

final class Product extends Model {
  static final ModelDefinition<Product> definition = ModelDefinition<Product>(
    table: 'products',
    factory: Product.new,
    fillable: ['price', 'stock'],
    timestamps: false,
  );

  @override
  ModelDefinition<Product> get modelDefinition => Product.definition;

  static ModelQuery<Product> query() => definition.query();
  static Future<Product> create(Map<String, Object?> attributes) =>
      query().create(attributes);

  static const cols = (
    id: ModelColumn<Product, int>('id'),
    stock: ModelColumn<Product, int>('stock'),
  );

  int get id => getAttr('id');
  int get price => getAttr('price');
  int get stock => getAttr('stock');
}

/// The relations of [User] after any relation path that ends at one.
extension UserRelationPath<Root extends Model> on RelationToken<Root, User> {
  RelationToken<Root, Post> get posts => nested(User.rels.posts);
}

/// The relations of [Post] after any relation path that ends at one.
extension PostRelationPath<Root extends Model> on RelationToken<Root, Post> {
  RelationToken<Root, User> get author => nested(Post.rels.author);
  RelationToken<Root, Comment> get comments => nested(Post.rels.comments);
}

/// The relations of [Comment] after any relation path that ends at one.
extension CommentRelationPath<Root extends Model>
    on RelationToken<Root, Comment> {
  RelationToken<Root, User> get author => nested(Comment.rels.author);
}

final class CreateExampleTables extends Migration {
  const CreateExampleTables();

  @override
  String get name => '2026_01_01_000000_create_example_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.timestamps();
    });
    await schema.create('roles', (table) {
      table.id();
      table.string('name');
    });
    await schema.create('role_user', (table) {
      table.integer('user_id');
      table.integer('role_id');
    });
    await schema.create('posts', (table) {
      table.id();
      table.integer('user_id');
      table.string('title');
      table.boolean('published').defaultTo(false);
      table.timestamps();
    });
    await schema.create('comments', (table) {
      table.id();
      table.integer('post_id');
      table.integer('user_id');
      table.text('body');
      table.boolean('approved').defaultTo(false);
      table.timestamps();
    });
    await schema.create('orders', (table) {
      table.id();
      table.integer('user_id');
      table.integer('total');
      table.boolean('paid').defaultTo(false);
      table.timestamps();
    });
    await schema.create('products', (table) {
      table.id();
      table.integer('price');
      table.integer('stock');
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in const [
      'products',
      'orders',
      'comments',
      'posts',
      'role_user',
      'roles',
      'users',
    ]) {
      await schema.dropIfExists(table);
    }
  }
}

/// Registers a user: the example of database.md "Query errors".
Future<void> register(String email, String name) async {
  // #region unique-violation
  try {
    await User.create({'email': email, 'name': name});
  } on UniqueConstraintViolationException {
    throw ValidationException.withMessages({
      'email': 'The email has already been taken.',
    });
  }
  // #endregion unique-violation
}

Application createApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [CreateExampleTables()])
        .withRouting(
          api: (router) => router.post('/users', (request) async {
            await register(
              await request.string('email'),
              await request.string('name'),
            );
            return Response.noContent();
          }),
          apiPrefix: '/api',
        )
        .create();

void main() {
  late Application app;

  setUp(() async {
    app = createApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
  });
  tearDown(() => app.shutdown());

  /// Ana writes a published post with an approved comment by Budi and a
  /// draft; Budi writes a draft; Cici writes nothing and has orders.
  Future<void> seed() async {
    for (final (name, email) in [
      ('Ana', 'ana@example.com'),
      ('Budi', 'budi@example.com'),
      ('Cici', 'cici@example.com'),
    ]) {
      await User.create({'name': name, 'email': email});
    }
    for (final name in ['reader', 'author', 'editor']) {
      await DB.table('roles').insert({'name': name});
    }
    await Post.create({'user_id': 1, 'title': 'Hello', 'published': true});
    await Post.create({'user_id': 1, 'title': 'Ana draft'});
    await Post.create({'user_id': 2, 'title': 'Budi draft'});
    await Comment.create({
      'post_id': 1,
      'user_id': 2,
      'body': 'Nice',
      'approved': true,
    });
    await Comment.create({'post_id': 3, 'user_id': 1, 'body': 'Hmm'});
    for (final (total, paid) in [(10, true), (60, false), (40, true)]) {
      await Order.create({'user_id': 3, 'total': total, 'paid': paid});
    }
  }

  test('a delete keeps to its limit, an update to its join', () async {
    await app.run(() async {
      await seed();
      expect(await someOfTheRows(), (1, 1));
      final posts = await Post.query().orderBy('id').get();
      expect(posts.map((post) => post.title), ['Hello', 'Budi draft']);
      expect(await Post.query().where(Post.cols.published.eq(true)).count(), 2);
    });
  });

  test('a unique index the rule did not see answers 422', () async {
    final client = TestClient(app);
    (await client.post(
      '/api/users',
      json: {'email': 'ana@example.com', 'name': 'Ana'},
    )).assertNoContent();
    (await client.post(
      '/api/users',
      json: {'email': 'ana@example.com', 'name': 'Ana again'},
    )).assertUnprocessable().assertJsonPath(
      'errors.email.0',
      'The email has already been taken.',
    );
  });

  test('withQueryCount: an eager load is one query', () async {
    await app.run(() async {
      await seed();
      final (users, queries) = await queryCount();
      expect(users, hasLength(3));
      expect(queries, hasLength(2));
    });
  });

  test('relations: eager loading, counts, whereHas, pivots', () async {
    await app.run(() async {
      await seed();
      final (users, user, posts, drafts) = await relations();
      expect(users.total, 1);
      expect(user.name, 'Ana');
      expect(user.getAttr<int>('posts_count'), 2);
      expect(posts.map((post) => post.title), ['Hello', 'Ana draft']);
      expect(user.roles, isEmpty);
      expect(drafts.map((post) => post.title), ['Ana draft']);
      expect(
        await DB.table('role_user').where('user_id', user.id).pluck('role_id'),
        [2],
      );
    });
  });

  test('automatic eager loading: one query for the whole loop', () async {
    await app.run(() async {
      await seed();
      addTearDown(() => Model.automaticallyEagerLoad = false);
      final (posts, count, _) = await DB.withQueryCount(autoload);
      expect(count, 2); // the posts, then their authors
      expect(posts.map((post) => post.related<User?>('author')?.name), [
        'Ana',
        'Ana',
        'Budi',
      ]);
    });
  });

  test('a builder is mutable; clone() branches it', () async {
    await app.run(() async {
      await seed();
      final (drafts, hello, all) = await mutableBuilder();
      expect(drafts, ['Ana draft']);
      expect(hello, ['Hello']);
      expect(all, ['Hello', 'Ana draft']);
    });
  });

  test('a conditional decrement sells no more than there is', () async {
    await app.run(() async {
      await seed();
      final cici = await User.findOrFail(3);
      final product = await Product.create({'price': 5, 'stock': 3});
      final before = await Order.query().count();
      // Four buyers at once, one each, and three in stock.
      final answers = await Future.wait([
        for (var i = 0; i < 4; i++)
          placeOrder(
            cici,
            product,
            1,
          ).then<Object>((order) => order, onError: (Object error) => error),
      ]);
      expect(answers.whereType<Order>(), hasLength(3));
      expect(
        answers.whereType<HttpException>().single.status,
        409,
        reason: '$answers',
      );
      await product.refresh();
      expect(product.stock, 0);
      expect(await Order.query().count(), before + 3);
    });
  });

  test('nested conditions and value under strict-inference', () async {
    await app.run(() async {
      await seed();
      final (drafts, same, title, other) = await nestedWhere();
      expect(drafts.map((post) => post.title), ['Budi draft']);
      expect(same.map((post) => post.title), ['Budi draft']);
      expect(title, 'Hello');
      expect(other, 'Ana draft');
    });
  });

  test('or conditions', () async {
    await app.run(() async {
      await seed();
      final (mine, same) = await orConditions();
      expect(mine.map((post) => post.title), ['Hello', 'Budi draft']);
      expect(same.map((post) => post.title), ['Hello', 'Budi draft']);
    });
  });

  test('nested whereHas', () async {
    await app.run(() async {
      await seed();
      final users = await nestedWhereHas();
      expect(users.map((user) => user.name), ['Ana']);
    });
  });

  test('typed relation paths are their strings', () async {
    await app.run(() async {
      await seed();
      final users = await relationPaths();
      expect(users.map((user) => user.name), ['Ana', 'Budi']);
      expect('${User.rels.posts.comments.author}', 'posts.comments.author');
      expect(
        '${User.rels.posts.only([Post.cols.id, Post.cols.title])}',
        'posts:id,title',
      );
      final ana = users.first.posts;
      expect(
        ana.first.attributes.keys,
        unorderedEquals(['id', 'title', 'user_id']),
      );
      final comment = ana.first.related<List<Comment>>('comments').single;
      expect(comment.related<User?>('author')?.name, 'Budi');
    });
  });

  test('relation aggregates', () async {
    await app.run(() async {
      await seed();
      final users = await aggregates();
      final cici = users.last;
      expect(cici.getAttr<int>('posts_count'), 0);
      expect(cici.getAttr<num>('orders_sum_total'), 110);
      expect(cici.getAttr<num>('orders_max_total'), 40); // paid only
      expect(cici.getAttr<bool>('orders_exists'), isTrue);
      expect(users.first.getAttr<bool>('orders_exists'), isFalse);
    });
  });
}

/// database.md, "Listening to queries".
Future<(ModelCollection<User>, List<QueryExecuted>)> queryCount() async {
  // #region query-count
  final (users, count, queries) = await DB.withQueryCount(
    () => User.query().with_([User.rels.posts]).get(),
  );
  expect(count, 2); // users, then every post in one query
  // #endregion query-count
  return (users, queries);
}

/// database.md, "Querying": builders are mutable.
Future<(Object, Object, Object)> mutableBuilder() async {
  // #region mutable-builder
  final query = DB.table('posts').where('user_id', 1);
  query.whereNotIn('title', ['Hello']); // result unused, still applies
  final drafts = await query.pluck('title'); // ['Ana draft']

  // clone() branches one base query without changing it.
  final base = DB.table('posts').where('user_id', 1).orderBy('id');
  final hello = await base.clone().where('title', 'Hello').pluck('title');
  final all = await base.pluck('title'); // ['Hello', 'Ana draft']
  // #endregion mutable-builder
  return (drafts, hello, all);
}

/// database.md, "Selling the last one once".
// #region conditional-decrement
Future<Order> placeOrder(User user, Product product, int quantity) =>
    DB.transaction(() async {
      final changed = await Product.query()
          .where(Product.cols.id.eq(product.id))
          .where(Product.cols.stock.gte(quantity))
          .decrement(Product.cols.stock, quantity);
      abortIf(changed == 0, 409, 'Not enough in stock.');

      return Order.create({
        'user_id': user.id,
        'total': product.price * quantity,
      });
    });
// #endregion conditional-decrement

/// database.md, "Updating or deleting some of the rows".
Future<(int, int)> someOfTheRows() async {
  // #region some-of-the-rows
  // The oldest draft, and no other.
  final deleted = await Post.query()
      .where(Post.cols.published.eq(false))
      .orderBy(Post.cols.id)
      .limit(1)
      .delete();
  // The posts of one author, found through another table.
  final published = await Post.query()
      .join('users', 'users.id', '=', 'posts.user_id')
      .where(User.cols.email.eq('budi@example.com'))
      .update({'published': true});
  // #endregion some-of-the-rows
  return (deleted, published);
}

/// database.md, "Nested conditions".
Future<(ModelCollection<Post>, ModelCollection<Post>, String?, String?)>
nestedWhere() async {
  // #region nested-where
  // WHERE published = ? AND (user_id = ? OR title = ?)
  final drafts = await Post.query()
      .where(Post.cols.published.eq(false))
      .whereNested((q) => q.where('user_id', 2).orWhere('title', 'Hello'))
      .get();
  // The same group through where: its closure needs the parameter type.
  final same = await Post.query()
      .where(Post.cols.published.eq(false))
      .where(
        (QueryBuilder q) => q.where('user_id', 2).orWhere('title', 'Hello'),
      )
      .get();

  // value<T> takes T from a declared type or a type argument.
  final String? title = await DB.table('posts').where('id', 1).value('title');
  final other = await DB.table('posts').where('id', 2).value<String>('title');
  // #endregion nested-where
  return (drafts, same, title, other);
}

/// database.md, "OR conditions".
Future<(ModelCollection<Post>, ModelCollection<Post>)> orConditions() async {
  // #region or-conditions
  final authors = [2];
  // WHERE published = ? OR user_id IN (?)
  final mine = await Post.query()
      .where(Post.cols.published.eq(true))
      .orWhereIn('user_id', authors)
      .get();
  // The same condition, with the typed column, through orWhere.
  final same = await Post.query()
      .where(Post.cols.published.eq(true))
      .orWhere(Post.cols.userId.inValues(authors))
      .get();
  // #endregion or-conditions
  return (mine, same);
}

/// orm.md, "Relations".
Future<
  (
    LengthAwarePaginator<User>,
    User,
    ModelCollection<Post>,
    ModelCollection<Post>,
  )
>
relations() async {
  // #region orm-relations
  final users = await User.query()
      .with_([User.rels.posts, User.rels.roles]) // `with` is reserved in Dart
      .withCount(User.rels.posts)
      .whereHas(User.rels.posts, (q) => q.where(Post.cols.published.eq(true)))
      .paginate();

  final user = users.items.first;
  final posts = user.posts;
  final drafts = await user
      .relatedQuery<Post>('posts')
      .where(Post.cols.published.eq(false))
      .get();

  await user.attach('roles', [1, 2]);
  await user.sync('roles', [2, 3]);
  await user.detach('roles', [3]);
  // #endregion orm-relations
  return (users, user, posts, drafts);
}

/// orm.md, automatic eager loading.
Future<ModelCollection<Post>> autoload() async {
  // #region orm-autoload
  Model.automaticallyEagerLoad = true;

  final posts = await Post.all();
  for (final post in posts) {
    await post.load(Post.rels.author); // One query for the whole loop.
  }
  // #endregion orm-autoload
  return posts;
}

/// orm.md, "Nested existence queries".
Future<ModelCollection<User>> nestedWhereHas() async {
  // #region orm-nested-where-has
  // Users with at least one approved comment on one of their posts.
  final users = await User.query()
      .whereHas(
        User.rels.posts.comments,
        (q) => q.where(Comment.cols.approved.eq(true)),
      )
      .get();
  // #endregion orm-nested-where-has
  return users;
}

/// orm.md, "Typed relation paths".
Future<ModelCollection<User>> relationPaths() async {
  // #region orm-relation-paths
  final users = await User.query()
      .with_([
        // 'posts.comments.author'
        User.rels.posts.comments.author,
        // 'posts:id,title'
        User.rels.posts.only([Post.cols.id, Post.cols.title]),
      ])
      .whereHas(User.rels.posts.comments)
      .get();
  // #endregion orm-relation-paths
  return users;
}

/// orm.md, "Relation aggregates".
Future<ModelCollection<User>> aggregates() async {
  // #region orm-aggregates
  final users = await User.query()
      .withCount(User.rels.posts)
      .withSum(User.rels.orders, Order.cols.total)
      .withMax({
        User.rels.orders: (ModelQuery<Model> q) =>
            q.where(Order.cols.paid.eq(true)),
      }, Order.cols.total)
      .withExists(User.rels.orders)
      .get();
  // #endregion orm-aggregates
  return users;
}
