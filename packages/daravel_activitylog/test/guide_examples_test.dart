// The regions between `// #region name` and `// #endregion name` are copied
// into docs/guide/activitylog.md by `dart run tool/docs/generate.dart`: they
// compile and run here, so the guide never shows code that does not work.
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel, CausesActivity {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['id', 'name'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  static Future<User> create(Map<String, Object?> attributes) =>
      definition.query().create(attributes);
}

// #region activitylog-model
final class Assessment extends Model with LogsActivity {
  static final ModelDefinition<Assessment> definition =
      ModelDefinition<Assessment>(
        table: 'assessments',
        factory: Assessment.new,
        fillable: ['title', 'score', 'status'],
        observers: [ActivityLogObserver<Assessment>()],
      );

  @override
  ModelDefinition<Assessment> get modelDefinition => Assessment.definition;

  static ModelQuery<Assessment> query() => definition.query();
  static Future<Assessment> findOrFail(Object id) => query().findOrFail(id);

  @override
  LogOptions get activitylogOptions => LogOptions.defaults()
      .logOnly(['title', 'score', 'status'])
      .logOnlyDirty()
      .dontSubmitEmptyLogs()
      .useLogName('assessments');
}
// #endregion activitylog-model

Future<void> gradeExam() async {
  // #region activitylog-update
  final exam = await Assessment.findOrFail(42);
  await exam.update({'score': 95, 'status': 'graded'});
  // #endregion activitylog-update
}

Future<void> readTheLog(Assessment exam, User user, String uuid) async {
  // #region activitylog-read
  final history = await exam.activities().latest().take(10).get();
  for (final entry in history) {
    final who = await entry.causer();
    Log.info('${who?['name']} ${entry.description} at ${entry.createdAt}', {
      'changes': entry.changes, // {attributes: {...}, old: {...}}
    });
  }

  await user.actions().get(); // with CausesActivity on User
  await Activity.query().inLog('security').get();
  await Activity.query().causedBy(user).forEvent('updated').get();
  await Activity.query().forBatch(uuid).get();
  await Activity.query().with_('causer').get(); // eager loading
  // #endregion activitylog-read
}

Future<void> lockExam(
  Request request,
  Assessment examSession,
  User user,
) async {
  // #region activitylog-manual
  await activity('security')
      .performedOn(examSession)
      .causedBy(user)
      .withProperties({'ip': request.ip, 'tab_switches': 3})
      .event('locked')
      .log(':causer.name locked :subject.title from :properties.ip');
  // #endregion activitylog-manual
}

/// A score of an exam session, logged as a whole.
final class Score extends Model with LogsActivity {
  static final ModelDefinition<Score> definition = ModelDefinition<Score>(
    table: 'scores',
    factory: Score.new,
    fillable: ['total'],
    observers: [ActivityLogObserver<Score>()],
  );

  @override
  ModelDefinition<Score> get modelDefinition => Score.definition;

  @override
  LogOptions get activitylogOptions => LogOptions.defaults().logFillable();
}

Future<void> finishExam(Assessment session, Score score) async {
  // #region activitylog-batch
  await LogBatch.within((uuid) async {
    await session.update({'status': 'finished'});
    await score.update({'total': 90});
  });
  // #endregion activitylog-batch
}

final class CreateTables extends Migration {
  const CreateTables();

  @override
  String get name => '2026_01_01_000000_create_test_tables';

  @override
  Future<void> up(SchemaBuilder schema) async {
    await schema.create('users', (table) {
      table.id();
      table.string('name');
      table.timestamps();
    });
    await schema.create('scores', (table) {
      table.id();
      table.integer('total').nullable();
      table.timestamps();
    });
    await schema.create('assessments', (table) {
      table.id();
      table.string('title');
      table.integer('score').nullable();
      table.string('status').nullable();
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    await schema.dropIfExists('assessments');
    await schema.dropIfExists('scores');
    await schema.dropIfExists('users');
  }
}

void main() {
  late Directory dir;
  late Application app;
  late TestClient client;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_activity_guide_');
    app = Application.configure(basePath: dir.path)
        .withActivityLog()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': '${dir.path}/app.sqlite',
          'LOG_CHANNEL': 'null', // Log.spy() reads the records
        })
        .withLogLevel(LogLevel.info)
        .withMigrations(const [CreateTables(), CreateActivityLogTable()])
        .withModels([User.definition, Assessment.definition, Score.definition])
        .withAuth(
          (auth) => auth.register(
            'token',
            ClosureGuard<User>(
              name: 'token',
              resolver: (request) async {
                final token = request.bearerToken();
                return token == null
                    ? null
                    : User.definition.query().find(int.parse(token));
              },
            ),
          ),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.put('/exams/42/grade', (_) async {
              await gradeExam();
              return Response.noContent();
            });
            router.post('/exams/{id}/lock', (request) async {
              await lockExam(
                request,
                await Assessment.findOrFail(request.param<int>('id')),
                await request.user<User>() ?? abort(401),
              );
              return Response.noContent();
            });
          },
        )
        .create();
    await app.boot();
    await app.run(() => App.make<Migrator>().run());
    client = TestClient(app);
  });

  tearDown(() async {
    Clock.restore();
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// User 7 and assessment 42, scored 60 and in progress.
  Future<(User, Assessment)> seed() => app.run(() async {
    Clock.travelTo(DateTime.utc(2026, 10, 28, 7));
    final user = await User.create({'id': 7, 'name': 'Ana'});
    // Id 42 as in the guide: `id` is not fillable.
    final exam = Assessment.definition.newInstance()
      ..forceFill({
        'id': 42,
        'title': 'Final exam',
        'score': 60,
        'status': 'in_progress',
      });
    await exam.save();
    return (user, exam);
  });

  test('saving a change writes the row the guide shows', () async {
    await seed();
    (await client.withToken('7').put('/exams/42/grade')).assertNoContent();
    final updated = await app.run(
      () async => (await Activity.query().forEvent('updated').get()).single,
    );
    expect(updated.toJson(), containsPair('log_name', 'assessments'));
    expect(updated.description, 'updated');
    expect(updated.event, 'updated');
    expect(updated.subjectType, r'App\Models\Assessment');
    expect(updated.subjectId, 42);
    expect(updated.causerType, r'App\Models\User');
    expect(updated.causerId, 7);
    expect(updated.changes, {
      'attributes': {'score': 95, 'status': 'graded'},
      'old': {'score': 60, 'status': 'in_progress'},
    });
  });

  test('a missing assessment is a 404, and nothing is logged', () async {
    (await client.withToken('7').put('/exams/42/grade')).assertNotFound();
    expect(await app.run(() => Activity.query().count()), 0);
  });

  test('reading the log', () async {
    final (user, exam) = await seed();
    Clock.travelTo(DateTime.utc(2026, 10, 28, 8));
    await client.withToken('7').put('/exams/42/grade');
    final log = await app.run(() async {
      final log = Log.spy();
      await readTheLog(exam, user, 'no-batch');
      return log;
    });
    // The newest first: the update by Ana, then the creation by nobody.
    expect(
      [for (final r in log.records) r.message],
      [startsWith('Ana updated at '), startsWith('null created at ')],
    );
    expect(log.records.first.context['changes'], {
      'attributes': {'score': 95, 'status': 'graded'},
      'old': {'score': 60, 'status': 'in_progress'},
    });
    await app.run(() async {
      expect(await user.actions().count(), 1);
      expect(
        await Activity.query().causedBy(user).forEvent('updated').count(),
        1,
      );
      expect(await Activity.query().inLog('security').count(), 0);
    });
  });

  test('an activity logged by hand fills its placeholders', () async {
    await seed();
    (await client.withToken('7').post('/exams/42/lock')).assertNoContent();
    await app.run(() async {
      final locked = (await Activity.query().inLog('security').get()).single;
      final ip = locked.getExtraProperty('ip');
      expect(ip, isA<String>());
      expect(locked.description, 'Ana locked Final exam from $ip');
      expect(locked.event, 'locked');
      expect(locked.getExtraProperty('tab_switches'), 3);
      expect(locked.subjectId, 42);
      expect(locked.causerId, 7);
    });
  });

  test('a batch gives its activities one batch_uuid', () async {
    final (_, exam) = await seed();
    await app.run(() async {
      final score = await Score.definition.query().create({'total': 60});
      await finishExam(exam, score);
      final updates = await Activity.query().forEvent('updated').get();
      expect(updates, hasLength(2));
      final uuid = updates.first.batchUuid;
      expect(uuid, isNotNull);
      expect(updates.last.batchUuid, uuid);
      expect(await Activity.query().forBatch(uuid!).count(), 2);
    });
  });
}
