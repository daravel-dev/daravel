// The code of the README of package:daravel, the page pub.dev shows.
// README.md and README.id.md of packages/daravel include the regions
// marked `#region readme-*` (`dart run tool/docs/generate.dart` writes
// them there, and `--check` fails when one is stale), and the tests below
// run them. The `bin/server.dart` of its quick start is
// package_readme_server.dart. The Dart of the README's inline table (and of
// the "Self-Documenting Routes" point) is code of the regions marked
// `#region readme-table-*`, and the last test fails when a code span of the
// table is not.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'package_readme_server.dart' as server;

// -- Models, with the members `dartisan model:sync` writes -----------------

final class User extends Model with AuthenticatableModel {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name', 'email', 'active'],
    casts: {'active': Cast.boolean},
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static ModelQuery<User> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => definition.query().where(column, operatorOrValue, value);

  static const cols = (
    id: ModelColumn<User, int>('id'),
    active: ModelColumn<User, bool>('active'),
  );

  int get id => getAttr('id');

  static Future<User> createWith({
    required String name,
    required String email,
    bool? active,
  }) => definition.query().create({
    'name': name,
    'email': email,
    'active': ?active,
  });
}

final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['title'],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static Future<Post> createWith({required String title}) =>
      definition.query().create({'title': title});

  int get id => getAttr('id');
  String get title => getAttr('title');
  set title(String value) => setAttr('title', value);
}

final class Assessment extends Model {
  static final ModelDefinition<Assessment> definition =
      ModelDefinition<Assessment>(
        table: 'assessments',
        factory: Assessment.new,
        fillable: ['title', 'score', 'email'],
      );

  @override
  ModelDefinition<Assessment> get modelDefinition => Assessment.definition;

  static Future<Assessment> findOrFail(Object id) =>
      definition.query().findOrFail(id);

  static Future<Assessment> createWith({
    required String title,
    required int score,
    required String email,
  }) => definition.query().create({
    'title': title,
    'score': score,
    'email': email,
  });

  int get id => getAttr('id');
  String get title => getAttr('title');
  int get score => getAttr('score');
  String get email => getAttr('email');
}

final class Audit extends Model {
  static final ModelDefinition<Audit> definition = ModelDefinition<Audit>(
    table: 'audits',
    factory: Audit.new,
    fillable: ['assessment_id', 'event'],
  );

  @override
  ModelDefinition<Audit> get modelDefinition => Audit.definition;

  static Future<Audit> createWith({
    required int assessmentId,
    required String event,
  }) => definition.query().create({
    'assessment_id': assessmentId,
    'event': event,
  });
}

final class CreateReadmeTables extends Migration {
  const CreateReadmeTables();

  @override
  String get name => '2026_01_01_000000_create_readme_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.string('email').unique();
      table.boolean('active').defaultTo(true);
      table.timestamps();
    });
    await schema.create('posts', (table) {
      table.id();
      table.string('title');
      table.timestamps();
    });
    await schema.create('assessments', (table) {
      table.id();
      table.string('title');
      table.integer('score');
      table.string('email');
      table.timestamps();
    });
    await schema.create('audits', (table) {
      table.id();
      table.integer('assessment_id');
      table.string('event');
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in const ['audits', 'assessments', 'posts', 'users']) {
      await schema.dropIfExists(table);
    }
  }
}

// -- The form request, its typed input (`dartisan request:sync`), the
// -- resource and the mail -------------------------------------------------

final class StoreAssessmentRequest extends FormRequest<StoreAssessmentInput> {
  const StoreAssessmentRequest();

  static const title = Field<String>('title');
  static const score = Field<int>('score');
  static const email = Field<String>('email');

  @override
  Map<String, Object> rules(Request request) => {
    title: Rules.required().string().max(120),
    score: Rules.required().integer().between(0, 100),
    email: Rules.required().email(),
  };
}

extension type const StoreAssessmentInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.field(StoreAssessmentRequest.title);
  int get score => _data.field(StoreAssessmentRequest.score);
  String get email => _data.field(StoreAssessmentRequest.email);
}

final class AssessmentResource extends JsonResource<Assessment> {
  AssessmentResource(super.resource);

  static const Map<String, Object?> schema = {
    'type': 'object',
    'properties': {
      'id': {'type': 'integer'},
      'title': {'type': 'string'},
      'score': {'type': 'integer'},
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
    'score': resource.score,
  };
}

final class AssessmentReportMail extends Mailable {
  AssessmentReportMail(this.assessment);

  final Assessment assessment;

  @override
  Envelope envelope() => Envelope(subject: 'Your ${assessment.title} report');

  @override
  MailContent content() => MailContent(text: 'You scored ${assessment.score}.');
}

// -- The inline table of the README: a post, its form request and the
// -- calls of its other rows ------------------------------------------------

final class StorePostRequest extends FormRequest<StorePostInput> {
  const StorePostRequest();

  // #region readme-table-rules
  @override
  Map<String, Object> rules(Request request) => {
    'title': Rules.required().max(120),
  };
  // #endregion readme-table-rules
}

extension type const StorePostInput(ValidatedData _data)
    implements ValidatedData {
  String get title => _data.string('title');
}

final class PostResource extends JsonResource<Post> {
  PostResource(super.resource);

  static const Map<String, Object?> schema = {
    'type': 'object',
    'properties': {
      'id': {'type': 'integer'},
      'title': {'type': 'string'},
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
  };
}

final class PostController {
  const PostController();

  Future<Object?> store(Request request, StorePostInput data) async {
    // #region readme-table-store
    final post = await Post.createWith(title: data.title);

    return PostResource(post);
    // #endregion readme-table-store
  }
}

final class UserRegistered {
  const UserRegistered(this.user);

  final User user;
}

abstract final class Stats {
  static Future<Map<String, int>> compute() async => {
    'posts': await Post.definition.query().count(),
  };
}

/// The rows of the table that are calls, run by a test with [user] signed
/// in; returns what they gave.
Future<List<Object?>> tableCalls(Request request, User user, Post post) async {
  // #region readme-table-calls
  final data = await request.validate({'title': Rules.required().max(120)});

  final users = await User.where(User.cols.active.eq(true))
      .paginate(perPage: 15);

  post.title = data.string('title');
  await DB.transaction(() => post.save());

  await Event.dispatch(UserRegistered(user));

  final signedIn = await Auth.user<User>();
  final id = await Auth.id();

  final stats = await Cache.remember('stats', 60.minutes, Stats.compute);
  // #endregion readme-table-calls
  return [users, signedIn, id, stats];
}

// -- The code of the README ------------------------------------------------

final class AssessmentController {
  const AssessmentController();

  // #region readme-store
  // lib/app/http/controllers/assessment_controller.dart
  Future<Object?> store(Request request, StoreAssessmentInput data) async {
    final assessment = await DB.transaction(() async {
      final assessment = await Assessment.createWith(
        title: data.title,
        score: data.score,
        email: data.email,
      );

      // A nested transaction is a savepoint.
      await DB.transaction(
        () => Audit.createWith(assessmentId: assessment.id, event: 'created'),
      );

      // Pushed after the outer commit, and not at all on a rollback.
      await Queue.dispatch(SendAssessmentReport(assessment.id));

      return assessment;
    });

    return AssessmentResource(assessment); // 201 Created
  }

  // #endregion readme-store
}

// #region readme-job
// lib/app/jobs/send_assessment_report.dart
final class SendAssessmentReport extends Job {
  const SendAssessmentReport(this.assessmentId);

  final int assessmentId;

  @override
  String get jobName => 'send-assessment-report';

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => [5.seconds, 30.seconds];

  @override
  Map<String, Object?> toJson() => {'assessment_id': assessmentId};

  @override
  Future<void> handle(JobContext ctx) async {
    final assessment = await Assessment.findOrFail(assessmentId);

    await Mail.to(assessment.email).send(AssessmentReportMail(assessment));
  }
}
// #endregion readme-job

void apiRoutes(Router router) {
  const assessments = AssessmentController();
  const posts = PostController();
  // #region readme-table-route
  router
      .postValidated('/posts', const StorePostRequest(), posts.store)
      .middleware([
        Mw.auth(['sanctum']),
        Mw.throttle('api'),
      ])
      .returns(PostResource.schema);
  // #endregion readme-table-route

  // #region readme-routes
  // routes/api.dart
  router
      .postValidated(
        '/assessments',
        const StoreAssessmentRequest(),
        assessments.store,
      )
      .middleware([
        Mw.auth(['sanctum']),
        Mw.throttleLimit(maxAttempts: 60),
      ])
      .returns(AssessmentResource.schema, status: 201);
  // #endregion readme-routes
}

void webRoutes(Router router) {
  // #region readme-sse
  // routes/web.dart
  router.get('/live-scores', (request) async {
    final scores = await Broadcast.subscribe('scores');

    return Response.sse(scores.messages);
  });
  // #endregion readme-sse
}

Application createTestApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMigrations(const [
          CreateReadmeTables(),
          CreatePersonalAccessTokensTable(),
        ])
        .withJobs([
          JobDefinition(
            'send-assessment-report',
            (json) => SendAssessmentReport(json['assessment_id']! as int),
          ),
        ])
        // `token`, the default guard (`Auth.user()`), and `sanctum`, the
        // one the routes name.
        .withAuth((auth) {
          auth
            ..token<User>('token', ModelUserProvider(User.definition))
            ..token<User>('sanctum', ModelUserProvider(User.definition));
        })
        .withRateLimits((limiter) {
          limiter.define(
            'api',
            (request) => Limit.perMinute(60).by(request.ip),
          );
        })
        .withRouting(api: apiRoutes, web: webRoutes, apiPrefix: '/api')
        .create();

void main() {
  late Application app;
  late TestClient client;

  setUp(() async {
    app = createTestApp();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });
  tearDown(() => app.shutdown());

  Future<User> ana() =>
      app.run(() => User.createWith(name: 'Ana', email: 'ana@example.com'));

  test(
    'routes: sanctum, the form request, 201 and the OpenAPI response',
    () async {
      final user = await ana();
      const valid = {
        'title': 'Algebra',
        'score': 87,
        'email': 'cici@example.com',
      };

      (await client.post('/api/assessments', json: valid)).assertUnauthorized();

      (await client
              .actingAs(user, guard: 'sanctum')
              .post('/api/assessments', json: {...valid, 'score': 101}))
          .assertStatus(422)
          .assertJsonPath(
            'errors.score.0',
            'The score field must be between 0 and 100.',
          );

      (await client
              .actingAs(user, guard: 'sanctum')
              .post('/api/assessments', json: valid))
          .assertCreated()
          .assertJsonPath('data.title', 'Algebra')
          .assertJsonPath('data.score', 87);

      final route = await app.run(
        () async => App.make<Router>().routes.singleWhere(
          (route) => route.path == '/api/assessments',
        ),
      );
      expect(route.declaredResponse?.schema, AssessmentResource.schema);
      expect(route.declaredResponse?.status, 201);
    },
  );

  test('routes: 60 requests a minute', () async {
    final user = await ana();
    final mail = await app.run(() async => Mail.fake());
    Future<TestResponse> store() => client
        .actingAs(user, guard: 'sanctum')
        .post('/api/assessments', json: {'title': 'x'});

    for (var i = 0; i < 60; i++) {
      (await store()).assertStatus(422);
    }
    (await store()).assertStatus(429);
    expect(mail.sent, isEmpty);
  });

  test('the transaction: a savepoint, and the job after the commit', () async {
    final user = await ana();
    final mail = await app.run(() async => Mail.fake());

    // The queue of the test is `sync`: the job runs once the outer
    // transaction committed, and sends the mail.
    (await client
            .actingAs(user, guard: 'sanctum')
            .post(
              '/api/assessments',
              json: {'title': 'Algebra', 'score': 87, 'email': 'c@example.com'},
            ))
        .assertCreated();

    await app.run(() async {
      expect(await DB.table('assessments').count(), 1);
      expect(await DB.table('audits').value<String>('event'), 'created');
    });
    mail.assertSent<AssessmentReportMail>(
      (m) => m.hasTo('c@example.com') && m.assessment.score == 87,
    );

    // The nested transaction of the region is a savepoint: one that fails
    // inside it is rolled back alone, and the outer work stays.
    await app.run(() async {
      await DB.transaction(() async {
        final assessment = await Assessment.createWith(
          title: 'Geometry',
          score: 64,
          email: 'd@example.com',
        );
        await expectLater(
          DB.transaction(() async {
            await Audit.createWith(
              assessmentId: assessment.id,
              event: 'created',
            );
            throw StateError('rolled back to the savepoint');
          }),
          throwsStateError,
        );
      });
      expect(await DB.table('assessments').count(), 2);
      expect(await DB.table('audits').count(), 1);
    });
  });

  test(
    'the transaction: a failure rolls back both and drops the job',
    () async {
      await app.run(() async {
        // The real (`sync`) queue: a fake records at the dispatch.
        final mail = Mail.fake();
        // A request that fails after the handler wrote: the outer
        // transaction takes the assessment and the savepoint's log with it.
        await expectLater(
          DB.transaction(() async {
            await const AssessmentController().store(
              Request.fake(method: 'POST', path: '/api/assessments'),
              StoreAssessmentInput(
                ValidatedData({
                  'title': 'Algebra',
                  'score': 87,
                  'email': 'c@example.com',
                }),
              ),
            );
            throw StateError('rolled back');
          }),
          throwsStateError,
        );
        expect(await DB.table('assessments').count(), 0);
        expect(await DB.table('audits').count(), 0);
        expect(mail.sent, isEmpty, reason: 'the job was dropped');
      });
    },
  );

  test('the job: three tries with a backoff, the mail', () async {
    await app.run(() async {
      final mail = Mail.fake();
      final assessment = await Assessment.createWith(
        title: 'Algebra',
        score: 87,
        email: 'c@example.com',
      );
      final job = SendAssessmentReport(assessment.id);
      expect(job.tries, 3);
      expect(job.backoff, [5.seconds, 30.seconds]);
      expect(job.toJson(), {'assessment_id': assessment.id});

      final queue = Queue.fake();
      await Queue.dispatch(job);
      queue.assertPushed<SendAssessmentReport>();
      Queue.restore();
      await Queue.dispatch(job);
      mail.assertSent<AssessmentReportMail>((m) => m.hasTo('c@example.com'));
    });
  });

  test('server-sent events: what is published on `scores`', () async {
    final response = await app.handle(
      Request.fake(method: 'GET', path: '/live-scores'),
    );
    expect(response.headers['content-type'], 'text/event-stream');
    final body = response.body;
    if (body is! StreamBody) {
      fail('Not a stream: $body');
    }
    final received = StringBuffer();
    final published = Completer<void>();
    final subscription = body.stream.transform(utf8.decoder).listen((chunk) {
      received.write(chunk);
      if (received.toString().contains('data: 87') && !published.isCompleted) {
        published.complete();
      }
    });
    await app.run(() => Broadcast.publish('scores', '87'));
    await published.future.timeout(5.seconds);
    await subscription.cancel();
    expect(received.toString(), contains('event: update\ndata: 87\n\n'));
  });

  test('the quick start: /api/ping and a validated /api/echo', () async {
    final app = server.createApp();
    await app.boot();
    addTearDown(app.shutdown);
    final client = TestClient(app);

    (await client.get('/api/ping'))
        .assertOk()
        .assertExactJson({'status': 'ok', 'framework': 'Daravel'});
    (await client.post(
      '/api/echo',
      json: {'message': 'Hello'},
    )).assertOk().assertExactJson({'message': 'Hello'});
    (await client.post('/api/echo', json: {}))
        .assertStatus(422)
        .assertJsonPath('errors.message.0', 'The message field is required.');
  });

  test('the table: the post route, 401, 422 and 201', () async {
    final user = await ana();
    (await client.post(
      '/api/posts',
      json: {'title': 'Hello'},
    )).assertUnauthorized();
    (await client
            .actingAs(user, guard: 'sanctum')
            .post('/api/posts', json: {'title': 'x' * 121}))
        .assertStatus(422);
    (await client
            .actingAs(user, guard: 'sanctum')
            .post('/api/posts', json: {'title': 'Hello'}))
        .assertCreated()
        .assertJsonPath('data.title', 'Hello');
  });

  test('the table: the calls of its rows', () async {
    await app.run(() async {
      final user = await User.createWith(name: 'Ana', email: 'a@example.com');
      await User.createWith(
        name: 'Budi',
        email: 'b@example.com',
        active: false,
      );
      final post = await Post.createWith(title: 'Draft');
      final events = Event.fake();
      Auth.setUser(user);

      final [users, signedIn, id, stats] = await tableCalls(
        Request.fake(method: 'POST', path: '/', json: {'title': 'Hello'}),
        user,
        post,
      );

      expect((users! as LengthAwarePaginator<User>).total, 1);
      expect((signedIn! as User).id, user.id);
      expect(id, user.id);
      expect(stats, {'posts': 1});
      expect(await DB.table('posts').value<String>('title'), 'Hello');
      events.assertDispatched<UserRegistered>();
    });
  });

  test(
    'README.md and README.id.md: the Dart of the table is in the regions',
    () {
      final source = File('test/docs/package_readme_examples_test.dart')
          .readAsStringSync();
      final code = [
        for (final name in RegExp(
          r'// #region (readme-table-[\w-]+)',
        ).allMatches(source).map((m) => m[1]!))
          flat(regionOf(source, name)),
      ].join('\n');
      for (final readme in ['README.md', 'README.id.md']) {
        final spans = dartSpans(File(readme).readAsStringSync());
        if (spans.length != 15) {
          fail(
            'The table of $readme and its "Self-Documenting Routes" point '
            'have ${spans.length} Dart code spans, and this test knows 15. '
            'Put the code of a new one into a `readme-table-*` region and '
            'change the number here.',
          );
        }
        for (final span in spans) {
          expect(
            code.contains(span),
            isTrue,
            reason: '`$span` of $readme is not code of a readme-table region.',
          );
        }
      }
    },
  );
}

/// The lines between `// #region [name]` and `// #endregion [name]`.
String regionOf(String source, String name) {
  final lines = source.split('\n');
  final start = lines.indexWhere((l) => l.trim() == '// #region $name');
  final end = lines.indexWhere((l) => l.trim() == '// #endregion $name');
  if (start == -1 || end <= start) {
    throw StateError('No region [$name].');
  }
  return lines.sublist(start + 1, end).join('\n');
}

/// [code] on one line, as the formatter would write it if lines were
/// endless: the lines joined (without a space after an opening or before a
/// closing bracket or a `.`), comments left out, and no trailing comma.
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
  return out.toString().replaceAllMapped(RegExp(r',\s*([)\]}])'), (m) => m[1]!);
}

/// The code spans of the Dart column of the README's table, then those of
/// its point 6 ("Self-Documenting Routes").
List<String> dartSpans(String readme) {
  final lines = readme.replaceAll('\r\n', '\n').split('\n');
  final span = RegExp('`([^`]+)`');
  final header = lines.indexWhere(
    (l) => l.startsWith('| Laravel 12 (PHP) | Daravel (Dart) |'),
  );
  final point = lines.indexWhere((l) => l.startsWith('6. **'));
  if (header == -1 || point == -1) {
    throw StateError('No table or no point 6 in the README.');
  }
  final spans = <String>[];
  for (final line in lines.skip(header + 2)) {
    if (!line.startsWith('|')) {
      break;
    }
    final columns = line.split(RegExp(r'(?<!\\)\|'));
    spans.addAll(span.allMatches(columns[2]).map((m) => m[1]!));
  }
  spans.addAll(span.allMatches(lines[point + 1]).map((m) => m[1]!));
  return spans;
}
