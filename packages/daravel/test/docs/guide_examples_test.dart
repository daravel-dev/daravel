// Code samples of the documentation site (docs/guide). Regions marked
// `#region name` are copied into the guides by `dart run tool/docs/generate.dart`,
// so every snippet in the docs compiles and runs (BLUEPRINT_V2 §11.3).
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/html.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

// #region html-layout
/// The site layout (Blade's `@extends('layouts.app')`): every `@yield` and
/// `@stack` is a parameter, and `body` is the default slot.
HtmlDocument appLayout({
  required String title,
  required List<Object?> body,
  List<Object?> head = const [],
  List<Object?> scripts = const [],
  String? csrfToken,
}) => document(
  title: '$title | Example',
  head: [
    link(rel: 'stylesheet', href: '/css/app.css'),
    ...head,
  ],
  // htmx sends these headers with every request from the page.
  bodyAttributes: {
    if (csrfToken != null)
      'hx-headers': jsonEncode({'X-CSRF-TOKEN': csrfToken}),
  },
  [
    header(classes: 'topbar', [
      a(['Home'], href: '/'),
    ]),
    mainEl(id: 'content', body),
    script(src: '/js/htmx.min.js', defer: true),
    ...scripts,
  ],
);

/// A component with named slots (Blade's `<x-card>` with `$title`, the
/// default slot and `<x-slot:actions>`).
Element card({
  required Object? title,
  required List<Object?> body,
  List<Object?>? actions,
}) => article(classes: 'card', [
  h2(classes: 'card-title', [title]),
  div(classes: 'card-body', body),
  if (actions != null) footer(classes: 'card-actions', actions),
]);
// #endregion html-layout

/// mail.md, "Mailables".
final class LogoExample extends Mailable {
  @override
  Envelope envelope() => const Envelope(subject: 'Shipped');

  // #region mail-embed
  @override
  MailContent content() {
    final logo = embed(MailAttachment.file('public/images/logo.png'));
    return MailContent(html: '<img src="$logo" alt="Example Ltd">');
  }

  // #endregion mail-embed
}

// #region htmx
Element postRow(Post post) => tr(id: 'post-${post.id}', [
  td([post.title]),
  td([
    if (post.published)
      'Published'
    else
      button(
        ['Publish'],
        attributes: {
          'hx-post': '/posts/${post.id}/publish',
          'hx-target': 'closest tr',
          'hx-swap': 'outerHTML',
        },
      ),
  ]),
]);

void webRoutes(Router router) {
  router.get('/posts', (request) async {
    final rows = tbody(id: 'posts', [
      for (final post in await Post.all()) postRow(post),
    ]);
    // htmx asks for the rows only; a browser gets the whole page.
    if (request.isHtmx) {
      return rows;
    }
    return appLayout(
      title: 'Posts',
      body: [
        card(
          title: 'Posts',
          body: [
            table([rows]),
          ],
        ),
      ],
    );
  });

  // The answer is the fragment htmx swaps in: the updated row.
  router.post('/posts/{id}/publish', (request) async {
    final post = await Post.findOrFail(request.param<int>('id'));
    await post.update({'published': true});
    return postRow(post);
  });

  // `HX-Redirect` for htmx (which would swap a followed 302 into the
  // target), an ordinary 303 for a plain form.
  router.post('/posts/clear', (request) async {
    await Post.query().delete();
    return htmxRedirect(request, '/posts', status: 303);
  });
}
// #endregion htmx

// #region model
final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['title', 'body', 'published'],
    casts: {'published': Cast.boolean},
    attributes: {'published': false},
    scopes: {
      'published': (query, args) => query.where(Post.cols.published.eq(true)),
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  // <dartisan:statics>
  static ModelQuery<Post> query() => definition.query();
  static Future<Post?> find(Object id) => query().find(id);
  static Future<Post> findOrFail(Object id) => query().findOrFail(id);
  static Future<Post> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static Future<ModelCollection<Post>> all() => query().get();
  static ModelQuery<Post> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  /// The columns of `posts`, for typed queries: `Post.cols.id`.
  static const cols = (
    id: ModelColumn<Post, int>('id'),
    title: ModelColumn<Post, String>('title'),
    body: ModelColumn<Post, String?>('body'),
    published: ModelColumn<Post, bool>('published'),
  );
  int get id => getAttr('id');
  String get title => getAttr('title');
  bool get published => getAttr('published');
  // </dartisan:accessors>
}
// #endregion model

// #region migration
final class CreatePostsTable extends Migration {
  const CreatePostsTable();

  @override
  String get name => '2026_01_01_000000_create_posts_table';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('posts', (table) {
    table.id();
    table.string('title');
    table.text('body').nullable();
    table.boolean('published').defaultTo(false);
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('posts');
}
// #endregion migration

// #region form-request
final class StorePostRequest extends FormRequest {
  const StorePostRequest();

  @override
  Map<String, Object> rules(Request request) => {
    'title': Rules.required().string().max(120),
    'body': Rules.nullable().string(),
    'published': Rules.sometimes().boolean(),
  };
}
// #endregion form-request

// #region resource
final class PostResource extends JsonResource<Post> {
  PostResource(super.resource);

  /// Documents the item for `dartisan openapi:generate` (`.returns(...)`).
  static const Map<String, Object?> schema = {
    'type': 'object',
    'properties': {
      'id': {'type': 'integer'},
      'title': {'type': 'string'},
      'published': {'type': 'boolean'},
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
    'published': resource.published,
  };
}
// #endregion resource

// #region job
final class PublishPost extends Job {
  const PublishPost(this.postId);

  final int postId;

  @override
  String get jobName => 'publish-post';

  @override
  Map<String, Object?> toJson() => {'post_id': postId};

  @override
  Future<void> handle(JobContext ctx) async {
    final post = await Post.findOrFail(postId);
    await post.update({'published': true});
  }
}
// #endregion job

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

final class PostPublished {
  const PostPublished(this.postId);
  final int postId;
}

// #region routing
// routes/api.dart
void apiRoutes(Router router) {
  final posts = PostController();

  router.get('/posts', posts.index).name('posts.index');
  router
      .get('/posts/{post}', posts.show)
      .name('posts.show')
      .whereNumber('post');

  router.group((router) {
    router
        .postValidated('/posts', const StorePostRequest(), posts.store)
        .name('posts.store')
        .returns(PostResource.schema, name: 'Post');
    router
        .patchValidated('/posts/{post}', const StorePostRequest(), posts.update)
        .name('posts.update');
  }, middleware: [Mw.auth(), Mw.throttle('writes')]);
}

// lib/app/http/controllers/post_controller.dart
final class PostController {
  Future<Object?> index(Request request) async => JsonResource.collection(
    await Post.query().scope('published').latest().paginate(),
    PostResource.new,
  );

  Future<Object?> show(Request request) async =>
      PostResource(await Post.findOrFail(request.param<int>('post')));

  Future<Object?> store(Request request, ValidatedData data) async =>
      PostResource(await Post.create(data.toMap())); // 201 Created

  Future<Object?> update(Request request, ValidatedData data) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    await post.update(data.toMap());
    return PostResource(post);
  }
}
// #endregion routing

void inputRoutes(Router router) {
  // #region reading-input
  router.get('/posts', (request) {
    final page = request.queryInt('page', 1); // ?page=2 → 2
    final drafts = request.queryBool('drafts'); // on, 1, true, yes
    final q = request.queryString('q'); // '' when missing
    final tags = request.queryInput['tags']; // ?tags[]=a&tags[]=b → [a, b]
    return {'page': page, 'drafts': drafts, 'q': q, 'tags': tags};
  });

  router
      .post('/posts', (request) {
        final data = request.validated(); // after .rules or .validates
        final title = data.string('title');
        final views = data.maybeInteger('views') ?? 0;
        return {'title': title, 'views': views};
      })
      .rules({
        'title': Rules.required().string(),
        'views': Rules.nullable().integer(),
      });
  // #endregion reading-input
}

void uploadRoutes(Router router) {
  // #region upload
  router.post('/avatar', (request) async {
    final data = await request.validate({
      'avatar': Rules.required().image().max(2048),
    });
    final path = await data.file('avatar').store('avatars', disk: 'public');
    return {'url': Storage.disk('public').url(path)};
  });
  // #endregion upload
}

// #region typed-request
final class StoreNoteRequest extends FormRequest<StoreNoteRequestInput> {
  const StoreNoteRequest();

  static const title = Field<String>('title');
  static const stars = Field<int?>('stars');

  @override
  Map<String, Object> rules(Request request) => {
    title: Rules.required().string(),
    stars: Rules.nullable().integer(),
  };
}

// <dartisan:input>
extension type const StoreNoteRequestInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(StoreNoteRequest.title);
  int? get stars => _data.field(StoreNoteRequest.stars);

  Map<String, Object?> get typed => {'title': title, 'stars': stars};
}
// </dartisan:input>
// #endregion typed-request

Application createApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [
          CreatePostsTable(),
          CreatePersonalAccessTokensTable(),
        ])
        .withJobs([
          JobDefinition(
            'publish-post',
            (json) => PublishPost(json['post_id']! as int),
          ),
        ])
        .withAuth(
          (auth) => auth.token<User>(
            'token',
            ModelUserProvider<User>(User.definition),
          ),
        )
        .withRateLimits((limiter) {
          // #region rate-limit
          limiter.define(
            'writes',
            (request) => Limit.perMinute(30).by(request.ip),
          );
          // #endregion rate-limit
        })
        .withRouting(
          api: apiRoutes,
          apiPrefix: '/api',
          web: webRoutes,
          then: [
            (router) => router.group(inputRoutes, prefix: '/input'),
            (router) => router.group(uploadRoutes, prefix: '/api'),
          ],
        )
        .create();

void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    app = createApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });
  tearDown(() => app.shutdown());

  test('query builder and Eloquent', () async {
    await app.run(() async {
      final (published, titles, count) = await queries();
      expect(published.map((post) => post.title), ['Hello']);
      expect(titles, ['Hello', 'Draft']);
      expect(
        await Post.findOrFail(1),
        isA<Post>().having((post) => post.title, 'title', 'Hello, Daravel'),
      );
      expect(count, 1);
    });
  });

  test('cache, events and queue', () async {
    await app.run(() async {
      final events = Event.fake();
      final jobs = Queue.fake();
      // #region cache-events-queue
      final total = await Cache.remember(
        'posts.count',
        5.minutes,
        () => Post.query().count(),
      );

      await Event.dispatch(const PostPublished(1));
      await Queue.dispatch(const PublishPost(1)).onQueue('posts');
      // #endregion cache-events-queue
      expect(total, 0);
      events.assertDispatched<PostPublished>();
      jobs.assertPushedOn<PublishPost>('posts');
    });
  });

  test('a fake queue: the assertions are methods of the fake', () async {
    await app.run(() async {
      // #region queue-fake
      final jobs = Queue.fake();
      await Queue.dispatch(const PublishPost(1)).onQueue('posts');
      jobs.assertPushed<PublishPost>((job) => job.postId == 1);
      // #endregion queue-fake
      expect(jobs.pushedTimes<PublishPost>(), 1);
      expect(
        () => jobs.assertPushed<PublishPost>((job) => job.postId == 2),
        throwsStateError,
      );
    });
  });

  test('the job publishes its post', () async {
    await app.run(() async {
      final post = await Post.create({'title': 'Hello'});
      await Queue.dispatch(PublishPost(post.id)); // the sync queue
      expect((await Post.findOrFail(post.id)).published, isTrue);
    });
  });

  test('strings, helpers and collections', () async {
    // #region support
    Str.slug('Laravel & Dart: Hello!'); // laravel-dart-hello
    Str.snake('emailVerifiedAt'); // email_verified_at
    Str.plural('category'); // categories
    Str.limit('The quick brown fox', 9); // The quick...
    Str.mask('ana@example.com', '*', 3); // ana************

    final rows = [
      {'id': 1, 'role': 'admin', 'total': 10},
      {'id': 2, 'role': 'editor', 'total': 5},
      {'id': 3, 'role': 'admin', 'total': 7},
    ];
    rows.pluck('id'); // [1, 2, 3]
    rows.groupBy((row) => row['role']); // {admin: [...], editor: [...]}
    rows.sumBy((row) => row['total'] as int); // 22
    rows.sortByDesc((row) => row['total'] as int).pluck('id'); // [1, 3, 2]

    final rate = await retry(3, fetchRate);
    final cached = await rescue(() => fetchRate(0), fallback: 1.0);
    blank('  '); // true
    dataGet({
      'user': {'name': 'Ana'},
    }, 'user.name'); // Ana
    // #endregion support
    expect(Str.slug('Laravel & Dart: Hello!'), 'laravel-dart-hello');
    expect(Str.snake('emailVerifiedAt'), 'email_verified_at');
    expect(Str.plural('category'), 'categories');
    expect(Str.limit('The quick brown fox', 9), 'The quick...');
    expect(Str.mask('ana@example.com', '*', 3), 'ana************');
    expect(rows.pluck('id'), [1, 2, 3]);
    expect(rows.groupBy((row) => row['role']).keys, ['admin', 'editor']);
    expect(rows.sumBy((row) => row['total'] as int), 22);
    expect(rows.sortByDesc((row) => row['total'] as int).pluck('id'), [
      1,
      3,
      2,
    ]);
    expect(blank('  '), isTrue);
    expect(
      dataGet({
        'user': {'name': 'Ana'},
      }, 'user.name'),
      'Ana',
    );
    expect(rate, 15600.0);
    expect(cached, 1.0);
  });

  test('HTML layout, slots and htmx fragments', () async {
    final post = await app.run(
      () => Post.create({'title': 'Hello <b>', 'published': false}),
    );
    const htmx = {'HX-Request': 'true'};

    final page = (await client.get('/posts')).assertOk();
    page
        .assertSee('<!doctype html>')
        .assertSee('<title>Posts | Example</title>')
        .assertSee('<article class="card"><h2 class="card-title">Posts</h2>')
        .assertSee('<td>Hello &lt;b&gt;</td>')
        .assertSee('<script src="/js/htmx.min.js" defer></script>');

    (await client.get(
      '/posts',
      headers: htmx,
    )).assertOk().assertHeader('content-type', 'text/html; charset=utf-8');
    final fragment = (await client.get('/posts', headers: htmx)).body;
    expect(fragment, startsWith('<tbody id="posts"><tr id="post-${post.id}">'));

    (await client.post(
      '/posts/${post.id}/publish',
      headers: htmx,
    )).assertOk().assertSee('<td>Published</td>');

    (await client.post(
      '/posts/clear',
      headers: htmx,
    )).assertOk().assertHeader('hx-redirect', '/posts');
    (await client.post('/posts/clear')).assertRedirect('/posts');

    final layout = appLayout(
      title: 'Home',
      csrfToken: 'tok',
      body: [
        card(title: 'Hi', body: ['x'], actions: ['y']),
      ],
    ).render();
    expect(layout, contains('<body hx-headers="{&quot;X-CSRF-TOKEN&quot;:'));
    expect(layout, contains('<footer class="card-actions">y</footer>'));
  });

  test('HTTP feature test', () async {
    await app.run(() => Post.create({'title': 'Hello', 'published': true}));
    // #region testing
    (await client.get('/api/posts'))
        .assertOk()
        .assertJsonPath('data.0.title', 'Hello')
        .assertJsonPath('meta.total', 1);

    (await client.post(
      '/api/posts',
      json: {'title': 'x'},
    )).assertUnauthorized().assertJsonPath('message', 'Unauthenticated.');

    (await client.get('/api/posts/99')).assertNotFound();
    // #endregion testing
  });

  test('routes name controller actions', () async {
    final ana = User()..setAttr('id', 1);

    final created =
        (await client
                .actingAs(ana)
                .post('/api/posts', json: {'title': 'Hello'}))
            .assertCreated();
    created
        .assertJsonPath('data.title', 'Hello')
        .assertJsonPath('data.published', false);
    final id = dataGet(created.json, 'data.id');

    (await client.get('/api/posts/$id'))
        .assertOk()
        .assertJsonPath('data.title', 'Hello');
    (await client.actingAs(ana).post('/api/posts', json: {}))
        .assertUnprocessable()
        .assertJsonValidationErrors(['title']);
    expect(
      app.router.url('posts.show', params: {'post': id}),
      '/api/posts/$id',
    );

    (await client.patch(
      '/api/posts/$id',
      json: {'title': 'Hello again'},
    )).assertUnauthorized();
    (await client
            .actingAs(ana)
            .patch('/api/posts/$id', json: {'title': 'Hello again'}))
        .assertOk()
        .assertJsonPath('data.title', 'Hello again');
    (await client.actingAs(ana).patch('/api/posts/99', json: {'title': 'x'}))
        .assertNotFound();
  });

  test('reading input', () async {
    (await client.get('/input/posts?page=2&drafts=on&tags[]=a&tags[]=b'))
        .assertOk()
        .assertExactJson({
          'page': 2,
          'drafts': true,
          'q': '',
          'tags': ['a', 'b'],
        });
    (await client.get('/input/posts'))
        .assertExactJson({'page': 1, 'drafts': false, 'q': '', 'tags': null});

    (await client.post(
      '/input/posts',
      json: {'title': 'Hello'},
    )).assertOk().assertExactJson({'title': 'Hello', 'views': 0});
    (await client.post(
      '/input/posts',
      json: {'title': 'Hello', 'views': '7'},
    )).assertExactJson({'title': 'Hello', 'views': 7});
    (await client.post(
      '/input/posts',
      json: {'views': 'many'},
    )).assertUnprocessable().assertJsonValidationErrors(['title', 'views']);
  });

  test('file uploads', () async {
    final disk = await app.run(() => Storage.fake('public'));

    // #region upload-test
    final response = await client.post(
      '/api/avatar',
      files: {
        'avatar': UploadedFile.fake.image('me.png', kilobytes: 120),
        'photos': [
          UploadedFile.fake.image('1.png'),
          UploadedFile.fake.image('2.gif'),
        ],
      },
    );
    response.assertOk();
    // #endregion upload-test

    expect(dataGet(response.json, 'url'), contains('/avatars/'));
    expect(await disk.files('avatars'), hasLength(1));

    (await client.post(
      '/api/avatar',
      files: {'avatar': UploadedFile.fake.create('notes.txt', kilobytes: 1)},
    )).assertUnprocessable().assertJsonValidationErrors(['avatar']);
    (await client.post(
      '/api/avatar',
      files: {'avatar': UploadedFile.fake.image('big.png', kilobytes: 3000)},
    )).assertUnprocessable().assertJsonValidationErrors(['avatar']);
  });

  test('a mail embeds the image it shows', () {
    final message = LogoExample().build(
      defaultFrom: MailAddress('noreply@example.com'),
    );
    final logo = message.attachments.single;
    expect(logo.filename, 'logo.png');
    expect(message.html, contains('src="cid:${logo.contentId}"'));
  });

  // #region typed-request-test
  test('StoreNoteRequest reads every field as its declared type', () async {
    await expectFormRequestTyped(const StoreNoteRequest(), {
      'title': 'Hello',
      'stars': '4',
    }, read: (input) => input.typed);
  });
  // #endregion typed-request-test

  test('a typed request converts its input', () async {
    final input = await const StoreNoteRequest().validateRequest(
      Request.fake(method: 'POST', json: {'title': 'Hello', 'stars': '4'}),
    );
    expect(input.title, 'Hello');
    expect(input.stars, 4);
    final noStars = await const StoreNoteRequest().validateRequest(
      Request.fake(method: 'POST', json: {'title': 'Hello'}),
    );
    expect(noStars.stars, isNull);
  });
}

/// database.md, "Querying".
Future<(ModelCollection<Post>, Object, int)> queries() async {
  // #region query
  await Post.create({'title': 'Hello', 'published': true});
  await DB.table('posts').insert({'title': 'Draft'});

  final published = await Post.where(Post.cols.published.eq(true))
      .orderByDesc(Post.cols.id)
      .get();
  final titles = await DB.table('posts').orderBy('id').pluck('title');
  final count = await Post.query().scope('published').count();

  await DB.transaction(() async {
    final post = await Post.findOrFail(1);
    await post.update({'title': 'Hello, Daravel'});
  });
  // #endregion query
  return (published, titles, count);
}

/// Fails twice, then answers (the `retry` example).
double fetchRate(int attempt) {
  if (attempt > 0 && attempt < 3) {
    throw StateError('timeout');
  }
  if (attempt == 0) {
    throw StateError('offline');
  }
  return 15600.0;
}
