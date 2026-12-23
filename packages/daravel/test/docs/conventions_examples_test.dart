// The code of docs/conventions.md: what an AI agent reads before it writes
// Daravel code (the `conventions` tool of `dartisan mcp:serve` and of
// mcp.daravel.dev, and AGENTS.md). Its blocks are include blocks of the
// regions below, and the last test keeps its code spans to code of this
// file, so the text cannot teach an API that does not compile.
//
// An agent reads all of it each time: keep the regions short.

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

// With the columns `dartisan new` gives it.
final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'password'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  int get id => getAttr('id');

  static Future<User> createWith({
    required String name,
    required String email,
    required String password,
  }) => definition.query().create({
    'name': name,
    'email': email,
    'password': password,
  });
}

// The members below the definition are what `dartisan make:model` and
// `dartisan model:sync` write.
final class Post extends Model {
  // #region model
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['user_id', 'title', 'published'],
    casts: {'published': Cast.boolean},
    relations: {'user': () => BelongsTo<User>(() => User.definition)},
  );
  // #endregion model

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static ModelQuery<Post> query() => definition.query();
  static Future<Post> findOrFail(Object id) => query().findOrFail(id);

  static const cols = (
    id: ModelColumn<Post, int>('id'),
    userId: ModelColumn<Post, int>('user_id'),
    title: ModelColumn<Post, String>('title'),
    published: ModelColumn<Post, bool>('published'),
  );

  static const rels = (user: RelationToken<Post, User>('user'));

  static Future<Post> createWith({
    required int userId,
    required String title,
    bool? published,
  }) => definition.query().create({
    'user_id': userId,
    'title': title,
    'published': ?published,
  });

  Future<bool> updateWith({String? title}) => update({'title': ?title});

  int get id => getAttr('id');
  String get title => getAttr('title');

  User? get user => related('user');
  Future<User?> loadUser() async {
    await load([rels.user]);
    return user;
  }
}

final class CreateConventionsTables extends Migration {
  const CreateConventionsTables();

  @override
  String get name => '2026_01_01_000000_create_conventions_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.string('password');
      table.timestamps();
    });
    await schema.create('posts', (table) {
      table.id();
      table.integer('user_id');
      table.string('title');
      table.boolean('published').defaultTo(false);
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('posts');
    await schema.dropIfExists('users');
  }
}

// #region request
final class StorePostRequest extends FormRequest<StorePostRequestInput> {
  const StorePostRequest();

  static const title = Field<String>('title');

  @override
  Map<String, Object> rules(Request request) => {
    title: Rules.required().string().max(120),
  };
}
// #endregion request

/// Written by `dartisan request:sync` from the fields.
extension type const StorePostRequestInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(StorePostRequest.title);
}

final class PostResource extends JsonResource<Post> {
  PostResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
  };
}

final class PostController {
  // #region controller
  Future<Object?> store(Request request, StorePostRequestInput data) async {
    final user = await request.user<User>() ?? abort(401);
    return PostResource(
      await Post.createWith(userId: user.id, title: data.title),
    );
  }
  // #endregion controller
}

void apiRoutes(Router router) {
  final posts = PostController();
  // #region route
  router
      .postValidated('/posts', const StorePostRequest(), posts.store)
      .name('posts.store')
      .middleware([Mw.auth()]);
  // #endregion route
}

/// A project whose `.env` names a database of its own, as a developer's
/// does: no test may open it.
final Directory project = Directory.systemTemp.createTempSync('conventions_');
final File envDatabase = File('${project.path}/dev.sqlite');

/// With the parameters of the `createApp` that `dartisan new` writes, so a
/// block that leaves `testEnv()` out runs on the database of `.env`, here
/// as in a project.
Application createApp({String? basePath, Map<String, String>? env}) =>
    Application.configure(basePath: basePath ?? project.path)
        .withEnv(env ?? const <String, String>{})
        .withMigrations(const [
          CreateConventionsTables(),
          CreatePersonalAccessTokensTable(),
        ])
        .withAuth(
          (auth) => auth.token<User>(
            'token',
            ModelUserProvider<User>(User.definition),
          ),
        )
        .withRouting(api: apiRoutes, apiPrefix: '/api')
        .create();

Future<(LengthAwarePaginator<Post>, Post)> queries(int id) async {
  // #region queries
  final posts = await Post.query()
      .with_([Post.rels.user])
      .where(Post.cols.published.eq(true))
      .orderByDesc(Post.cols.id)
      .paginate(perPage: 15);
  final post = await Post.findOrFail(id);
  await post.updateWith(title: 'New title');
  // #endregion queries
  return (posts, post);
}

void main() {
  File('${project.path}/.env').writeAsStringSync(
    'APP_ENV=local\nDB_CONNECTION=sqlite\nDB_DATABASE=dev.sqlite\n',
  );
  tearDownAll(() => project.deleteSync(recursive: true));

  // #region test
  final db = refreshDatabase(() => createApp(env: testEnv()));

  db.test('a user stores a post', () async {
    final user = await User.createWith(
      name: 'Ana',
      email: 'ana@example.com',
      password: await Hash.make('secret-123'),
    );
    final client = db.client.actingAs(user);

    (await client.post('/api/posts', json: {'title': 'Hi'})).assertCreated();
    await assertDatabaseHas('posts', {'title': 'Hi', 'user_id': user.id});

    (await client.post('/api/posts', json: {})).assertInvalid(['title']);
  });
  // #endregion test

  db.test('the taught test never opens the database of .env', () {
    expect(envDatabase.existsSync(), isFalse);
    expect(db.app.env.maybeString('APP_ENV'), 'testing');
  });

  db.test('a guest is refused', () async {
    (await db.client.post(
      '/api/posts',
      json: {'title': 'Hi'},
    )).assertUnauthorized();
  });

  db.test('queries: published posts with their user, one renamed', () async {
    final user = await User.createWith(
      name: 'Ana',
      email: 'ana@example.com',
      password: 'secret-123',
    );
    final draft = await Post.createWith(userId: user.id, title: 'Draft');
    await Post.createWith(userId: user.id, title: 'One', published: true);

    final (posts, post) = await queries(draft.id);
    expect(posts.items.map((post) => post.title), ['One']);
    expect(posts.items.single.user?.id, user.id);
    expect(post.title, 'New title');
    await assertDatabaseHas('posts', {'id': draft.id, 'title': 'New title'});
  });

  db.test('a relation is not loaded by reading it', () async {
    final user = await User.createWith(
      name: 'Ana',
      email: 'ana@example.com',
      password: 'secret-123',
    );
    await Post.createWith(userId: user.id, title: 'One');

    final post = await Post.query().firstOrFail();
    expect(() => post.user, throwsStateError);
    await post.loadUser();
    expect(post.user?.id, user.id);
  });

  db.test('Clock.now() stands still after freezeTime()', () async {
    final frozen = freezeTime();
    expect(Clock.now(), frozen);
    travel(1.hours);
    expect(Clock.now(), frozen.add(1.hours));
  });

  db.test('a nested transaction is a savepoint; dispatchAfterCommit waits for '
      'the outer commit', () async {
    final heard = <String>[];
    Event.listen<String>((event) => heard.add(event));
    await DB.transaction(() async {
      await User.createWith(
        name: 'Ana',
        email: 'ana@example.com',
        password: 'secret-123',
      );
      await Event.dispatchAfterCommit('saved');
      await expectLater(
        DB.transaction(() async {
          await User.createWith(
            name: 'Budi',
            email: 'budi@example.com',
            password: 'secret-123',
          );
          throw const FormatException('inner');
        }),
        throwsFormatException,
      );
      expect(heard, isEmpty);
    });
    expect(heard, ['saved']);
    await assertDatabaseCount('users', 1);
  });

  // The text itself: no Dart block outside an include block, and no code
  // span that is not code of this file, a command, a path or a table.
  test('docs/conventions.md holds only code of this file', () {
    final markdown = File('../../docs/conventions.md').readAsStringSync();
    final prose = markdown.replaceAll(
      RegExp(
        r'<!-- include: packages/daravel/test/docs/conventions_examples_test'
        r'\.dart#[\w-]+ -->\n.*?<!-- /include -->',
        dotAll: true,
      ),
      '',
    );
    expect(prose, isNot(contains('```')));

    // Without the comments, so a name in one does not vouch for itself.
    final code = File('test/docs/conventions_examples_test.dart')
        .readAsLinesSync()
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');
    // Commands, comments, rule and table names, and paths.
    final notDart = RegExp(r'^(dartisan|dart) |^--|^// |^[a-z]+(_[a-z]+)+$|/');
    final spans = [
      for (final span in RegExp('`([^`]+)`').allMatches(prose)) span[1]!,
    ];
    expect(spans, isNotEmpty);
    expect([
      for (final span in spans)
        if (!notDart.hasMatch(span) && !code.contains(span)) span,
    ], isEmpty);
  });
}
