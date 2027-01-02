import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_teorion/daravel_teorion.dart';
import 'package:test/test.dart';

enum PostStatus { draft, published }

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    fillable: ['name'],
    relations: {
      'posts': () =>
          HasMany<Post>(() => Post.definition, foreignKey: 'author_id'),
    },
  );

  @override
  ModelDefinition<Author> get modelDefinition => Author.definition;
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition = ModelDefinition<Comment>(
    table: 'comments',
    factory: Comment.new,
    fillable: ['post_id', 'score'],
  );

  @override
  ModelDefinition<Comment> get modelDefinition => Comment.definition;
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    softDeletes: true,
    fillable: ['title', 'body', 'status', 'is_active', 'views', 'author_id'],
    hidden: ['body'],
    relations: {
      'author': () =>
          BelongsTo<Author>(() => Author.definition, foreignKey: 'author_id'),
      'comments': () =>
          HasMany<Comment>(() => Comment.definition, foreignKey: 'post_id'),
    },
    scopes: {
      'popular': (ModelQuery<Post> q, List<Object?> args) =>
          q.where('views', '>=', 100),
      // A scope that reads its own parameter from the request it is given.
      'byAuthor': (ModelQuery<Post> q, List<Object?> args) {
        final request = args.first! as Request;
        q.where('author_id', request.query['author_id']);
      },
      // Laravel-style scopes given values: `scopeTitled($query, $term)`.
      'titled': (ModelQuery<Post> q, List<Object?> args) =>
          q.where('title', 'like', '%${args.first}%'),
      'shuffled': (ModelQuery<Post> q, List<Object?> args) =>
          q.builder.orderByRaw('views * 7 % 5'),
      'sortBy': (ModelQuery<Post> q, List<Object?> args) {
        sortCalls.add(args);
        q.orderBy(args[0]! as String, args[1]! as String);
      },
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  String get title => getAttr('title');
}

/// The `[column, direction]` each `sortBy` scope call received.
final List<List<Object?>> sortCalls = [];

/// Filters and sorts that map URL parameters onto model scopes (#196).
final class ScopedPostFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'term': Filter.scopeValue('titled').alias('q'),
    // laravel-teorion parity: the scope is given the request.
    'author': Filter.scope('byAuthor'),
    'missing': Filter.scopeValue('undefined'),
  };

  @override
  List<String> get allowedSorts => ['id', 'title', 'views'];

  @override
  String? get sortScope => 'sortBy';

  /// Wins over [sortScope]: views the other way round.
  @override
  Map<String, void Function(ModelQuery<Post> query, String direction)>
  get customSorts => {
    'views': (query, direction) =>
        query.orderBy('views', direction == 'asc' ? 'desc' : 'asc'),
  };
}

/// A sort that nobody waits for.
final class AsyncSortFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => const {};

  @override
  List<String> get allowedSorts => ['views'];

  @override
  Map<String, void Function(ModelQuery<Post> query, String direction)>
  get customSorts => {
    'views': (query, direction) async {
      final column = await Future.value('views');
      query.orderBy(column, direction);
    },
  };
}

/// A scope filter with a default, sorted by the scope by default.
final class DefaultScopedPostFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'term': Filter.scopeValue('titled').withDefault('Da'),
  };

  @override
  List<String> get allowedSorts => ['title'];

  @override
  List<String> get defaultSort => ['-title'];

  @override
  String? get sortScope => 'sortBy';
}

final class PostQueryFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'search': Filter.multiLike(['title', 'body']).alias('q'),
    'status': Filter.enum_('status', PostStatus.values),
    'is_active': Filter.boolean(),
    'views': Filter.range(),
    'min_views': Filter.gt('views', true),
    'ids': Filter.in_('id'),
    'has_comments': Filter.has('comments'),
  };

  @override
  List<String> get allowedScopes => ['popular', 'byAuthor'];

  @override
  List<String> get allowedWiths => ['author'];

  @override
  Map<String, List<String>> get allowedWithColumns => {
    'author': ['name'],
  };

  @override
  List<String> get allowedWithCounts => ['comments'];

  @override
  Map<String, Map<String, List<String>>> get allowedAggregates => {
    'comments': {
      'sum': ['score'],
      'count': [],
    },
  };

  @override
  List<String> get allowedSorts => ['id', 'title', 'views'];

  @override
  List<String> get defaultSort => ['-id'];
}

/// Sorts that a cursor can and cannot follow.
final class CursorPostFilter extends QueryFilter<Post> {
  CursorPostFilter({this.defaultSort = const []});

  @override
  Map<String, Filter> get filters => const {};

  @override
  List<String> get allowedScopes => ['shuffled'];

  @override
  List<String> get allowedWithCounts => ['comments'];

  @override
  List<String> get allowedSorts => [
    ...['id', 'title', 'body', 'is_active', 'views', 'created_at'],
    ...[
      'deleted_at',
      'digest',
      'comments_count',
      'length',
      'author',
      'shown',
      'half',
    ],
  ];

  @override
  final List<String> defaultSort;

  @override
  Map<String, void Function(ModelQuery<Post> query, String direction)>
  get customSorts => {
    'length': (query, direction) =>
        query.builder.orderByRaw('LENGTH(title) $direction'),
    // Of a relation: the rows do not hold what they are ordered by...
    'author': (query, direction) => _byAuthor(query, ['posts.*'], direction),
    // ... or do.
    'shown': (query, direction) =>
        _byAuthor(query, ['posts.*', 'authors.name'], direction),
    'half': (query, direction) => query
      ..builder.select(['posts.*'])
      ..builder.selectRaw('views / 2 AS half')
      ..orderBy('half', direction),
  };

  static void _byAuthor(
    ModelQuery<Post> query,
    List<Object> columns,
    String direction,
  ) => query
    ..builder.select(columns)
    ..builder.join('authors', 'authors.id', '=', 'posts.author_id')
    ..orderBy('authors.name', direction)
    ..orderBy('posts.id');
}

/// Ranges with an alias and a default of their own.
final class RangePostFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'views': Filter.range().alias('v').withDefault([100, null]),
    'created': Filter.dateRange(
      'created_at',
      'start_date',
      'end_date',
    ).withDefault(['2026-12-01', '2026-12-31']),
  };
}

/// A multi-column search over no column: its group is empty.
final class CreatedPostFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {
    'created': Filter.dateRange('created_at', 'start_date', 'end_date'),
    'from': Filter.gt('created_at', true),
    'before': Filter.lt('created_at'),
  };
}

final class NoColumnsPostFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {'q': Filter.multiLike(const [])};
}

/// `author` has a list and `comments` has none; `author.posts` is loaded
/// through it.
final class NestedPostFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => const {};

  @override
  List<String> get allowedWiths => ['author', 'author.posts', 'comments'];

  @override
  Map<String, List<String>> get allowedWithColumns => {
    'author': ['name'],
  };
}

final class QualifiedPostFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => const {};

  @override
  List<String> get allowedWiths => ['author', 'comments'];

  @override
  Map<String, List<String>> get allowedWithColumns => {
    'author': ['users.name'],
    'comments': [],
  };
}

/// The same filter, letting a client see the hidden `body`.
final class OpenPostQueryFilter extends PostQueryFilter {
  @override
  List<String> get allowedVisibles => ['body'];
}

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('authors', (t) {
      t.id();
      t.string('name');
      t.timestamps();
    });
    await schema.create('posts', (t) {
      t.id();
      t.string('title');
      t.text('body');
      t.string('status');
      t.boolean('is_active');
      t.integer('views');
      t.unsignedBigInteger('author_id');
      t.binary('digest').nullable();
      t.timestamps();
      t.softDeletes();
    });
    await schema.create('comments', (t) {
      t.id();
      t.unsignedBigInteger('post_id');
      t.integer('score');
      t.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {}
}

/// SQLite always; PostgreSQL and MySQL / MariaDB with `DARAVEL_TEST_PG` and
/// `DARAVEL_TEST_MYSQL`.
void main() {
  group('sqlite', teorionTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group('pgsql', () => teorionTests(databaseUrl: pg), tags: 'integration');
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group('mysql', () => teorionTests(databaseUrl: mysql), tags: 'integration');
  }
}

/// A `?cursor=` as a person reads it.
String _shown(String cursor) {
  try {
    final text = utf8.decode(base64Url.decode(base64Url.normalize(cursor)));
    return text.length > 300 ? '${text.substring(0, 300)}...' : text;
  } on FormatException {
    return cursor;
  }
}

void teorionTests({String? databaseUrl}) {
  late Directory dir;
  late Application app;

  /// The filter of `GET /listing`.
  QueryFilter<Post>? listing;
  Map<String, String> database() => databaseUrl == null
      ? {'DB_DATABASE': '${dir.path}/app.sqlite'}
      : {'DB_URL': databaseUrl};

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_teorion_');
    app = Application.configure(basePath: dir.path)
        .withQueryFilters({Post: PostQueryFilter.new})
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withEnv({
          'APP_ENV': 'testing',
          ...database(),
          'TEORION_STRICT': 'false',
        })
        .withMigrations(const [CreateTables()])
        .withRouting(
          web: (router) => router.get(
            '/listing',
            (request) =>
                Post.definition.query().filterAndPaginate(request, listing),
          ),
        )
        .create();
    await app.boot();
    await app.run(() async {
      if (databaseUrl != null) {
        final schema = await Schema.builder();
        for (final table in ['comments', 'posts', 'authors']) {
          await schema.dropIfExists(table);
        }
        if (await schema.hasTable('migrations')) {
          await DB
              .table('migrations')
              .where('migration', const CreateTables().name)
              .delete();
        }
      }
      await App.make<Migrator>().run();
      final ana = await Author.definition.query().create({'name': 'Ana'});
      final bo = await Author.definition.query().create({'name': 'Bo'});
      final rows = [
        ('Dart tips', 'published', true, 150, ana),
        ('Laravel notes', 'draft', true, 20, ana),
        ('Daravel launch', 'published', false, 300, bo),
        ('Old post', 'published', true, 5, bo),
      ];
      for (final (title, status, active, views, author) in rows) {
        await Post.definition.query().create({
          'title': title,
          'body': 'About $title',
          'status': status,
          'is_active': active,
          'views': views,
          'author_id': author.key,
        });
      }
      await Comment.definition.query().create({'post_id': 1, 'score': 4});
      await Comment.definition.query().create({'post_id': 1, 'score': 5});
      final old = await Post.definition
          .query()
          .where('title', 'Old post')
          .first();
      await old!.delete();
    });
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// The titles of `GET /posts?<query>`, filtered.
  Future<Object> list(String query, [QueryFilter<Post>? filter]) => app.run(
    () => Post.definition.query().filterAndPaginate(
      Request.fake(path: '/posts?$query'),
      filter,
    ),
  );

  Future<List<String>> titles(String query) async {
    final result = await list(query);
    final items = switch (result) {
      final ModelCollection<Post> all => all,
      final LengthAwarePaginator<Post> page => page.items,
      final CursorPaginator<Post> page => page.items,
      _ => throw StateError('$result'),
    };
    return [for (final post in items) post.title];
  }

  test('without parameters: every row, the default sort, no paging', () async {
    expect(await titles(''), ['Daravel launch', 'Laravel notes', 'Dart tips']);
    expect(await list(''), isA<ModelCollection<Post>>());
  });

  test('declared filters, aliases and enums', () async {
    expect(await titles('q=Laravel'), ['Laravel notes']);
    expect(
      await titles('search=Laravel'),
      isNot(['Laravel notes']),
      reason: 'the alias replaces the name',
    );
    expect(await titles('status=draft'), ['Laravel notes']);
    expect(await titles('status=bogus'), isEmpty);
    expect(await titles('is_active=0'), ['Daravel launch']);
    expect(await titles('views_min=100&views_max=200'), ['Dart tips']);
    expect(await titles('min_views=150'), ['Daravel launch', 'Dart tips']);
    expect(await titles('ids=1,3'), ['Daravel launch', 'Dart tips']);
    expect(await titles('ids[]=2'), ['Laravel notes']);
    expect(await titles('has_comments=1'), ['Dart tips']);
    expect(await titles('has_comments=0'), ['Daravel launch', 'Laravel notes']);
  });

  test('dateRange: an end that is a date is the start of that day; with its '
      'time, the whole day is in it', () async {
    await app.run(
      () => DB.table('posts').update({'created_at': '2026-12-31 15:30:00'}),
    );
    Future<int> found(String query) async => ((await list(
      query,
      CreatedPostFilter(),
    )) as ModelCollection<Post>).length;
    const start = 'start_date=2026-12-01';
    expect(await found('$start&end_date=2026-12-31'), 0);
    expect(await found('$start&end_date=2026-12-31%2023:59:59'), 3);
    // Alone, each is a day.
    expect(await found('end_date=2026-12-31'), 3);
    expect(await found('start_date=2026-12-31'), 3);

    // With fractions of a second, up to the next day and without it. The
    // column needs a precision for them: that of `timestamps()` has none,
    // and MySQL and PostgreSQL round to the second there.
    await app.run(() async {
      final schema = await Schema.builder();
      await schema.table('posts', (t) {
        t.timestamp('created_at', precision: 6).nullable().change();
      });
      await DB.table('posts').where('id', 1).update({
        'created_at': '2026-12-31 23:59:59.500000',
      });
      await DB.table('posts').where('id', 2).update({
        'created_at': '2027-01-01 00:00:00.000000',
      });
    });
    expect(await found('$start&end_date=2026-12-31%2023:59:59'), 1);
    expect(await found('from=2026-12-01&before=2027-01-01'), 2);
  });

  test('range and dateRange take their alias and their default', () async {
    await app.run(() async {
      await DB.table('posts').update({'created_at': '2026-12-15 12:00:00'});
      await DB.table('posts').where('id', 1).update({
        'created_at': '2026-11-15 12:00:00',
      });
    });
    Future<List<int>> ids(String query) async => [
      for (final post
          in (await list(query, RangePostFilter())) as ModelCollection<Post>)
        post.getAttr<int>('id'),
    ]..sort();
    const always = 'start_date=2026-01-01&end_date=2027-01-01';
    // The posts 1 to 3 have 150, 20 and 300 views.
    expect(await ids('$always&v_max=50'), [2]);
    // The default stands in when neither end is sent, open at its null.
    expect(await ids(always), [1, 3]);
    // With an alias the declared name is not read, as with every filter.
    expect(await ids('$always&views_max=50'), [1, 3]);

    // The default of the dates leaves out the first post.
    expect(await ids('v_min=0'), [2, 3]);
    expect(await ids('v_min=0&$always'), [1, 2, 3]);
    // One end alone is open at the other.
    expect(await ids('v_min=0&start_date=2026-01-01'), [1, 2, 3]);
    expect(await ids('v_min=0&end_date=2026-11-30'), [1]);
  });

  test('a required range needs one of its ends, not its name', () async {
    for (final (name, sent, missing) in [
      ('views', 'views=1&v=1&views_min=5', 'v_min or v_max'),
      ('created', 'created=1', 'start_date or end_date'),
    ]) {
      for (final query in ['', sent]) {
        await expectLater(
          list(query, _RequiredRanges(name)),
          throwsA(
            isA<RequiredFilterMissingException>().having(
              (e) => e.message,
              'message',
              contains('[$missing]'),
            ),
          ),
          reason: '$name: $query',
        );
      }
    }
    await list('v_max=5', _RequiredRanges('views'));
    await list('end_date=2026-12-31', _RequiredRanges('created'));
  });

  test('multiLike over no column adds no condition', () async {
    // An empty group adds nothing, as Laravel's addNestedWhereQuery (it
    // used to be WHERE (), an error).
    final result = await list('q=x', NoColumnsPostFilter());
    expect(
      [for (final post in result as ModelCollection<Post>) post.title],
      ['Dart tips', 'Laravel notes', 'Daravel launch'],
    );
  });

  test('sorts: Spatie style, the legacy formats, and the whitelist', () async {
    expect(await titles('sort=title'), [
      'Daravel launch',
      'Dart tips',
      'Laravel notes',
    ]);
    expect(await titles('sort=-views,title'), [
      'Daravel launch',
      'Dart tips',
      'Laravel notes',
    ]);
    expect(await titles('order_by=views&order_direction=asc'), [
      'Laravel notes',
      'Dart tips',
      'Daravel launch',
    ]);
    expect(await titles('order[0][by]=views&order[0][direction]=desc'), [
      'Daravel launch',
      'Dart tips',
      'Laravel notes',
    ]);
    await expectLater(
      list('sort=body'),
      throwsA(
        isA<DisallowedSortException>()
            .having((e) => e.status, 'status', 400)
            .having(
              (e) => e.message,
              'message',
              'Sort column [body] is not in the allowed sorts list.',
            ),
      ),
    );
    // laravel-teorion interpolates this into SQL; here it must be allowed.
    await expectLater(
      list('order_null_bottoms[]=id);DROP TABLE posts;--'),
      throwsA(isA<DisallowedSortException>()),
    );
    expect(await titles('order_null_bottoms[]=views&sort=views'), [
      'Laravel notes',
      'Dart tips',
      'Daravel launch',
    ]);
  });

  group('scopes given values (#196)', () {
    Future<List<String>> titlesWith(String query, QueryFilter<Post> filter) =>
        list(query, filter).then(
          (result) => [
            for (final post in result as ModelCollection<Post>) post.title,
          ],
        );
    setUp(sortCalls.clear);

    test('Filter.scopeValue gives the scope the value, after alias and '
        'default', () async {
      expect(await titlesWith('q=Dar&sort=title', ScopedPostFilter()), [
        'Daravel launch',
        'Dart tips',
      ]);
      expect(
        await titlesWith('term=Laravel&sort=title', ScopedPostFilter()),
        hasLength(3),
        reason: 'the alias replaces the name',
      );
      expect(await titlesWith('', DefaultScopedPostFilter()), [
        'Dart tips',
        'Daravel launch',
      ]);
      expect(await titlesWith('term=Laravel', DefaultScopedPostFilter()), [
        'Laravel notes',
      ]);
      expect(
        await titlesWith('missing=x&sort=id', ScopedPostFilter()),
        hasLength(3),
        reason: 'a scope the model lacks is skipped outside strict mode',
      );
    });

    test('Filter.scope still gives the scope the request', () async {
      expect(
        await titlesWith('author=1&author_id=2&sort=id', ScopedPostFilter()),
        ['Daravel launch'],
      );
    });

    test('sortScope gets [column, direction] from every sort format', () async {
      expect(await titlesWith('sort=-title,id', ScopedPostFilter()), [
        'Laravel notes',
        'Dart tips',
        'Daravel launch',
      ]);
      expect(sortCalls, [
        ['title', 'desc'],
        ['id', 'asc'],
      ]);
      sortCalls.clear();
      await titlesWith(
        'order[0][by]=title&order[0][direction]=desc',
        ScopedPostFilter(),
      );
      expect(sortCalls, [
        ['title', 'desc'],
      ]);
      sortCalls.clear();
      await titlesWith(
        'order_by=title&order_direction=asc',
        ScopedPostFilter(),
      );
      expect(sortCalls, [
        ['title', 'asc'],
      ]);
      sortCalls.clear();
      await titlesWith('', DefaultScopedPostFilter());
      expect(sortCalls, [
        ['title', 'desc'],
      ], reason: 'the default sort takes the same way');
    });

    test('a custom sort that is async is refused', () async {
      await expectLater(
        list('sort=views', AsyncSortFilter()),
        throwsArgumentError,
      );
    });

    test('customSorts win over sortScope; the whitelist still holds', () async {
      expect(await titlesWith('sort=views', ScopedPostFilter()), [
        'Daravel launch',
        'Dart tips',
        'Laravel notes',
      ]);
      expect(sortCalls, isEmpty);
      await expectLater(
        list('sort=body', ScopedPostFilter()),
        throwsA(isA<DisallowedSortException>()),
      );
    });
  });

  test('scopes: legacy, isolated parameters, and the whitelist', () async {
    expect(await titles('scopes[]=popular'), ['Daravel launch', 'Dart tips']);
    expect(
      await titles('scopes[0][name]=byAuthor&scopes[0][params][author_id]=2'),
      ['Daravel launch'],
    );
    // `params` that is not a map is a client's mistake, read as none, not
    // a 500.
    expect(await titles('scopes[0][name]=popular&scopes[0][params]=x'), [
      'Daravel launch',
      'Dart tips',
    ]);
    await expectLater(
      list('scopes[]=secret'),
      throwsA(
        isA<DisallowedScopeException>().having(
          (e) => e.message,
          'message',
          'Scope [secret] is not in the allowed scopes list.',
        ),
      ),
    );
  });

  test('relations, counts and aggregates within their whitelists', () async {
    final posts = await list(
      'withs[]=author&withs[]=comments&withCounts[]=comments'
      '&withAggregates[comments][sum][]=score&sort=id',
    ) as ModelCollection<Post>;
    final first = posts.first.toJson();
    // Without columns: those listed, plus the key the relation matches on.
    expect(first['author'], {'name': 'Ana', 'id': 1});
    expect(
      first.containsKey('comments'),
      isFalse,
      reason: 'not in allowedWiths',
    );
    expect(first['comments_count'], 2);
    // MySQL returns SUM as DECIMAL text, as Laravel reads it.
    expect(num.parse('${first['comments_sum_score']}'), 9);
    // Listed columns only, plus the key the relation matches on.
    final picked =
        await list('withs[]=author:name&sort=id') as ModelCollection<Post>;
    expect(picked.first.toJson()['author'], {'name': 'Ana', 'id': 1});
    // Anything else is not loaded: an unlisted column, an expression, or
    // columns of a relation without a list.
    for (final refused in [
      'withs[]=author:name,created_at',
      'withs[]=author:(select 1)',
      'withs[]=author:',
    ]) {
      final posts = await list(refused) as ModelCollection<Post>;
      expect(
        posts.first.toJson().containsKey('author'),
        isFalse,
        reason: refused,
      );
    }
    // `author` in the list opens `author` only: a nested path is checked
    // whole, so neither a deeper relation nor one the model does not even
    // define (which would be a 500 from the loader) is reached.
    for (final nested in [
      'withs[]=author.comments',
      'withs[]=author.nothing.deeper',
      'withs[]=author.nothing:name',
    ]) {
      final posts = await list('$nested&sort=id') as ModelCollection<Post>;
      expect(
        posts.first.toJson().containsKey('author'),
        isFalse,
        reason: nested,
      );
    }
  });

  test('a listed relation shows its listed columns only, on the way to a '
      'nested one too', () async {
    for (final query in [
      'withs[]=author.posts&withs[]=comments',
      'withs[]=author&withs[]=author.posts&withs[]=comments',
      'withs[]=author.posts&withs[]=author:name&withs[]=comments',
    ]) {
      final posts =
          await list(query, NestedPostFilter()) as ModelCollection<Post>;
      final post = posts.first.toJson();
      final author = post['author']! as Map;
      expect(author.keys, unorderedEquals(['id', 'name', 'posts']));
      // Without a list: whole.
      expect(
        ((author['posts']! as List).first as Map).keys,
        containsAll(['title', 'created_at']),
      );
      expect(
        ((post['comments']! as List).first as Map).keys,
        containsAll(['score', 'created_at']),
      );
    }
  });

  test('an entry without a plain column name opens no column', () async {
    final posts = await list(
      'withs[]=author&withs[]=comments',
      QualifiedPostFilter(),
    ) as ModelCollection<Post>;
    final post = posts.first.toJson();
    expect(post, isNot(contains('author')));
    // An empty list is no list.
    expect(post, contains('comments'));
  });

  test('strict mode refuses relations outside the whitelist', () async {
    await app.shutdown();
    app = Application.configure(basePath: dir.path)
        .withQueryFilters({Post: PostQueryFilter.new})
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withEnv({
          'APP_ENV': 'testing',
          ...database(),
          'TEORION_STRICT': 'true',
        })
        .create();
    await app.boot();
    await expectLater(
      list('withs[]=comments'),
      throwsA(
        isA<DisallowedWithException>().having(
          (e) => e.message,
          'message',
          'Relation [comments] is not in the allowed withs list.',
        ),
      ),
    );
    await expectLater(
      list('withs[]=author:created_at'),
      throwsA(
        isA<DisallowedWithColumnsException>()
            .having((e) => e.status, 'status', 400)
            .having(
              (e) => e.message,
              'message',
              'Column [created_at] of relation [author] is not in the '
                  'allowed with columns list.',
            ),
      ),
    );
    await expectLater(
      list('withs[]=author.comments'),
      throwsA(
        isA<DisallowedWithException>().having(
          (e) => e.message,
          'message',
          'Relation [author.comments] is not in the allowed withs list.',
        ),
      ),
    );
    await expectLater(
      list('visibles[]=body'),
      throwsA(
        isA<DisallowedVisibleException>()
            .having((e) => e.status, 'status', 400)
            .having(
              (e) => e.message,
              'message',
              'Attribute [body] is not in the allowed visibles list.',
            ),
      ),
    );
    // One model by its id: refused also when there is none with it.
    for (final id in [1, 999]) {
      await expectLater(
        app.run(
          () => Post.definition.query().findFiltered(
            Request.fake(path: '/posts/$id?visibles[]=body'),
            id,
          ),
        ),
        throwsA(isA<DisallowedVisibleException>()),
        reason: '$id',
      );
    }
  });

  test('pagination: is_paginate, per_page, max_results, cursor', () async {
    final page =
        await list('is_paginate=1&per_page=2') as LengthAwarePaginator<Post>;
    expect(page.total, 3);
    expect(page.items, hasLength(2));
    final limited = await titles('max_results=1');
    expect(limited, ['Daravel launch']);
    final cursor =
        await list('pagination=cursor&per_page=2') as CursorPaginator<Post>;
    expect(cursor.items, hasLength(2));
    expect(cursor.nextCursor, isNotNull);
  });

  group('pagination=cursor:', () {
    /// The JSON of `GET /listing`, as a client gets it.
    Future<(int, Map<String, Object?>)> get(String query) async {
      final response = await app.handle(
        Request.fake(path: '/listing?pagination=cursor&$query'),
      );
      final body = jsonDecode(await response.bodyText());
      return (response.status, body as Map<String, Object?>);
    }

    setUp(() => listing = CursorPostFilter());

    /// The titles of every page from the first, two a page, each read with
    /// the `next_cursor` of the one before; or the message of a 400.
    Future<Object> walk(String query) async {
      final seen = <Object?>[];
      Object? cursor;
      for (var page = 0; page < 6; page++) {
        final (status, json) = await get(
          '$query&per_page=2${cursor == null ? '' : '&cursor=$cursor'}',
        );
        if (status == 400) {
          expect(page, 0, reason: 'refused at once, not at a later page');
          return json['message']!;
        }
        expect(status, 200, reason: '$query, page $page: $json');
        for (final post in json['data']! as List<Object?>) {
          seen.add((post! as Map)['title']);
        }
        cursor = json['next_cursor'];
        if (cursor == null) {
          return seen;
        }
      }
      fail('no end: $seen');
    }

    const tips = 'Dart tips';
    const notes = 'Laravel notes';
    const launch = 'Daravel launch';
    const old = 'Old post';

    test('a sort by columns of the rows reaches every row', () async {
      // Of one second: the rows may be written across the start of another,
      // and `created_at` has no fraction.
      await app.run(
        () => DB.table('posts').update({'created_at': '2026-01-02 03:04:05'}),
      );
      expect(await walk('sort=-views'), [launch, tips, notes]);
      expect(await walk('sort=is_active,id'), [launch, tips, notes]);
      expect(await walk('sort=-created_at,id'), [tips, notes, launch]);
      expect(await walk('sort=shown'), [tips, notes, launch]);
      expect(await walk('sort=title&withCounts[]=comments'), [
        launch,
        tips,
        notes,
      ]);
    });

    test('without any sort: by the key', () async {
      expect(await walk(''), [tips, notes, launch]);
      expect(await walk('with_trashed=1'), [tips, notes, launch, old]);
    });

    test('a sort by a nullable column is a page, whatever it holds', () async {
      for (final sort in ['deleted_at,id', '-deleted_at,id']) {
        expect(
          await walk('with_trashed=1&sort=$sort'),
          containsAll([tips, notes, launch]),
        );
      }
    });

    test('order_null_bottoms[] is refused, with any sort', () async {
      const refused =
          'Parameter [order_null_bottoms] cannot be used with cursor '
          'pagination.';
      expect(await walk('order_null_bottoms[]=views'), refused);
      expect(await walk('order_null_bottoms[]=views&sort=views'), refused);
      expect(await walk('order_null_bottoms[0]=id&sort=-views,id'), refused);
      expect(
        await walk('order_null_bottoms[]=password'),
        'Sort column [password] is not in the allowed sorts list.',
      );
      expect(await walk('order_null_bottoms=views'), [tips, notes, launch]);
    });

    test('a sort that no cursor can follow is refused by its name', () async {
      String refused(String column) =>
          'Sort column [$column] cannot be used with cursor pagination.';
      expect(await walk('sort=length'), refused('length'));
      expect(await walk('sort=-id,length'), refused('length'));
      expect(await walk('order_by=length'), refused('length'));
      expect(await walk('order[0][by]=length'), refused('length'));
      expect(await walk('sort=author'), refused('author'));
      expect(
        await walk('sort=half'),
        databaseUrl == null ? [notes, tips, launch] : refused('half'),
      );
      expect(
        await walk('sort=-comments_count,id&withCounts[]=comments'),
        databaseUrl == null ? [tips, notes, launch] : refused('comments_count'),
      );
    });

    test('a sort by bytes, which no cursor holds, is refused', () async {
      await app.run(
        () => DB.table('posts').update({
          'digest': Uint8List.fromList([1, 2, 255]),
        }),
      );
      expect(
        await walk('sort=digest,id'),
        'Sort column [digest] cannot be used with cursor pagination.',
      );
    });

    test('an order that is not of the client is refused by '
        'pagination', () async {
      const refused =
          'Parameter [pagination] cannot be [cursor] for this list: a cursor '
          'cannot follow its order.';
      expect(await walk('scopes[]=shuffled'), refused);
      listing = CursorPostFilter(defaultSort: ['length']);
      expect(await walk(''), refused);
      expect(await walk('sort=id'), [tips, notes, launch]);
    });

    test('a cursor that is none of the query gives a page', () async {
      String encoded(Object? json) =>
          base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
      final values = <Object?>[
        ...[null, true, false, 0, -1, 1.5, 1e300, 9223372036854775807],
        ...['', 'x', '\u0000', '\ud800', '😀', "'", '1e999', '9' * 40],
        ...['2026-13-45', 'infinity', 'NaN', 'x' * 5000],
        <Object?>[],
        [1],
        {'a': 1},
      ];
      final cursors = [
        ...['x', '%00', '====', 'bnVsbA', '%F0%9F%98%80', 'e30'],
        base64Url.encode([0xff, 0xfe]),
        encoded([1, 2]),
        encoded('x'),
        encoded({'_pointsToNextItems': true}),
        base64Url.encode(utf8.encode('{"id":1e999,"_pointsToNextItems":1}')),
        base64Url.encode(
          utf8.encode('{"id":${'9' * 30},"_pointsToNextItems":1}'),
        ),
      ];
      const columns = [
        ...['id', 'title', 'body', 'is_active', 'views', 'created_at'],
        ...['deleted_at', 'authors.name'],
      ];
      for (final column in columns) {
        for (final value in values) {
          cursors.add(
            encoded({
              for (final other in columns) other: 1,
              'posts.id': 1,
              column: value,
              '_pointsToNextItems': value != null,
            }),
          );
        }
      }
      for (final sort in [
        ...['', 'id', 'title', 'body', 'is_active,id', '-views,id'],
        ...['created_at,id', '-deleted_at', 'shown'],
      ]) {
        for (final cursor in cursors) {
          final (status, json) = await get('sort=$sort&cursor=$cursor');
          expect(
            status,
            200,
            reason: 'sort=$sort, ${_shown(cursor)}: ${json['message']}',
          );
        }
      }
      expect((await get('cursor[]=x')).$1, 200);
    });
  });

  test(
    'per_page and max_results are clamped to TEORION_MAX_PER_PAGE',
    () async {
      await app.shutdown();
      app = Application.configure(basePath: dir.path)
          .withQueryFilters({Post: PostQueryFilter.new})
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withEnv({
            'APP_ENV': 'testing',
            ...database(),
            'TEORION_DEFAULT_PER_PAGE': '1',
            'TEORION_MAX_PER_PAGE': '2',
          })
          .create();
      await app.boot();
      expect(
        App.make<ConfigRepository>()
            .section<TeorionConfig>()
            .toMap()['max_per_page'],
        2,
      );
      // Above the cap: cut to it, not the whole table.
      expect(await titles('max_results=100000000'), hasLength(2));
      expect(await titles('is_paginate=1&per_page=1000'), hasLength(2));
      // Below 1 is not a size: the default, not "no limit" (which is how the
      // builder reads a negative limit) and not a division by zero in the
      // paginator.
      expect(await titles('max_results=-1'), hasLength(1));
      expect(await titles('per_page=0'), hasLength(1));
      final page =
          await list('is_paginate=1&per_page=0') as LengthAwarePaginator<Post>;
      expect(page.items, hasLength(1));
      expect(page.lastPage, 3);
      expect(await titles('pagination=cursor&per_page=-5'), hasLength(1));
    },
  );

  test('soft deletes, visibles and hiddens', () async {
    expect(await titles('with_trashed=1'), contains('Old post'));
    expect(await titles('only_trashed=1'), ['Old post']);
    // A hidden attribute is shown only when the filter lists it in
    // allowedVisibles; PostQueryFilter lists none, so `body` stays hidden.
    final kept = await list('visibles[]=body&sort=id') as ModelCollection<Post>;
    expect(kept.first.toJson().containsKey('body'), isFalse);
    final shown = await list(
      'visibles[]=body&sort=id',
      OpenPostQueryFilter(),
    ) as ModelCollection<Post>;
    expect(shown.first.toJson()['body'], 'About Dart tips');
    // Showing a hidden attribute keeps the others (the model has no visible
    // list), as Eloquent's makeVisible.
    expect(shown.first.toJson().keys, containsAll(kept.first.toJson().keys));
    final one = await app.run(
      () => Post.definition.query().findFiltered(
        Request.fake(path: '/posts?visibles[]=body'),
        1,
        OpenPostQueryFilter(),
      ),
    );
    expect(one!.toJson()['body'], 'About Dart tips');
    final hidden = await list('hiddens[]=title') as ModelCollection<Post>;
    expect(hidden.first.toJson().containsKey('title'), isFalse);
  });

  test('findFiltered, explicit filters and missing registrations', () async {
    await app.run(() async {
      final post = await Post.definition.query().findFiltered(
        Request.fake(path: '/posts/1?withs[]=author'),
        1,
      );
      expect(post!.title, 'Dart tips');
      expect((post.toJson()['author']! as Map)['name'], 'Ana');
      await expectLater(
        Comment.definition.query().filter(Request.fake()),
        throwsA(isA<QueryFilterNotFoundException>()),
      );
    });
  });

  test('a required filter, and the audit with its fingerprint', () async {
    await app.shutdown();
    final audits = <QueryAudited>[];
    app = Application.configure(basePath: dir.path)
        .withQueryFilters({Post: PostQueryFilter.new})
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withEvents((events) => events.listen<QueryAudited>(audits.add))
        .withEnv({
          'APP_ENV': 'testing',
          ...database(),
          'TEORION_AUDIT_ENABLED': 'true',
        })
        .create();
    await app.boot();
    await list('status=published&sort=id');
    await list('sort=id&status=published&page=3');
    expect(audits, hasLength(2));
    final first = audits.first.record;
    expect(first['terminal_mode'], 'collection');
    expect(first['result_count'], 2);
    expect(
      (first['fingerprint']! as Map)['hash'],
      (audits.last.record['fingerprint']! as Map)['hash'],
      reason: 'parameter order and page do not change the intent',
    );

    await app.run(() async {
      await expectLater(
        Post.definition.query().filter(Request.fake(), _RequiredFilter()),
        throwsA(
          isA<RequiredFilterMissingException>().having(
            (e) => e.message,
            'message',
            'Required filter parameter [tenant] is missing from the request.',
          ),
        ),
      );
    });
  });

  test('validation rules and OpenAPI parameters', () {
    final rules = PostQueryFilter().validationRules;
    expect(rules['status'], 'nullable|in:draft,published');
    expect(rules['q'], 'nullable|string|max:255');
    expect(rules['per_page'], 'nullable|integer|min:1|max:100');
    final names = [
      for (final p in PostQueryFilter().openApiParameters) p['name'],
    ];
    expect(
      names,
      containsAll(['q', 'status', 'sort', 'withs[]', 'is_paginate']),
    );
    final withs = PostQueryFilter().openApiParameters.firstWhere(
      (p) => p['name'] == 'withs[]',
    );
    expect(withs['description'], contains('author (name)'));
  });

  test('a filter declared by the name of an end of a range keeps its rule, '
      'and is listed once', () {
    for (final rangeFirst in [true, false]) {
      final filter = _NamedEnd(rangeFirst: rangeFirst);
      expect(
        filter.validationRules,
        allOf(
          containsPair('period_min', 'nullable|date'),
          containsPair('period_max', 'nullable'),
        ),
        reason: 'range first: $rangeFirst',
      );
      final listed = [
        for (final p in filter.openApiParameters)
          if ('${p['name']}'.startsWith('period')) p,
      ];
      expect(
        listed,
        unorderedEquals([
          {
            'name': 'period_min',
            'in': 'query',
            'required': true,
            'schema': {'type': 'string'},
          },
          {
            'name': 'period_max',
            'in': 'query',
            'required': false,
            'description': 'One of period_min, period_max is required.',
            'schema': {'type': 'string'},
          },
        ]),
        reason: 'range first: $rangeFirst',
      );
    }
  });

  test('the rules and the OpenAPI parameters of a range are those it '
      'reads', () {
    final rules = {
      for (final name in ['views', 'created'])
        ..._RequiredRanges(name).validationRules,
    }..removeWhere((name, _) => QueryFilter.baseRules.containsKey(name));
    expect(rules, {
      'v_min': 'nullable',
      'v_max': 'nullable',
      'start_date': 'nullable|date',
      'end_date': 'nullable|date',
    });
    expect(_RequiredRanges('views').openApiParameters.take(2), [
      for (final name in ['v_min', 'v_max'])
        {
          'name': name,
          'in': 'query',
          'required': false,
          'description': 'One of v_min, v_max is required.',
          'schema': {'type': 'string'},
        },
    ]);
    expect(
      [
        for (final p in PostQueryFilter().openApiParameters)
          if ('${p['name']}'.startsWith('views')) p,
      ],
      [
        for (final name in ['views_min', 'views_max'])
          {
            'name': name,
            'in': 'query',
            'required': false,
            'schema': {'type': 'string'},
          },
      ],
    );
  });
}

/// A range, and a filter declared by the name of one of its ends.
final class _NamedEnd extends QueryFilter<Post> {
  _NamedEnd({required this.rangeFirst});

  final bool rangeFirst;

  @override
  Map<String, Filter> get filters => {
    if (rangeFirst) 'period': Filter.range('views').required(),
    'period_min': Filter.date('created_at').required(),
    if (!rangeFirst) 'period': Filter.range('views').required(),
  };
}

final class _RequiredRanges extends QueryFilter<Post> {
  _RequiredRanges(this.name);

  final String name;

  @override
  Map<String, Filter> get filters => {
    name: switch (name) {
      'views' => Filter.range().alias('v').required(),
      _ => Filter.dateRange('created_at', 'start_date', 'end_date').required(),
    },
  };
}

final class _RequiredFilter extends QueryFilter<Post> {
  @override
  Map<String, Filter> get filters => {'tenant': Filter.exact().required()};
}
