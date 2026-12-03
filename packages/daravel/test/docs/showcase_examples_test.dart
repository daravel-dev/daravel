// The code of the "Laravel ↔ Daravel at a glance" table of README.md and
// README.id.md. The regions marked `#region showcase-*` compile and run
// here, and the last test fails when a README shows other code than its
// region, so the first code a reader sees is code that works.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

// -- Models, with the members `dartisan model:sync` writes -----------------

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'active'],
    casts: {'active': Cast.boolean},
    relations: {
      'posts': () =>
          HasMany<Post>(() => Post.definition, foreignKey: 'user_id'),
      'roles': () => BelongsToMany<Role>(
        () => Role.definition,
        pivotTable: 'role_user',
        foreignPivotKey: 'user_id',
        relatedPivotKey: 'role_id',
      ),
    },
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static ModelQuery<User> query() => definition.query();

  static const cols = (
    id: ModelColumn<User, int>('id'),
    name: ModelColumn<User, String>('name'),
    email: ModelColumn<User, String>('email'),
    active: ModelColumn<User, bool>('active'),
  );

  static const rels = (
    posts: RelationToken<User, Post>('posts'),
    roles: RelationToken<User, Role>('roles'),
  );

  int get id => getAttr('id');

  static Future<User> createWith({
    required String name,
    required String email,
    bool? active,
  }) => definition.query().create(<String, Object?>{
    'name': name,
    'email': email,
    'active': ?active,
  });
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

  static Future<Role> createWith({required String name}) =>
      definition.query().create(<String, Object?>{'name': name});
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['user_id', 'title', 'body'],
    relations: {
      'comments': () =>
          HasMany<Comment>(() => Comment.definition, foreignKey: 'post_id'),
    },
    observers: [const PostObserver()],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static const rels = (comments: RelationToken<Post, Comment>('comments'));

  int get id => getAttr('id');
  String get title => getAttr('title');
  String get body => getAttr('body');

  static Future<Post> createWith({
    required String title,
    required String body,
    int? userId,
  }) => definition.query().create(<String, Object?>{
    'title': title,
    'body': body,
    'user_id': ?userId,
  });
}

/// The relations of [Post] after any relation path that ends at one: the
/// path, then `comments` (as `dartisan model:sync` writes it).
extension PostRelationPath<Root extends Model> on RelationToken<Root, Post> {
  /// The path, then `comments`: `<path>.comments`.
  RelationToken<Root, Comment> get comments => nested(Post.rels.comments);
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition = ModelDefinition<Comment>(
    table: 'comments',
    factory: Comment.new,
    fillable: ['post_id', 'body'],
  );

  @override
  ModelDefinition<Comment> get modelDefinition => Comment.definition;

  static Future<Comment> createWith({
    required int postId,
    required String body,
  }) => definition.query().create(<String, Object?>{
    'post_id': postId,
    'body': body,
  });
}

final class Order extends Model {
  static final ModelDefinition<Order> definition = ModelDefinition<Order>(
    table: 'orders',
    factory: Order.new,
    fillable: ['user_id', 'total'],
  );

  @override
  ModelDefinition<Order> get modelDefinition => Order.definition;

  int get id => getAttr('id');

  static Future<Order> createWith({required int total, required int userId}) =>
      definition.query().create(<String, Object?>{
        'total': total,
        'user_id': userId,
      });
}

/// A new post is published by a queued job.
final class PostObserver extends ModelObserver<Post> {
  const PostObserver();

  @override
  Future<bool?> created(Post model) async {
    await Queue.dispatch(PublishPost(model.id));
    return null;
  }
}

final class CreateShowcaseTables extends Migration {
  const CreateShowcaseTables();

  @override
  String get name => '2026_01_01_000000_create_showcase_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.boolean('active').defaultTo(true);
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
      table.integer('user_id').nullable();
      table.string('title');
      table.text('body');
      table.timestamps();
    });
    await schema.create('comments', (table) {
      table.id();
      table.integer('post_id');
      table.text('body');
      table.timestamps();
    });
    await schema.create('orders', (table) {
      table.id();
      table.integer('user_id');
      table.integer('total');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in const [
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

// -- The typed form request, as `dartisan request:sync` writes its input ---

final class StorePostRequest extends FormRequest<StorePostInput> {
  const StorePostRequest();

  static const title = Field<String>('title');
  static const body = Field<String>('body');

  @override
  Map<String, Object> rules(Request request) => {
    title: [Rules.required(), Rules.string(), Rules.max(120)],
    body: [Rules.required(), Rules.string()],
  };
}

extension type const StorePostInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(StorePostRequest.title);
  String get body => _data.field(StorePostRequest.body);
}

final class PostResource extends JsonResource<Post> {
  PostResource(super.resource);

  static const Map<String, Object?> schema = {
    'type': 'object',
    'properties': {
      'id': {'type': 'integer'},
      'title': {'type': 'string'},
      'body': {'type': 'string'},
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
    'body': resource.body,
  };
}

final class PostController {
  const PostController();

  // #region showcase-routes-handler
  Future<Object?> store(Request request, StorePostInput data) async {
    final post = await Post.createWith(title: data.title, body: data.body);

    return PostResource(post); // 201 Created
  }

  // #endregion showcase-routes-handler
}

final class SearchController {
  const SearchController();

  Future<Object?> index(Request request) async => {
    'query': request.queryInput['q'],
  };
}

final class PublishPost extends Job {
  const PublishPost(this.postId);

  final int postId;

  @override
  String get jobName => 'publish-post';

  @override
  Map<String, Object?> toJson() => {'post_id': postId};

  @override
  Future<void> handle(JobContext ctx) async {}
}

final class SendReceipt extends Job {
  const SendReceipt(this.orderId);

  final int orderId;

  @override
  String get jobName => 'send-receipt';

  @override
  Map<String, Object?> toJson() => {'order_id': orderId};

  /// The orders whose receipt was sent, in order.
  static final List<int> sent = <int>[];

  @override
  Future<void> handle(JobContext ctx) async => sent.add(orderId);
}

abstract final class Stats {
  static int computed = 0;

  static Future<Map<String, int>> compute() async {
    computed++;
    return {'posts': await Post.definition.query().count()};
  }
}

abstract final class Report {
  static int built = 0;

  static Future<void> build() async {
    built++;
  }
}

void apiRoutes(Router router) {
  const posts = PostController();
  const search = SearchController();
  // #region showcase-routes
  router
      .postValidated('/posts', const StorePostRequest(), posts.store)
      .middleware([Mw.auth(), Mw.throttle('posts')])
      .returns(PostResource.schema, name: 'Post');
  // #endregion showcase-routes

  // #region showcase-throttle
  router.get('/search', search.index).middleware([
    Mw.throttleLimit(maxAttempts: 60),
  ]);
  // #endregion showcase-throttle
}

Application createApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [
          CreateShowcaseTables(),
          CreatePersonalAccessTokensTable(),
        ])
        .withJobs([
          JobDefinition(
            'publish-post',
            (json) => PublishPost(json['post_id']! as int),
          ),
          JobDefinition(
            'send-receipt',
            (json) => SendReceipt(json['order_id']! as int),
          ),
        ])
        .withAuth(
          (auth) => auth.token<User>(
            'token',
            ModelUserProvider<User>(User.definition),
          ),
        )
        .withRateLimits((limiter) {
          limiter.define(
            'posts',
            (request) => Limit.perMinute(30).by(request.ip),
          );
        })
        .withRouting(api: apiRoutes, apiPrefix: '/api')
        .create();

/// The lines of [region] in [source], without their common indentation and
/// without blank lines at either end (as `tool/docs/generate.dart` cuts
/// them).
String regionOf(String source, String region, String path) {
  final lines = source.split('\n').map((l) => l.trimRight()).toList();
  final start = lines.indexOf(
    lines.firstWhere(
      (l) => l.trim() == '// #region $region',
      orElse: () => fail('No region [$region] in $path.'),
    ),
  );
  final end = lines.indexWhere((l) => l.trim() == '// #endregion $region');
  expect(end, greaterThan(start), reason: 'Region [$region] in $path.');
  var body = lines.sublist(start + 1, end);
  while (body.isNotEmpty && body.first.isEmpty) {
    body = body.sublist(1);
  }
  while (body.isNotEmpty && body.last.isEmpty) {
    body = body.sublist(0, body.length - 1);
  }
  final indent = body
      .where((l) => l.isNotEmpty)
      .map((l) => l.length - l.trimLeft().length)
      .reduce((a, b) => a < b ? a : b);
  return body.map((l) => l.isEmpty ? l : l.substring(indent)).join('\n');
}

void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    Stats.computed = 0;
    Report.built = 0;
    SendReceipt.sent.clear();
    app = createApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });
  tearDown(() => app.shutdown());

  test('routes and validation: a typed input, 201, 422 and 401', () async {
    final user = await app.run(
      () => User.createWith(name: 'Ana', email: 'ana@example.com'),
    );
    await app.run(() async => Queue.fake());

    (await client.post(
      '/api/posts',
      json: {'title': 'Hello', 'body': 'World'},
    )).assertUnauthorized();

    (await client.actingAs(user).post('/api/posts', json: {'title': 'Hello'}))
        .assertStatus(422)
        .assertJsonPath('errors.body.0', 'The body field is required.');

    (await client
            .actingAs(user)
            .post('/api/posts', json: {'title': 'Hello', 'body': 'World'}))
        .assertCreated()
        .assertJsonPath('data.title', 'Hello')
        .assertJsonPath('data.body', 'World');
  });

  test('models and relations: typed columns, relation paths, sync', () async {
    await app.run(() async {
      final user = await User.createWith(name: 'Ana', email: 'ana@example.com');
      await User.createWith(
        name: 'Budi',
        email: 'budi@example.com',
        active: false,
      );
      for (final name in const ['reader', 'author', 'editor']) {
        await Role.createWith(name: name);
      }
      Queue.fake();
      final post = await Post.createWith(
        title: 'Hello',
        body: 'World',
        userId: user.id,
      );
      await Comment.createWith(postId: post.id, body: 'First');

      // #region showcase-models
      final users = await User.query()
          .with_([User.rels.posts.comments])
          .withCount(User.rels.posts)
          .where(User.cols.active.eq(true))
          .paginate();

      await user.sync('roles', [2, 3]);
      // #endregion showcase-models

      expect(users.total, 1);
      final loaded = users.items.single;
      expect(loaded.id, user.id);
      expect(loaded.getAttr<int>('posts_count'), 1);
      expect(loaded.relationLoaded('posts'), isTrue);
      expect(User.rels.posts.comments, 'posts.comments');
      expect(await DB.table('role_user').orderBy('role_id').pluck('role_id'), [
        2,
        3,
      ]);
    });
  });

  test('transactions and queues: the job waits for the commit', () async {
    await app.run(() async {
      final user = await User.createWith(name: 'Ana', email: 'ana@example.com');
      const data = (total: 125000);

      // #region showcase-transactions
      await DB.transaction(() async {
        final order = await Order.createWith(
          total: data.total,
          userId: user.id,
        );

        // Dispatched after the outer commit.
        await Queue.dispatch(SendReceipt(order.id)).onQueue('emails');
      });
      // #endregion showcase-transactions

      // The queue of the test is `sync`, the real one: the job ran, once.
      final orderId = await DB.table('orders').value<int>('id');
      expect(SendReceipt.sent, [orderId]);

      // What the comment in the region says: nothing is pushed before the
      // commit, and nothing at all when the transaction rolls back.
      await DB.transaction(() async {
        await Queue.dispatch(const SendReceipt(7)).onQueue('emails');
        expect(SendReceipt.sent, [orderId], reason: 'not before the commit');
      });
      expect(SendReceipt.sent, [orderId, 7]);

      await expectLater(
        DB.transaction(() async {
          await Queue.dispatch(const SendReceipt(8)).onQueue('emails');
          throw StateError('rolled back');
        }),
        throwsStateError,
      );
      expect(SendReceipt.sent, [orderId, 7], reason: 'dropped on rollback');

      // The queue the job goes to (a fake records at the dispatch).
      final queue = Queue.fake();
      await Queue.dispatch(const SendReceipt(9)).onQueue('emails');
      queue.assertPushedOn<SendReceipt>('emails');
    });
  });

  test('cache, locks and limits: 60 a minute, then 429', () async {
    await app.run(() async {
      // #region showcase-cache
      final stats = await Cache.remember(
        'stats',
        const Duration(minutes: 1),
        Stats.compute,
      );

      await Cache.lock('report')
          .block(const Duration(seconds: 5), Report.build);
      // #endregion showcase-cache

      expect(stats, {'posts': 0});
      await Cache.remember('stats', const Duration(minutes: 1), Stats.compute);
      expect(Stats.computed, 1);
      expect(Report.built, 1);
    });

    for (var i = 0; i < 60; i++) {
      (await client.get('/api/search?q=tea')).assertOk();
    }
    (await client.get('/api/search?q=tea')).assertStatus(429);
  });

  test('testing: the kernel in memory, a queue fake', () async {
    final user = await app.run(
      () => User.createWith(name: 'Ana', email: 'ana@example.com'),
    );

    // #region showcase-testing
    final queue = Queue.fake();

    (await client
            .actingAs(user)
            .post('/api/posts', json: {'title': 'Hello', 'body': 'World'}))
        .assertCreated()
        .assertJsonPath('data.title', 'Hello');

    queue.assertPushed<PublishPost>();
    // #endregion showcase-testing
  });

  test('README.md and README.id.md show the code of these regions', () {
    // From packages/daravel, where the tests run.
    final root = p.normalize(p.join(Directory.current.path, '..', '..'));
    String read(String path) =>
        File(p.join(root, path)).readAsStringSync().replaceAll('\r\n', '\n');
    const own = 'packages/daravel/test/docs/showcase_examples_test.dart';
    const mcp = 'packages/daravel_mcp/test/guide_examples_test.dart';
    const regions = [
      (own, 'showcase-routes'),
      (own, 'showcase-routes-handler'),
      (own, 'showcase-models'),
      (own, 'showcase-transactions'),
      (own, 'showcase-cache'),
      (own, 'showcase-throttle'),
      (own, 'showcase-testing'),
      (mcp, 'mcp-tool'),
    ];
    for (final readme in const ['README.md', 'README.id.md']) {
      final text = read(readme);
      for (final (path, region) in regions) {
        final code = regionOf(read(path), region, path);
        // Not `contains(code)`: its failure prints the whole README.
        expect(
          text.contains(code),
          isTrue,
          reason:
              '$readme must show the region [$region] of $path as it is:\n'
              '$code',
        );
      }
    }
  });
}
