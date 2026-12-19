// dart format width=66
// Strings or typed: the same code written with the strings
// Laravel taught (middleware aliases, column and relation names,
// rule strings) and with Daravel's typed forms (`Mw`, `cols`,
// `rels`, the `Rules` chain, the duration shorthand). Both are
// Daravel. The regions `strings-<pair>` and `typed-<pair>` are
// the "Strings or typed" section of the guide's "Getting started"
// page (include blocks) and the panel of the same name on
// daravel.dev (tool/docs/landing.dart reads them). Each test
// below runs both forms of a pair and checks that they do the
// same thing: the same SQL and bindings, the same middleware and
// statuses, the same validation errors, the same Duration. The
// last test keeps the code spans of the guide's table of
// equivalents to code of these regions.
//
// The width above keeps the regions narrow: on daravel.dev two of
// them stand side by side, and each pane shows a whole line of 64
// columns.

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

// -- Models, with members `dartisan model:sync` writes: typed
// -- columns, relation tokens, relation paths -------------------

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition =
      ModelDefinition<User>(
        table: 'users',
        factory: User.new,
        fillable: ['name', 'email'],
        relations: {
          'posts': () => HasMany<Post>(
            () => Post.definition,
            foreignKey: 'user_id',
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
  );

  static const rels = (posts: RelationToken<User, Post>('posts'));

  int get id => getAttr('id');

  static Future<User> createWith({
    required String name,
    required String email,
  }) => definition.query().create(<String, Object?>{
    'name': name,
    'email': email,
  });
}

final class Post extends Model {
  static final ModelDefinition<Post> definition =
      ModelDefinition<Post>(
        table: 'posts',
        factory: Post.new,
        fillable: ['user_id', 'title', 'published'],
        casts: {'published': Cast.boolean},
        relations: {
          'comments': () => HasMany<Comment>(
            () => Comment.definition,
            foreignKey: 'post_id',
          ),
        },
      );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static ModelQuery<Post> query() => definition.query();

  static const cols = (
    id: ModelColumn<Post, int>('id'),
    userId: ModelColumn<Post, int>('user_id'),
    title: ModelColumn<Post, String>('title'),
    published: ModelColumn<Post, bool>('published'),
  );

  static const rels = (
    comments: RelationToken<Post, Comment>('comments'),
  );

  int get id => getAttr('id');

  static Future<Post> createWith({
    required int userId,
    required String title,
    required bool published,
  }) => definition.query().create(<String, Object?>{
    'user_id': userId,
    'title': title,
    'published': published,
  });
}

/// The relations of [Post] after a relation path that ends at
/// one.
extension PostRelationPath<Root extends Model>
    on RelationToken<Root, Post> {
  /// The path, then `comments`: `<path>.comments`.
  RelationToken<Root, Comment> get comments =>
      nested(Post.rels.comments);
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition =
      ModelDefinition<Comment>(
        table: 'comments',
        factory: Comment.new,
        fillable: ['post_id', 'body'],
      );

  @override
  ModelDefinition<Comment> get modelDefinition =>
      Comment.definition;

  static Future<Comment> createWith({
    required int postId,
    required String body,
  }) => definition.query().create(<String, Object?>{
    'post_id': postId,
    'body': body,
  });
}

final class CreateStringsAndTypedTables extends Migration {
  const CreateStringsAndTypedTables();

  @override
  String get name =>
      '2026_01_01_000000_create_strings_and_typed_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.timestamps();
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
      table.text('body');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in const ['comments', 'posts', 'users']) {
      await schema.dropIfExists(table);
    }
  }
}

abstract final class Stats {
  static int computed = 0;

  static Future<Map<String, int>> compute() async {
    computed++;
    return {'posts': await Post.query().count()};
  }
}

// -- Middleware: aliases, or `Mw` tokens ------------------------

Future<Object?> feed(Request request) async => {
  'posts': <Object?>[],
};

void stringsMiddleware(Router router) {
  // #region strings-middleware
  router.get('/feed', feed).middleware(['auth', 'throttle:60,1']);
  // #endregion strings-middleware
}

void typedMiddleware(Router router) {
  // #region typed-middleware
  router.get('/feed', feed).middleware([
    Mw.auth(),
    Mw.throttleLimit(maxAttempts: 60),
  ]);
  // #endregion typed-middleware
}

// -- Queries: column names, or `Post.cols` ----------------------

Future<ModelCollection<Post>> publishedWithStrings() async {
  // #region strings-query
  final posts = await Post.query()
      .where('published', true)
      .orderByDesc('id')
      .get();
  // #endregion strings-query
  return posts;
}

Future<ModelCollection<Post>> publishedTyped() async {
  // #region typed-query
  final posts = await Post.query()
      .where(Post.cols.published.eq(true))
      .orderByDesc(Post.cols.id)
      .get();
  // #endregion typed-query
  return posts;
}

// -- Eager loading: relation names, or `User.rels` --------------

Future<ModelCollection<User>> usersWithStrings() async {
  // #region strings-eager
  final users = await User.query()
      .with_(['posts.comments'])
      .withCount('posts')
      .get();
  // #endregion strings-eager
  return users;
}

Future<ModelCollection<User>> usersTyped() async {
  // #region typed-eager
  final users = await User.query()
      .with_([User.rels.posts.comments])
      .withCount(User.rels.posts)
      .get();
  // #endregion typed-eager
  return users;
}

// -- Validation: rule strings, or the `Rules` chain -------------

Future<Object?> registerWithStrings(Request request) async {
  // #region strings-validation
  final data = await request.validate({
    'name': 'required|string|max:255',
    'email': 'required|email|max:255',
  });
  // #endregion strings-validation
  return {
    'name': data.string('name'),
    'email': data.string('email'),
  };
}

Future<Object?> registerTyped(Request request) async {
  // #region typed-validation
  final data = await request.validate({
    'name': Rules.required().string().max(255),
    'email': Rules.required().email().max(255),
  });
  // #endregion typed-validation
  return {
    'name': data.string('name'),
    'email': data.string('email'),
  };
}

void validationRoutes(Router router) {
  router.post('/strings/register', registerWithStrings);
  router.post('/typed/register', registerTyped);
}

// -- Durations: `Duration`, or the shorthand --------------------

Future<Map<String, int>> statsWithDuration() async {
  // #region strings-duration
  final stats = await Cache.remember(
    'stats',
    const Duration(minutes: 10),
    Stats.compute,
  );
  // #endregion strings-duration
  return stats;
}

Future<Map<String, int>> statsWithShorthand() async {
  // #region typed-duration
  final stats = await Cache.remember(
    'stats',
    10.minutes,
    Stats.compute,
  );
  // #endregion typed-duration
  return stats;
}

/// An application of the tests, with [routes], in memory.
Application createTestApp(void Function(Router router) routes) =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
        })
        .withMigrations(const [
          CreateStringsAndTypedTables(),
          CreatePersonalAccessTokensTable(),
        ])
        .withAuth(
          (auth) => auth.token<User>(
            'token',
            ModelUserProvider<User>(User.definition),
          ),
        )
        .withRouting(api: routes, apiPrefix: '/api')
        .create();

/// A booted [createTestApp] with its tables, shut down after the
/// test.
Future<Application> bootTestApp(
  void Function(Router router) routes,
) async {
  final app = createTestApp(routes);
  addTearDown(app.shutdown);
  await app.boot();
  await app.run(() => App.make<Migrator>().run());
  return app;
}

/// What [run] sent to the database: each statement and its
/// bindings.
Future<(T, List<List<Object?>>)> statements<T>(
  Future<T> Function() run,
) async {
  final (result, _, queries) = await DB.withQueryCount(run);
  return (
    result,
    [
      for (final query in queries) [query.sql, query.bindings],
    ],
  );
}

void main() {
  setUp(() => Stats.computed = 0);

  test(
    'middleware: the same entries, 401, then 60 requests and 429',
    () async {
      final seen = <String, (List<Object>, List<int>)>{};
      for (final (form, routes) in [
        ('strings', stringsMiddleware),
        ('typed', typedMiddleware),
      ]) {
        final app = await bootTestApp(routes);
        final user = await app.run(
          () => User.createWith(
            name: 'Ana',
            email: 'ana@example.com',
          ),
        );
        final entries = await app.run(
          () async => App.make<Router>().routes
              .singleWhere(
                (route) => route.path.endsWith('/feed'),
              )
              .middlewareEntries,
        );
        final client = TestClient(app);
        final statuses = [
          (await client.get('/api/feed')).status,
          for (var i = 0; i < 61; i++)
            (await client.actingAs(user).get('/api/feed')).status,
        ];
        seen[form] = (entries, statuses);
      }

      // Each token is the alias string itself.
      expect(seen['strings']!.$1, ['auth', 'throttle:60,1']);
      expect(seen['typed']!.$1, seen['strings']!.$1);
      // A guest gets 401; a user 60 answers in the minute, then
      // 429.
      expect(seen['strings']!.$2, [
        401,
        for (var i = 0; i < 60; i++) 200,
        429,
      ]);
      expect(seen['typed']!.$2, seen['strings']!.$2);
    },
  );

  test('queries: the same SQL, bindings and rows', () async {
    final app = await bootTestApp(validationRoutes);
    await app.run(() async {
      final user = await User.createWith(
        name: 'Ana',
        email: 'ana@example.com',
      );
      for (final (title, published) in [
        ('One', true),
        ('Draft', false),
        ('Two', true),
      ]) {
        await Post.createWith(
          userId: user.id,
          title: title,
          published: published,
        );
      }

      final (strings, stringSql) = await statements(
        publishedWithStrings,
      );
      final (typed, typedSql) = await statements(publishedTyped);

      expect(stringSql, hasLength(1));
      expect(stringSql.single.first, contains('"published" = ?'));
      expect(
        stringSql.single.first,
        contains('ORDER BY "id" DESC'),
      );
      expect(typedSql, stringSql);
      expect([for (final post in strings) post.id], [3, 1]);
      expect([for (final post in typed) post.id], [3, 1]);
    });
  });

  test(
    'eager loading: the same queries, relations and counts',
    () async {
      final app = await bootTestApp(validationRoutes);
      await app.run(() async {
        final ana = await User.createWith(
          name: 'Ana',
          email: 'ana@example.com',
        );
        final budi = await User.createWith(
          name: 'Budi',
          email: 'budi@example.com',
        );
        final post = await Post.createWith(
          userId: ana.id,
          title: 'Hello',
          published: true,
        );
        await Comment.createWith(postId: post.id, body: 'First');
        await Comment.createWith(postId: post.id, body: 'Second');
        await Post.createWith(
          userId: budi.id,
          title: 'Hi',
          published: false,
        );

        final (strings, stringSql) = await statements(
          usersWithStrings,
        );
        final (typed, typedSql) = await statements(usersTyped);

        // Users with their counts, their posts, the posts'
        // comments.
        expect(stringSql, hasLength(3));
        expect(typedSql, stringSql);
        expect(User.rels.posts.comments, 'posts.comments');
        for (final users in [strings, typed]) {
          expect(
            [
              for (final user in users)
                [
                  user.id,
                  user.getAttr<int>('posts_count'),
                  [
                    for (final post in user.related<List<Post>>(
                      'posts',
                    ))
                      post
                          .related<List<Comment>>('comments')
                          .length,
                  ],
                ],
            ],
            [
              [
                ana.id,
                1,
                [2],
              ],
              [
                budi.id,
                1,
                [0],
              ],
            ],
          );
        }
      });
    },
  );

  test('validation: the same statuses, errors, data', () async {
    final app = await bootTestApp(validationRoutes);
    final client = TestClient(app);
    final bodies = <Map<String, Object?>>[
      {},
      {'name': 'Ana', 'email': 'not an email'},
      {'name': 'x' * 256, 'email': 'ana@example.com'},
      {'name': 42, 'email': 'ana@example.com'},
      {'name': 'Ana', 'email': '${'a' * 60}@${longDomain()}'},
      {'name': 'Ana', 'email': 'ana@example.com'},
    ];
    final answers = <String, List<List<Object?>>>{};
    for (final form in ['strings', 'typed']) {
      final seen = answers[form] = [];
      for (final body in bodies) {
        final response = await client.post(
          '/api/$form/register',
          json: body,
        );
        seen.add([response.status, response.json]);
      }
    }

    expect(answers['typed'], answers['strings']);
    final [missing, invalid, long, notString, longEmail, valid] =
        answers['strings']!;
    expect(missing.first, 422);
    expect(dataGet(missing.last, 'errors'), {
      'name': ['The name field is required.'],
      'email': ['The email field is required.'],
    });
    expect(invalid.first, 422);
    expect(dataGet(invalid.last, 'errors'), {
      'email': ['The email field must be a valid email address.'],
    });
    expect(long.first, 422);
    expect(dataGet(long.last, 'errors'), {
      'name': [
        'The name field must not be greater than 255 characters.',
      ],
    });
    expect(notString.first, 422);
    expect(dataGet(notString.last, 'errors'), {
      'name': ['The name field must be a string.'],
    });
    expect(longEmail.first, 422);
    expect(dataGet(longEmail.last, 'errors'), {
      'email': [
        'The email field must not be greater than 255 characters.',
      ],
    });
    expect(valid, [
      200,
      {'name': 'Ana', 'email': 'ana@example.com'},
    ]);
  });

  test(
    'durations: the same Duration, remembered for ten minutes',
    () async {
      expect(10.minutes, const Duration(minutes: 10));
      final app = await bootTestApp(validationRoutes);
      freezeTime();
      for (final remember in [
        statsWithDuration,
        statsWithShorthand,
      ]) {
        await app.run(() async {
          Stats.computed = 0;
          expect(await remember(), {'posts': 0});
          travel(10.minutes - 1.seconds);
          await remember();
          expect(
            Stats.computed,
            1,
            reason: 'remembered for the ten minutes',
          );
          travel(2.seconds);
          await remember();
          expect(Stats.computed, 2, reason: 'and not longer');
          await Cache.forget('stats');
        });
      }
    },
  );

  test('the table of the guide shows code of these regions', () {
    final source = File('test/docs/strings_and_typed_test.dart')
        .readAsStringSync();
    String code(String form) => [
      for (final name in RegExp(
        '// #region ($form-[\\w-]+)',
      ).allMatches(source).map((m) => m[1]!))
        flat(regionOf(source, name)),
    ].join('\n');
    final strings = code('strings');
    final typed = code('typed');
    for (final page in const [
      '../../docs/guide/getting-started.md',
      '../../docs/guide/id/getting-started.md',
    ]) {
      final rows = tableRows(File(page).readAsStringSync());
      if (rows.length != 6) {
        fail(
          'The table of equivalents of $page has '
          '${rows.length} rows, and this test knows 6. Put the '
          'code of a new row into a `strings-*` and a `typed-*` '
          'region and change the number here.',
        );
      }
      for (final (left, right) in rows) {
        for (final span in left) {
          expect(
            strings.contains(span),
            isTrue,
            reason:
                '`$span` of $page is not code of a strings-* '
                'region.',
          );
        }
        for (final span in right) {
          expect(
            typed.contains(span),
            isTrue,
            reason:
                '`$span` of $page is not code of a typed-* '
                'region.',
          );
        }
      }
    }
  });
}

/// The lines between `// #region [name]` and
/// `// #endregion [name]`.
String regionOf(String source, String name) {
  final lines = source.split('\n');
  final start = lines.indexWhere(
    (l) => l.trim() == '// #region $name',
  );
  final end = lines.indexWhere(
    (l) => l.trim() == '// #endregion $name',
  );
  if (start == -1 || end <= start) {
    throw StateError('No region [$name].');
  }
  return lines.sublist(start + 1, end).join('\n');
}

/// [code] on one line, as the formatter would write it if lines
/// were endless: the lines joined (without a space after an
/// opening or before a closing bracket or a `.`), comments left
/// out, and no trailing comma.
String flat(String code) {
  final out = StringBuffer();
  for (final line in code.split('\n')) {
    final text = line.trim();
    if (text.isEmpty || text.startsWith('//')) {
      continue;
    }
    final before = out.toString();
    final tight =
        before.isEmpty ||
        RegExp(r'[(\[{]$').hasMatch(before) ||
        RegExp(r'^[.)\]}]').hasMatch(text);
    out.write(tight ? text : ' $text');
  }
  return out.toString().replaceAllMapped(
    RegExp(r',\s*([)\]}])'),
    (m) => m[1]!,
  );
}

/// The code spans of the strings column and of the typed column
/// of each row of the first table after the line
/// `<!-- strings-and-typed-table -->`, with `\|` read as `|`, as
/// a renderer reads it in a table.
List<(List<String>, List<String>)> tableRows(String page) {
  final lines = page.replaceAll('\r\n', '\n').split('\n');
  final marker = lines.indexOf(
    '<!-- strings-and-typed-table -->',
  );
  if (marker == -1) {
    throw StateError('No <!-- strings-and-typed-table --> line.');
  }
  final header = lines.indexWhere(
    (l) => l.startsWith('|'),
    marker,
  );
  final span = RegExp('`([^`]+)`');
  List<String> spans(String cell) => [
    for (final match in span.allMatches(cell))
      match[1]!.replaceAll(r'\|', '|'),
  ];
  final rows = <(List<String>, List<String>)>[];
  // The header and the delimiter row, then the rows.
  for (final line in lines.skip(header + 2)) {
    if (!line.startsWith('|')) {
      break;
    }
    final cells = line.split(RegExp(r'(?<!\\)\|'));
    rows.add((spans(cells[2]), spans(cells[3])));
  }
  return rows;
}

/// A valid domain of 247 characters: with a 60-character local part
/// the address is a valid email over 255 characters.
String longDomain() =>
    [for (final c in 'bcde'.split('')) c * 60, 'com'].join('.');
