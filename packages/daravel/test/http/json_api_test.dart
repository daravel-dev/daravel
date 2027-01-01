import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    timestamps: false,
    relations: {
      'articles': () =>
          HasMany<Article>(() => Article.definition, foreignKey: 'author_id'),
    },
  );
  @override
  ModelDefinition<Author> get modelDefinition => definition;
}

final class Article extends Model {
  static final ModelDefinition<Article> definition = ModelDefinition<Article>(
    table: 'articles',
    factory: Article.new,
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<Author>(() => Author.definition, foreignKey: 'author_id'),
      'comments': () =>
          HasMany<Note>(() => Note.definition, foreignKey: 'article_id'),
      'labels': () => BelongsToMany<Label>(
        () => Label.definition,
        pivotTable: 'article_label',
        foreignPivotKey: 'article_id',
        relatedPivotKey: 'label_id',
      ),
    },
  );
  @override
  ModelDefinition<Article> get modelDefinition => definition;
}

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<Author>(() => Author.definition, foreignKey: 'author_id'),
    },
  );
  @override
  ModelDefinition<Note> get modelDefinition => definition;
}

final class Label extends Model {
  static final ModelDefinition<Label> definition = ModelDefinition<Label>(
    table: 'labels',
    factory: Label.new,
    timestamps: false,
  );
  @override
  ModelDefinition<Label> get modelDefinition => definition;
}

final class AuthorResource extends JsonApiResource<Author> {
  AuthorResource(super.resource);

  @override
  String toType(Request? request) => 'authors';

  @override
  Map<String, Object?> toArray(Request? request) => {
    'name': resource.getAttr<String>('name'),
  };
}

final class NoteResource extends JsonApiResource<Note> {
  NoteResource(super.resource);

  @override
  String toType(Request? request) => 'notes';

  @override
  Map<String, Object?> toArray(Request? request) => {
    'body': resource.getAttr<String>('body'),
  };

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(AuthorResource.new),
  };
}

final class LabelResource extends JsonApiResource<Label> {
  LabelResource(super.resource);

  @override
  String toType(Request? request) => 'labels';

  @override
  Map<String, Object?> toArray(Request? request) => {
    'name': resource.getAttr<String>('name'),
  };
}

final class ArticleResource extends JsonApiResource<Article> {
  ArticleResource(super.resource);

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, Object?> toArray(Request? request) => {
    'title': resource.getAttr<String>('title'),
    'body': resource.getAttr<String>('body'),
    'hidden': when(false, () => 'x'),
  };

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(AuthorResource.new),
    'comments': JsonApiRelationship<Note>(NoteResource.new),
    'labels': JsonApiRelationship<Label>(LabelResource.new),
  };

  @override
  Map<String, Object?> toLinks(Request? request) => {
    'self': '/articles/${resource.key}',
  };

  @override
  Map<String, Object?> toMeta(Request? request) => {'views': 3};
}

/// [LabelResource] with the article of its pivot row in `meta`.
final class RankedLabelResource extends JsonApiResource<Label> {
  RankedLabelResource(super.resource);

  @override
  String toType(Request? request) => 'labels';

  @override
  Map<String, Object?> toMeta(Request? request) => {
    'article': resource.pivot?['article_id'],
  };
}

final class RankedResource extends JsonApiResource<Article> {
  RankedResource(super.resource);

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'labels': JsonApiRelationship<Label>(RankedLabelResource.new),
  };
}

/// Laravel's default `toArray`: the JSON of the model.
final class WholeResource extends JsonApiResource<Article> {
  WholeResource(super.resource);

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, Object?> toArray(Request? request) => resource.toJson();

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(AuthorResource.new),
  };
}

/// Resolvers that give resources, not models.
final class ResolvedResource extends JsonApiResource<Article> {
  ResolvedResource(super.resource);

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(
      AuthorResource.new,
      resolver: (article) =>
          AuthorResource(article.relations['author']! as Author),
    ),
    'comments': JsonApiRelationship<Note>(
      NoteResource.new,
      resolver: (article) => JsonApiResource.collection<Note>(
        (article.relations['comments']! as Iterable<Object?>).cast<Note>(),
        NoteResource.new,
      ),
    ),
  };
}

/// What [MadeResource] gives for the comments of its article.
late Object? Function(Article article) _made;

/// Its resolver asks the resource it is of, not the model it is given.
final class MadeResource extends JsonApiResource<Article> {
  MadeResource(super.resource);

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'comments': JsonApiRelationship<Note>(
      NoteResource.new,
      resolver: (_) => _made(resource),
    ),
    // The model has no relation of this name.
    'latest': JsonApiRelationship<Note>(
      NoteResource.new,
      resolver: (_) => _made(resource),
    ),
    'author': JsonApiRelationship<Author>(AuthorResource.new),
  };
}

/// What the author of a [MadeNoteResource] is.
late Object? Function() _madeAuthor;

final class MadeNoteResource extends JsonApiResource<Note> {
  MadeNoteResource(super.resource);

  @override
  String toType(Request? request) => 'notes';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(
      AuthorResource.new,
      resolver: (_) => _madeAuthor(),
    ),
  };
}

/// The same label by a resolver and by the many-to-many relation, each with
/// what [metaOf] says of it there.
final class LabelledResource extends JsonApiResource<Article> {
  LabelledResource(super.resource, this.names, this.metaOf);

  final List<String> names;
  final Map<String, Object?> Function(String name) metaOf;

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    for (final name in names)
      name: JsonApiRelationship<Label>(
        (label) => NotedLabelResource(label, metaOf(name)),
        resolver: (_) {
          Label label() => Label()
            ..setAttr('id', 1)
            ..setAttr('name', 'dart');
          return name == 'labels' ? [label()] : label();
        },
      ),
  };
}

final class NotedLabelResource extends LabelResource {
  NotedLabelResource(super.resource, this.meta);

  final Map<String, Object?> meta;

  @override
  Map<String, Object?> toMeta(Request? request) => meta;
}

/// Every author has a next one, which the resolver makes, and with an article
/// between the two when [viaArticle].
final class ChainedResource extends JsonApiResource<Author> {
  ChainedResource(super.resource, {this.viaArticle = false});

  final bool viaArticle;

  static int made = 0;

  @override
  String toType(Request? request) => 'authors';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'next': JsonApiRelationship<Author>(
      ChainedResource.new,
      resolver: (author) {
        if (++made > 50) throw StateError('It does not end.');
        final next = Author()
          ..setAttr('id', (author.key! as int) + 1)
          ..setRelation('next', null);
        return viaArticle
            ? ChainedArticleResource(
                Article()
                  ..setAttr('id', author.key)
                  ..setRelation('author', next),
              )
            : next;
      },
    ),
  };
}

final class ChainedArticleResource extends JsonApiResource<Article> {
  ChainedArticleResource(super.resource);

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(
      (author) => ChainedResource(author, viaArticle: true),
    ),
  };
}

/// Leads to [shared] by itself (`next`) and over another (`way.next`).
final class _TwoWays extends JsonApiResource<Author> {
  _TwoWays(super.resource, this.shared, {required this.longFirst});
  final JsonApiResource<Author> shared;
  final bool longFirst;

  @override
  String toType(Request? request) => 'authors';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) {
    JsonApiRelationship<Author> to(JsonApiResource<Author> Function() next) =>
        JsonApiRelationship<Author>(
          AuthorResource.new,
          resolver: (_) => next(),
        );
    final next = MapEntry('next', to(() => shared));
    final way = MapEntry(
      'way',
      to(() => _TwoWays(Author()..setAttr('id', 9), shared, longFirst: false)),
    );
    return Map.fromEntries(longFirst ? [way, next] : [next, way]);
  }
}

/// Its declaration holds the author that is loaded when it is made.
final class HoldingResource extends JsonApiResource<Article> {
  HoldingResource(super.resource);

  static int declared = 0;

  @override
  String toType(Request? request) => 'articles';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) {
    declared++;
    final author = resource.relations['author'];
    return {
      'author': JsonApiRelationship<Author>(
        AuthorResource.new,
        resolver: (_) => author,
      ),
    };
  }
}

/// A note that names nobody.
final class BriefNoteResource extends JsonApiResource<Note> {
  BriefNoteResource(super.resource);

  @override
  String toType(Request? request) => 'notes';
}

final class PlainResource extends JsonApiResource<Map<String, Object?>> {
  PlainResource(super.resource);

  @override
  String toType(Request? request) => 'plains';

  @override
  String? toId(Request? request) => '${resource['id']}';

  @override
  Map<String, Object?> toArray(Request? request) => resource;
}

void main() {
  late Directory base;
  late Application app;

  Future<Map<String, Object?>> get(String uri) async {
    final parsed = Uri.parse(uri);
    final response = await app.handle(
      Request.fake(path: parsed.path, query: parsed.queryParameters),
    );
    expect(response.status, 200);
    expect(response.headers['content-type'], 'application/vnd.api+json');
    return jsonDecode(utf8.decode(await response.bodyBytes()))
        as Map<String, Object?>;
  }

  setUp(() async {
    base = Directory.systemTemp.createTempSync('daravel_json_api');
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .withRouting(
          web: (router) {
            router
              ..get('/articles', (Request request) async {
                final page = await Article.definition
                    .query()
                    .orderBy('id')
                    .get();
                return JsonApiResource.collection<Article>(
                  page.toList(),
                  ArticleResource.new,
                );
              })
              ..get('/paged', (Request request) async {
                final page = await Article.definition
                    .query()
                    .orderBy('id')
                    .paginate(perPage: 1);
                return JsonApiResource.collection<Article>(
                  page,
                  ArticleResource.new,
                );
              })
              ..get(
                '/ranked',
                (Request request) async => JsonApiResource.collection<Article>(
                  (await Article.definition.query().orderBy('id').get())
                      .toList(),
                  RankedResource.new,
                ),
              )
              ..get(
                '/whole',
                (Request request) async =>
                    WholeResource((await Article.definition.query().find(1))!),
              )
              ..get('/whole-loaded', (Request request) async {
                final article = await Article.definition
                    .query()
                    .with_(['author'])
                    .find(1);
                return WholeResource(article!);
              })
              ..get('/resolved', (Request request) async {
                final article = await Article.definition
                    .query()
                    .with_(['author', 'comments'])
                    .find(1);
                return ResolvedResource(article!);
              })
              ..get(
                '/made',
                (Request request) async => JsonApiResource.collection<Article>(
                  (await Article.definition.query().orderBy('id').get())
                      .toList(),
                  MadeResource.new,
                ),
              )
              ..get(
                '/holding',
                (Request request) async => HoldingResource(
                  (await Article.definition.query().find(1))!,
                ),
              )
              ..get(
                '/resolved-later',
                (Request request) async => ResolvedResource(
                  (await Article.definition.query().find(1))!,
                ),
              )
              ..get('/one', (Request request) async {
                final article = await Article.definition.query().find(1);
                return ArticleResource(article!);
              });
          },
        )
        .create();
    await app.boot();
    await app.run(() async {
      for (final sql in const [
        'CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT)',
        'CREATE TABLE articles (id INTEGER PRIMARY KEY, title TEXT, body TEXT, '
            'author_id INTEGER)',
        'CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT, '
            'article_id INTEGER, author_id INTEGER)',
        'CREATE TABLE labels (id INTEGER PRIMARY KEY, name TEXT)',
        'CREATE TABLE article_label (article_id INTEGER, label_id INTEGER)',
      ]) {
        await DB.statement(sql);
      }
      await DB.table('authors').insert([
        {'id': 1, 'name': 'Ana'},
        {'id': 2, 'name': 'Budi'},
      ]);
      await DB.table('articles').insert([
        {'id': 1, 'title': 'One', 'body': 'b1', 'author_id': 1},
        {'id': 2, 'title': 'Two', 'body': 'b2', 'author_id': 1},
      ]);
      await DB.table('notes').insert([
        {'id': 1, 'body': 'n1', 'article_id': 1, 'author_id': 2},
        {'id': 2, 'body': 'n2', 'article_id': 1, 'author_id': 1},
      ]);
      await DB.table('labels').insert([
        {'id': 1, 'name': 'dart'},
      ]);
      await DB.table('article_label').insert([
        {'article_id': 1, 'label_id': 1},
        {'article_id': 2, 'label_id': 1},
      ]);
    });
  });

  tearDown(() async {
    JsonApiResource.jsonApiInformation = const {};
    JsonApiResource.maxRelationshipDepth(5);
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  test('a resource object, with no relationships unless asked', () async {
    expect(await get('/one'), {
      'data': {
        'id': '1',
        'type': 'articles',
        'attributes': {'title': 'One', 'body': 'b1'},
        'links': {'self': '/articles/1'},
        'meta': {'views': 3},
      },
    });
  });

  test('members keep Laravel\'s order', () async {
    final data = (await get('/one?include=author'))['data']! as Map;
    expect(data.keys, [
      'id',
      'type',
      'attributes',
      'relationships',
      'links',
      'meta',
    ]);
  });

  test('fields narrow the attributes of a type', () async {
    final body = await get('/one?fields[articles]=title');
    expect((body['data']! as Map)['attributes'], {'title': 'One'});
  });

  test('empty fields leave no attributes', () async {
    final body = await get('/one?fields[articles]=');
    expect((body['data']! as Map).containsKey('attributes'), isFalse);
  });

  test('fields reach included objects by their type', () async {
    final body = await get('/one?include=comments&fields[notes]=id');
    expect((body['included']! as List).first, {'id': '1', 'type': 'notes'});
  });

  test('include loads the relation and identifies it', () async {
    final body = await get('/one?include=author');
    expect((body['data']! as Map)['relationships'], {
      'author': {
        'data': {'id': '1', 'type': 'authors'},
      },
    });
    expect(body['included'], [
      {
        'id': '1',
        'type': 'authors',
        'attributes': {'name': 'Ana'},
      },
    ]);
  });

  test('an unknown include is ignored', () async {
    final body = await get('/one?include=nothing');
    expect(body.containsKey('included'), isFalse);
    expect((body['data']! as Map).containsKey('relationships'), isFalse);
  });

  test('nested includes load, and included carries identifiers', () async {
    final body = await get('/one?include=comments.author');
    final included = (body['included']! as List).cast<Map<String, Object?>>();
    expect(
      [for (final i in included) '${i['type']}:${i['id']}'],
      ['notes:1', 'notes:2', 'authors:2', 'authors:1'],
    );
    expect(included.first['relationships'], {
      'author': {
        'data': {'id': '2', 'type': 'authors'},
      },
    });
  });

  test('included holds each object once', () async {
    final body = await get('/articles?include=author');
    expect((body['included']! as List).length, 1);
    final data = (body['data']! as List).cast<Map<String, Object?>>();
    expect(data, hasLength(2));
  });

  test('BelongsToMany rows with the same content are included once', () async {
    final body = await get('/articles?include=labels');
    expect(body['included'], [
      {
        'id': '1',
        'type': 'labels',
        'attributes': {'name': 'dart'},
      },
    ]);
  });

  for (final names in [
    ['labels', 'first', 'second'],
    ['first', 'labels', 'second'],
    ['first', 'second', 'labels'],
  ]) {
    group('one that ${names.join(', ')} name is included', () {
      List<Object?> included(Map<String, Object?> Function(String name) meta) =>
          LabelledResource(Article()..setAttr('id', 1), names, meta).toPayload(
                Request.fake(query: {'include': names.join(',')}),
              )['included']!
              as List<Object?>;

      test('once where all say the same', () {
        expect(included((_) => const {}), hasLength(1));
      });

      test('twice where the BelongsToMany says something else', () {
        expect(
          included((name) => {if (name == 'labels') 'rank': 1}),
          hasLength(2),
        );
      });
    });
  }

  test('BelongsToMany rows stay when their pivot data differs', () async {
    final body = await get('/ranked?include=labels');
    expect(
      [
        for (final label in body['included']! as List)
          ((label as Map)['meta']! as Map)['article'],
      ],
      [1, 2],
    );
  });

  test('a relation loaded for include is no attribute of a resource made from '
      'the JSON of its model', () async {
    final body = await get('/whole?include=author');
    expect((body['data']! as Map)['attributes'], {
      'id': 1,
      'title': 'One',
      'body': 'b1',
      'author_id': 1,
    });
    expect(body['included'], hasLength(1));
  });

  test('a relation the route loaded itself stays an attribute', () async {
    final body = await get('/whole-loaded?include=author');
    expect(((body['data']! as Map)['attributes']! as Map)['author'], {
      'id': 1,
      'name': 'Ana',
    });
  });

  test('a resolver gives a resource or a collection of resources', () async {
    final body = await get('/resolved?include=author,comments');
    expect((body['data']! as Map)['relationships'], {
      'author': {
        'data': {'id': '1', 'type': 'authors'},
      },
      'comments': {
        'data': [
          {'id': '1', 'type': 'notes'},
          {'id': '2', 'type': 'notes'},
        ],
      },
    });
    expect(body['included'], hasLength(3));
  });

  test('what a resolver takes from its relation is loaded first, and what is '
      'asked for below it as well', () async {
    final body = await get('/resolved-later?include=author,comments.author');
    expect(
      [
        for (final object in body['included']! as List)
          '${(object as Map)['type']}:${object['id']}',
      ],
      ['authors:1', 'notes:1', 'notes:2', 'authors:2'],
    );
  });

  group('what is asked for below a resolver is loaded', () {
    Note note(int id, int author) =>
        Note()..forceFill({'id': id, 'body': 'n$id', 'author_id': author});

    Future<List<String>> included() async => [
      for (final object
          in (await get('/made?include=comments.author'))['included']! as List)
        '${(object as Map)['type']}:${object['id']}',
    ];

    test('when it makes its models anew, and it is asked once', () async {
      var asked = 0;
      _made = (article) {
        asked++;
        return article.key == 1 ? NoteResource(note(7, 2)) : null;
      };
      expect(await included(), ['notes:7', 'authors:2']);
      expect(asked, 2, reason: 'once for each article');
    });

    test('when the model has no relation of that name', () async {
      _made = (article) => article.key == 1 ? note(7, 2) : null;
      final body = await get('/made?include=latest.author');
      expect(
        [
          for (final object in body['included']! as List)
            '${(object as Map)['type']}:${object['id']}',
        ],
        ['notes:7', 'authors:2'],
      );
    });

    test('for each resource by its own resolver', () async {
      final notes = {1: note(1, 2), 2: note(2, 1)};
      _made = (article) => NoteResource(notes[article.key]!);
      expect(
        await included(),
        unorderedEquals(['notes:1', 'authors:2', 'notes:2', 'authors:1']),
      );
    });

    test('for resources of two classes', () async {
      final notes = [BriefNoteResource(note(1, 2)), NoteResource(note(2, 1))];
      _made = (article) => article.key == 1 ? notes : null;
      expect(await included(), ['notes:1', 'notes:2', 'authors:1']);
    });

    test('and null is an answer too', () async {
      final shared = MadeNoteResource(note(1, 2));
      _made = (_) => shared;
      var asked = 0;
      _madeAuthor = () {
        asked++;
        return null;
      };
      await get('/made?include=comments.author.articles');
      expect(asked, 1, reason: 'one resource, of two articles');
    });
  });

  test('the relations of a resource are all loaded before a resolver of it '
      'runs, in whatever order they are asked for', () async {
    _made = (article) => [
      for (final note in [
        Note()..forceFill({'id': 7, 'body': 'n', 'author_id': 2}),
      ])
        if (article.relations['author']! case Author()) note,
    ];
    for (final include in [
      'author,comments.author',
      'comments.author,author',
    ]) {
      final body = await get('/made?include=$include');
      expect(
        [
          for (final object in body['included']! as List)
            '${(object as Map)['type']}:${object['id']}',
        ],
        unorderedEquals(['authors:1', 'notes:7', 'authors:2']),
        reason: include,
      );
    }
  });

  test('what a resource declares is asked again once its relations are '
      'loaded, and then no more', () async {
    for (final include in ['author', 'author.articles']) {
      HoldingResource.declared = 0;
      final body = await get('/holding?include=$include');
      expect(HoldingResource.declared, 2, reason: include);
      expect((body['data']! as Map)['relationships'], {
        'author': {
          'data': {'id': '1', 'type': 'authors'},
        },
      }, reason: include);
    }
  });

  test('a collection loads a page in one query per relation', () async {
    final count = await app.run(() async {
      final (_, queries) = await DB.manager.captureQueries(() async {
        await get('/articles?include=author,comments.author');
      });
      return queries.length;
    });
    expect(count, 4, reason: 'articles, authors, notes, their authors');
  });

  test('a relation of the model that the resource does not declare is not '
      'loaded, whoever asks', () async {
    for (final include in ['author', 'comments.author']) {
      await app.run(() async {
        final (body, queries) = await DB.manager.captureQueries(
          () => get('/ranked?include=$include'),
        );
        expect(queries, hasLength(1), reason: 'the articles');
        expect(body.containsKey('included'), isFalse);
      });
    }
  });

  test('an empty relation is an empty list', () async {
    final body = await get('/articles?include=comments');
    final second = (body['data']! as List)[1] as Map<String, Object?>;
    expect(second['relationships'], {
      'comments': {'data': <Object?>[]},
    });
  });

  test('a missing to-one relation is null', () async {
    await app.run(
      () => DB.table('articles').where('id', 1).update({'author_id': null}),
    );
    final body = await get('/one?include=author');
    expect((body['data']! as Map)['relationships'], {
      'author': {'data': null},
    });
    expect(body.containsKey('included'), isFalse);
  });

  test('a paginator adds links and meta', () async {
    final body = await get('/paged');
    expect(body.keys, ['data', 'links', 'meta']);
    expect((body['meta']! as Map)['total'], 2);
    expect(body['links'], contains('next'));
  });

  test('configure adds the jsonapi member', () async {
    JsonApiResource.configure(version: '1.1', ext: ['atomic']);
    expect((await get('/one'))['jsonapi'], {
      'version': '1.1',
      'ext': ['atomic'],
    });
  });

  test('depth limits include', () async {
    JsonApiResource.maxRelationshipDepth(1);
    final body = await get('/one?include=comments.author');
    final types = {
      for (final i in (body['included']! as List).cast<Map<String, Object?>>())
        i['type'],
    };
    expect(types, {'notes'});
  });

  group('a resolver whose resources lead on is followed as deep as a request '
      'can ask', () {
    List<String> included({bool viaArticle = false}) {
      ChainedResource.made = 0;
      final payload = ChainedResource(
        Author()..setAttr('id', 1),
        viaArticle: viaArticle,
      ).toPayload(Request.fake(query: {'include': 'next'}));
      return [
        for (final object
            in (payload['included']! as List).cast<Map<String, Object?>>())
          '${object['type']} ${object['id']}',
      ];
    }

    test('from one to the next', () {
      expect(included(), [for (var id = 2; id <= 6; id++) 'authors $id']);
      JsonApiResource.maxRelationshipDepth(2);
      expect(included(), ['authors 2', 'authors 3']);
    });

    test('and with a loaded relation between them', () {
      expect(included(viaArticle: true), [
        'articles 1',
        'authors 2',
        'articles 2',
        'authors 3',
        'articles 3',
        // Loaded, so it is there whatever the depth.
        'authors 4',
      ]);
    });

    test('from the shorter of two ways to one resource', () {
      JsonApiResource.maxRelationshipDepth(2);
      for (final longFirst in [true, false]) {
        ChainedResource.made = 0;
        final shared = ChainedResource(
          Author()
            ..setAttr('id', 2)
            ..setRelation('next', null),
        );
        final payload = _TwoWays(
          Author()..setAttr('id', 1),
          shared,
          longFirst: longFirst,
        ).toPayload(Request.fake(query: {'include': 'next,way.next'}));
        expect(
          [
            for (final object
                in (payload['included']! as List).cast<Map<String, Object?>>())
              object['id'],
          ],
          unorderedEquals(['2', '9', '3']),
          reason: 'the long way first: $longFirst',
        );
      }
    });

    test('from the way of this answer to a resource that is kept', () {
      JsonApiResource.maxRelationshipDepth(2);
      ChainedResource.made = 0;
      final kept = ChainedResource(
        Author()
          ..setAttr('id', 2)
          ..setRelation('next', null),
      );
      List<Object?> ids(JsonApiResource<Author> of, String include) => [
        for (final object
            in (of.toPayload(
                      Request.fake(query: {'include': include}),
                    )['included']!
                    as List)
                .cast<Map<String, Object?>>())
          object['id'],
      ];
      _TwoWays root() =>
          _TwoWays(Author()..setAttr('id', 1), kept, longFirst: false);
      expect(ids(root(), 'next'), ['2', '3']);
      expect(ids(root(), 'way.next'), unorderedEquals(['9', '2']));
      expect(ids(root(), 'next'), ['2', '3']);
      expect(ids(root(), 'way.next'), unorderedEquals(['9', '2']));
      // Nothing leads to it where it is the one that is returned.
      expect(ids(kept, 'next'), ['3', '4']);
    });
  });

  test('a path that leads nowhere asks for what comes before that', () async {
    final whole = await get('/one?include=comments.author');
    for (final include in [
      'comments.author,comments.author',
      'comments,comments.author',
      'comments.author.nothing,nothing.author',
      '.,,comments.author.,.author',
    ]) {
      expect(await get('/one?include=$include'), whole, reason: include);
    }
    final comments = await get('/one?include=comments');
    for (final include in ['comments.', 'nothing,comments,nothing.a.b']) {
      expect(await get('/one?include=$include'), comments, reason: include);
    }
  });

  group('names in the query cost their length, not that for each object: ', () {
    /// An article with a note for every fourth of [size] names.
    Article article(int size) => Article()
      ..forceFill({'id': 1, 'title': 'One', 'body': 'b'})
      ..setRelation('comments', [
        for (var id = 1; id <= size ~/ 4; id++)
          Note()..forceFill({'id': id, 'body': 'n'}),
      ]);

    for (final (label, query) in <(String, Map<String, String> Function(int))>[
      (
        'relations below one that is included',
        (size) => {
          'include': [for (var i = 0; i < size; i++) 'comments.r$i'].join(','),
        },
      ),
      (
        'the same relation again',
        (size) => {'include': List.filled(size, 'comments.author').join(',')},
      ),
      (
        'attributes of a type that is included',
        (size) => {
          'include': 'comments',
          'fields[notes]': [for (var i = 0; i < size; i++) 'f$i'].join(','),
        },
      ),
    ]) {
      test(label, () async {
        await expectLinear(8192, (size) {
          final resource = article(size);
          final asked = query(size);
          return () =>
              ArticleResource(resource).toPayload(Request.fake(query: asked));
        });
      });
    }
  });

  test('outside a route, what is not loaded is left out', () async {
    await app.run(() async {
      final article = await Article.definition.query().find(1);
      final request = Request.fake(query: {'include': 'author'});
      final payload = ArticleResource(article!).toPayload(request);
      expect(payload.containsKey('included'), isFalse);
    });
  });

  test('a resource written out before has in the response what the request '
      'asks for', () async {
    await app.run(() async {
      final article = await Article.definition.query().find(1);
      final resource = ArticleResource(article!);
      resource.toJson();
      final request = Request.fake(query: {'include': 'author'});
      // As a handler that logs its answer, nothing loaded yet.
      expect(resource.toPayload(request).containsKey('included'), isFalse);

      await resource.prepare(request);
      final payload = resource.toPayload(request);

      expect(payload['included'], hasLength(1));
      expect((payload['data']! as Map)['relationships'], contains('author'));
      // And nothing of that request in what follows it.
      expect(resource.toPayload().containsKey('included'), isFalse);
      expect(resource.toJson(), isNot(contains('relationships')));
    });
  });

  test('a resource without a model needs toId', () {
    final payload = PlainResource(const {'id': 7, 'a': 1}).toPayload();
    expect((payload['data']! as Map)['id'], '7');
  });

  test('additional data goes next to data', () async {
    await app.run(() async {
      final article = await Article.definition.query().find(1);
      final payload = ArticleResource(article!)
          .additional({'extra': true})
          .toPayload();
      expect(payload['extra'], isTrue);
    });
  });

  test('additional meta goes beside that of a paginator', () async {
    await app.run(() async {
      final page = await Article.definition.query().paginate(perPage: 1);
      final payload = JsonApiResource.collection(page, ArticleResource.new)
          .additional({
            'meta': {'mine': 1},
          })
          .toPayload();
      expect(payload['meta'], containsPair('mine', 1));
      expect(payload['meta'], containsPair('total', 2));
    });
  });
}
