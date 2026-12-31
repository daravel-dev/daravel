// The Daravel side of bench/interop/laravel_matrix.sh: one step per run, on
// the SQLite database a Laravel 8 to 13 application uses too. The settings
// (COMPAT_LARAVEL_VERSION, SESSION_*, DB_*) come from the environment.
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_test/daravel_test.dart';

const String cookieName = 'interop_session';

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;
}

/// The Laravel side's `Exam`.
final class Exam extends Model {
  static final ModelDefinition<Exam> definition = ModelDefinition<Exam>(
    table: 'exams',
    factory: Exam.new,
    timestamps: false,
    casts: {'price': Cast.decimalString(2), 'ratio': Cast.decimalString(3)},
  );

  @override
  ModelDefinition<Exam> get modelDefinition => Exam.definition;
}

final class Author extends Model {
  static final ModelDefinition<Author> definition = ModelDefinition<Author>(
    table: 'authors',
    factory: Author.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Author> get modelDefinition => Author.definition;
}

final class Comment extends Model {
  static final ModelDefinition<Comment> definition = ModelDefinition<Comment>(
    table: 'comments',
    factory: Comment.new,
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<Author>(() => Author.definition, foreignKey: 'author_id'),
    },
  );

  @override
  ModelDefinition<Comment> get modelDefinition => Comment.definition;
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    timestamps: false,
    relations: {
      'author': () =>
          BelongsTo<Author>(() => Author.definition, foreignKey: 'author_id'),
      'comments': () =>
          HasMany<Comment>(() => Comment.definition, foreignKey: 'post_id'),
      'labels': () => BelongsToMany<Label>(
        () => Label.definition,
        pivotTable: 'label_post',
        foreignPivotKey: 'post_id',
        relatedPivotKey: 'label_id',
        withPivot: const ['rank'],
      ),
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;
}

final class Label extends Model {
  static final ModelDefinition<Label> definition = ModelDefinition<Label>(
    table: 'labels',
    factory: Label.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Label> get modelDefinition => Label.definition;
}

final class Note extends Model {
  static final ModelDefinition<Note> definition = ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    timestamps: false,
    relations: {
      'subject': () =>
          MorphTo(types: [() => Post.definition, () => Author.definition]),
    },
  );

  @override
  ModelDefinition<Note> get modelDefinition => Note.definition;
}

final class LabelResource extends JsonApiResource<Label> {
  LabelResource(super.resource);

  @override
  String toType(Request? request) => 'labels';

  @override
  Map<String, Object?> toAttributes(Request? request) => {
    'name': resource.getAttr<String>('name'),
  };
}

final class NoteResource extends JsonApiResource<Note> {
  NoteResource(super.resource);

  @override
  String toType(Request? request) => 'notes';

  @override
  Map<String, Object?> toAttributes(Request? request) => {
    'body': resource.getAttr<String>('body'),
  };

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'subject': JsonApiRelationship<Model>(
      (Model subject) => switch (subject) {
        final Post post => PostResource(post),
        _ => AuthorResource(subject as Author),
      },
    ),
  };
}

final class AuthorResource extends JsonApiResource<Author> {
  AuthorResource(super.resource);

  @override
  String toType(Request? request) => 'authors';

  @override
  Map<String, Object?> toAttributes(Request? request) => {
    'name': resource.getAttr<String>('name'),
  };
}

final class CommentResource extends JsonApiResource<Comment> {
  CommentResource(super.resource);

  @override
  String toType(Request? request) => 'comments';

  @override
  Map<String, Object?> toAttributes(Request? request) => {
    'body': resource.getAttr<String>('body'),
    'stars': resource.getAttr<int>('stars'),
  };

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(AuthorResource.new),
  };
}

final class PostResource extends JsonApiResource<Post> {
  PostResource(super.resource);

  @override
  String toType(Request? request) => 'posts';

  @override
  Map<String, Object?> toAttributes(Request? request) => {
    'title': resource.getAttr<String>('title'),
    'body': resource.getAttr<String>('body'),
  };

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(AuthorResource.new),
    'comments': JsonApiRelationship<Comment>(CommentResource.new),
    'labels': JsonApiRelationship<Label>(LabelResource.new),
  };

  @override
  Map<String, Object?> toLinks(Request? request) => {
    'self': '/posts/${resource.key}',
  };

  @override
  Map<String, Object?> toMeta(Request? request) => {'views': 3};
}

final class RankedLabelResource extends JsonApiResource<Label> {
  RankedLabelResource(super.resource);

  @override
  String toType(Request? request) => 'labels';

  @override
  Map<String, Object?> toAttributes(Request? request) => {
    'name': resource.getAttr<String>('name'),
  };

  @override
  Map<String, Object?> toMeta(Request? request) => {
    'rank': resource.pivot?['rank'],
  };
}

final class RankedResource extends JsonApiResource<Post> {
  RankedResource(super.resource);

  @override
  String toType(Request? request) => 'posts';

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'labels': JsonApiRelationship<Label>(RankedLabelResource.new),
  };
}

/// Laravel's default `toArray`: the array of the model.
final class WholeResource extends JsonApiResource<Post> {
  WholeResource(super.resource);

  @override
  String toType(Request? request) => 'posts';

  @override
  Map<String, Object?> toArray(Request? request) => resource.toJson();

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(AuthorResource.new),
    'comments': JsonApiRelationship<Comment>(CommentResource.new),
  };
}

/// Resolvers that give resources, not models.
final class ResolvedResource extends JsonApiResource<Post> {
  ResolvedResource(super.resource);

  @override
  String toType(Request? request) => 'posts';

  @override
  Map<String, Object?> toAttributes(Request? request) => {
    'title': resource.getAttr<String>('title'),
  };

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<Author>(
      AuthorResource.new,
      resolver: (post) => AuthorResource(post.relations['author']! as Author),
    ),
    'comments': JsonApiRelationship<Comment>(
      CommentResource.new,
      resolver: (post) => JsonApiResource.collection<Comment>(
        (post.relations['comments']! as Iterable<Object?>).cast<Comment>(),
        CommentResource.new,
      ),
    ),
  };
}

Author author(int id, String name) =>
    Author()..forceFill({'id': id, 'name': name});

Comment comment(int id, String body, Author by) => Comment()
  ..forceFill({'id': id, 'body': body, 'stars': id * 2})
  ..setRelation('author', by);

Post post(int id, Author? by, List<Comment> comments) => Post()
  ..forceFill({'id': id, 'title': 'T$id', 'body': 'B$id'})
  ..setRelation('author', by)
  ..setRelation('comments', comments);

Future<void> main(List<String> args) async {
  final app = Application.configure(basePath: Directory.current.path)
      .withSession()
      .withEnv({'LOG_LEVEL': 'error', 'SESSION_COOKIE': cookieName})
      .withAuth((auth) {
        auth.session<User>('web', ModelUserProvider<User>(User.definition));
        // Sanctum's tokens, owned by Laravel's App\Models\User.
        auth.token<User>(
          'sanctum',
          ModelUserProvider<User>(
            User.definition,
            morphClass: r'App\Models\User',
          ),
        );
        // tymon/jwt-auth's tokens, with JWT_SECRET and JWT_SUBJECT_CLASS
        // from the environment; only when the run gives a secret.
        if (Platform.environment['JWT_SECRET'] != null) {
          auth.jwt<User>('jwt', ModelUserProvider<User>(User.definition));
        }
      })
      .withRouting(
        web: (router) {
          SessionGuard<User> guard() =>
              App.make<AuthManager>().guard('web') as SessionGuard<User>;
          router.group((r) {
            r.get('/touch', (request) {
              request.session.put('daravel', 'héllo');
              return {
                'id': request.session.id,
                'name': request.session.get<String>('name'),
                'status': request.session.get<String>('status'),
              };
            });
            r
                .get('/whoami', (request) async => {'user': await guard().id()})
                .middleware(['auth:web']);
            r.get(
              '/form',
              (_) => Response.text('form').withCookie(
                'theme',
                'dark é',
                maxAge: const Duration(minutes: 10),
              ),
            );
            r.post('/form', (request) => {'theme': request.cookies['theme']});
            r.get('/invalid', (request) {
              throw ValidationException({
                'title': ['Title is required.'],
              });
            });
            r.get('/errors', (request) => {'errors': request.session.errors});
            r.get('/remember', (request) async {
              final ok = await guard().attempt({
                'email': 'ana@example.com',
                'password': 'secret',
              }, remember: true);
              return {'ok': ok};
            });
            r.get('/signin', (request) async {
              final ok = await guard().attempt({
                'email': 'ana@example.com',
                'password': 'secret',
              });
              request.session.put('daravel', 'héllo');
              return {'id': request.session.id, 'ok': ok};
            });
          }, middleware: const ['web']);
          router.post('/wire/validate', (request) async {
            await request.validate({
              'email': 'required|email',
              'name': 'required|min:3',
              'age': 'integer',
            });
            return {'ok': true};
          });
          router.post('/wire/terms', (request) async {
            await request.validate({
              'tos': 'accepted',
              'paid_tos': 'accepted_if:plan,paid,gold',
              'ads': 'declined',
              'calls': 'declined_if:plan,paid',
            });
            return {'ok': true};
          });
          final ana = author(1, 'Ana');
          final one = post(1, ana, [
            comment(1, 'c1', author(2, 'Budi')),
            comment(2, 'c2', ana),
          ]);
          final two = post(2, ana, []);
          final label = Label()..forceFill({'id': 1, 'name': 'dart'});
          one.setRelation('labels', [label]);
          two.setRelation('labels', [label]);
          Note note(int id, Model subject) => Note()
            ..forceFill({'id': id, 'body': 'n$id'})
            ..setRelation('subject', subject);
          final notes = [note(1, one), note(2, ana), note(3, two)];
          Future<List<Post>> stored() async =>
              (await Post.definition.query().orderBy('id').get()).toList();
          router
            ..get(
              '/jsonapi/ranked',
              (_) async => JsonApiResource.collection<Post>(
                await stored(),
                RankedResource.new,
              ),
            )
            ..get(
              '/jsonapi/stored',
              (_) async => PostResource((await stored()).first),
            )
            ..get(
              '/jsonapi/whole',
              (_) async => WholeResource((await stored()).first),
            )
            ..get(
              '/jsonapi/whole-loaded',
              (_) async => WholeResource(
                (await Post.definition.query().with_(['author']).find(1))!,
              ),
            )
            ..get(
              '/jsonapi/wholes',
              (_) async => JsonApiResource.collection<Post>(
                await stored(),
                WholeResource.new,
              ),
            )
            ..get(
              '/jsonapi/resolved',
              (_) async => ResolvedResource((await stored()).first),
            )
            ..get(
              '/jsonapi/notes',
              (_) => JsonApiResource.collection<Note>(notes, NoteResource.new),
            )
            ..get('/jsonapi/configured', (_) {
              JsonApiResource.configure(
                version: '1.1',
                ext: ['atomic'],
                meta: {'a': 1},
              );
              return PostResource(two);
            })
            ..get('/jsonapi/post', (_) => PostResource(one))
            ..get('/jsonapi/empty', (_) => PostResource(two))
            ..get('/jsonapi/none', (_) => PostResource(post(3, null, [])))
            ..get(
              '/jsonapi/posts',
              (_) => JsonApiResource.collection<Post>([
                one,
                two,
              ], PostResource.new),
            )
            ..get(
              '/jsonapi/page',
              (_) => JsonApiResource.collection<Post>(
                LengthAwarePaginator<Post>(
                  items: [one, two],
                  total: 30,
                  perPage: 2,
                  currentPage: 2,
                  path: 'http://localhost/posts',
                ),
                PostResource.new,
              ),
            );
          router.get('/wire/model', (_) {
            final exam = Exam()
              ..forceFill({'id': 1, 'price': '12.5', 'ratio': '0.1255'})
              ..setRelation(
                'tipeUjian',
                Exam()..forceFill({'id': 2, 'price': '0.125', 'ratio': 3}),
              )
              ..setRelation('jenisSoal', null);
            return Response.json(exam.toJson());
          });
          router.get(
            '/wire/paginator',
            (_) => Response.json(
              LengthAwarePaginator<int>(
                items: const [1, 2],
                total: 30,
                perPage: 15,
                currentPage: 2,
                path: 'http://localhost/items',
              ).toJson(),
              // Laravel's default JsonResponse escapes `/`.
              phpCompatible: true,
            ),
          );
          router
              .get('/token/whoami', (request) async {
                final guard = Auth.tokenGuard('sanctum');
                return {
                  'user': (await guard.user())?.authIdentifier,
                  'can': await guard.tokenCan('posts:read'),
                  'cannot': await guard.tokenCan('posts:write'),
                };
              })
              .middleware(['auth:sanctum']);
          router
              .get(
                '/jwt/whoami',
                (request) async => {
                  'user': (await Auth.guard('jwt').user())?.authIdentifier,
                },
              )
              .middleware(['auth:jwt']);
          router.bind('user', (_, _) async => null);
          router.get('/wire/bound/{user}', (_) => 'x').middleware(['auth:web']);
        },
      )
      .create();
  await app.boot();
  final client = TestClient(app);
  Map<String, String> cookie(List<String> args) => {
    if (args.length > 1)
      'cookie': '$cookieName=${Uri.encodeComponent(args[1])}',
  };
  const json = {'accept': 'application/json'};
  final out = await app.run(() async {
    switch (args.first) {
      case 'touch': // [cookie]: a request carrying Laravel's cookie, or none.
        return (await client.get('/touch', headers: cookie(args))).body;
      case 'invalid': // <cookie>: fails validation, as a browser.
        final response = await client.get(
          '/invalid',
          headers: {'accept': 'text/html', ...cookie(args)},
        );
        return jsonEncode({'status': response.status});
      case 'errors': // <cookie>
        return (await client.get('/errors', headers: cookie(args))).body;
      case 'form': // [cookies]: the page of a form, or with them the post.
        final cookies = args.length > 1 ? args[1] : '';
        final token = RegExp('XSRF-TOKEN=([^;]*)').firstMatch(cookies)?[1];
        final response = token == null
            ? await client.get('/form', headers: json)
            : await client.post(
                '/form',
                headers: {
                  ...json,
                  'cookie': cookies,
                  'x-xsrf-token': Uri.decodeComponent(token),
                },
              );
        return jsonEncode({
          'status': response.status,
          'body': token == null ? response.body : response.jsonMap,
          'cookies': [
            for (final line in response.headers.all('set-cookie'))
              line.split(';').first,
          ].join('; '),
        });
      case 'whoami': // <cookie>
        final response = await client.get(
          '/whoami',
          headers: {...json, ...cookie(args)},
        );
        return response.body;
      case 'recall': // <cookie name> <cookie>
        final response = await client.get(
          '/whoami',
          headers: {
            ...json,
            'cookie': '${args[1]}=${Uri.encodeComponent(args[2])}',
          },
        );
        return response.body;
      case 'remember':
        final response = await client.get('/remember');
        final line = response.headers
            .all('set-cookie')
            .firstWhere((l) => l.startsWith('remember_web_'));
        final equals = line.indexOf('=');
        return jsonEncode({
          'name': line.substring(0, equals),
          'cookie': Uri.decodeComponent(
            line.substring(equals + 1, line.indexOf(';')),
          ),
        });
      case 'signin':
        return (await client.get('/signin')).body;
      case 'token-write': // [expired]
        final user = (await User.definition.query().find(7))!;
        final issued = await Auth.tokenGuard('sanctum').issue(
          user as Authenticatable,
          'matrix',
          abilities: const ['posts:read'],
          expiresAt: args.length > 1 && args[1] == 'expired'
              ? Clock.now().toUtc().subtract(const Duration(minutes: 1))
              : null,
        );
        return jsonEncode({'plain': issued.plainTextToken});
      case 'jwt-write': // [expired]
        final user = (await User.definition.query().find(7))!;
        final expired = args.length > 1 && args[1] == 'expired';
        final token = await Auth.jwtGuard('jwt').issue(
          user as Authenticatable,
          ttl: expired ? const Duration(seconds: -60) : null,
        );
        return jsonEncode({'plain': token});
      case 'jwt-read': // <token>
        final response = await client.get(
          '/jwt/whoami',
          headers: {...json, 'authorization': 'Bearer ${args[1]}'},
        );
        return response.status == 200
            ? response.body
            : jsonEncode({'user': null});
      case 'token-read': // <plain token>
        final response = await client.get(
          '/token/whoami',
          headers: {...json, 'authorization': 'Bearer ${args[1]}'},
        );
        final id = int.parse(args[1].split('|').first);
        final used = await DB
            .table('personal_access_tokens')
            .where('id', id)
            .value<Object?>('last_used_at');
        final body = response.status == 200
            ? response.jsonMap
            : const <String, Object?>{'user': null};
        return jsonEncode({...body, 'last_used': used != null});
      case 'crypt':
        return jsonEncode({
          'encrypt': await Crypt.encrypt('fröm daravel'),
          'string': await Crypt.encryptString('fröm daravel'),
          'hash': await Hash.make('secret'),
        });
      case 'decrypt': // <encrypt payload> <encryptString payload> <hash>
        return jsonEncode({
          'encrypt': await Crypt.decrypt<String>(args[1]),
          'string': await Crypt.decryptString(args[2]),
          'hash': await Hash.check('secret', args[3]),
        });
      case 'wire':
        final responses = [
          await client.post(
            '/wire/validate',
            json: {'email': 'x', 'age': 'a'},
            headers: json,
          ),
          await client.get('/wire/nope', headers: json),
          await client.get('/wire/validate', headers: json),
          await client.post(
            '/wire/terms',
            json: {'plan': 'gold', 'tos': 'no', 'ads': 'yes'},
            headers: json,
          ),
          await client.get('/wire/model', headers: json),
          await client.get('/wire/paginator', headers: json),
          await client.get('/wire/bound/7', headers: json),
        ];
        return jsonEncode([
          for (final response in responses)
            {'status': response.status, 'body': response.body},
        ]);
      case 'jsonapi':
        return jsonEncode([
          for (final uri in const [
            '/jsonapi/post',
            '/jsonapi/post?include=author',
            '/jsonapi/post?include=comments',
            '/jsonapi/post?include=comments.author',
            '/jsonapi/post?include=author,comments.author',
            '/jsonapi/post?fields[posts]=title',
            '/jsonapi/post?fields[posts]=',
            '/jsonapi/post?include=comments&fields[comments]=body',
            '/jsonapi/post?include=nothing',
            '/jsonapi/empty?include=comments',
            '/jsonapi/none?include=author',
            '/jsonapi/posts?include=author',
            '/jsonapi/posts?include=comments.author',
            '/jsonapi/page?include=author',
            '/jsonapi/post?include=labels',
            '/jsonapi/posts?include=labels',
            '/jsonapi/notes?include=subject',
            '/jsonapi/notes?include=subject.author',
            '/jsonapi/notes?include=subject&fields[authors]=name',
            '/jsonapi/ranked?include=labels',
            '/jsonapi/stored?include=author,comments.author,labels',
            '/jsonapi/whole',
            '/jsonapi/whole?include=author,comments',
            '/jsonapi/whole-loaded?include=author,comments',
            '/jsonapi/wholes?include=comments.author',
            '/jsonapi/resolved?include=author,comments',
            '/jsonapi/resolved?include=comments.author',
            '/jsonapi/post?fields[posts][]=title',
            '/jsonapi/post?fields=title',
            '/jsonapi/post?fields[posts]=title,nothing',
            '/jsonapi/post?fields[posts]=0',
            '/jsonapi/post?include=author&fields[authors]=',
            '/jsonapi/post?include[]=author',
            '/jsonapi/post?include=',
            '/jsonapi/post?include=author,author',
            '/jsonapi/post?include=comments,author',
            '/jsonapi/post?include=comments.author.nothing',
            '/jsonapi/configured',
          ])
            await () async {
              final response = await client.get(
                uri,
                headers: {'accept': 'application/vnd.api+json'},
              );
              return {
                'uri': uri,
                'status': response.status,
                'type': response.headers['content-type'],
                'body': response.body,
              };
            }(),
        ]);
      default:
        throw ArgumentError(args.first);
    }
  });
  await app.shutdown();
  stdout.writeln(out);
}
