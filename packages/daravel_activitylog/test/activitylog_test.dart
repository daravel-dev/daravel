import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_activitylog/commands.dart';
import 'package:daravel_activitylog/daravel_activitylog.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

final class User extends Model with AuthenticatableModel, CausesActivity {
  static final ModelDefinition<User> definition = ModelDefinition<User>(
    table: 'users',
    factory: User.new,
    fillable: ['name'],
  );

  @override
  ModelDefinition<User> get modelDefinition => User.definition;

  int get id => getAttr<num>('id').toInt();
  String get name => getAttr('name');
}

/// Spatie's README model: a few attributes, only what changed.
final class Assessment extends Model with LogsActivity {
  static final ModelDefinition<Assessment> definition =
      ModelDefinition<Assessment>(
        table: 'assessments',
        factory: Assessment.new,
        fillable: ['title', 'score', 'status', 'meta', 'author_id'],
        casts: {'meta': Cast.json},
        relations: {
          'author': () =>
              BelongsTo<User>(() => User.definition, foreignKey: 'author_id'),
        },
        observers: [ActivityLogObserver<Assessment>()],
      );

  @override
  ModelDefinition<Assessment> get modelDefinition => Assessment.definition;

  static LogOptions options = LogOptions.defaults()
      .logOnly(['title', 'score', 'status'])
      .logOnlyDirty()
      .dontSubmitEmptyLogs()
      .useLogName('assessments');

  @override
  LogOptions get activitylogOptions => options;

  static void Function(Assessment)? onTap;

  @override
  void tapActivity(Activity activity, String eventName) => onTap?.call(this);

  int get id => getAttr<num>('id').toInt();
}

/// Every attribute but the secret, soft deletes, a custom description.
/// Soft deletes, and logs every column, its key included.
final class LoggedPost extends Model with LogsActivity {
  static final ModelDefinition<LoggedPost> definition =
      ModelDefinition<LoggedPost>(
        table: 'posts',
        factory: LoggedPost.new,
        fillable: ['title'],
        softDeletes: true,
        observers: [ActivityLogObserver<LoggedPost>()],
      );

  @override
  ModelDefinition<LoggedPost> get modelDefinition => LoggedPost.definition;

  @override
  LogOptions get activitylogOptions => LogOptions.defaults().logAll();
}

final class Post extends Model with LogsActivity {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['title', 'secret'],
    softDeletes: true,
    observers: [ActivityLogObserver<Post>()],
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  @override
  LogOptions get activitylogOptions => LogOptions.defaults()
      .logAll()
      .logExcept(['secret', 'id', 'deleted_at'])
      .setDescriptionForEvent((event) => 'Post was $event');

  @override
  void tapActivity(Activity activity, String eventName) {
    activity.setAttr(
      'properties',
      jsonEncode({...activity.properties, 'tapped': eventName}),
    );
  }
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
    await schema.create('assessments', (table) {
      table.id();
      table.string('title');
      table.integer('score').defaultTo(0);
      table.string('status').defaultTo('draft');
      table.json('meta').nullable();
      table.unsignedBigInteger('author_id').nullable();
      table.timestamps();
    });
    await schema.create('posts', (table) {
      table.id();
      table.string('title');
      table.string('secret').nullable();
      table.timestamps();
      table.softDeletes();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) async {
    for (final table in ['posts', 'assessments', 'users']) {
      await schema.dropIfExists(table);
    }
  }
}

/// SQLite always; PostgreSQL and MySQL / MariaDB with `DARAVEL_TEST_PG` and
/// `DARAVEL_TEST_MYSQL`.
void main() {
  group('sqlite', activitylogTests);
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  if (pg != null && pg.isNotEmpty) {
    group(
      'pgsql',
      () => activitylogTests(databaseUrl: pg),
      tags: 'integration',
    );
  }
  final mysql = Platform.environment['DARAVEL_TEST_MYSQL'];
  if (mysql != null && mysql.isNotEmpty) {
    group(
      'mysql',
      () => activitylogTests(databaseUrl: mysql),
      tags: 'integration',
    );
  }
}

void activitylogTests({String? databaseUrl}) {
  late Directory dir;
  final apps = <Application>[];

  Map<String, String> env([Map<String, String> extra = const {}]) => {
    'APP_ENV': 'testing',
    'LOG_LEVEL': 'error',
    if (databaseUrl == null)
      'DB_DATABASE': '${dir.path}/app.sqlite'
    else
      'DB_URL': databaseUrl,
    ...extra,
  };

  Future<Application> boot([Map<String, String> extra = const {}]) async {
    final app = Application.configure(basePath: dir.path)
        .withActivityLog()
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withDatabaseConnection(
          'legacy',
          (_) => const ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        )
        .withEnv(env(extra))
        .withMigrations(const [CreateTables(), CreateActivityLogTable()])
        .withModels([User.definition, Assessment.definition, Post.definition])
        .withAuth((auth) {
          auth.register(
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
          );
        })
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.put('/assessments/{id}', (Request request) async {
              final assessment = (await Assessment.definition.query().find(
                int.parse(request.routeParams['id']!),
              ))!;
              await assessment.update({'score': 95, 'status': 'graded'});
              return {'ok': true};
            });
          },
        )
        .create();
    await app.boot();
    apps.add(app);
    return app;
  }

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_activity_'));

  tearDown(() async {
    for (final app in apps) {
      await app.shutdown();
    }
    apps.clear();
    Clock.restore();
    dir.deleteSync(recursive: true);
  });

  Future<Application> migrated([Map<String, String> extra = const {}]) async {
    final app = await boot(extra);
    await app.run(() async {
      if (databaseUrl != null) {
        final schema = await Schema.builder();
        for (final table in ['activity_log', 'posts', 'assessments', 'users']) {
          await schema.dropIfExists(table);
        }
        if (await schema.hasTable('migrations')) {
          await DB.table('migrations').whereIn('migration', [
            const CreateTables().name,
            const CreateActivityLogTable().name,
          ]).delete();
        }
      }
      await App.make<Migrator>().run();
    });
    return app;
  }

  Future<List<Activity>> activities() => Activity.query().orderBy('id').get();

  Future<Assessment> assessment(Map<String, Object?> attributes) =>
      Assessment.definition.query().create(attributes);

  test('model events, as Spatie records them', () async {
    final app = await migrated();
    await app.run(() async {
      final exam = await assessment({
        'title': 'Exam',
        'score': 60,
        'status': 'in_progress',
      });
      exam
        ..setAttr('score', 95)
        ..setAttr('status', 'graded');
      await exam.save();
      await exam.delete();

      final [created, updated, deleted] = await activities();
      expect(created.logName, 'assessments');
      expect(created.description, 'created');
      expect(created.event, 'created');
      expect(created.subjectType, r'App\Models\Assessment');
      expect(created.subjectId, exam.id);
      expect(created.causerType, isNull);
      expect(created.properties, {
        'attributes': {'title': 'Exam', 'score': 60, 'status': 'in_progress'},
      });
      expect(updated.event, 'updated');
      expect(updated.properties, {
        'attributes': {'score': 95, 'status': 'graded'},
        'old': {'score': 60, 'status': 'in_progress'},
      });
      expect(updated.changes, updated.properties);
      expect(deleted.event, 'deleted');
      expect(deleted.properties, {
        'old': {'title': 'Exam', 'score': 95, 'status': 'graded'},
      });
    });
  });

  test('a change of cancelled work is in the log', () async {
    final app = await migrated();
    await app.run(() async {
      final exam = await assessment({'title': 'Exam'});
      Future<void> cancelledAt(String sql, Future<void> Function() change) {
        final token = CancellationToken();
        late final void Function() stop;
        stop = DB.listen((event) {
          if (event.sql.toLowerCase().startsWith(sql)) {
            stop();
            token.cancel('timeout');
          }
        });
        return token.run(change);
      }

      await cancelledAt('update', () => exam.update({'score': 95}));
      await cancelledAt('delete', exam.delete);
      expect(
        [for (final activity in await activities()) activity.event],
        ['created', 'updated', 'deleted'],
      );
    });
  });

  test('database defaults are logged, as Spatie reads the row again', () async {
    final app = await migrated();
    await app.run(() async {
      await assessment({'title': 'Quiz'});
      final [created] = await activities();
      expect(created.properties['attributes'], {
        'title': 'Quiz',
        'score': 0,
        'status': 'draft',
      });

      // As in Laravel, the created model does not hold the database's
      // defaults, so its updates compare them with null until it is
      // refreshed.
      final quiz = (await Assessment.definition.query().first())!;
      final made = await assessment({'title': 'Created'});
      await made.update({
        'meta': {'room': 'A'},
      });
      expect((await activities()).last.properties, {
        'attributes': {'status': 'draft', 'score': 0},
        'old': {'status': null, 'score': null},
      });
      // Loaded from the database, it knows them: nothing to log.
      await quiz.update({
        'meta': {'room': 'A'},
      });
      expect(await activities(), hasLength(3));
    });
  });

  test('empty logs, ignored changes, a disabled model', () async {
    final app = await migrated();
    await app.run(() async {
      final exam = await assessment({
        'title': 'Exam',
        'score': 1,
        'status': 'draft',
      });
      // Not a logged attribute: with dontSubmitEmptyLogs, nothing.
      await exam.update({
        'meta': {'room': 'A'},
      });
      expect(await activities(), hasLength(1));

      final previous = Assessment.options;
      Assessment.options = LogOptions.defaults()
          .logOnly(['score'])
          .dontLogIfAttributesChangedOnly(['meta', 'updated_at']);
      await exam.update({
        'meta': {'room': 'B'},
      });
      expect(await activities(), hasLength(1));
      await exam.update({'score': 2});
      expect(await activities(), hasLength(2));
      Assessment.options = previous;

      exam.disableLogging();
      await exam.update({'score': 3});
      expect(await activities(), hasLength(2));
    });
  });

  test('json paths, relation attributes and dates', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await User.definition.query().create({'name': 'Ana'});
      final previous = Assessment.options;
      Assessment.options = LogOptions.defaults().logOnly([
        'meta->room.name',
        'author.name',
        'created_at',
      ]);
      Clock.travelTo(DateTime.utc(2026, 10, 28, 7, 30));
      await assessment({
        'title': 'Exam',
        'meta': {
          'room': {'name': 'A-1', 'floor': 2},
        },
        'author_id': ana.id,
      });
      Assessment.options = previous;
      final [created] = await activities();
      expect(created.properties['attributes'], {
        'meta': {
          'room': {'name': 'A-1'},
        },
        'author.name': 'Ana',
        'created_at': '2026-10-28T07:30:00.000000Z',
      });
    });
  });

  test(
    'a raw value that is a date is written as any other, as Spatie does',
    () async {
      final app = await migrated();
      await app.run(() async {
        final previous = Assessment.options;
        addTearDown(() => Assessment.options = previous);
        Assessment.options = LogOptions.defaults()
            .logOnly(['created_at', 'meta'])
            .useAttributeRawValues(['created_at', 'meta']);
        Clock.travelTo(DateTime.utc(2026, 10, 28, 7, 30));
        await assessment({
          'title': 'Exam',
          'meta': {'floor': 2},
        });
        final [created] = await activities();
        expect(created.properties['attributes'], {
          'created_at': '2026-10-28T07:30:00.000000Z',
          // Text, whatever the driver gives; the database spaces it.
          'meta': isA<String>().having(jsonDecode, 'decoded', {'floor': 2}),
        });
      });
    },
  );

  test('a raw value of a JSON column is its text, as Spatie logs it', () async {
    final app = await migrated();
    await app.run(() async {
      final previous = Assessment.options;
      addTearDown(() => Assessment.options = previous);
      Assessment.options = LogOptions.defaults()
          .logOnly(['meta'])
          .useAttributeRawValues(['meta'])
          .logOnlyDirty();
      Future<void> logged(Object? value, Object? text) async {
        await Activity.query().delete();
        await assessment({'title': 'Exam', 'meta': value});
        final [created] = await activities();
        expect(created.properties['attributes'], {'meta': text});
      }

      Matcher json(Object? value) =>
          isA<String>().having(jsonDecode, 'decoded', value);
      await logged([1, 'two'], json([1, 'two']));
      await logged('hello', '"hello"');
      await logged(5, '5');
      await logged(true, 'true');
      await logged(null, null);

      // The values before a change are text too.
      final exam = await assessment({
        'title': 'Exam',
        'meta': {'floor': 2},
      });
      await Activity.query().delete();
      await exam.update({
        'meta': {'floor': 3},
      });
      final [updated] = await activities();
      expect(updated.properties, {
        'attributes': {
          'meta': json({'floor': 3}),
        },
        'old': {
          'meta': json({'floor': 2}),
        },
      });
      // Another attribute alone changes no raw value.
      await Activity.query().delete();
      final read = (await Assessment.definition.query().find(exam.id))!;
      await read.update({'title': 'Other'});
      final [other] = await activities();
      expect(other.properties['attributes'], isEmpty);
    });
  });

  test('soft deletes and restores, every attribute but the excluded', () async {
    final app = await migrated();
    await app.run(() async {
      final post = await Post.definition.query().create({
        'title': 'Hello',
        'secret': 'hunter2',
      });
      Clock.travelTo(DateTime.utc(2026, 10, 28, 8));
      await post.delete();
      Clock.travelTo(DateTime.utc(2026, 10, 28, 9));
      await post.restore();
      // At the same instant updated_at does not change, so the restore
      // saves deleted_at alone and only `restored` is logged.
      await post.delete();
      await post.restore();
      Clock.restore();

      final rows = await activities();
      expect(
        [for (final a in rows) a.event],
        [
          'created',
          'deleted',
          // Laravel's restore() saves deleted_at and a later updated_at,
          // so Spatie logs the update as well as the restore.
          'updated',
          'restored',
          'deleted',
          'restored',
        ],
      );
      expect(rows.first.description, 'Post was created');
      final attributes =
          rows.first.properties['attributes']! as Map<String, Object?>;
      expect(
        attributes.keys,
        unorderedEquals(['title', 'created_at', 'updated_at']),
      );
      expect(rows.first.properties['tapped'], 'created');
      expect(rows[1].properties.keys, unorderedEquals(['old', 'tapped']));
    });
  });

  test('a model whose key was changed and not saved is logged as the row '
      'it deletes', () async {
    final app = await migrated();
    await app.run(() async {
      final first = await Post.definition.query().create({'title': 'First'});
      final second = await Post.definition.query().create({'title': 'Second'});
      final firstKey = first.key;
      first.setAttr('id', second.key);
      await first.delete();
      final deleted = (await activities()).last;
      expect(deleted.event, 'deleted');
      expect(deleted.getAttr<Object?>('subject_id'), firstKey);
    });
  });

  test('a save that changes the key is logged as the row it is now, and '
      'taps the model itself', () async {
    final before = Assessment.options;
    addTearDown(() => Assessment.options = before);
    Assessment? tapped;
    addTearDown(() => Assessment.onTap = null);
    Assessment.options = LogOptions.defaults().logAll();
    final app = await migrated();
    await app.run(() async {
      final model = await assessment({'title': 'First'});
      final author = User();
      model
        ..setRelation('author', author)
        ..forceFill({'id': 77, 'title': 'Moved'});
      Assessment.onTap = (model) {
        tapped = model;
        expect(model.getChanges().keys, containsAll(['id', 'title']));
      };
      await model.save();
      expect(tapped, same(model));
      expect(tapped!.related<User>('author'), same(author));
      final updated = (await activities()).last;
      expect(updated.event, 'updated');
      expect(updated.getAttr<Object?>('subject_id'), 77);
      final attributes =
          updated.properties['attributes']! as Map<String, Object?>;
      expect(attributes['id'], 77);
      expect(attributes['title'], 'Moved');
    });
  });

  test('an increment of a model whose key was changed and not saved is '
      'logged as the row it wrote', () async {
    final before = Assessment.options;
    addTearDown(() => Assessment.options = before);
    Assessment.options = LogOptions.defaults().logAll();
    final app = await migrated();
    await app.run(() async {
      final model = await assessment({'title': 'First', 'score': 1});
      final key = model.key;
      model.setAttr('id', 77);
      await model.increment('score');
      final updated = (await activities()).last;
      expect(updated.event, 'updated');
      expect(updated.getAttr<Object?>('subject_id'), key);
    });
  });

  test('a soft delete of a model whose key was changed logs, in old, the key '
      'it was deleted by', () async {
    final app = await migrated();
    await app.run(() async {
      final first = await LoggedPost.definition.query().create({
        'title': 'First',
      });
      final second = await LoggedPost.definition.query().create({
        'title': 'Second',
      });
      final firstKey = first.key;
      first.setAttr('id', second.key);
      await first.delete();
      final deleted = (await activities()).last;
      expect(deleted.event, 'deleted');
      expect(deleted.getAttr<Object?>('subject_id'), firstKey);
      expect(
        (deleted.properties['old']! as Map<String, Object?>)['id'],
        firstKey,
      );
    });
  });

  test('a subject whose key was changed and not saved reads activities by '
      'the key it holds, as relations do', () async {
    final app = await migrated();
    await app.run(() async {
      final first = await Post.definition.query().create({'title': 'First'});
      final second = await Post.definition.query().create({'title': 'Second'});
      await activity().performedOn(first).log('about first');
      await activity().performedOn(second).log('about second');
      first.setAttr('id', second.key);
      final read = [
        for (final a in await first.activities().get()) a.description,
      ];
      expect(read, contains('about second'));
      expect(read, isNot(contains('about first')));
    });
  });

  test('a hard delete of a model whose key was changed logs the key it was '
      'deleted by', () async {
    final before = Assessment.options;
    addTearDown(() => Assessment.options = before);
    Assessment.options = LogOptions.defaults().logAll();
    final app = await migrated();
    await app.run(() async {
      final first = await assessment({'title': 'First'});
      final second = await assessment({'title': 'Second'});
      final firstKey = first.key;
      first.setAttr('id', second.key);
      await first.delete();
      final deleted = (await activities()).last;
      expect(deleted.event, 'deleted');
      expect(deleted.getAttr<Object?>('subject_id'), firstKey);
      expect(
        (deleted.properties['old']! as Map<String, Object?>)['id'],
        firstKey,
      );
    });
  });

  test('a rollback removes the activity with the change', () async {
    final app = await migrated();
    await app.run(() async {
      await expectLater(
        DB.transaction(() async {
          await assessment({'title': 'Exam'});
          throw StateError('rolled back');
        }),
        throwsStateError,
      );
      expect(await activities(), isEmpty);
    });
  });

  test('withoutLogs and causedBy hold for after-commit work whose outer '
      'transaction timed out', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await User.definition.query().create({'name': 'Ana'});

      /// Creates an assessment after the commit of a transaction in [around],
      /// itself in a transaction that has timed out by then.
      Future<void> late(
        String title,
        Future<void> Function(Future<void> Function() body) around,
      ) async {
        final done = Completer<void>();
        await expectLater(
          DB.transaction(() async {
            try {
              await around(
                () => DB.transaction(() async {
                  await DB.afterCommit(() => assessment({'title': title}));
                  await Future<void>.delayed(const Duration(milliseconds: 300));
                }, connection: 'legacy'),
              );
            } finally {
              done.complete();
            }
          }, timeout: const Duration(milliseconds: 100)),
          throwsA(isA<TransactionTimeoutException>()),
        );
        await done.future;
      }

      await late('Silent', ActivityLog.withoutLogs);
      expect(await Assessment.definition.query().count(), 1);
      expect(await activities(), isEmpty);
      await late('By Ana', (body) => ActivityLog.causedBy(ana, body));
      expect((await activities()).single.causerId, ana.id);
    });
  });

  test('the authenticated user is the causer', () async {
    final app = await migrated();
    final (userId, examId) = await app.run(() async {
      final ana = await User.definition.query().create({'name': 'Ana'});
      final exam = await assessment({'title': 'Exam', 'score': 60});
      return (ana.id, exam.id);
    });
    final response = await app.handle(
      Request.fake(
        method: 'PUT',
        path: '/assessments/$examId',
        headers: {'authorization': 'Bearer $userId'},
      ),
    );
    expect(response.status, 200);
    await app.run(() async {
      final rows = await activities();
      expect(rows.first.causerId, isNull, reason: 'created outside a request');
      final updated = rows.last;
      expect(updated.causerType, r'App\Models\User');
      expect(updated.causerId, userId);
      final causer = await updated.causer();
      expect(causer, isA<User>());
      expect((causer! as User).name, 'Ana');
      final ana = (await User.definition.query().find(userId))!;
      expect(await ana.actions().get(), hasLength(1));
    });
  });

  test('activity() by hand, placeholders, causers', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await User.definition.query().create({'name': 'Ana'});
      final exam = await assessment({'title': 'Exam'});

      final logged = (await activity('security')
          .performedOn(exam)
          .causedBy(ana)
          .withProperties({'ip': '10.0.0.7', 'at': DateTime.utc(2026)})
          .withProperty('tab_switches', 3)
          .event('locked')
          .log(
            ':causer.name locked :subject.title from :properties.ip :unknown.x',
          ))!;
      expect(logged.description, 'Ana locked Exam from 10.0.0.7 :unknown.x');
      expect(logged.getExtraProperty('tab_switches'), 3);
      expect(logged.getExtraProperty('at'), '2026-01-01T00:00:00.000000Z');
      expect(logged.getExtraProperty('missing', 'none'), 'none');

      final reread = (await Activity.query().find(logged.id))!;
      expect(reread.logName, 'security');
      expect(reread.event, 'locked');
      expect(await reread.subject(), isA<Assessment>());
      expect(await exam.activities().inLog('security').get(), hasLength(1));
      expect(await Activity.query().causedBy(ana).get(), hasLength(1));
      expect(await Activity.query().forEvent('locked').get(), hasLength(1));

      await ActivityLog.causedBy(ana, () => activity().log('as Ana'));
      expect(
        (await Activity.query().causedBy(ana).get()).map((a) => a.description),
        contains('as Ana'),
      );
      final anonymous = (await activity()
          .causedByAnonymous()
          .tap((a) => a.setAttr('log_name', 'tapped'))
          .log('nobody'))!;
      expect(anonymous.causerId, isNull);
      expect(anonymous.logName, 'tapped');
      expect(anonymous.getAttr<Object?>('properties'), isEmpty);

      final eager = await Activity.query()
          .whereNotNull('causer_id')
          .with_('causer')
          .get();
      expect(eager.first.related<Model?>('causer'), isA<User>());
    });
  });

  test('batches and logging switched off', () async {
    final app = await migrated();
    await app.run(() async {
      final uuid = await LogBatch.within((uuid) async {
        await assessment({'title': 'One'});
        await LogBatch.within((inner) async {
          expect(inner, uuid, reason: 'a nested batch keeps the uuid');
          await activity().log('inside');
        });
        return uuid;
      });
      await activity().log('outside');
      final rows = await activities();
      expect([for (final a in rows) a.batchUuid], [uuid, uuid, null]);
      expect(await Activity.query().forBatch(uuid).get(), hasLength(2));
      expect(await Activity.query().hasBatch().get(), hasLength(2));

      await ActivityLog.withoutLogs(() async {
        expect(await activity().log('dropped'), isNull);
        await assessment({'title': 'Unlogged'});
      });
      expect(await activities(), hasLength(3));
    });

    final off = await boot({'ACTIVITY_LOGGER_ENABLED': 'false'});
    await off.run(() async {
      expect(await activity().log('dropped'), isNull);
      expect(await activities(), hasLength(3));
    });
  });

  test("Spatie's table, and rows a Laravel application wrote", () async {
    final app = await migrated();
    await app.run(() async {
      final schema = await Schema.builder();
      expect(
        [
          for (final column in await schema.getColumns('activity_log'))
            column.name,
        ],
        [
          'id',
          'log_name',
          'description',
          'subject_type',
          'event',
          'subject_id',
          'causer_type',
          'causer_id',
          'properties',
          'batch_uuid',
          'created_at',
          'updated_at',
        ],
      );
      final exam = await assessment({'title': 'Exam'});
      // As spatie/laravel-activitylog 4.10 inserts it.
      await DB.table('activity_log').insert({
        'log_name': 'default',
        'description': 'viewed',
        'subject_type': r'App\Models\Assessment',
        'subject_id': exam.id,
        'causer_type': null,
        'causer_id': null,
        'properties': '[]',
        'batch_uuid': null,
        'event': null,
        'created_at': '2026-10-28 08:00:00',
        'updated_at': '2026-10-28 08:00:00',
      });
      final laravel = (await Activity.query()
          .where('description', 'viewed')
          .first())!;
      expect(laravel.properties, isEmpty);
      expect(laravel.changes, isEmpty);
      expect(laravel.createdAt, DateTime.utc(2026, 10, 28, 8));
      expect((await laravel.subject())! as Assessment, isA<Assessment>());
      final ours = (await activity().performedOn(exam).log('ours'))!;
      final raw = await DB.table('activity_log').where('id', ours.id).first();
      expect(
        '${raw!['created_at']}',
        matches(RegExp(r'^\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d')),
      );
      await const CreateActivityLogTable().up(schema); // kept: the table exists
    });
  });

  test('activitylog:clean', () async {
    final app = await migrated();
    await app.run(() async {
      Clock.travelTo(DateTime.utc(2026, 1, 1));
      await activity('old').log('a');
      await activity('kept').log('b');
      Clock.travelTo(DateTime.utc(2026, 10, 1));
      await activity('old').log('c');
      Clock.restore();
    });
    Future<int?> dartisan(List<String> args, [Map<String, String>? extra]) =>
        DartisanRunner(
          () =>
              Application.configure(basePath: dir.path)
                  .withActivityLog()
                  .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
                  .withEnv(env(extra ?? const {}))
                  .create(),
          commands: activitylogCommands,
        ).run(args);

    Clock.travelTo(DateTime.utc(2026, 10, 28));
    expect(await dartisan(['activitylog:clean', '--days=abc']), 1);
    expect(
      await dartisan(['activitylog:clean'], {'APP_ENV': 'production'}),
      1,
      reason: 'needs --force in production',
    );
    expect(await dartisan(['activitylog:clean', 'old', '--days=100']), 0);
    await app.run(() async {
      expect([for (final a in await activities()) a.description], ['b', 'c']);
    });
    expect(await dartisan(['activitylog:clean', '--days=10']), 0);
    await app.run(() async {
      expect(await activities(), isEmpty);
    });
  });

  for (final days in ['-1', '999999999', '99999999999999999']) {
    test('activitylog:clean deletes nothing for $days days', () async {
      final app = await migrated();
      await app.run(() => activity().log('kept'));
      for (final (args, set) in [
        (['--days=$days'], const <String, String>{}),
        (
          const <String>[],
          {'ACTIVITY_LOGGER_DELETE_RECORDS_OLDER_THAN_DAYS': days},
        ),
      ]) {
        final code = await DartisanRunner(
          () =>
              Application.configure(basePath: dir.path)
                  .withActivityLog()
                  .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
                  .withEnv(env(set))
                  .create(),
          commands: activitylogCommands,
        ).run(['activitylog:clean', ...args]);
        await app.run(() async {
          expect(await activities(), hasLength(1), reason: '$args $set');
        });
        expect(code, days == '-1' ? 1 : 0, reason: '$args $set');
      }
    });
  }

  test('forceDelete is logged as deleted, of a trashed row too', () async {
    final app = await migrated();
    await app.run(() async {
      for (final trashed in [false, true]) {
        final post = await LoggedPost.definition.query().create({
          'title': 'Force me',
          'secret': 'hidden',
        });
        if (trashed) {
          await post.delete();
        }
        await Activity.query().delete();
        await post.forceDelete();
        final logged = (await activities()).single;
        expect(logged.event, 'deleted');
        expect(logged.description, 'deleted');
        expect(logged.subjectId, post.key);
        expect(logged.properties['old'], containsPair('title', 'Force me'));
      }
    });
  });

  test('placeholders read the properties as they are stored', () async {
    final app = await migrated();
    await app.run(() async {
      final logged = (await activity()
          .withProperties({
            'ip': '1.2.3.4',
            'at': DateTime.utc(2026, 1, 2, 3, 4, 5),
          })
          .tap(
            (activity) => activity.setAttr(
              'properties',
              jsonEncode({...activity.properties, 'added': 'yes'}),
            ),
          )
          .log(':properties.ip :properties.added :properties.at'))!;
      expect(logged.description, '1.2.3.4 yes 2026-01-02T03:04:05.000000Z');
    });
  });

  test('placeholders load the relations they name', () async {
    final app = await migrated();
    await app.run(() async {
      final ana = await User.definition.query().create({'name': 'Ana'});
      final exam = await assessment({'title': 'Exam', 'author_id': ana.id});
      final orphan = await assessment({'title': 'Exam'});
      Future<String?> log(Assessment subject, String text) async =>
          (await activity().performedOn(subject).log(text))?.description;
      expect(await log(exam, 'by :subject.author.name'), 'by Ana');
      expect(
        await log(orphan, 'by :subject.author.name'),
        'by :subject.author.name',
      );
      expect(
        await log(exam, 'by :subject.nobody.name'),
        'by :subject.nobody.name',
      );
    });
  });
}
